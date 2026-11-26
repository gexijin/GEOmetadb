#!/usr/bin/env bash
# publish.sh RUN_DIR [force] -- atomically publish the finalized database to $WWW_DIR.
#
#   $WWW_DIR/GEOmetadb.sqlite.gz        the download (replaced by rename: a
#                                       client never sees a half-written file)
#   $WWW_DIR/GEOmetadb.sqlite.gz.md5    "md5  GEOmetadb.sqlite.gz"
#   $WWW_DIR/GEOmetadb.info.json        date, counts, completeness of this build
#   $WWW_DIR/previous/                  the last KEEP_PREVIOUS builds, for rollback
#
# Normally called only after update.R passed its gates; `force` publishes a run
# whose gates failed (count/completeness) -- never one whose integrity is not ok.
# Records the published counts in $DATA_DIR/state/last_published.json (the
# baseline for next week's gates).
set -euo pipefail

RUN_DIR=${1:?usage: publish.sh RUN_DIR}
DATA_DIR=${DATA_DIR:-/data}
WWW_DIR=${WWW_DIR:-/www}
DB="$DATA_DIR/${DB_FILE:-GEOmetadb.sqlite}"
NAME=${PUBLISH_NAME:-GEOmetadb.sqlite.gz}
KEEP_PREVIOUS=${KEEP_PREVIOUS:-1}
CORES=${CORES:-8}
log() { echo "[$(date '+%F %T')] $*"; }

[ -f "$RUN_DIR/info.json" ] && [ -f "$RUN_DIR/public_info.json" ] \
  || { log "no info.json/public_info.json in $RUN_DIR -- run did not finish"; exit 1; }
grep -q '"integrity": "ok"' "$RUN_DIR/info.json" || { log "run $RUN_DIR: integrity not ok -- refusing"; exit 3; }
if ! grep -q '"status": "ok"' "$RUN_DIR/info.json"; then
  [ "${2:-}" = force ] || { log "run $RUN_DIR did not pass its gates (add 'force' to publish anyway)"; exit 3; }
  log "publishing $RUN_DIR despite failed gates (force)"
fi
# info.json must describe the DB as it is now: refuse if a later run changed it.
if [ "$DB" -nt "$RUN_DIR/info.json" ]; then
  log "$DB changed after run $(basename "$RUN_DIR") finished -- publish the latest run instead"; exit 1
fi
mkdir -p "$WWW_DIR/previous"

# 1. compress next to the destination (same filesystem => rename is atomic)
tmp="$WWW_DIR/.$NAME.tmp"
trap 'rm -f "$tmp" "$tmp.md5" "$tmp.json"' EXIT
log "compressing $DB with pigz -p $CORES..."
pigz -p "$CORES" -c "$DB" > "$tmp"
pigz -t "$tmp"
md5=$(md5sum "$tmp" | cut -d' ' -f1)
log "compressed: $(stat -c %s "$tmp") bytes, md5 $md5"

# 2. keep the current download as previous/ (hard link: instant, no copy)
if [ -f "$WWW_DIR/$NAME" ]; then
  stamp=$(date -r "$WWW_DIR/$NAME" +%Y%m%d)
  ln -f "$WWW_DIR/$NAME" "$WWW_DIR/previous/${NAME%.sqlite.gz}_$stamp.sqlite.gz" 2>/dev/null \
    || cp -f "$WWW_DIR/$NAME" "$WWW_DIR/previous/${NAME%.sqlite.gz}_$stamp.sqlite.gz"
  ls -1 "$WWW_DIR"/previous/*.sqlite.gz 2>/dev/null | sort | head -n -"$KEEP_PREVIOUS" | xargs -r rm -f
fi

# 3. swap in: data first, then its checksum and info
printf '%s  %s\n' "$md5" "$NAME" > "$tmp.md5"
cp "$RUN_DIR/public_info.json" "$tmp.json"      # public: no warnings / internals
chmod 0644 "$tmp" "$tmp.md5" "$tmp.json"
mv -f "$tmp"      "$WWW_DIR/$NAME"
mv -f "$tmp.md5"  "$WWW_DIR/$NAME.md5"
mv -f "$tmp.json" "$WWW_DIR/GEOmetadb.info.json"
trap - EXIT

cp "$RUN_DIR/info.json" "$DATA_DIR/state/last_published.json"
log "published $WWW_DIR/$NAME"
