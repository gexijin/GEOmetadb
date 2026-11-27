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
  - `fetchSoft.R` — SOFT fetchers (`.geo_get_ftp`, `.geo_get`) on `curl`:
    404/410 fail at once (`http_permanent`), only network errors/408/429/5xx
    retry; truncated transfers and corrupt `.gz` are errors (pipe path signals
    gzip failure in-band with a marker line; small files verified with
    `memDecompress`); error messages never contain URLs. Output verified
    byte-identical to the old `url()` code. `tests/test_fetchSoft.R`.
  - `parseGeoSoft.R` — parse SOFT text → entities (the storage-convention rules)
  - `harvestGSE.R` — fetch + map a series to schema rows (`harvestGSE`)
  - `harvestGPL.R` — fetch platform rows
  - `loadHarvest.R` — idempotent transactional writer into the SQLite tables
  - `updateGEOmetadb.R` — **the entrypoint**: exported `updateGEOmetadb()` that
    runs discover → harvest (batch/mclapply) → load → enrich (`enrich=TRUE`
    default), additive & resumable
  - `enrichGSE.R` — exported `enrichGSE()`: merges NCBI's PubMed IDs into
    `gse.pubmed_id` (`refresh_pubmed_id=TRUE` default) and adds
    `gse.bioproject`/`sra_study`/`pubmed_title`/`pubmed_abstract`/`pubmed_mesh`
    from E-utilities (see Enrich)
  - `repairGSE.R` — exported `repairGSE()` / `findIncompleteGSE()`: brings
    sample links of series already in `gse` in line with GEO — `nolink` (no
    `gse_gsm`), `dangling` (`gse_gsm` → absent `gsm`), and with the enrich
    cache `short`/`extra` (link count ≠ GEO's esummary `n_samples`, which
    `enrichGSE()` now caches in `gds_summary.n_samples`). Re-harvests via FTP,
    inserts missing gsm/gpl/gse_gsm/gse_gpl/geoConvert rows, and (`prune=TRUE`)
    deletes links to samples GEO no longer lists — ONLY when the harvested
    sample count == GEO's n_samples; never deletes gsm rows, never touches
    the `gse` row. Run by `updateGEOmetadb(repair=TRUE)` (default) AFTER
    enrich so n_samples is fresh. `finalizeGEOmetadb()` runs a completeness
    check (`.completeness_counts`) → `metaInfo` "completeness: ..." rows +
    warning if any real gap remains.
  - `finalizeGEOmetadb.R` — exported `finalizeGEOmetadb()`: VACUUM → ANALYZE →
    integrity_check (+ optional gzip via the shared `.gzip_file`)
  - `publishGEOmetadb.R` — exported `publishGEOmetadb(db, dest_dir)`: gates vs
    `<db dir>/state/last_published.json` (integrity ok [never overridable],
    gse/gsm/gpl not shrunk, completeness gaps from finalize's metaInfo rows ≤
    last + `tolerance`; first publish = no state → current gaps become the
  baseline; `force=TRUE` overrides the latter two) → pigz/gzip into
    `dest_dir` under a temp name → verify → hard-link old to `previous/` →
    atomic rename; `.md5` + `GEOmetadb.info.json`. Only reads the DB.
    `tests/test_publishGEOmetadb.R` (hermetic, no network) covers every gate.
  - (pre-existing: `geoConvert.R`, `columnDescriptions.R`, `getSQLiteFile.R`, `getBiocPlatformMap.R`)
