#!/usr/bin/env bash
# entrypoint.sh -- container entrypoint of the geomine-label image.
# Called by run.sh (host side), which owns snapshot freezing, state and publishing.
#
#   label     register the snapshot's partition (gates), then run GEOmine's
#             run_stage1_update.sh to completion or resume. Needs SNAPSHOT_FILE,
#             GEOMINE_RUN_ID.
#   check     the same, with no paid call and nothing registered: gates in dry-run
#             mode, then run_stage1_update.sh --check. Needs SNAPSHOT_FILE.
#   register [force]   register the snapshot's partition (force: despite failed gates)
#   status    Batch state of both variants + store counts
#   selftest  hermetic test of the registration gates and the overlay (no data)
#   bash      shell
#
# Mounts (set by run.sh):
#   /opt/geomine/data     GEOmine data/: geomine.sqlite, stage1_batch/, cache/, work lists
#   /opt/geomine/results  GEOmine results/: annotations.csv, llm_usage.tsv, retry files
#   /label/snapshots      frozen GEOmetadb snapshot(s), read-only
#   /label/state          label_partitions.tsv (the auto-registry)
#
# Exit status: 0 ok, 1 error, 2 finished with unresolved GSEs (resume later),
#              3 registration gates refused the snapshot.
set -uo pipefail
cd /opt/geomine

cmd=${1:-label}; shift || true
log() { echo "[$(date '+%F %T')] $*"; }

need_snapshot() {
  : "${SNAPSHOT_FILE:?SNAPSHOT_FILE is not set}"
  export GEOMINE_GEOMETADB="$GEOMINE_LABEL_SNAPSHOTS/$SNAPSHOT_FILE"
  [ -s "$GEOMINE_GEOMETADB" ] || { log "snapshot not found: $GEOMINE_GEOMETADB"; exit 1; }
}

# GEOmine settings this job fixes. The launcher enforces the rest (model,
# reasoning, transport) itself; ANNOT_WORKERS only matters for the sync path.
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
export GEOMINE_STORE_DB=data/geomine.sqlite
export ANNOT_REASONING=low

case "$cmd" in
  bash|sh) exec "$cmd" "$@" ;;

  register)
    need_snapshot
    if [ "${1:-}" = force ]; then exec Rscript /opt/geomine-label/register_partition.R --force; fi
    exec Rscript /opt/geomine-label/register_partition.R ;;

  check)
    need_snapshot
    export GEOMINE_RUN_ID="${GEOMINE_RUN_ID:-stage1-auto-check}"
    # Evaluate the gates without writing the real registry; if they pass, register
    # into a throwaway copy so GEOmine's preflight can run against this snapshot.
    real="$GEOMINE_LABEL_PARTITIONS"
    tmpreg=$(mktemp -d)/label_partitions.tsv
    [ -s "$real" ] && cp "$real" "$tmpreg"
    GEOMINE_LABEL_PARTITIONS="$tmpreg" Rscript /opt/geomine-label/register_partition.R; st=$?
    [ "$st" -eq 0 ] || exit "$st"
    GEOMINE_LABEL_PARTITIONS="$tmpreg" ./run_stage1_update.sh --check; st=$?
    [ "$st" -eq 0 ] || exit 1
    log "CHECK OK: no paid call made; the real registry was not changed"
    exit 0 ;;

  label)
    need_snapshot
    : "${GEOMINE_RUN_ID:?GEOMINE_RUN_ID is not set}"
    log "label run $GEOMINE_RUN_ID: snapshot $SNAPSHOT_FILE, GEOmine ${GEOMINE_CODE_REVISION:0:12}"
    Rscript /opt/geomine-label/register_partition.R; st=$?
    [ "$st" -eq 0 ] || exit "$st"

    ./run_stage1_update.sh; st=$?
    if [ "$st" -ne 0 ]; then
      unresolved=0
      for v in 1a 1b; do
        f="results/stage1_update_${v}_retry.txt"
        [ -s "$f" ] && unresolved=$((unresolved + $(wc -l < "$f")))
      done
      if [ "$unresolved" -gt 0 ]; then
        log "UNRESOLVED: $unresolved GSE(s) after the repair round; the next run resends them"
        exit 2
      fi
      log "run_stage1_update.sh failed (exit $st)"
      exit 1
    fi

    # Provenance of the annotations.csv run.sh is about to publish.
    mkdir -p results/label_runs
    Rscript R/llm_cost.R --run "$GEOMINE_RUN_ID" > "results/label_runs/$GEOMINE_RUN_ID.cost.txt" 2>&1 || true
    Rscript /opt/geomine-label/run_info.R "$GEOMINE_RUN_ID" || { log "could not write label_run.json"; exit 1; }
    log "label run $GEOMINE_RUN_ID complete"
    exit 0 ;;

  status)
    if [ -n "${SNAPSHOT_FILE:-}" ] && [ -s "$GEOMINE_LABEL_SNAPSHOTS/$SNAPSHOT_FILE" ]; then
      export GEOMINE_GEOMETADB="$GEOMINE_LABEL_SNAPSHOTS/$SNAPSHOT_FILE"
      for v in 1a 1b; do
        echo "---- Batch state, variant $v ----"
        ANNOT_VARIANT=$v Rscript R/annotate_batch.R status 2>&1 | tail -n 25
      done
    fi
    echo "---- store: annotation rows by snapshot/model/status ----"
    sqlite3 -readonly -column -header data/geomine.sqlite \
      "SELECT snapshot, model, status, COUNT(*) n FROM annotation GROUP BY 1,2,3 ORDER BY 1,2,3;"
    echo "---- auto-registered partitions ----"
    if [ -s "$GEOMINE_LABEL_PARTITIONS" ]; then cat "$GEOMINE_LABEL_PARTITIONS"; else echo "(none)"; fi
    exit 0 ;;

  selftest) exec bash /opt/geomine-label/selftest.sh ;;

  *) echo "unknown command: $cmd (label | check | register [force] | status | selftest | bash)" >&2
     exit 1 ;;
esac
