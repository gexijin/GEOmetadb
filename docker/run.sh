#!/usr/bin/env bash
# run.sh -- HOST-side launcher, called by cron. Starts a throwaway container
# that updates the database in $HOST_DATA_DIR and publishes to $HOST_WWW_DIR.
#
#   run.sh                 normal weekly run
#   run.sh publish RUN_ID [force]  publish a finished run (PUBLISH=0 dry run, or
#                          `force` one whose gates failed after you checked it)
#   run.sh bash            interactive shell in the container (debugging)
#
# Full output goes to $HOST_DATA_DIR/logs/cron.log. Prints NOTHING on success
# and a short failure summary otherwise, so cron's MAILTO mails you only when
# something went wrong (set ALWAYS_REPORT=1 to also get a success line).
set -uo pipefail

ENV_FILE=${GEOMETADB_ENV:-"$(cd "$(dirname "$0")" && pwd)/geometadb.env"}
[ -r "$ENV_FILE" ] || { echo "run.sh: cannot read $ENV_FILE" >&2; exit 1; }
set -a; . "$ENV_FILE"; set +a
: "${HOST_DATA_DIR:?set HOST_DATA_DIR in $ENV_FILE}"
: "${HOST_WWW_DIR:?set HOST_WWW_DIR in $ENV_FILE}"
IMAGE=${IMAGE:-geometadb-update:latest}
DOCKER=${DOCKER:-docker}

mkdir -p "$HOST_DATA_DIR/logs"
LOG="$HOST_DATA_DIR/logs/cron.log"

# Run as the owner of the data directory so every file it writes stays theirs.
uidgid=$(stat -c %u:%g "$HOST_DATA_DIR" 2>/dev/null || stat -f %u:%g "$HOST_DATA_DIR")

tty=(); [ "${1:-}" = bash ] && tty=(-it)
limits=(); [ -n "${DOCKER_MEMORY:-}" ] && limits+=(--memory "$DOCKER_MEMORY")
[ -n "${DOCKER_CPUS:-}" ] && limits+=(--cpus "$DOCKER_CPUS")

cmd=("$DOCKER" run --rm ${tty[@]+"${tty[@]}"} ${limits[@]+"${limits[@]}"}
     --name "geometadb-update-$$" --user "$uidgid" --env-file "$ENV_FILE"
     -v "$HOST_DATA_DIR:/data" -v "$HOST_WWW_DIR:/www" "$IMAGE" "$@")

if [ "${1:-}" = bash ]; then exec "${cmd[@]}"; fi

{ echo; echo "===== $(date '+%F %T') run.sh $* ====="; } >> "$LOG"
"${cmd[@]}" >> "$LOG" 2>&1
status=$?

case $status in
  0)  [ "${ALWAYS_REPORT:-0}" = 1 ] && echo "GEOmetadb update OK: $(grep "summary:" "$LOG" | tail -n 1)" ;;
  75) echo "GEOmetadb update skipped: a previous run still holds the lock (see $LOG)" ;;
  *)  echo "GEOmetadb update FAILED (exit $status) on $(hostname) -- nothing was published."
      echo "  3=publish gates failed, 4=low disk, 1=error. Full log: $LOG"
      echo "---- last 40 log lines ----"; tail -n 40 "$LOG" ;;
esac
exit $status
