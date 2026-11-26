#!/usr/bin/env bash
# run.sh -- HOST-side launcher of the monthly GEOmine Stage-1 labelling job.
# Called by cron (or launchd). See README.md.
#
#   run.sh start           monthly: freeze the live GEOmetadb if it is a NEW, settled
#                          snapshot, register its partition (gates), label it
#   run.sh continue        daily: advance whatever is pending (finish a Batch run,
#                          resend failures, retry a freeze that had to wait); else no-op
#   run.sh check           everything up to the first paid call, nothing changed
#   run.sh register force  register a gate-refused snapshot after checking it, then label
#   run.sh status          state, Batch progress, store counts
#   run.sh publish         re-publish the last completed annotations.csv
#   run.sh bootstrap STORE copy an existing GEOmine Stage-1 store in (once)
#   run.sh selftest        hermetic test of the registration gates (no data)
#   run.sh bash            shell in the container
#
# start/continue/check/register log to $LABEL_DIR/logs/label.log and print NOTHING
# unless something needs a human, so cron's MAILTO mails only then.
#
# Exit status: 0 ok / nothing to do, 1 error, 2 unresolved GSEs (continue retries),
#              3 gates refused the snapshot, 4 low disk, 5 live DB not settled (check),
#              75 another label run holds the lock.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE=${GEOMINE_LABEL_ENV:-"$HERE/label.env"}
[ -r "$ENV_FILE" ] || { echo "run.sh: cannot read $ENV_FILE (copy label.env.example)" >&2; exit 1; }
set -a; . "$ENV_FILE"; set +a

DATA_DIR=${GEOMETADB_DATA_DIR:-"$HERE/../../data"}
DATA_DIR="$(cd "$DATA_DIR" 2>/dev/null && pwd)" || { echo "run.sh: no data directory ${GEOMETADB_DATA_DIR:-$HERE/../../data}" >&2; exit 1; }
LIVE_DB="$DATA_DIR/${LIVE_DB_FILE:-GEOmetadb_update.sqlite}"
LABEL_DIR=${LABEL_DIR:-"$DATA_DIR/geomine_label"}
PUBLISH_DIR=${PUBLISH_DIR:-"$DATA_DIR"}
UPDATE_RUNS_DIR=${UPDATE_RUNS_DIR:-"$DATA_DIR/runs"}
IMAGE=${IMAGE:-geomine-label:latest}
DOCKER=${DOCKER:-docker}
SETTLE_MINUTES=${SETTLE_MINUTES:-60}
UNRESOLVED_GRACE_DAYS=${UNRESOLVED_GRACE_DAYS:-3}
PUBLISH=${PUBLISH:-1}
KEEP_SNAPSHOT=${KEEP_SNAPSHOT:-0}
ALWAYS_REPORT=${ALWAYS_REPORT:-0}

STORE_DIR="$LABEL_DIR/geomine_data"      # -> /opt/geomine/data
RESULTS_DIR="$LABEL_DIR/geomine_results" # -> /opt/geomine/results
SNAP_DIR="$LABEL_DIR/snapshots"          # -> /label/snapshots (read-only)
STATE_DIR="$LABEL_DIR/state"             # -> /label/state
LOG="$LABEL_DIR/logs/label.log"
TARGET="$STATE_DIR/target.env"           # the snapshot being labelled
DONE="$STATE_DIR/last_complete.env"      # the last snapshot fully labelled
mkdir -p "$STORE_DIR" "$RESULTS_DIR" "$SNAP_DIR" "$STATE_DIR" "$LABEL_DIR/logs" "$LABEL_DIR/previous"

cmd=${1:-start}; shift || true