- `inst/scripts/run_update.R` — **THE one update command** (no other run
  scripts exist; `run_enrich.R`, `docker/update.R`, `docker/publish.sh` were
  removed 2026-11-27 as duplicates). Sources `R/` from the checkout (no
  install), `--steps=update,enrich,repair,finalize[,publish][,label]` (publish
  added by default when `--dest`/`PUBLISH_DIR` is set; label is NEVER a
  default — opt in with `--label`/`LABEL=1` or list it; it runs LAST so the
  Batch wait never delays the download; publish-gate failure still labels),
  `--db --dest --target --batch --cores --skip(0) --source --worklist
  --tolerance --keep-previous --force --label`; every option also from env (STEPS, DB,
  PUBLISH_DIR, ...). Per run `<db dir>/runs/<YYYYmmdd-HHMMSS>/` = scratch +
  `label.log` + `info.json` written LAST on every exit. Redacts the NCBI and
  OpenAI keys from its own messages (label.sh/GEOmine output streams through
  unfiltered; neither prints keys). An unfinished label run (`geomine_label/
  state/pending.env`, same DB timestamp) is resumed BEFORE update/enrich/repair
  write a new timestamp, even without `--label` (needs OPENAI_API_KEY, else a
  warning: its in-flight batches would be lost). enrich/repair without update
  write a new metaInfo `creation timestamp` (update always does) so labelling
  never sees a changed file under a labelled timestamp; the label gates accept
  an unchanged total (they refuse only a SHRINKING one).
  Exit 0 ok / 1 error / 3 publish gates failed / 5 label gates refused /
  6 label failed (data part fine) / 75 locked. Lock = an
  EXCLUSIVE transaction on `<db dir>/.update.lock` held for the whole run
  (POSIX lock dies with the process: never stale; per kernel, so a direct
  macOS run and a Docker Desktop run are NOT mutually excluded). macOS
  re-exec for fork safety.
  (The old `run_update_stream.R` crew orchestrator was **removed** 2026-07-19 —
  its bulk/CGI capability is folded into `updateGEOmetadb(source=)`; git history
  keeps it if the streaming straggler-immunity is ever wanted again.)
- `docker/` — **everything runs in ONE image** (`Dockerfile` = R +
  pipeline, label and Suggests deps + pigz/sqlite3/git/pandoc; NO code, data or
  secrets; user `dev` uid 1000 for the dev container). The job files live in
  `docker/` (moved out of `.devcontainer/` 2026-11-27: running the update in a
  container has nothing to do with dev containers); `.devcontainer/` holds ONLY
  `devcontainer.json`, which builds `../docker/Dockerfile` and
  mounts the checkout at `/repo` (same path as the job; data `/repo/data`,
  keys via `${localEnv:...}`). `run.sh` = host launcher for the weekly cron on
  the Linux server: env from
  `docker/geometadb.env` [gitignored], `HOST_DATA_DIR` default
  `<checkout>/data` → `/data`, optional `HOST_WWW_DIR` → `/www`; container
  `geometadb-update-<pid>` with `--init` (signals reach R), `--user` = data
  owner; `run.sh build|test|bash`; prints only on failure for cron MAILTO;
  refuses to start unless `HOST_WWW_DIR` (if set) exists and is writable.
  `entrypoint.sh` (passed as the command, NOT an image ENTRYPOINT, so the dev
  container is unaffected): disk check → `run_update.R "$@"` → prune runs.
  Exit 4 low disk. `README.md` is the runbook (setup, store bootstrap, exit
  codes, label gates). Working DB is `GEOmetadb_update.sqlite` everywhere.
- `inst/scripts/run_label.R` — **the separate curation command** (user decision
  2026-11-27: curation is its own script, optional, off by default):
  `--db --check --force`; takes the SAME `.update.lock` (exit 75 if an update
  runs), run dir `runs/<id>-label/` (`label.log`, `info.json`), runs
  `geomine/label.sh`. Exit 0 (unresolved = warning) / 1 / 5 gates refused /
  6 label failed / 75. Container: `docker/run.sh label [--check|--force]`.
