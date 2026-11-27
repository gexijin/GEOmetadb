#!/usr/bin/env bash
# label.sh -- the worker of the curation command inst/scripts/run_label.R (and
# of the optional `label` step of run_update.R): GEOmine Stage-1 labelling (LLM
# curation) of the series new or changed in the GEOmetadb DB.
#
#   label.sh run      register the DB's 1a/1b partition (gates), label through the
#                     OpenAI Batch API and WAIT for it (usually 1-2 h, at most ~24 h),
#                     then publish annotations.csv + annotations.info.json
#   label.sh force    the same, registering the partition despite failed gates
#   label.sh check    gates (dry run) + GEOmine preflight; no paid call and the
#                     registry is untouched (GEOmine's selector does refresh its
#                     work lists and routing-index cache in data/, as any run does)
#
# Called by run_label.R / run_update.R while they hold the update lock, so the DB cannot change
# underneath (no frozen snapshot is needed). Settings from the environment:
#   GEOMETADB_DB     the live GEOmetadb file (required; only read)
#   LABEL_DIR        GEOmine's working tree + store (default <db dir>/geomine_label)
#   ANNOTATIONS_DIR  where annotations.csv is published (default <db dir>)
#   LABEL_LOG        full output is appended here (default $LABEL_DIR/logs/label.log)
#   OPENAI_API_KEY   for run/force; LABEL_MAX_NEW, LABEL_MAX_DROP (gates);
#   STAGE1_UPDATE_MAX_RELABEL (GEOmine's own relabel cap)
#
# $LABEL_DIR is GEOmine's working directory:
#   R/ config/ harmonization/ run_stage1_update.sh   copied from geomine/code each run
#                                                    (+ the partition overlay)
#   data/geomine.sqlite       THE Stage-1 store (bootstrap it once; see README)
#   data/stage1_batch/ cache/ Batch JSONL (audit), routing-index cache, work lists
#   results/                  annotations.csv, retry lists, label_runs/<run id>.*
#   state/label_partitions.tsv  auto-registered partitions (register_partition.R)
#   state/pending.env         a label run that has not finished (resumed first)
#   previous/                 the previously published annotations.csv
#
# Exit: 0 done + published, 2 done + published with unresolved GSEs (they are
#       retried next run), 3 gates refused the snapshot, 1 error.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
mode=${1:-run}
DB=${GEOMETADB_DB:?GEOMETADB_DB is not set}
DB="$(cd "$(dirname "$DB")" && pwd)/$(basename "$DB")"
LABEL_DIR=${LABEL_DIR:-"$(dirname "$DB")/geomine_label"}
ANNOTATIONS_DIR=${ANNOTATIONS_DIR:-"$(dirname "$DB")"}
LOG=${LABEL_LOG:-"$LABEL_DIR/logs/label.log"}

lines() { if [ -f "$LOG" ]; then wc -l < "$LOG" | tr -d ' '; else echo 0; fi; }
since() { tail -n +"$(( $1 + 1 ))" "$LOG"; }   # log lines written after mark $1
say() { echo "[$(date '+%F %T')] label: $*"; echo "[$(date '+%F %T')] $*" >> "$LOG"; }
die() { say "ERROR: $*"; exit 1; }

mkdir -p "$LABEL_DIR"/{data,results,state,previous,logs} "$(dirname "$LOG")" || exit 1
[ -s "$DB" ] || die "no database at $DB"
[ -d "$HERE/code/R" ] || die "no vendored GEOmine code in $HERE/code (run geomine/vendor.sh)"

# ---- working copy of the vendored code (+ the registry overlay) -----------------
# Refreshed every run, so a `git pull` of this repo is the code update. The overlay
# makes the partitions this job registered count as KNOWN_LABEL_PARTITIONS.
cd "$LABEL_DIR" || exit 1
rm -rf R config harmonization run_stage1_update.sh
cp -R "$HERE/code/." . || die "copying the vendored code failed"
cat "$HERE/partition_overlay.R" >> R/label_routing.R
chmod 0755 run_stage1_update.sh

