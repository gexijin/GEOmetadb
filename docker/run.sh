#!/usr/bin/env bash
# run.sh -- HOST-side launcher, called by cron (Linux server) or by hand (any
# machine with Docker). Runs inst/scripts/run_update.R from THIS checkout in a
# throwaway geometadb-update container.
#
#   docker/run.sh                     weekly run: update, enrich, repair, finalize,
#                                     publish (publish only when HOST_WWW_DIR is set)
#   docker/run.sh --steps=enrich,finalize      any run_update.R options
#   docker/run.sh --steps=publish --force      publish after a gate refused it
#   docker/run.sh build               (re)build the image (only R dependencies)
#   docker/run.sh bash                shell in the container
#
# Settings: docker/geometadb.env (copy geometadb.env.example; gitignored).
# Full output is appended to $HOST_DATA_DIR/logs/cron.log. Prints NOTHING on
# success and a short summary otherwise, so cron's MAILTO mails you only when
# something went wrong (ALWAYS_REPORT=1 also reports success).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
ENV_FILE=${GEOMETADB_ENV:-"$HERE/geometadb.env"}
if [ -r "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi
HOST_DATA_DIR=${HOST_DATA_DIR:-"$REPO/data"}
IMAGE=${IMAGE:-geometadb-update:latest}
DOCKER=${DOCKER:-docker}

if [ "${1:-}" = build ]; then exec "$DOCKER" build -t "$IMAGE" "$HERE"; fi
if ! "$DOCKER" image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "image $IMAGE not found -- building it (once)..." >&2
  "$DOCKER" build -q -t "$IMAGE" "$HERE" >&2 || { echo "docker build failed" >&2; exit 1; }
fi

# The web directory must already exist and be writable by this user (= the
# data-dir owner the container runs as). Checked now, not after a 2-hour run --
# and Docker would otherwise create a missing mount source owned by root.
if [ -n "${HOST_WWW_DIR:-}" ] && { [ ! -d "$HOST_WWW_DIR" ] || [ ! -w "$HOST_WWW_DIR" ]; }; then
  echo "run.sh: HOST_WWW_DIR=$HOST_WWW_DIR must exist and be writable by $(id -un)" >&2
  exit 1
fi

mkdir -p "$HOST_DATA_DIR/logs"
LOG="$HOST_DATA_DIR/logs/cron.log"
# Run as the owner of the data directory so every file it writes stays theirs.
uidgid=$(stat -c %u:%g "$HOST_DATA_DIR" 2>/dev/null || stat -f %u:%g "$HOST_DATA_DIR")

opts=(--rm --name "geometadb-update-$$" --user "$uidgid"
      -v "$REPO:/repo:ro" -v "$HOST_DATA_DIR:/data")
[ -n "${HOST_WWW_DIR:-}" ] && opts+=(-v "$HOST_WWW_DIR:/www")
[ -r "$ENV_FILE" ]         && opts+=(--env-file "$ENV_FILE")
[ -n "${DOCKER_MEMORY:-}" ] && opts+=(--memory "$DOCKER_MEMORY")
[ -n "${DOCKER_CPUS:-}" ]   && opts+=(--cpus "$DOCKER_CPUS")

if [ "${1:-}" = bash ]; then exec "$DOCKER" run -it "${opts[@]}" "$IMAGE" bash; fi

{ echo; echo "===== $(date '+%F %T') run.sh $* ====="; } >> "$LOG"
"$DOCKER" run "${opts[@]}" "$IMAGE" "$@" >> "$LOG" 2>&1
status=$?

case $status in
  0)  [ "${ALWAYS_REPORT:-0}" = 1 ] && echo "GEOmetadb update OK: $(grep 'summary:' "$LOG" | tail -n 1)" ;;
  75) echo "GEOmetadb update skipped: a previous run still holds the lock (see $LOG)" ;;
  *)  echo "GEOmetadb update FAILED (exit $status) on $(hostname)."
      echo "  1=error, 3=publish gates failed (nothing published), 4=low disk. Full log: $LOG"
      echo "---- last 40 log lines ----"; tail -n 40 "$LOG" ;;
esac
exit $status