# ---- helpers ---------------------------------------------------------------
now()   { date '+%F %T'; }
log()   { echo "[$(now)] $*" >> "$LOG"; }
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
fsize() { stat -c %s "$1" 2>/dev/null || stat -f %z "$1"; }
kv()    { [ -f "$1" ] && grep "^$2=" "$1" | tail -n 1 | cut -d= -f2- || true; }
write_kv() {  # write_kv FILE KEY=VALUE...
  local f=$1; shift
  printf '%s\n' "$@" > "$f.tmp" && mv -f "$f.tmp" "$f"
}
stamp() { echo "$1" | tr -d ':-' | tr ' ' '-'; }   # "2026-11-25 11:32:45" -> 20261125-113245

meta_ts() {
  local q="SELECT value FROM metaInfo WHERE name='creation timestamp'"
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 -readonly "$1" "$q"
  else
    "$DOCKER" run --rm --entrypoint sqlite3 -v "$(dirname "$1"):/db:ro" "$IMAGE" \
      -readonly "/db/$(basename "$1")" "$q"
  fi
}

# Report = print (cron mails it). Only for things a human should see.
report() {
  echo "GEOmine label job on $(hostname): $*"
  echo "  state: $(tr '\n' ' ' 2>/dev/null < "$TARGET")"
  echo "  log:   $LOG"
  echo "---- last 30 log lines ----"; tail -n 30 "$LOG"
}

# Lock (mkdir is atomic everywhere; macOS has no flock(1)).
LOCK="$STATE_DIR/.lock"
lock() {
  if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; trap 'rm -rf "$LOCK"' EXIT; return 0; fi
  local pid; pid=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    log "another label run (pid $pid) holds $LOCK -- exiting"; return 1
  fi
  log "removing stale lock of dead pid ${pid:-?}"
  rm -rf "$LOCK"; mkdir "$LOCK" && echo $$ > "$LOCK/pid" && trap 'rm -rf "$LOCK"' EXIT
}

docker_ok() {
  "$DOCKER" info >/dev/null 2>&1 && return 0
  log "docker is not available (is Docker running?)"; return 1
}

# Keep a Mac awake while this script runs (Batch waits can take hours); the
# assertion ends when run.sh exits. No-op where caffeinate does not exist.
stay_awake() { command -v caffeinate >/dev/null 2>&1 && { caffeinate -ims -w $$ & } ; return 0; }

docker_run() {  # docker_run [-it] COMMAND...
  local tty=(); if [ "${1:-}" = -it ]; then tty=(-it); shift; fi
  "$DOCKER" run --rm ${tty[@]+"${tty[@]}"} --name "geomine-label-$$-$RANDOM" \
    --user "$(id -u):$(id -g)" --env-file "$ENV_FILE" \
    -e SNAPSHOT_FILE="${SNAPSHOT_FILE:-}" -e GEOMINE_RUN_ID="${RUN_ID:-}" \
    -v "$STORE_DIR:/opt/geomine/data" -v "$RESULTS_DIR:/opt/geomine/results" \
    -v "$SNAP_DIR:/label/snapshots:ro" -v "$STATE_DIR:/label/state" \
    "$IMAGE" "$@"
}

