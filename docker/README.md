# Running GEOmetadb in a container (development + the weekly job)

Everything in this repository runs in **one container image**, built from
`docker/Dockerfile`. The image holds R and the dependencies only. The
checkout is mounted at `/repo`, so `git pull` is the whole code update, and the
data stay in a host directory.

- **Development:** open the repo in VS Code (or any dev-container client) and
  choose *Reopen in Container* (`.devcontainer/devcontainer.json`, optional). You get a shell with R, `sqlite3` and `pandoc`,
  at `/repo`, with the data in `/repo/data`.
- **The weekly job:** `docker/run.sh`, from cron on the Linux server.
  It starts a throwaway container from the same image and runs the update
  command. **LLM curation is a separate command** and is off by default:

```
docker/run.sh        ──► /repo/inst/scripts/run_update.R   ← the update
                                  update → enrich → repair → finalize → publish
docker/run.sh label  ──► /repo/inst/scripts/run_label.R    ← curation (optional)
                                  gates → GEOmine Stage 1 (OpenAI Batch) → annotations.csv
```

| step | what | where the code is |
|---|---|---|
| update, enrich, repair, finalize | new GEO series, PubMed/SRA enrichment, sample repair, VACUUM/ANALYZE/integrity | `R/` (package functions) |
| publish | gates vs the last publish, then an atomic swap of `GEOmetadb.sqlite.gz` into the web dir | `R/publishGEOmetadb.R` |
| curation (`run_label.R`) | LLM curation (GEOmine Stage 1) of the new or changed series, then `annotations.csv` | `geomine/label.sh` + vendored GEOmine in `geomine/code/` |

`publish` runs when `HOST_WWW_DIR` is set. Curation runs only when you ask
for it, in one of two ways (pick one):

- **its own job:** `run.sh label` (= `Rscript inst/scripts/run_label.R`), e.g.
  a second cron line after the weekly update (`crontab.example`);
- **at the end of the update:** `run.sh --label`, or `LABEL=1` in
  `geometadb.env`. It runs after publish, so the OpenAI Batch wait (usually
  1–2 h, at most ~24 h) never holds up the download.

Both take the same lock as the update, so the database cannot change while it
is being labelled, and an update and a curation run never overlap.

## Layout

```
<checkout>/                         mounted at /repo (read-only for the job)
  docker/geometadb.env       your settings + keys (gitignored, chmod 600)
  geomine/code/                     vendored GEOmine Stage-1 code (geomine/VENDORED = commit)
HOST_DATA_DIR/  (default <checkout>/data; /data in the job, /repo/data in the dev container)
  GEOmetadb_update.sqlite           the working database (~27 GB), updated in place
  enrich_cache.sqlite               NCBI fetch cache (~0.5 GB): keep, it makes enrich incremental
  annotations.csv                   published search index (one row per GSE) + annotations.info.json
  geomine_label/                    GEOmine's working directory for the label step:
    data/geomine.sqlite               THE Stage-1 store (bootstrap once, see below)
    data/stage1_batch/ cache/         Batch JSONL (audit), routing-index cache, work lists
    results/                          annotations.csv, retry lists, label_runs/<run id>.*
    state/label_partitions.tsv        auto-registered snapshot partitions
    state/pending.env                 a label run that has not finished (resumed first)
    previous/                         the previously published annotations.csv
    R/ config/ harmonization/ ...     working copy of geomine/code, refreshed every run
  runs/<YYYYmmdd-HHMMSS>/           per run: update_progress.log, label.log, worklists, info.json
  state/last_published.json         baseline for the next publish's gates
  .update.lock                      held by the running job (one run at a time)
  logs/cron.log                     everything, appended
  tmp/                              SQLite temp space (VACUUM needs ~DB size)
HOST_WWW_DIR/  (optional, mounted at /www)
  GEOmetadb.sqlite.gz  .md5  GEOmetadb.info.json  previous/
```

## Requirements

- **Docker.** On Linux, the user that runs cron must be in the `docker`
  group. Docker Desktop on a Mac works too. On a Mac, keep Spotlight off the
  data directory (`data/.metadata_never_index`).
- **Disk:** about 60 GB free for `HOST_DATA_DIR` (27 GB DB, a 27 GB VACUUM
  temp copy, plus slack; the label step adds ~2 GB) and about 6 GB in
  `HOST_WWW_DIR`.
- **Web directory** (`HOST_WWW_DIR`): it must already exist and be writable by
  the owner of `HOST_DATA_DIR`, because the container runs as that user.
  `run.sh` checks this before starting.