- `geomine/` — the curation worker (excluded from the build): `code/` = GEOmine
  Stage-1 code vendored byte-identical at one commit (`VENDORED`; GEOmine has
  NO git remote, re-vendor with `geomine/vendor.sh /path/to/GEOmine`),
  `label.sh` (copies code into `<db dir>/geomine_label/` + appends
  `partition_overlay.R` → `register_partition.R` gates → GEOmine
  `run_stage1_update.sh` (OpenAI Batch, waits) → unresolved GSEs: publish the
  rest via `make_report.R`, exit 2 = warning → `run_info.R` → atomic publish of
  `annotations.csv` + `annotations.info.json` into `ANNOTATIONS_DIR` [default
  db dir]). Needs the Stage-1 store at `geomine_label/data/geomine.sqlite`
  (bootstrapped once from `~/Documents/research/GEOmine/data/geomine.sqlite`).
  Tested 2026-11-27 in the image: `tests/test_label_gates.sh` + `tests/test_label_sh.sh`
  (outcome handling with stand-in GEOmine scripts; both in `run.sh test`) PASS; the 2-series
  DB → exit 6 (no store) / exit 5 (gates); real DB `--check` → 0 GSEs;
  real DB label run with a dummy key (0 work = no API call) → published
  annotations.csv byte-identical to GEOmine's own (md5 f1701f6b…), DB mtime
  unchanged; pending.env resume before update.
- `tests/` — dev/integration tests (excluded from the build via `.Rbuildignore`)
- `data/` — local working DBs, **gitignored** (too large to commit):
  - `GEOmetadb.sqlite` — the 18 GB 2024-03-06 source snapshot (never written to)
  - `GEOmetadb_update.sqlite` — the working copy that receives new records
  - `enrich_cache.sqlite` — `enrichGSE()` fetch cache (keep between runs; it is
    what makes enrichment incremental). Not part of the delivered file.
  - `GEOmetadb_test.sqlite` — schema-only throwaway for tests (see Testing below)
- `man/` — hand-written `.Rd` docs (one per exported function)

## Pipeline (six stages)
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
4. **Orchestrate** — `updateGEOmetadb(target=Inf, batch=150, cores=8, skip=500,
   source="ftp")` (the run command uses skip=0): copies the DB (never the source), refreshes the worklist
   (`discover=TRUE`), harvests newest-available-first in parallel `mclapply`
   batches, loads each batch via the idempotent `loadHarvest`, stops at `target`.
   The `mclapply` **barrier** means a batch waits on its slowest member (one big
   single-cell `family.soft.gz` can stall a 150-batch minutes), but in practice
   this cost little once the data-table bloat is filtered, and the batch path's
   **bulk commits avoid the Spotlight storm** that crippled the old streaming
   writer (see Data-source facts). `source="cgi"` switches to a gentle serial
   backup pass (with GPL backfill). Run via `inst/scripts/run_update.R`.
5. **Enrich** — `enrichGSE(db)`, called by `updateGEOmetadb()` at the end of
   every run (`enrich=TRUE`, even with 0 new series; wrapped so a failure never
   affects the harvest — rerun `run_update.R --steps=enrich,finalize` to resume). ~75 min from an
   empty cache, ~40 min after; a same-day rerun (frontier sweep) is minutes
   since the esummary cache is fresh for 1 day. First it MERGES each series'
   esummary PubMed list into `gse.pubmed_id` (`refresh_pubmed_id=TRUE`:
   keep existing IDs/order, append NCBI-only, never remove; log
   `pubmed_id_refreshed.tsv`) — this is what catches papers linked to OLD
   series after harvest. Then: five additive TEXT columns on `gse`,
   NULL (never "") when absent. Phase A fetches into `data/enrich_cache.sqlite`,
   committing per request (a failed request leaves its items uncached):
   `esummary db=gds` POSTs of 500 for **every** series, re-asked each run
   (`sra_max_age=1` day — SRA links appear late, so no permanent "no SRA"
   answer); `efetch db=pubmed` POSTs of 200 for uncached PMIDs plus cached
   papers with no MeSH whose `MedlineCitation/@Status` is In-Process/
   In-Data-Review/Publisher, after `pubmed_recheck_days=30` (PubMed-not-MEDLINE
   never gets MeSH; MEDLINE papers are never refetched). Phase B rebuilds all
   five columns for every series from the cache in one `UPDATE ... FROM`
   (only changed rows written). Multi-paper series: titles/abstracts joined by a
   blank line in `pubmed_id` order, MeSH union by `ui`. Multiple SRA studies
   join with `";\t"`. Writes dated counts to `metaInfo` and descriptions to
   `geodb_column_desc`. Logs `pubmed_not_found.txt` and
   `pubmed_id_discrepancies.tsv` to `log_dir` (the run dir `data/runs/<id>/`).
   Gotcha: `gse.pubmed_id` is declared INTEGER but holds text like
   `"123;\t456"` — read it with `CAST(pubmed_id AS TEXT)` or RSQLite's type
   inference silently drops the second ID.
