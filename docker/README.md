# GEOmetadb weekly update on a server (Docker + host cron)

A Docker image holds R and the GEOmetadb package. Once a week, host cron runs
`run.sh`, which starts a container to:

1. **update** the database from NCBI GEO by calling `updateGEOmetadb()`. This
   discovers new series, harvests them from FTP, refreshes PubMed IDs and
   enrichment, and repairs series with missing samples.
2. **finalize** it with `finalizeGEOmetadb()`: index, completeness check,
   VACUUM, ANALYZE and integrity_check.
3. **check** it before publishing. It publishes only if all of these hold:
   - integrity is `ok`;
   - the `gse`/`gsm`/`gpl` counts did not shrink since the last publish;
   - the completeness gaps grew by no more than `COMPLETENESS_TOLERANCE`.
4. **publish** it atomically to the web directory. The new `.gz` replaces the
   old one by rename, so a download in progress is never corrupted. Each
   publish also writes an `.md5` and `GEOmetadb.info.json` and keeps the
   previous build in `previous/`.

Your data stays on host directories that are mounted into the container. The
image holds no data and no secrets.

```
HOST_DATA_DIR/                      (mounted at /data)
  GEOmetadb.sqlite                  working database (~27 GB), updated in place
  enrich_cache.sqlite               NCBI fetch cache (~0.5 GB) -- keep it; makes enrich incremental
  state/last_published.json         baseline for next week's gates
  runs/<YYYYmmdd-HHMMSS>/           per run: job.log, update_progress.log, worklists, info.json
  logs/cron.log                     everything, appended
  tmp/                              SQLite temp space (VACUUM needs ~DB size)
HOST_WWW_DIR/                       (mounted at /www)
  GEOmetadb.sqlite.gz               the public download (~1.7 GB)
  GEOmetadb.sqlite.gz.md5
  GEOmetadb.info.json               date, counts and completeness of this build
                                    (public copy: warnings and gate details stay in runs/<id>/info.json)
  previous/GEOmetadb_<date>.sqlite.gz   last build(s), for rollback
```

## Requirements

- A Linux host with Docker. The account that runs cron must be in the
  `docker` group.
- **Disk:** about 60 GB free for `HOST_DATA_DIR` (27 GB DB, plus a 27 GB
  VACUUM temp copy, plus slack) and about 4 GB in `HOST_WWW_DIR` (current
  and previous `.gz`).
- **RAM:** 4 GB is enough; 8+ GB is comfortable with `CORES=8`.
- **Outbound network:** HTTPS to `eutils.ncbi.nlm.nih.gov` and
  `ftp.ncbi.nlm.nih.gov` (the GEO FTP tree is fetched over HTTPS).
