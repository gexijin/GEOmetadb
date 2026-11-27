#!/usr/bin/env bash
# run.sh -- HOST-side launcher of the weekly job, called by cron on the Linux
# server (or by hand on any machine with Docker). Runs the one update command,
# inst/scripts/run_update.R, from THIS checkout in a throwaway container of the
# dev-container image (.devcontainer/Dockerfile).
#
#   .devcontainer/run.sh                  weekly run: update, enrich, repair, finalize,
#                                         publish (when HOST_WWW_DIR is set)
#   .devcontainer/run.sh --steps=enrich,finalize      any run_update.R options
#   .devcontainer/run.sh --steps=publish --force      publish after a gate refused it
#   .devcontainer/run.sh --label          the weekly run, then LLM curation (opt-in)
#   .devcontainer/run.sh label            LLM curation only (inst/scripts/run_label.R)
#   .devcontainer/run.sh label --check    curation plumbing, no paid call
#   .devcontainer/run.sh build            (re)build the image (dependencies only)
#   .devcontainer/run.sh test             hermetic tests (no network, no data)
#   .devcontainer/run.sh bash             shell in the container
#
# Settings: .devcontainer/geometadb.env (copy geometadb.env.example; gitignored).
# Full output is appended to $HOST_DATA_DIR/logs/cron.log. Prints NOTHING on
# success and a short summary otherwise, so cron's MAILTO mails you only when
# something went wrong (ALWAYS_REPORT=1 also reports success).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
ENV_FILE=${GEOMETADB_ENV:-"$HERE/geometadb.env"}
if [ -r "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi
HOST_DATA_DIR=${HOST_DATA_DIR:-"$REPO/data"}
IMAGE=${IMAGE:-geometadb:latest}
DOCKER=${DOCKER:-docker}

if [ "${1:-}" = build ]; then exec "$DOCKER" build -t "$IMAGE" "$HERE"; fi
if ! "$DOCKER" image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "image $IMAGE not found -- building it (once, ~10 min)..." >&2
  "$DOCKER" build -q -t "$IMAGE" "$HERE" >&2 || { echo "docker build failed" >&2; exit 1; }
fi

if [ "${1:-}" = test ]; then
  exec "$DOCKER" run --rm --init --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$REPO:/repo:ro" -w /repo "$IMAGE" bash -c \
    'set -e; bash tests/test_label_gates.sh; bash tests/test_label_sh.sh; Rscript tests/test_publishGEOmetadb.R'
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

# --init: a real PID 1 that forwards signals, so stopping the job stops R too
# (a bash PID 1 would ignore them and leave a labelling run going).
opts=(--rm --init --name "geometadb-update-$$" --user "$uidgid"
      -e DATA_DIR=/data -e HOME=/tmp
      -v "$REPO:/repo:ro" -v "$HOST_DATA_DIR:/data")
[ -n "${HOST_WWW_DIR:-}" ] && opts+=(-v "$HOST_WWW_DIR:/www")
[ -r "$ENV_FILE" ]         && opts+=(--env-file "$ENV_FILE")
[ -n "${DOCKER_MEMORY:-}" ] && opts+=(--memory "$DOCKER_MEMORY")
[ -n "${DOCKER_CPUS:-}" ]   && opts+=(--cpus "$DOCKER_CPUS")

if [ "${1:-}" = bash ]; then exec "$DOCKER" run -it "${opts[@]}" -w /repo "$IMAGE" bash; fi

job=update; [ "${1:-}" = label ] && job=curation
{ echo; echo "===== $(date '+%F %T') run.sh $* ====="; } >> "$LOG"
"$DOCKER" run "${opts[@]}" "$IMAGE" bash /repo/.devcontainer/entrypoint.sh "$@" >> "$LOG" 2>&1
status=$?

case $status in
  0)  [ "${ALWAYS_REPORT:-0}" = 1 ] && echo "GEOmetadb $job OK: $(grep -E 'summary:|label run .*: ok' "$LOG" | tail -n 1)" ;;
  75) echo "GEOmetadb $job skipped: another update or curation run holds the lock (see $LOG)" ;;
  *)  echo "GEOmetadb $job FAILED (exit $status) on $(hostname)."
      echo "  1=error, 3=publish gates failed (nothing published), 4=low disk,"
      echo "  5=label gates refused the snapshot, 6=label step failed (data part OK). Full log: $LOG"
      echo "---- last 40 log lines ----"; tail -n 40 "$LOG" ;;
esac
exit $status
