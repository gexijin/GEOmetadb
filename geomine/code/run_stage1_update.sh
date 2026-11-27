#!/bin/bash

# Safe production entry point for an INCREMENTAL Stage-1 labelling update against a
# newer GEOmetadb snapshot: label every series the snapshot added (or whose stored
# label is not terminal), carry every matching finished row forward, and never
# touch Stage 2. `--check` performs every local preflight without an LLM call.
#
#   export GEOMINE_GEOMETADB=/path/to/GEOmetadb_update.sqlite
#   export GEOMINE_RUN_ID=stage1-update-YYYYMMDD     # keep it for every resume
#   ./run_stage1_update.sh --check
#   caffeinate -dimsu ./run_stage1_update.sh 2>&1 | tee -a results/${GEOMINE_RUN_ID}.log
#
# OpenAI-direct models (the default, gpt-6.2-sol) go through the Batch API: results
# arrive within 24h, so the run can take hours. Ctrl-C is safe at any point; re-run
# the same command with the same GEOMINE_RUN_ID to resume polling. Batch state lives
# in the store (annotation_batch / annotation_batch_item); inspect it with
#   ANNOT_VARIANT=1a Rscript R/annotate_batch.R status
#
# GEOMINE_GEOMETADB is REQUIRED and must not be the default data/GEOmetadb/GEOmetadb.sqlite:
# every Stage-2 provenance check keys on that file's snapshot, so the labelled
# snapshot stays in place and only this launcher reads the newer one. The two
# variants run sequentially because they share <store>.annotate.lock.

set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-run}"
if [ "$MODE" != "run" ] && [ "$MODE" != "--check" ]; then
  echo "usage: GEOMINE_GEOMETADB=<updated.sqlite> ./run_stage1_update.sh [--check]" >&2
  exit 2
fi

if [ -z "${GEOMINE_GEOMETADB:-}" ]; then
  echo "GEOMINE_GEOMETADB must name the updated GEOmetadb snapshot" >&2
  exit 2
fi
if [ ! -s "$GEOMINE_GEOMETADB" ]; then
  echo "GEOMINE_GEOMETADB does not exist or is empty: $GEOMINE_GEOMETADB" >&2
  exit 2
fi

export GEOMINE_GEOMETADB
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
export GEOMINE_STORE_DB="${GEOMINE_STORE_DB:-data/geomine.sqlite}"
export GEOMINE_RUN_ID="${GEOMINE_RUN_ID:-stage1-update-$(date +%Y%m%d)}"
export GEOMINE_CODE_REVISION="${GEOMINE_CODE_REVISION:-$(git rev-parse HEAD 2>/dev/null || true)}"
export GEOMINE_STAGE=annotate
# New work is labelled by STAGE1_LABEL_MODEL (R/stage1_update_common.R); the
# preflight refuses any other model. Rows from every ACCEPTED_LABEL_MODELS entry are
# carried forward, so a model change never relabels the existing index.
export ANNOT_MODEL="${ANNOT_MODEL:-gpt-6.2-sol}"
export ANNOT_REASONING="${ANNOT_REASONING:-low}"

ANNOT_WORKERS="${ANNOT_WORKERS:-180}"
VARIANTS="1a 1b"

if [ "$ANNOT_REASONING" != "low" ]; then
  echo "Stage 1 production requires low reasoning" >&2
  exit 2
fi
# Provider follows the model (llm_provider() in R/chat_azure.R).
PROVIDER="$(Rscript -e 'source("R/chat_azure.R"); cat(llm_provider(Sys.getenv("ANNOT_MODEL")))')"
KEY_VAR="$(Rscript -e 'source("R/chat_azure.R"); cat(llm_api_key_var(llm_provider(Sys.getenv("ANNOT_MODEL"))))')"
# Transport: OpenAI-direct models default to the Batch API (R/annotate_batch.R, 50%
# price, results within 24h); Azure models only have the synchronous pool.
# ANNOT_TRANSPORT=sync forces the synchronous pool (e.g. for a handful of GSEs).
ANNOT_TRANSPORT="${ANNOT_TRANSPORT:-$([ "$PROVIDER" = "openai" ] && echo batch || echo sync)}"
if [ "$ANNOT_TRANSPORT" != "batch" ] && [ "$ANNOT_TRANSPORT" != "sync" ]; then
  echo "ANNOT_TRANSPORT must be batch or sync" >&2
  exit 2
fi
if [ "$ANNOT_TRANSPORT" = "batch" ] && [ "$PROVIDER" != "openai" ]; then
  echo "Batch transport requires an OpenAI-direct model; $ANNOT_MODEL routes to $PROVIDER" >&2
  exit 2
fi
if ! [[ "$ANNOT_WORKERS" =~ ^[1-9][0-9]*$ ]]; then
  echo "ANNOT_WORKERS must be a positive integer" >&2
  exit 2
