#!/usr/bin/env bash
# entrypoint.sh -- runs INSIDE the container for the scheduled job (started by
# .devcontainer/run.sh; also usable from a dev-container shell). Checks free
# disk, then hands everything to the one update command,
# inst/scripts/run_update.R, from the mounted repo (which takes the lock).
#
#   (no args)            update -> enrich -> repair -> finalize (-> publish)
#   --steps=... --force  any run_update.R options, passed through
#   label [--check|--force]   the separate curation command, inst/scripts/run_label.R
#
# Exit status: run_update.R's / run_label.R's (0 ok, 1 error, 3 publish gates
#              failed, 5 label gates refused, 6 label failed, 75 another run holds
#              the lock), or 4 not enough free disk.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DATA_DIR=${DATA_DIR:-"$REPO/data"}
KEEP_RUNS=${KEEP_RUNS:-8}
export DB="$DATA_DIR/${DB_FILE:-GEOmetadb_update.sqlite}"
# publish into /www when it is mounted (run.sh mounts HOST_WWW_DIR there)
if [ -z "${PUBLISH_DIR:-}" ] && [ -d /www ]; then export PUBLISH_DIR=/www; fi
# VACUUM writes a full temporary copy of the DB: keep it on the data volume.
export SQLITE_TMPDIR="$DATA_DIR/tmp" TMPDIR="$DATA_DIR/tmp"

mkdir -p "$DATA_DIR/tmp" "$DATA_DIR/runs"

# Keep the newest KEEP_RUNS update run dirs (<id>/) and, separately, the newest
# KEEP_RUNS curation run dirs (<id>-label/), so neither evicts the other's logs.
prune_runs() {
  { ls -1d "$DATA_DIR"/runs/*[0-9]/ 2>/dev/null || true; } | sort | head -n -"$KEEP_RUNS" | xargs -r rm -rf
  { ls -1d "$DATA_DIR"/runs/*-label/ 2>/dev/null || true; } | sort | head -n -"$KEEP_RUNS" | xargs -r rm -rf
}

if [ "${1:-}" = label ]; then        # curation only: reads the DB, no VACUUM
  shift; status=0
  Rscript "$REPO/inst/scripts/run_label.R" "$@" || status=$?
  prune_runs; exit "$status"
fi

# One run at a time: run_update.R itself holds a lock ($DATA_DIR/.update.lock)
# and exits 75 if another run (cron overlap, manual run) has it.

# VACUUM writes a full temporary copy of the DB; the .gz is ~7% of it.
# Require DB size * 1.15 + 2 GB free on the data volume.
db_bytes=$(stat -c %s "$DB" 2>/dev/null || echo 0)
need=$(( db_bytes * 115 / 100 + 2000000000 ))
avail=$(df -B1 --output=avail "$DATA_DIR" | tail -1)
if [ "$avail" -lt "$need" ]; then
  echo "[$(date '+%F %T')] NOT ENOUGH SPACE on $DATA_DIR: need $need bytes, have $avail" >&2
  exit 4
fi

status=0
Rscript "$REPO/inst/scripts/run_update.R" "$@" || status=$?

prune_runs
rm -f "$DATA_DIR"/tmp/etilqs_* 2>/dev/null || true   # SQLite temp files of a killed VACUUM
exit "$status"
