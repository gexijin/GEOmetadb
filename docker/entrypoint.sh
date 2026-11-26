#!/usr/bin/env bash
# entrypoint.sh -- container entrypoint for the weekly GEOmetadb update.
#
#   docker run ... geometadb-update            # run: update -> gates -> publish
#   docker run ... geometadb-update publish RUN_ID [force]  # publish a finished run
#   docker run ... geometadb-update bash       # debugging shell
#
# Exit status: 0 ok (published, or PUBLISH=0), 1 error, 3 publish gates failed,
#              4 not enough free disk, 75 another run holds the lock.
set -euo pipefail

DATA_DIR=${DATA_DIR:-/data}
WWW_DIR=${WWW_DIR:-/www}
DB_FILE=${DB_FILE:-GEOmetadb.sqlite}
KEEP_RUNS=${KEEP_RUNS:-8}
PUBLISH=${PUBLISH:-1}
export DATA_DIR WWW_DIR DB_FILE

cmd=${1:-run}
case "$cmd" in
  bash|sh) exec "$@" ;;
  run|publish) ;;
  *) echo "unknown command: $cmd (use: run | publish RUN_ID | bash)" >&2; exit 1 ;;
esac

mkdir -p "$DATA_DIR/tmp" "$DATA_DIR/runs" "$DATA_DIR/state"

# One writer at a time: a second run (cron overlap, manual run) exits at once.
exec 9>"$DATA_DIR/.lock"
if ! flock -n 9; then
  echo "[$(date '+%F %T')] another GEOmetadb run holds $DATA_DIR/.lock -- exiting" >&2
  exit 75
fi

if [ "$cmd" = publish ]; then
  [ -n "${2:-}" ] || { echo "usage: publish RUN_ID [force]" >&2; exit 1; }
  exec /opt/geometadb/publish.sh "$DATA_DIR/runs/$2" "${3:-}"
fi

RUN_ID=$(date +%Y%m%d-%H%M%S)
RUN_DIR="$DATA_DIR/runs/$RUN_ID"
mkdir -p "$RUN_DIR"
export RUN_DIR SCRATCH_DIR="$RUN_DIR"
exec > >(tee -a "$RUN_DIR/job.log") 2>&1
echo "[$(date '+%F %T')] GEOmetadb update $RUN_ID (image package $(Rscript -e 'cat(as.character(packageVersion("GEOmetadb")))'))"

# Free space: VACUUM writes a full temporary copy of the DB and the .gz is ~7%
# of it, so require DB size * 1.15 + 2 GB on /data (and the .gz on /www).
db_bytes=$(stat -c %s "$DATA_DIR/$DB_FILE" 2>/dev/null || echo 0)
need=$(( db_bytes * 115 / 100 + 2000000000 ))
avail=$(df -B1 --output=avail "$DATA_DIR" | tail -1)
if [ "$avail" -lt "$need" ]; then
  echo "[$(date '+%F %T')] NOT ENOUGH SPACE on $DATA_DIR: need $need bytes, have $avail" >&2
  exit 4
fi

status=0
Rscript /opt/geometadb/update.R || status=$?

if [ "$status" -eq 0 ]; then
  if [ "$PUBLISH" = 1 ]; then
    /opt/geometadb/publish.sh "$RUN_DIR" || status=$?
  else
    echo "[$(date '+%F %T')] PUBLISH=0 -- not publishing (re-publish later with: publish $RUN_ID)"
  fi
fi

# Keep the newest KEEP_RUNS run directories (logs, worklists, info.json).
ls -1d "$DATA_DIR"/runs/*/ 2>/dev/null | sort | head -n -"$KEEP_RUNS" | xargs -r rm -rf
rm -f "$DATA_DIR"/tmp/etilqs_* 2>/dev/null || true   # SQLite temp files from a killed VACUUM

echo "[$(date '+%F %T')] exit status $status"
exit "$status"