# Is the live DB finished and quiet? Prints the reason when it is not.
settled() {
  [ -s "$LIVE_DB" ] || { echo "live DB missing: $LIVE_DB"; return 1; }
  if [ -s "$LIVE_DB-wal" ] || [ -e "$LIVE_DB-journal" ]; then
    echo "live DB has an open -wal/-journal (a writer is active or was killed)"; return 1
  fi
  if [ -n "$("$DOCKER" ps -q --filter name=geometadb-update 2>/dev/null)" ]; then
    echo "a geometadb-update container is running"; return 1
  fi
  local age=$(( $(date +%s) - $(mtime "$LIVE_DB") ))
  if [ "$age" -lt $(( SETTLE_MINUTES * 60 )) ]; then
    echo "live DB modified $((age / 60)) min ago (< SETTLE_MINUTES=$SETTLE_MINUTES)"; return 1
  fi
  # When the Docker update job manages this DB, it must have FINISHED since the
  # last change: its newest info.json is not older than the DB and integrity is ok.
  local info; info=$(ls -1t "$UPDATE_RUNS_DIR"/*/info.json 2>/dev/null | head -n 1 || true)
  if [ -n "$info" ]; then
    if [ "$LIVE_DB" -nt "$info" ]; then
      echo "live DB changed after the last finished update run ($(dirname "$info"))"; return 1
    fi
    grep -q '"integrity": "ok"' "$info" || { echo "last update run's integrity is not ok ($info)"; return 1; }
  fi
  return 0
}

# Freeze the live DB into $SNAP_DIR; prints the snapshot file name.
# A copy-on-write clone where the filesystem has one (APFS, btrfs/xfs reflink):
# instant and no extra space until the live file is rewritten.
freeze() {
  local ts=$1 name tmp s1 m1
  name="GEOmetadb_$(stamp "$ts").sqlite"
  if [ -s "$SNAP_DIR/$name" ] && [ "$(meta_ts "$SNAP_DIR/$name")" = "$ts" ]; then echo "$name"; return 0; fi
  s1=$(fsize "$LIVE_DB"); m1=$(mtime "$LIVE_DB")
  local avail; avail=$(df -Pk "$SNAP_DIR" | awk 'NR==2 {print $4 * 1024}')
  if [ "$avail" -lt $(( s1 + 5000000000 )) ]; then
    log "NOT ENOUGH SPACE in $SNAP_DIR for a snapshot: need $(( s1 + 5000000000 )) bytes, have $avail"; return 4
  fi
  tmp="$SNAP_DIR/.$name.tmp"; rm -f "$tmp"
  cp -c "$LIVE_DB" "$tmp" 2>/dev/null || cp --reflink=auto "$LIVE_DB" "$tmp" 2>/dev/null \
    || cp "$LIVE_DB" "$tmp" || { rm -f "$tmp"; log "copying $LIVE_DB failed"; return 1; }
  if [ "$(fsize "$LIVE_DB")" != "$s1" ] || [ "$(mtime "$LIVE_DB")" != "$m1" ] || [ -s "$LIVE_DB-wal" ]; then
    rm -f "$tmp"; log "live DB changed while it was being copied; try again later"; return 5
  fi
  if [ "$(meta_ts "$tmp")" != "$ts" ]; then rm -f "$tmp"; log "frozen copy has a different timestamp"; return 1; fi
  chmod 0444 "$tmp"; mv -f "$tmp" "$SNAP_DIR/$name"
  log "froze $LIVE_DB ('$ts') -> $SNAP_DIR/$name"
  echo "$name"
}

drop_snapshot() {  # drop_snapshot FILE: the frozen copy and its routing-index cache
  [ -n "${1:-}" ] || return 0
  [ "$KEEP_SNAPSHOT" = 1 ] && return 0
  rm -f "$SNAP_DIR/$1" "$STORE_DIR/cache/gse_label_index_${1%.sqlite}.rds"
}

publish() {
  local src="$RESULTS_DIR/annotations.csv" info="$RESULTS_DIR/label_run.json"
  [ -s "$src" ] && [ -s "$info" ] || { log "nothing to publish ($src / $info missing)"; return 1; }
  if [ -s "$PUBLISH_DIR/annotations.csv" ]; then
    ln -f "$PUBLISH_DIR/annotations.csv" "$LABEL_DIR/previous/annotations.csv" 2>/dev/null \
      || cp -f "$PUBLISH_DIR/annotations.csv" "$LABEL_DIR/previous/annotations.csv"
    [ -s "$PUBLISH_DIR/annotations.info.json" ] \
      && cp -f "$PUBLISH_DIR/annotations.info.json" "$LABEL_DIR/previous/annotations.info.json"
  fi
  # Same directory => rename is atomic; a reader never sees a half-written file.
  cp "$src" "$PUBLISH_DIR/.annotations.csv.tmp" && cp "$info" "$PUBLISH_DIR/.annotations.info.json.tmp" \
    && mv -f "$PUBLISH_DIR/.annotations.csv.tmp" "$PUBLISH_DIR/annotations.csv" \
    && mv -f "$PUBLISH_DIR/.annotations.info.json.tmp" "$PUBLISH_DIR/annotations.info.json" \
    || { rm -f "$PUBLISH_DIR"/.annotations.*.tmp; log "publish failed"; return 1; }
  log "published $PUBLISH_DIR/annotations.csv ($(fsize "$PUBLISH_DIR/annotations.csv") bytes)"
}

# ---- the label step ----------------------------------------------------------
label() {
  SNAPSHOT_FILE=$(kv "$TARGET" SNAPSHOT_FILE); RUN_ID=$(kv "$TARGET" RUN_ID)
  local ts started; ts=$(kv "$TARGET" SNAPSHOT_TS); started=$(kv "$TARGET" STARTED_EPOCH)
  [ -s "$SNAP_DIR/$SNAPSHOT_FILE" ] || { log "frozen snapshot $SNAPSHOT_FILE is gone"; report "frozen snapshot missing"; return 1; }
  log "labelling '$ts' as run $RUN_ID"
  { echo; echo "===== $(now) label $RUN_ID ($SNAPSHOT_FILE) ====="; } >> "$LOG"
  stay_awake
  docker_run label >> "$LOG" 2>&1
  local st=$?
  case $st in
    0)
      local published=no
      if [ "$PUBLISH" = 1 ]; then publish && published=yes || { report "labelling finished but publishing failed"; return 1; }; fi
      write_kv "$DONE" "SNAPSHOT_TS=$ts" "SNAPSHOT_FILE=$SNAPSHOT_FILE" "RUN_ID=$RUN_ID" \
        "FINISHED=$(now)" "PUBLISHED=$published"
      rm -f "$TARGET"; drop_snapshot "$SNAPSHOT_FILE"
      log "COMPLETE: '$ts' labelled (run $RUN_ID, published=$published)"
      [ "$ALWAYS_REPORT" = 1 ] && echo "GEOmine labels updated to GEOmetadb '$ts' (run $RUN_ID)"
      return 0 ;;
    2)
      local days=$(( ($(date +%s) - ${started:-0}) / 86400 ))
      log "unresolved GSEs remain; 'continue' resends them (day $days of $UNRESOLVED_GRACE_DAYS before reporting)"
      [ "$days" -ge "$UNRESOLVED_GRACE_DAYS" ] && report "unresolved GSEs for $days days (see results/stage1_update_*_retry.tsv)"
      return 2 ;;
    3)
      write_kv "$TARGET" "STATUS=blocked" "SNAPSHOT_TS=$ts" "SNAPSHOT_FILE=$SNAPSHOT_FILE" \
        "RUN_ID=$RUN_ID" "STARTED_EPOCH=$started"
      report "the registration gates REFUSED snapshot '$ts'. Read the GATES lines; if understood: run.sh register force"
      return 3 ;;
    *)
      report "label run failed (exit $st); 'continue' will retry"
      return 1 ;;
  esac
}

# Begin labelling the live DB if it is a new snapshot. Shared by start and by
# continue (when a start had to wait for the live DB to settle).
begin() {
  local live_ts last_ts reason name st
  live_ts=$(meta_ts "$LIVE_DB") || { report "cannot read metaInfo of $LIVE_DB"; return 1; }
  last_ts=$(kv "$DONE" SNAPSHOT_TS)
  if [ "$live_ts" = "$last_ts" ]; then
    log "no new snapshot: live DB is still '$live_ts' (labelled $(kv "$DONE" FINISHED))"
    [ -f "$TARGET" ] && { drop_snapshot "$(kv "$TARGET" SNAPSHOT_FILE)"; rm -f "$TARGET"; }
    return 0
  fi
  if ! reason=$(settled); then
    log "live DB not settled ($reason); 'continue' retries the freeze"
    write_kv "$TARGET" "STATUS=waiting" "SNAPSHOT_TS=$live_ts" "STARTED_EPOCH=$(date +%s)" "REASON=$reason"
    return 0
  fi
  local old; old=$(kv "$TARGET" SNAPSHOT_FILE)
  name=$(freeze "$live_ts"); st=$?
  if [ "$st" -ne 0 ]; then
    [ "$st" = 5 ] && { write_kv "$TARGET" "STATUS=waiting" "SNAPSHOT_TS=$live_ts" "STARTED_EPOCH=$(date +%s)"; return 0; }
    report "could not freeze $LIVE_DB (exit $st)"; return "$st"
  fi
  [ -n "$old" ] && [ "$old" != "$name" ] && drop_snapshot "$old"
  write_kv "$TARGET" "STATUS=labelling" "SNAPSHOT_TS=$live_ts" "SNAPSHOT_FILE=$name" \
    "RUN_ID=stage1-auto-$(stamp "$live_ts")" "STARTED_EPOCH=$(date +%s)"
  label
}

# ---- commands ----------------------------------------------------------------
case "$cmd" in
  start)
    lock || exit 75; docker_ok || { report "docker is not available"; exit 1; }
    { echo; echo "===== $(now) run.sh start ====="; } >> "$LOG"
    if [ "$(kv "$TARGET" STATUS)" = labelling ]; then label; else begin; fi
    exit $? ;;

  continue)
    lock || exit 75
    case "$(kv "$TARGET" STATUS)" in
      "")        exit 0 ;;
      blocked)   log "target '$(kv "$TARGET" SNAPSHOT_TS)' is blocked by the gates; waiting for a human"; exit 0 ;;
      waiting)   docker_ok || exit 1; { echo; echo "===== $(now) run.sh continue (freeze) ====="; } >> "$LOG"; begin; exit $? ;;
      labelling) docker_ok || { report "docker is not available"; exit 1; }; label; exit $? ;;
    esac ;;

  check)
    lock || exit 75; docker_ok || { echo "docker is not available" >&2; exit 1; }
    tmp_snap=""
    if [ -n "$(kv "$TARGET" SNAPSHOT_FILE)" ] && [ -s "$SNAP_DIR/$(kv "$TARGET" SNAPSHOT_FILE)" ]; then
      SNAPSHOT_FILE=$(kv "$TARGET" SNAPSHOT_FILE); RUN_ID=$(kv "$TARGET" RUN_ID)
    else
      reason=$(settled) || { echo "live DB not settled: $reason" >&2; exit 5; }
      ts=$(meta_ts "$LIVE_DB") || exit 1
      SNAPSHOT_FILE=$(freeze "$ts") || exit $?
      tmp_snap=$SNAPSHOT_FILE; RUN_ID="stage1-auto-$(stamp "$ts")"
    fi
    echo "checking $SNAPSHOT_FILE (run id $RUN_ID); no paid call"
    docker_run check 2>&1 | tee -a "$LOG"; st=${PIPESTATUS[0]}
    [ -n "$tmp_snap" ] && drop_snapshot "$tmp_snap"
    exit "$st" ;;

  register)
    [ "${1:-}" = force ] || { echo "usage: run.sh register force   (after reading the GATES lines)" >&2; exit 1; }
    lock || exit 75; docker_ok || exit 1
    [ -n "$(kv "$TARGET" SNAPSHOT_FILE)" ] || { echo "no frozen target snapshot; run 'run.sh start' first" >&2; exit 1; }
    SNAPSHOT_FILE=$(kv "$TARGET" SNAPSHOT_FILE); RUN_ID=$(kv "$TARGET" RUN_ID)
    docker_run register force 2>&1 | tee -a "$LOG"; st=${PIPESTATUS[0]}
    [ "$st" -eq 0 ] || exit "$st"
    write_kv "$TARGET" "STATUS=labelling" "SNAPSHOT_TS=$(kv "$TARGET" SNAPSHOT_TS)" \
      "SNAPSHOT_FILE=$SNAPSHOT_FILE" "RUN_ID=$RUN_ID" "STARTED_EPOCH=$(date +%s)"
    echo "registered; labelling now (follow $LOG)"
    label; exit $? ;;

  status)
    echo "live DB:        $LIVE_DB ('$(meta_ts "$LIVE_DB" 2>/dev/null)')"
    echo "settled:        $(settled && echo yes)"
    echo "target:         $(tr '\n' ' ' 2>/dev/null < "$TARGET" || echo none)"
    echo "last complete:  $(tr '\n' ' ' 2>/dev/null < "$DONE" || echo none)"
    echo "published:      $PUBLISH_DIR/annotations.csv"
    [ -s "$PUBLISH_DIR/annotations.info.json" ] && sed 's/^/                /' "$PUBLISH_DIR/annotations.info.json"
    for v in 1a 1b; do
      f="$RESULTS_DIR/stage1_update_${v}_retry.txt"
      [ -s "$f" ] && echo "unresolved $v:  $(wc -l < "$f" | tr -d ' ') GSEs ($f)"
    done
    docker_ok || { echo "(docker not available)"; exit 0; }
    SNAPSHOT_FILE=$(kv "$TARGET" SNAPSHOT_FILE); RUN_ID=$(kv "$TARGET" RUN_ID)
    docker_run status ;;

  publish)
    lock || exit 75
    [ "$(kv "$DONE" PUBLISHED)" ] || { echo "no completed run" >&2; exit 1; }
    publish || exit 1
    write_kv "$DONE" "SNAPSHOT_TS=$(kv "$DONE" SNAPSHOT_TS)" "SNAPSHOT_FILE=$(kv "$DONE" SNAPSHOT_FILE)" \
      "RUN_ID=$(kv "$DONE" RUN_ID)" "FINISHED=$(kv "$DONE" FINISHED)" "PUBLISHED=yes"
    echo "published $PUBLISH_DIR/annotations.csv" ;;

  bootstrap)
    src=${1:?usage: run.sh bootstrap /path/to/GEOmine/data/geomine.sqlite}
    lock || exit 75
    dest="$STORE_DIR/geomine.sqlite"
    [ -e "$dest" ] && { echo "refusing: $dest already exists" >&2; exit 1; }
    [ -s "$src" ] || { echo "no such store: $src" >&2; exit 1; }
    command -v sqlite3 >/dev/null || { echo "bootstrap needs the sqlite3 CLI on the host" >&2; exit 1; }
    # The online-backup API gives a consistent copy even if the source is open.
    sqlite3 -readonly "$src" ".backup '$dest.tmp'" || { rm -f "$dest.tmp"; exit 1; }
    [ "$(sqlite3 "$dest.tmp" 'PRAGMA quick_check')" = ok ] || { echo "quick_check failed" >&2; rm -f "$dest.tmp"; exit 1; }
    sqlite3 "$dest.tmp" "PRAGMA journal_mode=DELETE" >/dev/null
    mv "$dest.tmp" "$dest"
    echo "bootstrapped $dest from $src:"
    sqlite3 -column -header "$dest" "SELECT snapshot, model, status, COUNT(*) n FROM annotation GROUP BY 1,2,3"
    log "bootstrapped store from $src" ;;

  selftest) docker_ok || exit 1; docker_run selftest ;;
  bash)     docker_ok || exit 1; SNAPSHOT_FILE=$(kv "$TARGET" SNAPSHOT_FILE); RUN_ID=$(kv "$TARGET" RUN_ID); docker_run -it bash ;;
  *) echo "unknown command: $cmd (start | continue | check | register force | status | publish | bootstrap STORE | selftest | bash)" >&2; exit 1 ;;
esac
