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
- **FTP frontier**: the newest series may not be on FTP yet (404), plus scattered
  per-series 404s (embargoed/withdrawn). `SKIP` skips the newest N; 404s are
  tolerated (logged, recorded to `failed.txt`). The lag is now small (~hundreds,
  not 3k — the newest accession was on FTP when last checked), so `SKIP=500` is
  the current default; a genuinely-recent series that 404s on FTP is recovered by
  the CGI backup pass (CGI reads the live DB).
- **Data-table bloat (the big slowdown)**: `family.soft.gz` interleaves sample
  metadata with per-sample data tables, and array/methylation series carry a huge
  platform annotation table up front. A 6-sample array series can be ~1 GB / 950k
  lines, **99.97% data-table rows that parseGeoSoft discards anyway**. Slowness
  tracks FILE SIZE, not sample count (a 2,160-sample seq series is ~5 MB / 2 s).
  Fix: `.geo_get_ftp` keeps only metadata lines (start with `!`/`^`) via a
  gzip|grep pipe (big files) or in-memory filter (small) — ~34 s → ~6 s, no 9 GB
  blowups, byte-identical rows. "First N lines" does NOT work: the platform table
  pushes sample 1 past line ~140k and samples are interspersed.
- **CGI platform cross-refs**: `acc.cgi targ=self` on a platform lists EVERY
  sample/series ever run on it (GPL17021 ≈ 326k lines / 11 MB) — `harvestGPL`
  drops the `!Platform_sample_id`/`!Platform_series_id` lines before parsing or it
  OOMs. Also: CGI series records carry NO platform, so the CGI pass backfills
  referenced-but-absent GPLs via `harvestGPL`.
- **Timeouts**: libcurl transfer cap is 120 s (`fetchSoft.R`/`harvestGSE.R`) and
  the stream's per-task timeout defaults to 120 s — dormant now that skip-table
  makes normal series ~6–15 s.
- **macOS fork bug (batch only)**: `mclapply` forks in `run_update.R` crash in
  objc/CoreFoundation during libcurl init unless
  `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`. `run_update_stream.R` uses crew
  (spawned processes, not forks) and does NOT need it. Launch long runs detached
  (`nohup … & disown`); a foreground tool call is SIGTERM'd at ~2 min. Redirect
  stdin too (`< /dev/null`) or the launch command hangs on the inherited pipe
  until the 2-min timeout SIGTERMs the whole process group (killing the run).
- **Spotlight indexing storm (the real overnight killer, 2026-07-19)**: macOS
  `mds_stores` re-indexes `GEOmetadb_update.sqlite` (20 GB) on every commit. The
  streaming writer's frequent small commits + WAL churn drove Spotlight into an
  I/O loop — disk saturated at ~230 MB/s / ~14k tps, harvest procs stuck in
  uninterruptible I/O wait ("UN"), even `sleep`/`kill`/`sqlite3` hung for
  minutes. Harvest rate collapsed to ~0.03 series/s and NO restart fixed it
  (contention is external to the harvest). Fix: `touch data/.metadata_never_index`
  (excludes the dir from Spotlight) AND prefer the batch orchestrator
  `run_update.R` here — its bulk 150-series commits churn the DB far less than
  the stream's per-50 commits, so it stayed at ~2.3 series/s while the stream
  crawled. Symptom to watch: main proc in "UN" state + `mds_stores` high CPU +
  `iostat` tps in the thousands.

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

## Progress — HARVEST COMPLETE (2026-07-19)
- **Delta closed to ZERO**: `discoverNewGSE` reports 0 new GSE to harvest —
  every current GEO series is now in `GEOmetadb_update.sqlite`.
- **Final counts**: gse **289,746** (= 289,632 GEO-current + 114 since-withdrawn,
  correctly retained), gsm 8,576,842, gpl 27,986, gse_gsm 10,332,504,
  gse_gpl 333,653, geoConvert 38,663,966. **gse.ID continuous 1..289,746, zero
  gaps, zero duplicates** (span == count).
- **Added vs the 2024-03 source snapshot** (`data/GEOmetadb.sqlite`):
  - Series (gse): 222,961 → 289,746 = **+66,785**
  - Platforms (gpl): 25,880 → 27,986 = **+2,106**
  - Samples (gsm): 7,017,233 → 8,576,842 = **+1,559,609**
- **Finalized**: `VACUUM; ANALYZE;` run 2026-07-19 (defragmented, fresh
  `sqlite_stat1` query stats); integrity_check `ok`; single clean file, no
  `-wal`/`-shm` sidecars. File ~22.7 GB (VACUUM reclaimed little — the update was
  almost all inserts).