6. **Finalize** — `finalizeGEOmetadb(db, gzip=FALSE)`: `VACUUM` (defragment) →
   `ANALYZE` (query stats) → `integrity_check`, reports counts/size, optional
   gzip; prints the manual swap/host steps (which change the public download).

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
- **Timeouts**: FTP/CGI fetches have no total cap; a transfer stalling below
  1 kB/s for 60 s is aborted (connect timeout 30 s). CGI also has a 300 s cap.
- **API key hygiene**: `discoverNewGSE` POSTs to esearch so `api_key` is never
  in a URL (base `url()` warnings echo the full URL, key included);
  `inst/scripts/run_update.R` also redacts `api_key=`/the key from all its
  output, and the published `GEOmetadb.info.json` (written by
  `publishGEOmetadb()`) carries no warnings.
- **Discovery completeness**: every esearch page but the last must hold
  exactly 100k IDs, `<ERROR>` bodies are retried, and the run stops if the
  unique UIDs fall >1000 short of `<Count>` (first `<Count>` tag = total).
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

## Progress — SAMPLE REPAIR 2026-11-25 (missing gsm/gse_gsm fixed)
- **Problem**: 3,608 series had no `gse_gsm`/`gse_gpl` rows (and mostly no
  `gsm`), 811 series had `gse_gsm` → absent `gsm` (21,450 rows). 3,505 / 813 of
  them were already in the 2024-03-06 source snapshot.
- **Root cause**: the upstream 2024 build's `gsm` stops at last_update
  2024-02-29 while `gse` runs to 03-01; 3,338 of the inherited gaps are series
  made public Feb–Mar 2024, recorded without samples. `loadHarvest` skips
  series already present, so our updates never completed them. The 103 gaps
  our runs added are all genuinely sample-less on GEO (no esummary record).
- **Fix**: `repairGSE()` on the 4,419 series (63 min, 8 cores): 4,131 repaired
  — **every one now matches esummary n_samples exactly**; +38,641 gsm, +27,303
  gse_gsm, +3,498 gse_gpl, +2 gpl, +138,884 geoConvert. 12 series (e.g.
  GSE254486) also held 355 snapshot links to samples GEO no longer lists under
  them (live count = links − dangling, exactly); deleted those 355 gse_gsm rows
  + their 710 geoConvert edges (user-approved; list in `stale_links.tsv`).
- **Remaining** (both = GEO lists zero samples, no esummary record): no-link
  query **267**, dangling query **21** (288 total; 24 also 404 on FTP).
  GSE67263 → 7 samples, GSE112332 → 8.
- `updateGEOmetadb(repair=TRUE)` now runs this every update (also arg 7 of
  `run_update.R`); `tests/test_repairGSE.R` PASS. Scratch
  `data/scratch/run_2026-11-repair/` (`repair.log`, `repair_progress.log`,
  `esummary_nsamples.tsv`, `counts_before/after.txt`, `finalize.log`).
  Pre-repair `.gz` kept as `data/GEOmetadb_update_2026-11-pre-repair.sqlite.gz`.
- Counts now: gse 301,634, gsm 8,852,718, gpl 28,400, gse_gsm 10,639,408,
  gse_gpl 350,269, geoConvert 39,891,676. Re-finalized (`gzip=TRUE`):
  integrity `ok`, DB **26,787,368,960** bytes, `.gz` **1,706,678,401**
  (`gzip -t` OK). **NEXT = SWAP/HOST** (unchanged, manual).
- The "known pre-existing quirk" (21,450 dangling gse_gsm) in the 2026-09
  section below is now FIXED.

