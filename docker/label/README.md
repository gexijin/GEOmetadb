# GEOmine Stage-1 labelling of new GEOmetadb series (monthly, Docker + cron)

This job labels the series that GEOmetadb has gained since the last run. It runs
GEOmine **Stage 1 only** (curation fields: summary, topics, conditions, materials, ...).
It does not touch Stage 2/3 or the Stage-2 store, and it does not use the DB that
Stage 2 is pinned to.

Once a month, `run.sh start` does the following:

1. **Checks for a new snapshot.** If the live GEOmetadb file still has the same
   metaInfo `creation timestamp` as the last snapshot it labelled, it stops.
2. **Freezes** the live file once it has *settled* (see below) into
   `snapshots/GEOmetadb_<timestamp>.sqlite`. On APFS (macOS) or a reflink
   filesystem this is a copy-on-write clone: instant, and it takes no space
   until the weekly update rewrites the live file. The labeller only ever reads
   this frozen copy, so the weekly update can run at any time.
3. **Registers the snapshot's 1a/1b partition** if it passes the automatic
   gates (see [Registration gates](#registration-gates)).
4. **Runs GEOmine's `run_stage1_update.sh`** unchanged, inside the container.
   The selector carries every finished label forward and lists only the new or
   changed series. Those go to `gpt-6.2-sol` through the OpenAI Batch API.
   There's one repair round, then `results/annotations.csv` is regenerated.
5. **Publishes** `annotations.csv` and `annotations.info.json` next to the live
   GEOmetadb file, swapping them in by rename (atomic). Then it deletes the
   frozen snapshot.

`run.sh continue` runs daily. It finishes whatever is pending:

- Batch results, which can take up to 24 h;
- resends of failed requests;
- a freeze that had to wait for the weekly update to finish.

When nothing is pending, it does nothing.

Cost: the 2026-11-25 update labelled 5,613 series for $23.61 (Batch pricing). A
month is typically ~3,000 new series.

## Files

```
docker/label/
  README.md               this file
  run.sh                  host launcher (cron/launchd calls it; owns state and publishing)
  build.sh                builds the image from a GEOmine checkout (git archive of one commit)
  Dockerfile              R + Stage-1 packages + GEOmine@commit + the scripts below
  entrypoint.sh           container commands: label, check, register, status, selftest, bash
  register_partition.R    the registration gates
  partition_overlay.R     merges auto-registered partitions into GEOmine's registry (image only)
  run_info.R              writes label_run.json (provenance of the published CSV)
  selftest.sh             hermetic test of the gates and the overlay
  label.env.example       settings (copy to label.env, chmod 600)
  crontab.example         monthly start + daily continue
  launchd/*.plist         the same for macOS launchd (catches up after sleep)
```

Data layout. The defaults put everything under `GEOmetadb/data` (`../../data`
from this directory):

```
GEOmetadb/data/
  GEOmetadb_update.sqlite        the LIVE database, updated in place (LIVE_DB_FILE); only read here
  annotations.csv                PUBLISHED search index: one row per GSE, all snapshots
  annotations.info.json          its provenance: snapshot, run id, GEOmine commit, counts, cost
  geomine_label/                 LABEL_DIR: this job's own state
    geomine_data/    -> /opt/geomine/data      geomine.sqlite (THE Stage-1 store), stage1_batch/
                                               (Batch JSONL, kept for audit), cache/, work lists
    geomine_results/ -> /opt/geomine/results   annotations.csv, llm_usage.tsv, retry files,
                                               label_runs/<run_id>.{json,cost.txt}
    snapshots/       -> /label/snapshots (ro)  the frozen GEOmetadb copy being labelled
    state/           -> /label/state           target.env, last_complete.env,
                                               label_partitions.tsv (auto-registry)
    logs/label.log                             everything, appended
    previous/                                  the previously published annotations.csv
```

## Requirements

- Docker (Docker Desktop on macOS). The image is ~1 GB, and builds for the
  host's architecture.
- A GEOmine checkout (`GEOMINE_SRC`). The image is built from one of its
  commits. **Nothing in the checkout is modified.**
- An OpenAI API key (`OPENAI_API_KEY`). Batch transport is used, at half the
  price.
- **Disk:**
  - about 1.5 GB for the store and results;
  - space for one frozen snapshot: free on APFS (a clone) until the weekly
    update rewrites the live file, otherwise about 27 GB;
  - `annotations.csv` is about 350 MB, plus one previous copy.
- The `sqlite3` CLI on the host (macOS has it). `run.sh` falls back to the
  image's copy for reading metadata.

## Setup

```sh
cd ~/Documents/GitHub/GEOmetadb/docker/label
cp label.env.example label.env && chmod 600 label.env
$EDITOR label.env            # GEOMINE_SRC, OPENAI_API_KEY, LIVE_DB_FILE, TZ

./build.sh                   # image geomine-label:latest (+ :<commit>)
./run.sh selftest            # gates + overlay, hermetic: must end "SELFTEST OK"
```

**Bootstrap the store, once.** The job needs the existing Stage-1 store: it is
how ~300k finished labels are recognised and carried forward. Without it, the
first run would try to relabel everything; the relabel bound refuses that, but
you would not get a result either.

```sh
./run.sh bootstrap ~/Documents/research/GEOmine/data/geomine.sqlite
```

The copy is made with SQLite's online backup, so the source store is only read.
**From then on, `GEOmetadb/data/geomine_label/geomine_data/geomine.sqlite` is the
authoritative store for incremental labelling.** Don't also run
`run_stage1_update.sh` from the GEOmine checkout against newer snapshots. The two
stores would fork, and each would pay to label the same new series. To give
GEOmine the new labels, use the published `annotations.csv`. To give it the
store itself, copy it back (`sqlite3 <label store> ".backup <GEOmine>/data/geomine.sqlite"`)
while no labelling run is active.

**Prove the plumbing without spending:**

```sh
./run.sh check     # freeze -> gates (dry) -> GEOmine preflight + tests; no paid call
```

On the 2026-11-25 snapshot, which is already fully labelled, this reports
`work list: 0 GSEs` for both variants.

**First run, by hand:**

```sh
./run.sh start; echo "exit $?"     # prints nothing on success
tail -f ../../data/geomine_label/logs/label.log
./run.sh status
```

**Schedule it:**

- **Always-on Mac or Linux server: cron.** Run `crontab -e` and paste
  `crontab.example`. On macOS, cron needs **Full Disk Access** to reach
  `~/Documents`: System Settings › Privacy & Security › Full Disk Access ›
  add `/usr/sbin/cron`. Without it, the job fails silently with "Operation not
  permitted".
- **Mac that sleeps: launchd.** cron skips any job whose time passes while the
  Mac is asleep; launchd runs it on wake. Run `./run.sh check` once first, so
  that `logs/` exists. Then:
  ```sh
  cp launchd/*.plist ~/Library/LaunchAgents/
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/org.geometadb.label.start.plist
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/org.geometadb.label.continue.plist
  ```
  Anything that needs you is written to `logs/attention.log`, because launchd
  doesn't send mail. `/bin/bash` may need Full Disk Access for the same reason
  cron does.

Docker Desktop must be running at the scheduled time. While a run is active,
`run.sh` holds a `caffeinate` assertion so the Mac doesn't sleep during a Batch
wait.

## How a month runs

`state/target.env` holds the snapshot in progress. `state/last_complete.env`
holds the last one finished.

| target status | `start` (monthly) | `continue` (daily) |
|---|---|---|
| none | new live snapshot? freeze, register, label; otherwise no-op | no-op |
| `waiting`: live DB not settled at freeze time | try again | try the freeze again |
| `labelling` | resume (same run id) | resume (same run id) |
| `blocked`: gates refused | try again from the current live DB (a newer snapshot may pass) | no-op (logged) |

**Settled** means all of the following hold:

- no non-empty `-wal` file and no `-journal` file;
- no running `geometadb-update*` container;
- the file is unmodified for `SETTLE_MINUTES` (60);
- if the Docker update job has run directories (`UPDATE_RUNS_DIR`, default
  `data/runs`), its newest `info.json` is no older than the DB and has
  integrity `ok`.

After copying, the job checks that the live file's size and mtime did not
change during the copy. If they did, the copy is discarded and the target
waits.

**Run id** is `stage1-auto-<snapshot timestamp>`. It comes from the data, not
the calendar, so every resume of the same snapshot reattaches to the same
in-flight Batch jobs. GEOmine's Batch runner never resends a request that is
still out.

## Registration gates

GEOmine refuses to label a snapshot whose metaInfo timestamp is missing from
`KNOWN_LABEL_PARTITIONS` (`R/label_routing.R`). Registering one is normally a
hand edit, and GEOmetadb rewrites that timestamp on every weekly update. This
job decides in advance instead. `register_partition.R` measures the 1a/1b
partition of the frozen snapshot with GEOmine's own `build_gse_label_index()`
and appends it to `state/label_partitions.tsv` only if, compared with the
largest snapshot already registered:

| gate | default | why |
|---|---|---|
| total grew | n/a | GEOmetadb updates are additive |
| new series ≤ `LABEL_MAX_NEW` | 20,000 | a month is ~3,000; far more means something upstream changed |
| neither 1a nor 1b dropped by more than `LABEL_MAX_DROP` | 2,000 | sample repairs legitimately move series 1b→1a (1,390 on 2026-11-25) |

GEOmine's own spending guard still applies after registration:
`STAGE1_UPDATE_MAX_RELABEL` (2,000) caps how many already-labelled series one
update may relabel.

If a timestamp is already registered but **measures differently**, it is always
refused. That means the file was changed in place under the same timestamp.
See [In-place change](#in-place-change).

**How the registry reaches GEOmine without editing it.** The image appends
`partition_overlay.R` to its own copy of `R/label_routing.R`. That is the only
change, and only inside the image. When sourced, it merges
`state/label_partitions.tsv` into `KNOWN_LABEL_PARTITIONS`, under these rules:

- hand-registered entries always win;
- a TSV row that contradicts a hand-registered entry stops everything;
- rows are added in increasing total order, so GEOmine's
  `test_label_routing.R` monotonicity check still holds;
- with no TSV, the image behaves exactly like GEOmine.

`./run.sh selftest` exercises all of this.

Columns of `state/label_partitions.tsv`: `timestamp`, `total`, `n_1a`, `n_1b`,
`source` (`auto`|`forced`), `registered_at`, `baseline`, `geometadb`,
`code_revision`, `gate_failures`.

## Exit codes and what to do

`run.sh` prints only when you need to act. Cron mails that output; launchd
writes it to `logs/attention.log`.

| exit | meaning | action |
|---|---|---|
| 0 | done, nothing new, or waiting for the live DB to settle | none |
| 1 | error (Docker down, OpenAI unreachable, R error, …) | read `logs/label.log`. The daily `continue` retries; all state is durable |
| 2 | unresolved GSEs after the repair round | normally clears on the next `continue`. Reported only after `UNRESOLVED_GRACE_DAYS` (3). See below |
| 3 | the gates refused the snapshot | read the `GATES FAILED` lines in the log. If the change is understood: `run.sh register force` |
| 4 | not enough disk for the frozen snapshot | free space under `LABEL_DIR` |
| 5 | (`check` only) live DB not settled | try later |
| 75 | another label run holds the lock | none; the run was skipped |

## Operations

- **Status:** `./run.sh status` shows the live snapshot, the target, the last
  completed run, the published info, per-variant Batch state, store counts by
  snapshot/model/status, and the auto-registry.
- **Shell in the container:** `./run.sh bash`. The working directory is
  `/opt/geomine`, a GEOmine tree with `data/` and `results/` mounted.
- **Persistently unresolved GSEs:** read
  `geomine_results/stage1_update_{1a,1b}_retry.tsv`. A GSE whose brief can never
  fit the model context belongs in GEOmine's
  `config/stage1_known_unlabelable.txt`. That is a GEOmine commit; then
  `./build.sh`.
- **GEOmine changed** (prompt, model, schema, vocabulary, …): run `./build.sh`
  to rebuild, and the next run uses the new image. A **schema or vocabulary
  bump** turns every carried-forward row into work. The relabel bound then
  refuses the run, and that is intended: a full relabel is a deliberate,
  hand-launched job, not a cron job. To pin a version, set
  `IMAGE=geomine-label:<sha12>`.
- **Roll back the published index:**
  `mv geomine_label/previous/annotations.csv ../annotations.csv` (and the same
  for `annotations.info.json`). The store is not rolled back.
- **Publish without labelling:** set `PUBLISH=0` to label without publishing,
  then run `./run.sh publish` once you are satisfied.
- **Killed run:** let the daily `continue` take it. Batch state lives in the
  store (`annotation_batch`, `annotation_batch_item`), so in-flight batches are
  polled again, not resent. A `.lock` left by a dead process is removed
  automatically.

### In-place change

This happens when the GEOmetadb file is repaired without its `creation
timestamp` changing, as on 2026-11-25. GEOmine refuses to label against it, and
so does this job. That is the safe outcome: the earlier rows under that
timestamp describe a different file. Resolve it by hand:

1. register the new triple in GEOmine's `KNOWN_LABEL_PARTITIONS`;
2. relabel the affected series as described in GEOmine's `CLAUDE.md`;
3. rebuild the image.

Or wait for the next weekly update. It writes a new timestamp, which goes
through the normal gates, and the `n_samples` guard relabels the series whose
samples changed.

## Notes and limits

- Only `annotation`, `annotation_attempt` and the Batch tables are written,
  through GEOmine's own runner. The Stage-2 store does not exist in this
  container, so `make_report.R` reports Stage 1 only.
- GEOmine's preflight checks `in_progress` attempts with `kill -0 <pid>`. Inside
  a fresh container, a pid recorded by an earlier container can collide with a
  live process and produce a spurious "live annotation worker" refusal. Batch
  attempts tied to a live batch are exempt, and a refused run is retried the
  next day. If it persists, mark the stale rows: `./run.sh bash`, then use
  `sqlite3 data/geomine.sqlite`.
- The weekly GEOmetadb update job (`docker/README.md`) is independent. The two
  share nothing but the live file, which this job only reads, and only after it
  has settled.
