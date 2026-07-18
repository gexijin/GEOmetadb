# GEOmetadb — database update project

## Goal
Update the GEOmetadb Bioconductor SQLite database (last refreshed 2024-03) with
recent GEO records, by adding a reproducible harvest pipeline to this package.
**Keep the package functional**: the existing public API (`geoConvert`,
`columnDescriptions`, `getBiocPlatformMap`, `getSQLiteFile`) and its
`GEOmetadb.sqlite`-in-working-directory contract must not change. New update
functions are additive.

## Repository layout
- `R/` — package functions (auto-exported via NAMESPACE `exportPattern`):
  - `discoverNewGSE.R` — find GSE accessions in GEO but not in the local DB
  - `fetchSoft.R` — SOFT fetchers (`.geo_get_ftp`, `.geo_get`)
  - `parseGeoSoft.R` — parse SOFT text → entities (the storage-convention rules)
  - `harvestGSE.R` — fetch + map a series to schema rows (`harvestGSE`)
  - `harvestGPL.R` — fetch platform rows
  - `loadHarvest.R` — idempotent transactional writer into the SQLite tables
  - (pre-existing: `geoConvert.R`, `columnDescriptions.R`, `getSQLiteFile.R`, `getBiocPlatformMap.R`)
- `inst/scripts/run_update.R` — the orchestrator (parallel harvest → batched load)
- `inst/scripts/run_update_stream.R` — streaming orchestrator (crew producer/
  consumer; paced + adaptive-backoff dispatch, single writer). See Pipeline §4.
- `tests/` — dev/integration tests (excluded from the build via `.Rbuildignore`)
- `data/` — local working DBs, **gitignored** (too large to commit):
  - `GEOmetadb.sqlite` — the 18 GB 2024-03-06 source snapshot (never written to)
  - `GEOmetadb_update.sqlite` — the working copy that receives new records
  - `GEOmetadb_test.sqlite` — schema-only throwaway for tests (see Testing below)
- `man/` — hand-written `.Rd` docs (one per exported function)

## Pipeline (four stages)
1. **Discover** — `discoverNewGSE(db_file, out_file)`: enumerates all current GSE
   UIDs via E-utilities `esearch` (db=gds, GSE[ETYP]), derives accessions
   arithmetically (`GSE = UID − 200000000`), set-differences against the local
   DB. Date-independent and exact. Writes a sorted accession list.
2. **Harvest** — `harvestGSE(accessions, source="ftp")`: **default source is FTP**
   (`ftp.ncbi.nlm.nih.gov/geo/series/GSExxxNNN/GSExxx/soft/GSExxx_family.soft.gz`),
   one gzipped file per series holding series + all samples + platform. Reuses
   `parseGeoSoft`. Returns records with `$gse`, `$gsm` (list), `$gpl` (list),
   `$gse_gsm`, `$gse_gpl`, `$accession`.
3. **Load** — `loadHarvest(con, records, gpl_rows)`: writes `gse`/`gsm`/`gpl`/
   `gse_gsm`/`gse_gpl`/`geoConvert` in one transaction. **Idempotent**: series
   already present are skipped (so the DB itself is the resume state). Continues
   the integer `ID` serials; builds all six `geoConvert` edge types.
4. **Orchestrate** — two options, same idempotent `loadHarvest`:
   - `inst/scripts/run_update.R TARGET BATCH CORES SKIP`: copies the DB, builds
     the worklist (newest-available first), harvests in parallel (`mclapply`),
     loads each batch, stops when TARGET loaded. Simple, but the `mclapply`
     **barrier** means each batch waits on its slowest member — one big
     single-cell `family.soft.gz` stalls the whole batch (observed 41s–33min per
     150-batch).
   - `inst/scripts/run_update_stream.R TARGET CORES TIMEOUT FLUSH SKIP INTERVAL`:
     **streaming** producer/consumer via `crew` — a persistent worker pool
     harvests concurrently and returns records as each finishes; the **main
     process is the sole SQLite writer** (drains completed records, commits in
     `FLUSH`-sized chunks, WAL). No batch barrier → a slow series runs in the
     background without blocking fast ones. Politeness: dispatch is paced
     `>= INTERVAL`s apart (global rate cap) and `<= CORES` in flight (peak
     concurrency), with **adaptive backoff** — spacing doubles (to 60s) on
     transient errors (resets/timeouts/5xx), decays back toward INTERVAL on
     success. crew workers are spawned processes, not forks, so the macOS
     objc fork bug does not apply here.

## Data-source facts (learned the hard way)
- **Use FTP, not the web CGI** (`acc.cgi`). The CGI is throttled at scale and
  the NCBI API key does **not** apply to it. FTP is bulk-friendly and ~15× faster.
- **`NCBI_API_KEY`** helps only E-utilities (discovery), not FTP. It lives in the
  user's **login** shell — pass it through explicitly:
  `export NCBI_API_KEY=$(zsh -lic 'printf %s "$NCBI_API_KEY"')`.