- **RAM:** 8 GB is comfortable with `CORES=8`.
- **Outbound network:** HTTPS to `eutils.ncbi.nlm.nih.gov`,
  `ftp.ncbi.nlm.nih.gov` and, for labelling, `api.openai.com`.
- **Keys:** an NCBI API key (optional, ~3× faster discovery and enrichment)
  and an OpenAI API key (for labelling).

## Set up the server (once)

```sh
# 1. code
git clone -b data-update https://github.com/<org>/GEOmetadb.git /srv/geometadb/GEOmetadb
cd /srv/geometadb/GEOmetadb

# 2. settings
$EDITOR docker/geometadb.env         # create it from the template in "Settings" below:
                                     # NCBI_API_KEY, OPENAI_API_KEY, HOST_WWW_DIR, TZ, CORES
chmod 600 docker/geometadb.env       # it holds the keys
mkdir -p /var/www/html/geo           # = HOST_WWW_DIR, writable by you

# 3. image (~10 min)
docker/run.sh build
docker/run.sh test            # hermetic tests: must end "ALL PASS"

# 4. data: start from the current finalized database, the enrich cache and the
#    GEOmine Stage-1 store, copied from the machine that has them. Make
#    consistent copies with SQLite's online backup, then rsync them:
#      sqlite3 -readonly ~/Documents/research/GEOmine/data/geomine.sqlite \
#              ".backup /tmp/geomine.sqlite"
#      rsync -avP data/GEOmetadb_update.sqlite data/enrich_cache.sqlite \
#            server:/srv/geometadb/GEOmetadb/data/
#      rsync -avP /tmp/geomine.sqlite \
#            server:/srv/geometadb/GEOmetadb/data/geomine_label/data/geomine.sqlite

# 5. curation only (skip if you don't use it): prove the plumbing without
#    spending (gates dry + GEOmine preflight)
docker/run.sh label --check; echo "exit $?"
grep -E 'work list|CHECK' data/logs/cron.log | tail -3

# 6. first full run by hand (prints nothing on success). The first publish has
#    no baseline: its completeness gaps become the baseline for later ones.
docker/run.sh; echo "exit $?"
tail -f data/logs/cron.log           # in another terminal

# 7. cron
crontab -e      # paste docker/crontab.example; fix the path and MAILTO;
                # uncomment the curation line, or set LABEL=1 (not both)
```