## Progress — PUBMED_ID REFRESH 2026-11-25 (stale-record finding, partly fixed)
- **Stale records**: GEO's esearch field `[UDAT]` = a series' last update date
  (verified equal to `!Series_last_update_date`). Day-by-day UDAT scan since
  2024-01-01 vs stored `last_update_date` → **26,053 series in the DB are older
  than GEO's copy** (18,911 from the 2024 snapshot, 5,857 July, 1,285 Sept).
  List + scanner: `data/scratch/run_2026-11/changed_series.csv`, `udat_scan.R`.
  Re-harvest diff of 10 of them: pubmed_id gained in 6/10, otherwise cosmetic
  (title typo, overall_design edits, contact, web_link); no sample/platform/
  status changes.
- **Fix for the main part**: `enrichGSE(refresh_pubmed_id = TRUE)` (CLI:
  `run_enrich.R DB CACHE TRUE`) merges NCBI's esummary PubMed list into
  `gse.pubmed_id` (existing IDs kept in order, NCBI-only appended, nothing
  removed; lone IDs stored as integer like harvested rows) before efetch.
  Run 2026-11-25 on the cached esummary (fresh <1 day, so no re-ask): **37,331
  series gained IDs**; 22,209 new PMIDs fetched (112 requests, 0 failed, 6 min).
  Scratch `data/scratch/run_2026-11-pmid/` (`enrich.log`, `finalize.log`,
  `pubmed_id_refreshed.tsv` old→new, `pubmed_id_discrepancies.tsv`).
- Counts: gse with pubmed_id 209,263 → **234,316**; pubmed_title 234,316,
  pubmed_abstract 233,267, pubmed_mesh 214,663. Remaining 72 discrepancies are
  DB-only IDs NCBI doesn't list (incl. the literal `0` on GSE41964/GSE238267 —
  kept by the never-remove rule).
- Verified: md5 over every other gse column identical before/after; 0 empty
  strings; every series with a pubmed_id has a title; spot checks match live
  GEO (GSE151589, GSE230296, GSE240784, GSE236393); test_enrichGSE.R PASS
  (6 new refresh checks).
- Re-finalized (`gzip=TRUE`): integrity `ok`, DB **26,685,230,080** bytes,
  `.gz` **1,700,494,395** (`gzip -t` OK). Prior post-enrich `.gz` kept as
  `data/GEOmetadb_update_2026-11-enriched.sqlite.gz`.
- **Still stale** (not fixed): title/summary/overall_design/contact/web_link
  edits and samples added later. Needs a replace mode in `loadHarvest` driven
  by the UDAT scan (~26k series, ~3 h at 2.4 series/s).
- **NEXT = SWAP/HOST** (unchanged, manual).

## Progress — ENRICH 2026-11-25 (bioproject / SRA / PubMed columns)
- `enrichGSE()` run on the finalized 2026-11-25 working copy; scratch
  `data/scratch/run_2026-11-enrich/` (`enrich.log`, `finalize.log`,
  `schema_/counts_/gse_md5_before|after`, `pubmed_not_found.txt`,
  `pubmed_id_discrepancies.tsv`). Pre-enrich `.gz` kept as
  `data/GEOmetadb_update_2026-11-pre-enrich.sqlite.gz`.
- esummary: 604 requests, 0 failed, 38 min; 301,476 records (= current GSE;
  158 withdrawn get none). efetch: 648 requests, 0 failed, 36 min; 129,472
  distinct PMIDs, 6 not found (incl. a literal `0` on GSE41964/GSE238267).
- Counts: sequencing series 201,283 → with bioproject 201,032, with sra_study
  76,266. All series: bioproject 301,297, sra_study 80,430 (43 with several
  SRPs). pubmed_id 209,263 → pubmed_title 209,256, pubmed_abstract 208,256,
  pubmed_mesh 191,565.
- Verified: checksum over the 18 original gse columns identical before/after;
  schema diff = the five appended columns only; all other table counts
  unchanged except metaInfo/geodb_column_desc; 0 empty strings; all MeSH JSON
  parses as [{ui,name,major}]; GSE158626 → PRJNA666001 / SRP285544;
  random cache entries match live esummary/efetch; `tests/test_enrichGSE.R` PASS;
  package v1.69.3 `R CMD check --ignore-vignettes` Status OK.