- **FTP frontier**: the newest ~2–3k series aren't on FTP yet (404), plus
  scattered per-series 404s (embargoed/withdrawn). The orchestrator's `SKIP` arg
  skips the newest N and it tolerates 404s (skip + log).
- **macOS fork bug**: `mclapply` forks crash in objc/CoreFoundation during
  libcurl init. Fix (already in `run_update.R` and required in the launch env):
  `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`. Launch long runs detached, not via
  a foreground `nohup &` (2-min tool timeouts SIGTERM it).

## Storage conventions (in `parseGeoSoft.R`, verified against the 2024 DB)
- Repeated `!Key = value` lines join with `";\t"` (semicolon+TAB) — universal.
- `submission_date`/`last_update_date` → ISO `YYYY-MM-DD`; `status` kept raw.
- A sample's `series_id` (multiple series) joins with a plain **comma**.
- `contact` is a composite: `Ucfirst(suffix): value` from `contact_*` lines,
  joined `";\t"`. **Personal names stored verbatim** (contributor, contact_name).
- `supplementary_file` value `"NONE"` → `""` (empty string, not NULL).
- `gsm.gpl` comes from `!Sample_platform_id`; `bioc_package` (gpl) left NA.
- Round-trip tests treat `contact` and `series_id` as **dynamic** (contact is
  rendered from the submitter's live GEO profile) and gate other diffs on
  `last_update_date` change — a mismatch on an unchanged record is a real bug.

## Progress
- **Delta measured**: 66,751 new GSE accessions (289,598 in GEO − 222,961 in DB).
- **Loaded so far**: `GEOmetadb_update.sqlite` holds **232,737 series**
  (2026-07-18) — **9,776 of the 66,751 delta harvested (~15%)**. IDs continuous
  222962..232737, no duplicates. Verified: re-harvest matches stored rows;
  `geoConvert()` resolves new accessions both ways; new records match live GEO
  (title/dates/type/pubmed/platform/sample IDs), UTF-8 preserved.
- **Remaining**: **~56,975 of the delta un-harvested — NOT finished.**
- Harvest is now fast/robust: `run_update_stream.R` (streaming, skip-table,
  paced+backoff, 120s timeouts) is the workhorse; the FTP big-file/data-table
  slowdown is solved (skip-table drops inline tables, ~34s→~6s on the worst
  cases). A CGI backup pass (`SOURCE=cgi`, `GEO_WORKLIST=failed.txt`) recovers
  frontier/failed accessions. To finish the remaining ~57k: run the FTP stream
  in chunks, then the CGI pass over `failed.txt`; drop `SKIP` toward 0 for a
  final frontier pass once GEO has mirrored the newest series.

## Testing (do not touch the real working copy)
Point `GEO_UPDATE_DB` at a schema-only throwaway so trial runs never write
`GEOmetadb_update.sqlite`. `run_update_stream.R` refuses to auto-clone the 18 GB
source onto a custom target, so the throwaway must exist first:
```sh
sqlite3 data/GEOmetadb_update.sqlite '.schema' | sqlite3 data/GEOmetadb_test.sqlite
export GEO_UPDATE_DB="$PWD/data/GEOmetadb_test.sqlite"
Rscript inst/scripts/run_update_stream.R 10 4 240 5 12800 1   # writes the throwaway only
```

## How to continue
```sh
export SCRATCH_DIR=/some/persistent/dir
export NCBI_API_KEY=$(zsh -lic 'printf %s "$NCBI_API_KEY"')
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
# 1. (re)generate the accession list into $SCRATCH_DIR/new_gse.txt (cheap, ~1 min)
Rscript -e 'source("R/discoverNewGSE.R"); library(RSQLite);
  discoverNewGSE("data/GEOmetadb_update.sqlite",
                 file.path(Sys.getenv("SCRATCH_DIR"),"new_gse.txt"))'
# 2. harvest the next chunk (idempotent; skips series already in the DB). Either:
#    a) batch:     Args: TARGET-loaded BATCH CORES SKIP(newest-N-to-avoid)
Rscript inst/scripts/run_update.R 20000 150 8 3000
#    b) streaming: Args: TARGET CORES TIMEOUT FLUSH SKIP INTERVAL(s between reqs)
Rscript inst/scripts/run_update_stream.R 20000 6 300 30 3000 1
```
Resumption is safe without the checkpoint file — `loadHarvest` skips series
already in the DB. Watch `$SCRATCH_DIR/update_progress.log`.

## Finalize (once the delta is complete)
1. `VACUUM; ANALYZE;` the working copy.
2. Swap `GEOmetadb_update.sqlite` → `GEOmetadb.sqlite`; update the download URL
   in `R/getSQLiteFile.R`; host the gzipped file.
3. `gds`/`gds_subset`/`sMatrix` intentionally left empty (GEO stopped curating
   GDS; they were already empty in the 2024 snapshot).

## Branch / commits
All work is on branch **`data-update`** (not pushed). Nothing writes the source
DB; the working copy is separate for inspection before any swap.