export GEOMINE_GEOMETADB="$DB"
export GEOMINE_STORE_DB=data/geomine.sqlite
export GEOMINE_LABEL_PARTITIONS="$LABEL_DIR/state/label_partitions.tsv"
export GEOMINE_CODE_REVISION
GEOMINE_CODE_REVISION=$(sed -n 's/^commit=//p' "$HERE/VENDORED" 2>/dev/null)
export ANNOT_REASONING=low
[ -s data/geomine.sqlite ] || die "no Stage-1 store at $LABEL_DIR/data/geomine.sqlite -- bootstrap it once (see .devcontainer/README.md)"

ts=$(sqlite3 -readonly "$DB" "SELECT value FROM metaInfo WHERE name='creation timestamp'") \
  || die "cannot read metaInfo of $DB"
[ -n "$ts" ] || die "$DB has no metaInfo 'creation timestamp'"
export GEOMINE_RUN_ID="stage1-auto-$(echo "$ts" | tr -d ':-' | tr ' ' '-')"
say "snapshot '$ts', run $GEOMINE_RUN_ID, GEOmine ${GEOMINE_CODE_REVISION:0:12} ($mode); log $LOG"
{ echo; echo "===== $(date '+%F %T') label.sh $mode: $GEOMINE_RUN_ID ($DB) ====="; } >> "$LOG"

# ---- check: no paid call, real registry untouched ---------------------------------
if [ "$mode" = check ]; then
  tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' EXIT
  tmpreg="$tmpdir/label_partitions.tsv"
  [ -s "$GEOMINE_LABEL_PARTITIONS" ] && cp "$GEOMINE_LABEL_PARTITIONS" "$tmpreg"
  GEOMINE_LABEL_PARTITIONS="$tmpreg" Rscript "$HERE/register_partition.R" 2>&1 | tee -a "$LOG"
  st=${PIPESTATUS[0]}; [ "$st" -eq 0 ] || { say "gates would refuse this snapshot"; exit "$st"; }
  GEOMINE_LABEL_PARTITIONS="$tmpreg" ./run_stage1_update.sh --check 2>&1 | tee -a "$LOG"
  [ "${PIPESTATUS[0]}" -eq 0 ] || die "GEOmine preflight failed"
  say "CHECK OK: no paid call made; the registry was not changed"
  exit 0
fi
[ "$mode" = run ] || [ "$mode" = force ] || die "unknown mode '$mode' (run | force | check)"
[ -n "${OPENAI_API_KEY:-}" ] || die "OPENAI_API_KEY is not set"

# ---- register the partition (gates) -------------------------------------------------
reg_args=(); [ "$mode" = force ] && reg_args=(--force)
mark=$(lines)
Rscript "$HERE/register_partition.R" ${reg_args[@]+"${reg_args[@]}"} >> "$LOG" 2>&1
st=$?
since "$mark" | grep -E 'measured partition|baseline:|delta:|GATES FAILED|\]   - |REFUSED|registered' \
  | sed 's/^\[[^]]*\] /  /'
if [ "$st" -eq 3 ]; then
  say "the registration gates REFUSED snapshot '$ts' (lines above). If understood:"
  say "  run_label.R --force   (container: .devcontainer/run.sh label --force)"
  rm -f state/pending.env
  exit 3
fi
[ "$st" -eq 0 ] || die "register_partition.R failed (exit $st)"

# ---- label (resumable: the same run id reattaches to in-flight batches) -----------
printf 'SNAPSHOT_TS=%s\nRUN_ID=%s\nSTARTED=%s\n' "$ts" "$GEOMINE_RUN_ID" "$(date '+%F %T')" \
  > state/pending.env
