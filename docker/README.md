# Updating GEOmetadb data (Docker; weekly cron on a Linux server)

This repository is the tool that updates the data. Every update, whether
scheduled or by hand, on the server or on a laptop, runs the same command
from a checkout of this repo:

```
docker/run.sh  ──►  container geometadb-update (R + dependencies only)
                      └─ /repo/inst/scripts/run_update.R      ← the one update command
                           update → enrich → repair → finalize → publish
```

- **The code is not in the image.** The checkout is mounted read-only at
  `/repo` and run from there, so `git pull` is the whole code update. Rebuild
  the image (`docker/run.sh build`) only when the R dependencies change.
- **The data lives in a host directory.** It defaults to `data/` in the
  checkout and is mounted at `/data`.
- **Publishing is optional.** If `HOST_WWW_DIR` is set, the result is
  published there as `GEOmetadb.sqlite.gz`. The swap is an atomic rename, so a
  download in progress never sees a partial file. It also writes an `.md5`,
  `GEOmetadb.info.json`, and keeps the previous build in `previous/`.

The steps are R functions in `R/`: `updateGEOmetadb()`, `enrichGSE()`,
`repairGSE()`, `finalizeGEOmetadb()` and `publishGEOmetadb()`.
`publishGEOmetadb()` only publishes if these checks pass against the last
publish:
- the integrity check is `ok`;
- the `gse`/`gsm`/`gpl` counts did not shrink;
- the completeness gaps grew by no more than `COMPLETENESS_TOLERANCE`.

## Layout

```
<checkout>/                         this repo (mounted read-only at /repo)
  docker/geometadb.env              your settings + NCBI key (gitignored, chmod 600)
HOST_DATA_DIR/  (default <checkout>/data, mounted at /data)
  GEOmetadb_update.sqlite           the working database (~27 GB), updated in place
  enrich_cache.sqlite               NCBI fetch cache (~0.5 GB) -- keep: makes enrich incremental
  GEOmetadb.sqlite                  (dev Mac only) the 2024 source snapshot -- never written
  runs/<YYYYmmdd-HHMMSS>/           per run: update_progress.log, worklists, failed.txt,
                                    info.json (written last; docker/label reads it)
  state/last_published.json         baseline for the next publish's gates
  .update.lock                      held by the running update (one run at a time)
  logs/cron.log                     everything, appended
  tmp/                              SQLite temp space (VACUUM needs ~DB size)
HOST_WWW_DIR/  (optional, mounted at /www)
  GEOmetadb.sqlite.gz  .md5  GEOmetadb.info.json  previous/
```

## Requirements

- **Docker.** On Linux, the user that runs cron must be in the `docker`
  group. Docker Desktop on a Mac works too. The image is Linux, so the macOS
  fork-safety issue doesn't apply. Spotlight still does, because the database
  file lives on the Mac's disk: keep `.metadata_never_index` in the data
  directory (`data/` has one).
- **Disk:** about 60 GB free for `HOST_DATA_DIR` (27 GB DB, a 27 GB VACUUM
  temp copy, plus slack) and about 6 GB in `HOST_WWW_DIR`. During a publish the
  current, previous and new `.gz` (about 1.7 GB each) coexist.
- **Web directory** (`HOST_WWW_DIR`): it must already exist and be writable
  by the owner of `HOST_DATA_DIR`, because the container runs as that user.
  `run.sh` checks this before starting.
- **RAM:** 4 GB is enough; 8+ GB is comfortable with `CORES=8`.
- **Outbound network:** HTTPS to `eutils.ncbi.nlm.nih.gov` and
  `ftp.ncbi.nlm.nih.gov`.
- **Optional:** an NCBI API key, which makes discovery and enrichment about
  3× faster.

## Set up a server (once)