- Re-finalized (`gzip=TRUE`): integrity `ok`. DB 26,100,075,520 → **26,599,911,424**
  bytes (+0.50 GB); `.gz` 1,589,189,780 → **1,682,123,425** (+93 MB, `gzip -t` OK).
  Cache `data/enrich_cache.sqlite` 0.47 GB. Whole enrich + finalize ~85 min.
- **NEXT = SWAP/HOST** (unchanged, manual).
- **Finding**: esummary's PubMed list disagrees with `gse.pubmed_id` for 37,345
  series — 25,053 have papers at NCBI but none in the DB, 12,278 differ (NCBI
  typically lists more), 14 the reverse. Cause: the pipeline is additive-only and never
  refreshes `pubmed_id` after first harvest. Not changed (out of scope); a
  candidate follow-up is to refresh `pubmed_id` from esummary before efetch.

## Progress — RERUN 2026-11-25 (delta closed again; finalized)
- **Third run** on 2026-11-25, appending to the existing working copy. Scratch:
  `data/scratch/run_2026-11/` (`run.log`, `frontier.log`, `finalize.log`,
  `test_*.log`, `counts_before/after.txt`). The September `.gz` was kept as
  `data/GEOmetadb_update_2026-09.sqlite.gz` before finalize overwrote the name.
- **Discovery**: GEO reported 301,476 current GSE; 5,709 new (158 since-withdrawn
  retained). Main pass `run_update.R Inf 150 8 500`: 5,209 series / 141,167
  samples in 36 min (35 batches, 100% fetched, ~2.4 series/s). Frontier sweep
  `Inf 100 8 0`: 500 / 19,147 samples in 5 min, 100% fetched. **Zero failures,
  no `failed.txt`, CGI pass not needed.** Post-run `discoverNewGSE` → **0**.
- **Counts now**: gse **301,634**, gsm 8,814,077, gpl 28,398, gse_gsm 10,612,460,
  gse_gpl 346,771, geoConvert 39,753,502. gse.ID continuous 1..301,634, no
  duplicates. Newest accession GSE355990 (submitted 2026-11-24).
- **Added this run**: +5,709 series, +131,508 samples, +258 platforms.
- **Verified**: 4 series checked vs live `acc.cgi` (title/dates/status/platforms/
  sample counts match); parser round-trip on 4 new series → 0 diffs;
  `test_load_end2end.R` → PASS; `geoConvert()` GSE355990 ↔ GSM/GPL both ways
  (indexed lookup ~5 ms); 0 dangling gse_gsm among new series.
- **Not a bug**: 8 new series have no `gse_gpl`/`gse_gsm` rows — they are
  sample-less "Third-party reanalysis"/"Other" series; live GEO also lists 0
  samples and no platform (Sept run had 2 such).
- **Finalized**: `finalizeGEOmetadb(gzip=TRUE)` — integrity `ok`, DB **26.1 GB**
  (26,100,075,520 bytes), `.gz` **1.6 GB** (1,589,189,780 bytes, `gzip -t` OK).
  Whole run discover → finalize ~51 min.
- **NEXT = SWAP/HOST** (unchanged, manual).
- Gotcha: when waiting on the run, `pgrep -f "run_update.R Inf"` does NOT match
  (cmdline is `--file=inst/scripts/run_update.R --args Inf ...`); use
  `pgrep -f "run_update.R --args"`.

## Progress — RERUN 2026-09-14 (delta closed again; finalized)
- **Rerun of the whole pipeline** on 2026-09-14, ~2 months after the July
  harvest, appending to the existing `GEOmetadb_update.sqlite` (no re-copy of
  the source). Scratch dir for this run: `data/scratch/run_2026-09/`
  (`run.log`, `frontier.log`, `finalize.log`, `counts_before/after.txt`).
- **Discovery**: GEO reported 295,798 current GSE; 6,179 new vs the July DB
  (127 since-withdrawn retained). Main pass `run_update.R Inf 150 8 500`
  loaded 5,679 series / 106,894 samples in 39 min (38 batches, 100% fetched,
  ~2.4 series/s); frontier sweep `run_update.R Inf 100 8 0` loaded the 500
  held-back in 4 min, 100% fetched. **Zero failures, no `failed.txt`, CGI
  backup pass not needed.** Post-run `discoverNewGSE` → **0**.