rm -f results/stage1_update_1a_retry.txt results/stage1_update_1b_retry.txt  # outputs; drop stale ones
say "running GEOmine run_stage1_update.sh (Batch; waits for results)"
mark=$(lines)
./run_stage1_update.sh >> "$LOG" 2>&1
st=$?
since "$mark" | grep -E 'work list|STARTING|SUBMITTING|nothing to label|unresolved|COMPLETE' | sed 's/^/  /'
unresolved=0
for v in 1a 1b; do
  f="results/stage1_update_${v}_retry.txt"
  [ -s "$f" ] && unresolved=$((unresolved + $(grep -c . "$f")))
done
if [ "$st" -ne 0 ]; then
  # "Unresolved" only when GEOmine got through BOTH variants and said so itself;
  # any other failure (it stops at the first error) may have left a batch in
  # flight, so pending.env stays and the run is an error -- even if a retry list
  # from a variant that did finish exists.
  if [ "$unresolved" -eq 0 ] \
     || ! since "$mark" | grep 'Stage 1 update finished with [0-9]* unresolved GSEs; rerun' >/dev/null; then
    die "run_stage1_update.sh failed (exit $st); rerunning resumes $GEOMINE_RUN_ID"
  fi
  # GEOmine stops before make_report.R when GSEs stay unresolved. Publish the labels
  # that did finish; the unresolved ones are not terminal, so the next run's
  # selector lists them again.
  say "$unresolved GSE(s) unresolved after the repair round (see results/stage1_update_*_retry.tsv); publishing the rest"
  Rscript R/make_report.R >> "$LOG" 2>&1 || die "make_report.R failed"
fi

# ---- provenance + publish ------------------------------------------------------------
mkdir -p results/label_runs
Rscript R/llm_cost.R --run "$GEOMINE_RUN_ID" > "results/label_runs/$GEOMINE_RUN_ID.cost.txt" 2>&1 || true
UNRESOLVED=$unresolved Rscript "$HERE/run_info.R" "$GEOMINE_RUN_ID" >> "$LOG" 2>&1 \
  || die "could not write results/label_run.json"
src=results/annotations.csv info=results/label_run.json
[ -s "$src" ] || die "no $LABEL_DIR/$src to publish"
mkdir -p "$ANNOTATIONS_DIR" || die "cannot create $ANNOTATIONS_DIR"
if [ -s "$ANNOTATIONS_DIR/annotations.csv" ]; then
  ln -f "$ANNOTATIONS_DIR/annotations.csv" previous/annotations.csv 2>/dev/null \
    || cp -f "$ANNOTATIONS_DIR/annotations.csv" previous/annotations.csv
  [ -s "$ANNOTATIONS_DIR/annotations.info.json" ] \
    && cp -f "$ANNOTATIONS_DIR/annotations.info.json" previous/annotations.info.json
fi
# Same directory => rename is atomic; a reader never sees a half-written file.
cp "$src" "$ANNOTATIONS_DIR/.annotations.csv.tmp" \
  && cp "$info" "$ANNOTATIONS_DIR/.annotations.info.json.tmp" \
  && mv -f "$ANNOTATIONS_DIR/.annotations.csv.tmp" "$ANNOTATIONS_DIR/annotations.csv" \
  && mv -f "$ANNOTATIONS_DIR/.annotations.info.json.tmp" "$ANNOTATIONS_DIR/annotations.info.json" \
  || { rm -f "$ANNOTATIONS_DIR"/.annotations.*.tmp; die "publishing annotations.csv failed"; }
rm -f state/pending.env
cost=$(sed -n 's/.*"cost": "\(.*\)".*/\1/p' "$info")
say "published $ANNOTATIONS_DIR/annotations.csv ($(grep -c '' "$ANNOTATIONS_DIR/annotations.csv") lines)${cost:+; $cost}"
[ "$unresolved" -gt 0 ] && exit 2
exit 0