- **Optional:** an NCBI API key (https://www.ncbi.nlm.nih.gov/account/settings/).
  It makes discovery and enrichment about 3× faster.

## 1. Build the image

**On the server**, from a checkout of this repository (branch `data-update`):

```sh
git clone -b data-update https://github.com/<org>/GEOmetadb.git /opt/geometadb-src
cd /opt/geometadb-src
docker build -f docker/Dockerfile -t geometadb-update:latest .
```

**Or build elsewhere and copy the image.** If the server is x86_64 and you
build on an Apple-Silicon Mac, add `--platform linux/amd64` (slower, emulated):

```sh
docker build --platform linux/amd64 -f docker/Dockerfile -t geometadb-update:latest .
docker save geometadb-update:latest | gzip | ssh server 'gunzip | docker load'
```

Rebuild whenever the package code changes. The next cron run uses the new
image automatically. To pin a version, tag the image, e.g.
`geometadb-update:1.69.5`, and set `IMAGE=` in the env file.

## 2. Install the job scripts

```sh
sudo mkdir -p /opt/geometadb && sudo chown $USER /opt/geometadb
cp docker/run.sh docker/geometadb.env.example docker/crontab.example /opt/geometadb/
cd /opt/geometadb
cp geometadb.env.example geometadb.env && chmod 600 geometadb.env
$EDITOR geometadb.env        # HOST_DATA_DIR, HOST_WWW_DIR, NCBI_API_KEY, TZ, CORES
```

`geometadb.env` must use plain `KEY=value` lines: no quotes, no spaces around
`=`, no `$VAR`. Both bash and `docker --env-file` read it.

## 3. Bootstrap the data (once)

Start from the current finalized database. Do not rebuild from the 2024
snapshot. Copy it **and the enrich cache** from the machine that has them.
Without the cache, the first run takes about 75 minutes longer.

```sh
mkdir -p /srv/geometadb/data /var/www/html/geo      # = HOST_DATA_DIR, HOST_WWW_DIR
# from the build machine (the working copy is named GEOmetadb_update.sqlite there):
rsync -avP data/GEOmetadb_update.sqlite server:/srv/geometadb/data/GEOmetadb.sqlite
rsync -avP data/enrich_cache.sqlite     server:/srv/geometadb/data/
```

Before you copy the cache, make sure no process has it open. Its `-wal`
file is folded in on the first run anyway.

Both directories must be writable by the user that runs cron. `run.sh` runs
the container as the owner of `HOST_DATA_DIR`.

## 4. First run, by hand

```sh
/opt/geometadb/run.sh; echo "exit $?"     # ~1.5-2 h; prints nothing on success
tail -f /srv/geometadb/data/logs/cron.log # in another terminal
cat /var/www/html/geo/GEOmetadb.info.json
```

For a dry run that doesn't publish, set `PUBLISH=0` in the env file. You can
publish that run later with `run.sh publish <RUN_ID>`.

## 5. Install the cron job

```sh
crontab -e     # paste docker/crontab.example; set MAILTO to your address
```

Cron emails whatever `run.sh` prints, and `run.sh` prints only on failure.
Set `ALWAYS_REPORT=1` to also get a weekly success line. If the host has no
mail transfer agent, check `logs/cron.log` instead.

## Exit codes / what to do

| exit | meaning | action |
|---|---|---|
| 0 | published (or `PUBLISH=0`) | none |
| 1 | error (NCBI down, R error, …) | read `runs/<id>/job.log`. A rerun resumes safely, because the DB itself is the resume state. |
| 3 | publish gates failed; old download still live | read the `GATES FAILED` lines and `runs/<id>/info.json`. If the change is expected, `run.sh publish <id> force` publishes it anyway (never when integrity failed). |
| 4 | not enough free disk for VACUUM | free space on `HOST_DATA_DIR` |
| 75 | previous run still running (lock held) | none; it was skipped |

## Operations

- **Shell in the container:** run `run.sh bash`. Inside it you have `R`,
  `sqlite3 /data/GEOmetadb.sqlite`, and `Rscript -e 'GEOmetadb::repairGSE("/data/GEOmetadb.sqlite")'`.
- **Roll back the download:**
  `mv /var/www/html/geo/previous/GEOmetadb_<date>.sqlite.gz /var/www/html/geo/GEOmetadb.sqlite.gz`,
  then `md5sum` it into the `.md5` file. The working DB is not rolled back.
  The next run simply continues from it.
- **Killed run:** just let the next run start. It folds any leftover WAL back
  into the DB, and `loadHarvest` skips series already loaded.
- **Pipeline knobs:** `CORES`, `BATCH`, `SKIP`, `ENRICH`, `REPAIR` in the env
  file. The defaults match the runs documented in `CLAUDE.md`.
- **Known limitation:** the pipeline is additive. Series edited on GEO after
  harvest are refreshed only for PubMed IDs (by enrich) and missing samples
  (by repair). Title and summary edits are not picked up.

## Pointing users at it

The package's `getSQLiteFile()` downloads from the URL hard-coded in
`R/getSQLiteFile.R`. After the first publish, change that URL to this
server's `GEOmetadb.sqlite.gz`. This is a one-time package change.
