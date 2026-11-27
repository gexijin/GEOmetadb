#!/usr/bin/env bash
# entrypoint.sh -- runs INSIDE the geometadb-update container (started by
# docker/run.sh). Checks free disk, then hands everything to the one update
# command, inst/scripts/run_update.R, from the mounted repo (which takes the lock).
#
#   (no args)            update -> enrich -> repair -> finalize -> publish
#   --steps=... --force  any run_update.R options, passed through
#   bash                 debugging shell
#
# Exit status: run_update.R's (0 ok, 1 error, 3 publish gates failed,
#              75 another run holds the lock), or 4 not enough free disk.
set -euo pipefail

DATA_DIR=${DATA_DIR:-/data}
KEEP_RUNS=${KEEP_RUNS:-8}
export DB="$DATA_DIR/${DB_FILE:-GEOmetadb_update.sqlite}"
# publish into /www when it is mounted (run.sh mounts HOST_WWW_DIR there)
if [ -z "${PUBLISH_DIR:-}" ] && [ -d /www ]; then export PUBLISH_DIR=/www; fi

case "${1:-}" in bash|sh) exec "$@" ;; esac

mkdir -p "$DATA_DIR/tmp" "$DATA_DIR/runs"

# One run at a time: run_update.R itself holds a lock ($DATA_DIR/.update.lock)
# and exits 75 if another run (cron overlap, manual run) has it.

# VACUUM writes a full temporary copy of the DB; the .gz is ~7% of it.
# Require DB size * 1.15 + 2 GB free on /data.
db_bytes=$(stat -c %s "$DB" 2>/dev/null || echo 0)
need=$(( db_bytes * 115 / 100 + 2000000000 ))
avail=$(df -B1 --output=avail "$DATA_DIR" | tail -1)
if [ "$avail" -lt "$need" ]; then
  echo "[$(date '+%F %T')] NOT ENOUGH SPACE on $DATA_DIR: need $need bytes, have $avail" >&2
  exit 4
fi

status=0
Rscript /repo/inst/scripts/run_update.R "$@" || status=$?

# Keep the newest KEEP_RUNS run directories (logs, worklists, info.json).
ls -1d "$DATA_DIR"/runs/*/ 2>/dev/null | sort | head -n -"$KEEP_RUNS" | xargs -r rm -rf
rm -f "$DATA_DIR"/tmp/etilqs_* 2>/dev/null || true   # SQLite temp files of a killed VACUUM
exit "$status"