**The Stage-1 store is what makes labelling incremental.** It holds the
~300k finished labels that are carried forward, so only new or changed
series are sent to the model. Without it the label step fails ("no Stage-1
store"); it never relabels everything. Once the server has the store, it is
**the** authoritative store. Don't also run GEOmine's `run_stage1_update.sh`
elsewhere against newer snapshots, or the two stores fork and each pays to
label the same series. To give GEOmine the new labels, use the published
`annotations.csv`. To give it the store itself, copy it back with
`sqlite3 ... ".backup ..."` while no job is running.

Cron emails whatever `run.sh` prints, and `run.sh` prints only on failure.
Set `ALWAYS_REPORT=1` to also get a weekly success line.

## Settings (`docker/geometadb.env`)

`run.sh` reads its settings from `docker/geometadb.env` (or the file named by
`GEOMETADB_ENV`). The file is gitignored because it holds the keys, so it is
not in the checkout: create it from this template. Every line is optional;
with no file at all, `run.sh` updates `<checkout>/data` without publishing.

```sh
# geometadb.env -- settings for docker/run.sh and the container (gitignored; holds keys).
# Plain KEY=value lines only: read both by bash and by `docker --env-file`
# (no quotes, no spaces around =, no $VAR expansion).

# ---- host side (run.sh) --------------------------------------------------------
# Data directory: GEOmetadb_update.sqlite, enrich_cache.sqlite, geomine_label/,
# runs/, state/, logs/ (~60 GB free needed). Default: data/ in this checkout.
#HOST_DATA_DIR=/srv/geometadb/data
# Web directory to publish GEOmetadb.sqlite.gz (+ .md5, GEOmetadb.info.json,
# previous/) into. Leave unset to update without publishing (e.g. on a laptop).
#HOST_WWW_DIR=/var/www/html/geo
IMAGE=geometadb:latest
# Optional resource caps so the job can't starve the web server
#DOCKER_CPUS=8
#DOCKER_MEMORY=16g
# 1 = also print a line on success (cron then mails every week)
ALWAYS_REPORT=0
# Run directories kept in HOST_DATA_DIR/runs
KEEP_RUNS=8

# ---- container side (inst/scripts/run_update.R) --------------------------------
# NCBI E-utilities key (10 req/s instead of 3); paste the value itself here
NCBI_API_KEY=
# Contact address NCBI asks E-utilities clients to send with requests
NCBI_EMAIL=
TZ=America/Chicago
# Parallel FTP fetches / pigz threads, and series per DB commit
CORES=8
BATCH=150
# Newest N accessions held back from FTP (0 is right for a weekly job:
# anything not yet mirrored is simply found again next week)
SKIP=0
# Default: update,enrich,repair,finalize (+ publish when HOST_WWW_DIR is set)
#STEPS=update,enrich,repair,finalize,publish
# Publish gate: allowed growth in "real" completeness gaps vs last publish
COMPLETENESS_TOLERANCE=50
# Old downloads kept in HOST_WWW_DIR/previous
KEEP_PREVIOUS=1
# Working database file name inside HOST_DATA_DIR (normally leave as is; NOT
# GEOmetadb.sqlite -- in this repo that is the read-only 2024 source snapshot)
DB_FILE=GEOmetadb_update.sqlite

# ---- LLM curation (inst/scripts/run_label.R = `run.sh label`; OFF by default) ---
# 1 = the weekly run also curates the new series at its end (same as run.sh --label).
# Alternatively leave 0 and schedule `run.sh label` on its own (crontab.example).
LABEL=0
# OpenAI key: labels with gpt-6.2-sol through the OpenAI Batch API (half price).
OPENAI_API_KEY=
# Where annotations.csv + annotations.info.json are published (a container path).
# Default: the data directory (/data). /www = HOST_WWW_DIR, next to the download.
#ANNOTATIONS_DIR=/www
# Registration gates for a new snapshot, against the largest registered one
LABEL_MAX_NEW=20000
LABEL_MAX_DROP=2000
# GEOmine's own spending guard: max already-labelled GSEs relabelled per run
STAGE1_UPDATE_MAX_RELABEL=2000
```

## Running steps by hand

`run.sh` passes any options through to `run_update.R`, and after `label` to
`run_label.R` (see their headers):

```sh
docker/run.sh                                  # the weekly run
docker/run.sh --steps=update --target=20       # load 20 new series only
docker/run.sh --steps=enrich,finalize          # redo enrichment
docker/run.sh --steps=publish --force          # publish after a gate refused it (checked by you)
docker/run.sh --label                          # the weekly run, then curation
docker/run.sh label                            # curation only (publishes annotations.csv)
docker/run.sh label --check                    # curation plumbing, no paid call
docker/run.sh label --force                    # curate despite refused partition gates
docker/run.sh --steps=update --source=cgi --cores=1 --worklist=/data/runs/<id>/failed.txt
docker/run.sh bash                             # shell: R, sqlite3 /data/GEOmetadb_update.sqlite
```

In the dev container, run the same commands directly:
`Rscript inst/scripts/run_update.R --steps=...`, `Rscript inst/scripts/run_label.R`
(data in `/repo/data`).

## Exit codes / what to do

| exit | meaning | action |
|---|---|---|
| 0 | done (published / curated, if configured). A few unresolved GSEs are only a warning: they are retried by the next curation run | none |
| 1 | error (NCBI down, R error, integrity check failed) | read the end of `logs/cron.log` or `runs/<id>/`. A rerun resumes safely; the DB itself is the resume state |
| 3 | publish gates failed; old download still live (`--label` curation still ran) | read the `GATE:` lines. If expected: `run.sh --steps=publish --force`. Never overrides a failed integrity check |
| 4 | not enough free disk for VACUUM | free space on `HOST_DATA_DIR` |
| 5 | curation: the label gates refused the snapshot; nothing labelled (the data are fine) | read the `GATES FAILED` lines (see below). If understood: `run.sh label --force` |
| 6 | curation failed (OpenAI down, GEOmine refusal, missing store, ...); the data are fine | read `runs/<id>/label.log`. The next curation run resumes it |
| 75 | another update or curation run still holds `.update.lock` (e.g. a long Batch wait) | none; it was skipped. The lock dies with its process, so it is never stale |

## Curation (the label step)

`geomine/label.sh` (run by `run_label.R`, or by `run_update.R --label`) works
in `geomine_label/`:

1. Refreshes the working copy of the vendored GEOmine code (`geomine/code`) and
   appends the partition overlay to its `R/label_routing.R`.
2. **Registers the snapshot's 1a/1b partition** if it passes the gates (below).
3. Runs GEOmine's `run_stage1_update.sh` unchanged. Its selector carries every
   finished label forward and lists only the new or changed series, which go to
   `gpt-6.2-sol` through the OpenAI Batch API. There is one repair round. The
   step waits for the Batch to finish.
4. Writes `results/label_run.json` (snapshot, run id, GEOmine commit, counts,
   cost) and publishes `annotations.csv` + `annotations.info.json` into
   `ANNOTATIONS_DIR` (default: the data directory; `/www` puts them next to
   the download) by atomic rename. The old copy goes to `previous/`.

The **run id** is `stage1-auto-<snapshot timestamp>`. It comes from the data,
not the calendar, so a killed run's in-flight Batch jobs are reattached when
it is rerun on the same DB. An update would change that timestamp, so
`run_update.R` resumes an unfinished run (recorded in `state/pending.env`)
before update, enrich or repair touch the DB, with or without `--label`, as
long as `OPENAI_API_KEY` is set; without the key it warns that the run's
in-flight batches will not be collected. A failed run is an error and is never
mistaken for "unresolved": that needs GEOmine's own report of unresolved GSEs. If GSEs stay unresolved after the repair
round, the finished labels are published anyway and the unresolved ones are
listed again by the next run. A GSE that can never be labelled belongs in
GEOmine's `config/stage1_known_unlabelable.txt`; that is a GEOmine commit,
then re-vendor (below).

Cost: the 2026-11-25 update labelled 5,613 series for $23.61 (Batch pricing).
A week is typically ~700 new series.

### Registration gates

GEOmine refuses to label a snapshot whose metaInfo `creation timestamp` is
missing from `KNOWN_LABEL_PARTITIONS` (its `R/label_routing.R`), and every run
that changes data writes a new timestamp. `geomine/register_partition.R`
measures the snapshot's partition with GEOmine's own code and appends it to
`state/label_partitions.tsv` only if, compared with the largest snapshot
already registered:

| gate | default | why |
|---|---|---|
| total did not shrink | n/a | GEOmetadb updates are additive (equal is fine: enrich/repair runs and weeks with no new series write a new timestamp too) |
| new series ≤ `LABEL_MAX_NEW` | 20,000 | a week is ~700; far more means something upstream changed |
| neither 1a nor 1b dropped by more than `LABEL_MAX_DROP` | 2,000 | sample repairs legitimately move series 1b→1a (1,390 on 2026-11-25) |

GEOmine's own spending guard still applies after registration:
`STAGE1_UPDATE_MAX_RELABEL` (2,000) caps how many already-labelled series one
run may relabel. `geomine/partition_overlay.R` merges the TSV into the working
copy's `KNOWN_LABEL_PARTITIONS`: hand-registered entries always win, a
contradicting TSV row stops everything, and with no TSV the code behaves
exactly like GEOmine. `tests/test_label_gates.sh` covers all of this.

### In-place change

A timestamp that is already registered but **measures differently** is always
refused: the file changed under the same timestamp, so earlier labels under it
describe a different file. `run_update.R` prevents this by writing a new
timestamp whenever enrich or repair runs without update (update always writes
one). If it happens anyway (e.g. a hand edit of the DB), resolve it in GEOmine:
register the new triple in `KNOWN_LABEL_PARTITIONS`, relabel the affected series
as its `CLAUDE.md` describes, and re-vendor. Or simply run an update, which
writes a new timestamp that goes through the normal gates.

## Operations

- **Update the code:** `git pull` (or the optional cron line in
  `crontab.example`). Rebuild the image only when a dependency changes:
  `docker/run.sh build`.
- **Update GEOmine** (prompt, model, schema, vocabulary, …): on a machine with
  the GEOmine checkout, `geomine/vendor.sh /path/to/GEOmine`, review
  `git diff --stat geomine/code`, run `docker/run.sh test`, commit. A
  **schema or vocabulary bump** turns every carried-forward label into work;
  the relabel cap then refuses the run (exit 6). That is intended: a full
  relabel is a deliberate, hand-launched job, not a cron job.
- **Roll back the download:** move `previous/GEOmetadb_<date>.sqlite.gz` back
  over `GEOmetadb.sqlite.gz` and `md5sum` it into the `.md5` file. **Roll back
  the index:** `mv geomine_label/previous/annotations.* <ANNOTATIONS_DIR>/`.
  Neither the working DB nor the store is rolled back.
- **Killed run:** just let the next run start. It folds any leftover WAL back
  into the DB, loading skips series already present, and an unfinished label
  run is resumed first.
- **Secrets:** both keys live only in `geometadb.env` (passed with
  `--env-file`). `run_update.R` masks them in its own messages, GEOmine never
  prints them, and the published info files carry neither.
- **Known limitation:** the pipeline is additive. Edits made on GEO after a
  series was harvested are refreshed only for PubMed IDs (enrich) and missing
  samples (repair).
- **`getSQLiteFile()`** still downloads from the URL in `R/getSQLiteFile.R`.
  Pointing it at the server is a one-time package change.