```sh
# 1. code
git clone -b data-update https://github.com/<org>/GEOmetadb.git /srv/geometadb/GEOmetadb
cd /srv/geometadb/GEOmetadb

# 2. settings
cp docker/geometadb.env.example docker/geometadb.env && chmod 600 docker/geometadb.env
$EDITOR docker/geometadb.env    # NCBI_API_KEY, HOST_WWW_DIR, TZ, CORES; HOST_DATA_DIR if not ./data
mkdir -p /var/www/html/geo      # = HOST_WWW_DIR, writable by you (sudo chown $USER if needed)

# 3. image (R + dependencies; ~3 min)
docker/run.sh build

# 4. data: start from the current finalized database, not from scratch. Copy it
#    AND the enrich cache from the machine that has them (from the dev Mac):
#      rsync -avP data/GEOmetadb_update.sqlite data/enrich_cache.sqlite \
#            server:/srv/geometadb/GEOmetadb/data/
#    Make sure no process has the files open while copying.

# 5. first run by hand (~1.5-2 h; prints nothing on success). The first publish
#    has no baseline: its completeness gaps become the baseline for later ones.
docker/run.sh; echo "exit $?"
tail -f data/logs/cron.log          # in another terminal
cat "$HOST_WWW_DIR/GEOmetadb.info.json"

# 6. cron
crontab -e      # paste docker/crontab.example; fix the path and MAILTO
```

Cron emails whatever `run.sh` prints, and `run.sh` prints only on failure.
Set `ALWAYS_REPORT=1` to also get a weekly success line. If the host has no
mail transfer agent, check `logs/cron.log` instead.

## Running steps by hand

`docker/run.sh` passes any options through to `run_update.R`:

```sh
docker/run.sh                                   # the weekly run
docker/run.sh --steps=update --target=20        # load 20 new series only
docker/run.sh --steps=enrich,finalize           # redo enrichment
docker/run.sh --steps=publish --force           # publish after a gate refused it (checked by you)
docker/run.sh --steps=update --source=cgi --cores=1 --worklist=/data/runs/<id>/failed.txt
docker/run.sh bash                              # shell: R, sqlite3 /data/GEOmetadb_update.sqlite
```

Without Docker, the same command runs directly from the checkout:
`Rscript inst/scripts/run_update.R --steps=...`. See its header for all
options.

## Exit codes / what to do

| exit | meaning | action |
|---|---|---|
| 0 | done (and published, if configured) | none |
| 1 | error (NCBI down, R error, integrity check failed) | read the end of `logs/cron.log` or `runs/<id>/`. A rerun resumes safely, because the DB itself is the resume state. |
| 3 | publish gates failed; old download still live | read the `GATE:` lines. If the change is expected, run `docker/run.sh --steps=publish --force`. That never overrides a failed integrity check. |
| 4 | not enough free disk for VACUUM | free space on `HOST_DATA_DIR` |
| 75 | another run still holds `.update.lock` | none; it was skipped. The lock dies with its process, so it is never stale. It covers all Docker runs, or all direct runs, on one machine; on a Mac, don't mix a direct `Rscript` run with a Docker one at the same time. |

## Operations

- **Update the code:** `git pull` (or the optional cron line in
  `crontab.example`). Rebuild the image only if `DESCRIPTION` gains a
  dependency: `docker/run.sh build`.
- **Roll back the download:** move `previous/GEOmetadb_<date>.sqlite.gz` back
  over `GEOmetadb.sqlite.gz` and `md5sum` it into the `.md5` file. The working
  DB is not rolled back; the next run simply continues from it.
- **Killed run:** just let the next run start. It folds any leftover WAL back
  into the DB, and loading skips series already present.
- **Secrets:** the NCBI key travels only in POST bodies and the env file. Logs
  mask it, and the public `GEOmetadb.info.json` carries no warnings.
- **Known limitation:** the pipeline is additive. Edits made on GEO after a
  series was harvested are refreshed only for PubMed IDs (by enrich) and
  missing samples (by repair).
- **`getSQLiteFile()`** still downloads from the URL in `R/getSQLiteFile.R`.
  Pointing it at this server is a one-time package change.
