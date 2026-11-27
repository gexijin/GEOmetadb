#!/usr/bin/env bash
set -euo pipefail

case "${DISEASE_HARMONIZATION_ENABLE_FULL:-}" in
  yes|true|1) ;;
  *)
    echo "Full disease harmonization is safety-gated; set DISEASE_HARMONIZATION_ENABLE_FULL=yes" >&2
    exit 2
    ;;
esac

prefix="${HARMONIZATION_FULL_PREFIX:-disease-full-$(date +%Y%m%d)}"
workers="${HARMONIZATION_WORKERS:-180}"
if [[ ! "$prefix" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "HARMONIZATION_FULL_PREFIX may contain only letters, digits, dot, underscore, and hyphen" >&2
  exit 2
fi
if [[ ! "$workers" =~ ^[1-9][0-9]*$ ]]; then
  echo "HARMONIZATION_WORKERS must be a positive integer" >&2
  exit 2
fi

run_dir="results/harmonization/runs/$prefix"
population="$run_dir/full_population.txt"
canary_keys="$run_dir/canary_500_keys.txt"
mkdir -p "$run_dir"

if [[ ! -f "$population" || ! -f "$canary_keys" ]]; then
  Rscript harmonization/prepare_full_population.R \
    --out="$population" \
    --canary-out="$canary_keys" \
    --canary-size=500 \
    > "$run_dir/population_manifest.json"
else
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] reusing frozen population in $run_dir"
fi

run_selector_stage() {
  local stage="$1"
  local input="$2"
  local max_arg="${3:-}"
  local retry_csv="$run_dir/${stage}_retry.csv"
  local retry_txt="$run_dir/${stage}_retry.txt"
  local report="$run_dir/${stage}_report.json"
  local run_id="$prefix-$stage"
  local args=(
    --input="$input"
    --workers="$workers"
    --mode="$stage"
    --retry-csv="$retry_csv"
    --retry-list="$retry_txt"
    --report="$report"
  )
  if [[ -n "$max_arg" ]]; then
    args+=(--max-keys="$max_arg")
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] starting $stage as $run_id"
  GEOMINE_RUN_ID="$run_id" \
    Rscript --max-connections=512 harmonization/harmonize_parallel.R "${args[@]}"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] finished $stage"
}

run_selector_stage canary "$population" 500
Rscript harmonization/check_canary.R \
  --run-id="$prefix-canary" \
  --input="$canary_keys" \
  --expected=500 \
  --report="$run_dir/canary_acceptance.json"

# The full input deliberately includes the canary. Current terminal mappings are
# skipped without a paid call, while the canary's retryable tail is attempted.
run_selector_stage full "$population"
run_selector_stage retry1 "$run_dir/full_retry.txt"
run_selector_stage retry2 "$run_dir/retry1_retry.txt"

Rscript harmonization/promote_mappings.R --run-id="$prefix-promotion"
Rscript harmonization/export_harmonized.R
Rscript harmonization/production_report.R \
  --prefix="$prefix" \
  --input="$population" \
  --run-dir="$run_dir"

echo "[$(date '+%Y-%m-%d %H:%M:%S')] disease harmonization production run complete"