- **Counts now**: gse **295,925** (295,798 current + 127 withdrawn), gsm
  8,682,569, gpl 28,140, gse_gsm 10,452,146, gse_gpl 340,365, geoConvert
  39,136,814. gse.ID continuous 1..295,925, no duplicates. Newest accession
  GSE347067 (submitted 2026-09-12).
- **Added this run**: +6,179 series, +105,727 samples, +154 platforms.
- **Verified**: 3 series spot-checked field-by-field vs live `acc.cgi`
  (title/dates/status/platform/sample count all match); parser round-trip
  test on 4 new series → 0 diffs; `tests/test_load_end2end.R` → PASS;
  `geoConvert()` resolves GSE347067 ↔ GSM/GPL both directions.
- **Known pre-existing quirk** (not from the pipeline): 21,450 `gse_gsm` rows
  reference GSMs absent from `gsm` — all belong to series from the 2024
  snapshot (the source DB has 21,464 such rows); 0 among series added since.
- **Finalized 2026-09-14**: `finalizeGEOmetadb(gzip=TRUE)` — VACUUM, ANALYZE,
  integrity_check, and `GEOmetadb_update.sqlite.gz` written. Whole rerun incl.
  finalize took ~55 min wall-clock.
- **New index `geoConvert_from_idx` on `geoConvert(from_acc, to_type)`**
  (2026-09-14): the upstream schema ships `geoConvert` (39M rows, the biggest
  table) with NO index, so every `geoConvert()` call was a full scan (~1 s warm,
  seconds cold). `finalizeGEOmetadb()` now creates it idempotently
  (`CREATE INDEX IF NOT EXISTS`); SQLite maintains it on later loads. Query plan
  confirmed `SEARCH ... USING INDEX geoConvert_from_idx`; lookup ~3 ms. Cost:
  DB 24.7 → **25.7 GB** (25,666,835,456 bytes), `.gz` 1.4 → **1.6 GB**
  (1,561,222,015 bytes, `gzip -t` OK). Re-finalized after adding it: integrity
  `ok`, no `-wal`/`-shm` sidecars. All other indexes are the upstream ones
  (accession indexes on gse/gsm/gpl, both columns of gse_gsm/gse_gpl) and are
  auto-maintained; only `sqlite_stat1` needs the explicit ANALYZE.
- **NEXT = SWAP/HOST** (unchanged, manual): swap `GEOmetadb_update.sqlite` →
  `GEOmetadb.sqlite`, host the `.gz`, update the URL in `R/getSQLiteFile.R`.
- **Limitation to remember**: the pipeline is additive-only. Series already in
  the DB whose GEO record changed later (samples appended, PubMed IDs added,
  status/last_update_date changes) are NOT refreshed. A refresh stage would
  need a modification-date discovery query plus a replace mode in
  `loadHarvest` (currently skip-if-present).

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
- **NEXT = SWAP/HOST** (Finalize step 2): VACUUM/ANALYZE already done; remaining
  is to swap `GEOmetadb_update.sqlite` → `GEOmetadb.sqlite`, update the download
  URL in `R/getSQLiteFile.R`, and host the gzipped file.
- **Pipeline finalized as functions** (2026-07-19): `updateGEOmetadb()` /
  `finalizeGEOmetadb()` now encapsulate the whole flow; the streaming
  orchestrator was retired. Both smoke-tested end-to-end.
- **Package v1.69.2, `R CMD check` clean** (Status: OK, 0 warnings/notes).
  Fixes made to get there: DESCRIPTION `Imports: parallel`; NAMESPACE now imports
  `gunzip` from `R.utils` (was undeclared `GEOquery`) + `mclapply`/`setNames`/
  `download.file`/`head`/`tail`; codoc fixes to `getSQLiteFile.Rd` (type="full")
  and `harvestGSE.Rd` (added `source`); `.Rbuildignore` excludes `.travis.yml`
  and build artifacts. New vignette `vignettes/UpdatingGEOmetadb.Rmd` (all chunks
  eval=FALSE except sessionInfo). The **existing** `GEOmetadb.Rmd` used defunct
  `dplyr::src_sqlite()` — modernized to `dbConnect(SQLite(), ...)`. Building
  vignettes needs Suggests installed (knitr, rmarkdown, dplyr, dbplyr, tm,
  wordcloud) + pandoc + network (the GEOmetadb.Rmd demo-DB download); the
  update vignette itself needs none. Tests: `tests/test_load_end2end.R` and
  `tests/test_parser_roundtrip.R` both pass (integration, need network + DB).