fi
if [ "$ANNOT_WORKERS" != "180" ] && [ "${ALLOW_NONPROD_STAGE1:-0}" != "1" ]; then
  echo "Stage 1 production requires 180 workers; set ALLOW_NONPROD_STAGE1=1 only for a deliberate reduced-worker run" >&2
  exit 2
fi

echo "===== STAGE 1 UPDATE PREFLIGHT: $GEOMINE_RUN_ID ====="
echo "===== geometadb: $GEOMINE_GEOMETADB ====="
Rscript R/select_stage1_update.R
Rscript R/test_label_routing.R
Rscript R/test_label_variants.R
Rscript R/test_annotation_schema.R
Rscript R/test_stage1_update.R
Rscript R/test_llm_provider.R
Rscript R/test_annotate_batch.R
for v in $VARIANTS; do
  ANNOT_VARIANT="$v" Rscript R/preflight_stage1_update.R "data/stage1_update_${v}.txt"
done

echo "===== transport: $ANNOT_TRANSPORT (provider $PROVIDER) ====="
if [ "$MODE" = "--check" ]; then
  echo "===== PREFLIGHT COMPLETE; NO PAID CALLS MADE ====="
  exit 0
fi

if [ -z "${!KEY_VAR:-}" ]; then
  echo "$KEY_VAR is not set (required by $ANNOT_MODEL)" >&2
  exit 2
fi

# Batch: submit EVERY variant before waiting on any, so 1b's 24h window is not
# queued behind 1a's. The first pass prepares and submits (and ingests anything
# already finished from an earlier invocation); the --wait pass then polls, runs
# the repair round, and writes the retry report. Re-running resumes in-flight
# batches; it never resends a GSE whose request is still out.
if [ "$ANNOT_TRANSPORT" = "batch" ]; then
  for v in $VARIANTS; do
    LIST="data/stage1_update_${v}.txt"
    [ "$(grep -c . "$LIST" || true)" = "0" ] && continue
    echo "===== SUBMITTING STAGE 1 UPDATE BATCH ($v): $(grep -c . "$LIST") GSEs ====="
    ANNOT_VARIANT="$v" ANNOT_RETRY_REPORT="results/stage1_update_${v}_retry.tsv" \
      ANNOT_RETRY_LIST="results/stage1_update_${v}_retry.txt" \
      Rscript R/annotate_batch.R run "$LIST"
  done
fi

UNRESOLVED=0
for v in $VARIANTS; do
  LIST="data/stage1_update_${v}.txt"
  RETRY_REPORT="results/stage1_update_${v}_retry.tsv"
  RETRY_LIST="results/stage1_update_${v}_retry.txt"
  N="$(grep -c . "$LIST" || true)"
  if [ "$N" = "0" ]; then
    echo "===== STAGE 1 UPDATE ($v): nothing to label ====="
    rm -f "$RETRY_LIST"
    continue
  fi
  echo "===== retry report: $RETRY_REPORT ====="
  if [ "$ANNOT_TRANSPORT" = "batch" ]; then
    echo "===== WAITING ON STAGE 1 UPDATE BATCH ($v): $N GSEs ====="
    ANNOT_VARIANT="$v" ANNOT_RETRY_REPORT="$RETRY_REPORT" ANNOT_RETRY_LIST="$RETRY_LIST" \
      Rscript R/annotate_batch.R run "$LIST" --wait
  else
    echo "===== STARTING STAGE 1 UPDATE ($v): $N GSEs, $ANNOT_WORKERS workers ====="
    ANNOT_VARIANT="$v" ANNOT_RETRY_REPORT="$RETRY_REPORT" ANNOT_RETRY_LIST="$RETRY_LIST" \
      Rscript --max-connections=512 R/annotate_parallel.R "$LIST" "$ANNOT_WORKERS"
  fi
  if [ -s "$RETRY_LIST" ]; then
    COUNT="$(wc -l < "$RETRY_LIST" | tr -d ' ')"
    echo "Stage 1 update ($v) finished with $COUNT unresolved GSEs; see $RETRY_REPORT" >&2
    UNRESOLVED=$((UNRESOLVED + COUNT))
  fi
done

if [ "$UNRESOLVED" != "0" ]; then
  echo "Stage 1 update finished with $UNRESOLVED unresolved GSEs; rerun with the same GEOMINE_RUN_ID" >&2
  exit 1
fi

# The store is not the deliverable: results/annotations.csv (the search index) is.
# Regenerate it here so a completed update never leaves the published index stale.
echo "===== REGENERATING results/annotations.csv (make_report.R) ====="
Rscript R/make_report.R
Rscript R/llm_cost.R --run "$GEOMINE_RUN_ID" || echo "(cost report failed; labels are complete)" >&2

N1A="$(grep -c . data/stage1_update_1a.txt || true)"
N1B="$(grep -c . data/stage1_update_1b.txt || true)"
echo "===== STAGE 1 UPDATE COMPLETE: $N1A (1a) + $N1B (1b) GSEs terminal under $(basename "$GEOMINE_GEOMETADB") ====="