- **How it finished**: after the 2024 snapshot (222,961) the ~66.7k delta was
  harvested mostly in one `run_update.R` batch run on 2026-07-19 (~49,648 series
  at ~1.8 series/s, SKIP=500), then a final `run_update.R 2000 100 8 0` (SKIP=0)
  frontier sweep grabbed the last 650 held-back/failed with zero failures.
  `failed.txt` holds 49 stale entries from the main run — all later succeeded in
  the SKIP=0 pass, so the CGI backup pass is NOT needed.
- **Spot-checked correct** against live GEO (E-utilities/acc.cgi) across every
  table + the public `geoConvert()` API: titles/dates/type/pubmed/platform/
  sample counts match, bidirectional accession resolution works, UTF-8 preserved.
- **NB on orchestrators**: `run_update.R` (batch, mclapply) proved the reliable
  workhorse here — its bulk 150-series commits avoid the Spotlight re-indexing
  storm that crippled `run_update_stream.R`'s frequent per-50 commits (see
  Data-source facts). The stream's straggler-immunity is nice but moot once the
  data-table bloat is filtered; the batch barrier cost little in practice.
- **NEXT = FINALIZE** (see below): VACUUM/ANALYZE, then swap
  `GEOmetadb_update.sqlite` → `GEOmetadb.sqlite`, update the download URL, host.

## Testing (do not touch the real working copy)
Point `GEO_UPDATE_DB` at a schema-only throwaway so trial runs never write
`GEOmetadb_update.sqlite`. `run_update_stream.R` refuses to auto-clone the 18 GB
source onto a custom target, so the throwaway must exist first:
```sh
sqlite3 data/GEOmetadb_update.sqlite '.schema' | sqlite3 data/GEOmetadb_test.sqlite
export GEO_UPDATE_DB="$PWD/data/GEOmetadb_test.sqlite"
Rscript inst/scripts/run_update_stream.R 10 4 120 5 500 1     # writes the throwaway only
```

## How to continue (streaming is the workhorse; use it, not the batch script)
```sh
export SCRATCH_DIR=/some/persistent/dir          # must persist across the run
export NCBI_API_KEY=$(zsh -lic 'printf %s "$NCBI_API_KEY"')   # from LOGIN shell
# NB: OBJC_DISABLE_INITIALIZE_FORK_SAFETY is only needed for the legacy batch
# run_update.R (mclapply forks). run_update_stream.R uses crew (spawned procs), so
# it is NOT needed there.

# 1. (re)generate the accession list into $SCRATCH_DIR/new_gse.txt (cheap, ~1 min).
#    Re-run each session so the delta reflects what is already loaded.
Rscript -e 'source("R/discoverNewGSE.R"); library(RSQLite);
  discoverNewGSE("data/GEOmetadb_update.sqlite",
                 file.path(Sys.getenv("SCRATCH_DIR"),"new_gse.txt"))'

# 2. FTP pass (primary). Args: TARGET CORES TIMEOUT FLUSH SKIP INTERVAL [SOURCE]
#    Idempotent: skips series already in the DB (the DB is the resume state).
#    Launch DETACHED for long runs (2-min foreground tool timeouts SIGTERM it):
nohup Rscript inst/scripts/run_update_stream.R 20000 6 120 30 500 1 \
      > "$SCRATCH_DIR/run.log" 2>&1 & disown
#    Watch: tail -f $SCRATCH_DIR/update_stream.log   (per-series: timing.csv)
#    Politeness: INTERVAL caps requests to <=1/s; CORES caps peak connections.
#    Raise CORES (~8-12) for speed; adaptive backoff guards resets either way.

# 3. CGI backup pass — recovers frontier / failed accessions FTP couldn't get
#    (public-but-not-yet-mirrored, transient resets). failed.txt is written by
#    the FTP pass. Gentler profile (throttled service, key does not apply):
GEO_WORKLIST=$SCRATCH_DIR/failed.txt \
  Rscript inst/scripts/run_update_stream.R 100000 3 120 30 500 3 cgi

# 4. Final frontier pass once GEO has mirrored the newest series: rerun step 2
#    with SKIP 0 (harvests the very newest that were held back).
```
Resumption is safe with no checkpoint file — `loadHarvest` skips series already
in the DB, and `harvested_done.txt` records loaded accessions. Re-running a
killed job just continues. Never run two writers against the same DB at once
(SQLite single-writer); if a run was killed uncleanly, `PRAGMA
wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;` to clear -wal/-shm.

## Finalize (once the delta is complete)
1. `VACUUM; ANALYZE;` the working copy.
2. Swap `GEOmetadb_update.sqlite` → `GEOmetadb.sqlite`; update the download URL
   in `R/getSQLiteFile.R`; host the gzipped file.
3. `gds`/`gds_subset`/`sMatrix` intentionally left empty (GEO stopped curating
   GDS; they were already empty in the 2024 snapshot).

## Branch / commits
All work is on branch **`data-update`** (not pushed). Nothing writes the source
DB; the working copy is separate for inspection before any swap.