## Testing (do not touch the real working copy)
Harvest a couple of series into a schema-only throwaway and inspect. The
`.schema` dump carries a `sqlite_stat1` line (from ANALYZE) that is reserved on
import — drop it:
```sh
sqlite3 data/GEOmetadb_update.sqlite '.schema' | grep -v sqlite_stat \
  | sqlite3 data/scratch/smoke_test.sqlite
printf 'GSE288174\nGSE288177\n' > data/scratch/smoke_worklist.txt
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES   # macOS: BEFORE R starts
Rscript -e 'library(RSQLite);
  for (f in c("parseGeoSoft","fetchSoft","harvestGSE","harvestGPL",
              "loadHarvest","repairGSE","discoverNewGSE","updateGEOmetadb"))
    source(file.path("R", paste0(f, ".R")));
  updateGEOmetadb(target=2, db_out="data/scratch/smoke_test.sqlite",
                  worklist="data/scratch/smoke_worklist.txt", discover=FALSE,
                  cores=2, skip=0, enrich=FALSE)'
# (enrich=TRUE also works here and is a cheap integration test -- it only asks
#  NCBI about the 2 series; then also source R/enrichGSE.R above.)
```

## How to run an update (one command; runbook = `docker/README.md`)
```sh
docker/run.sh                            # weekly job: update,enrich,repair,finalize(,publish)
docker/run.sh --steps=enrich,finalize    # any subset; any run_update.R option
docker/run.sh --steps=publish --force    # after checking a gate refusal
docker/run.sh label                      # LLM curation (separate, optional; = run_label.R)
docker/run.sh label --check              # curation plumbing, no paid call
docker/run.sh --label                    # update, then curation
docker/run.sh test                       # hermetic tests
# in the dev container: Rscript inst/scripts/run_update.R --steps=...
# directly on the Mac (the script re-execs with the fork-safety env itself):
export NCBI_API_KEY=$(zsh -lic 'printf %s "$NCBI_API_KEY"')
nohup Rscript inst/scripts/run_update.R > data/logs/manual.log 2>&1 < /dev/null & disown
#   (`< /dev/null` matters: else the launcher hangs on stdin and gets SIGTERM'd)
# CGI backup pass for FTP failures:
#   run_update.R --steps=update --source=cgi --cores=1 --worklist=data/runs/<id>/failed.txt
```
Watch: `tail -f data/runs/<id>/update_progress.log` (or `data/logs/cron.log`).
macOS direct runs: keep Spotlight off the DB (`touch data/.metadata_never_index`).

Resumption is safe with no checkpoint file — `loadHarvest` skips series already
in the DB, and `harvested_done.txt` records loaded accessions. Never run two
writers against the same DB at once (SQLite single-writer); if a run was killed
uncleanly, `PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;` clears
any -wal/-shm.

## Finalize (once the delta is complete)
1. `finalizeGEOmetadb()` — `VACUUM; ANALYZE; integrity_check`. Verified
   2026-07-19: indexed lookups stay sub-ms; scans slow only in proportion to
   added rows.
2. `publishGEOmetadb(dest_dir=<web dir>)` (the run command's `publish` step)
   gates + atomically swaps in `GEOmetadb.sqlite.gz`. Still manual, once:
   point the URL in `R/getSQLiteFile.R` at the server.
3. `gds`/`gds_subset`/`sMatrix` intentionally left empty (GEO stopped curating
   GDS; they were already empty in the 2024 snapshot).

## Branch / commits
All work is on branch **`data-update`** (not pushed). Nothing writes the source
DB; the working copy is separate for inspection before any swap.
