#!/bin/sh
set -eu

test "${MATERIAL_HARMONIZATION_ENABLE_PAID:-}" = yes || {
  echo "set MATERIAL_HARMONIZATION_ENABLE_PAID=yes" >&2; exit 1; }
test "${MATERIAL_HARMONIZATION_ENABLE_FULL:-}" = yes || {
  echo "set MATERIAL_HARMONIZATION_ENABLE_FULL=yes" >&2; exit 1; }
test -n "${MATERIAL_HARMONIZATION_FULL_PREFIX:-}" || {
  echo "MATERIAL_HARMONIZATION_FULL_PREFIX is required" >&2; exit 1; }

workers=${MATERIAL_HARMONIZATION_WORKERS:-8}
profile=material_uberon
type=biofluid
for arg in "$@"; do
  case "$arg" in
    --profile=*) profile=${arg#--profile=} ;;
    --type=*) type=${arg#--type=} ;;
    *) echo "unknown option: $arg" >&2; exit 1 ;;
  esac
done
case "$workers" in ''|*[!0-9]*|0) echo "MATERIAL_HARMONIZATION_WORKERS must be a positive integer" >&2; exit 1;; esac
case "$MATERIAL_HARMONIZATION_FULL_PREFIX" in *[!A-Za-z0-9._-]*)
  echo "MATERIAL_HARMONIZATION_FULL_PREFIX contains unsafe characters" >&2; exit 1;; esac
results_dir=${GEOMINE_MATERIAL_HARMONIZATION_RESULTS:-results/harmonization/materials}
run_dir="$results_dir/runs/${MATERIAL_HARMONIZATION_FULL_PREFIX}"

Rscript harmonization/materials/prepare_full_population.R \
  --prefix="$MATERIAL_HARMONIZATION_FULL_PREFIX" --profile="$profile" --type="$type"

GEOMINE_RUN_ID="${MATERIAL_HARMONIZATION_FULL_PREFIX}-canary" \
  Rscript --max-connections=512 harmonization/materials/harmonize_parallel.R \
  --profile="$profile" --type="$type" --workers="$workers" \
  --input="$run_dir/canary_500_keys.txt" --full
Rscript harmonization/materials/check_canary.R

GEOMINE_RUN_ID="${MATERIAL_HARMONIZATION_FULL_PREFIX}-pass1" \
  Rscript --max-connections=512 harmonization/materials/harmonize_parallel.R \
  --profile="$profile" --type="$type" --workers="$workers" \
  --input="$run_dir/population_keys.txt" --full

for pass in 2 3; do
  test -s "$results_dir/material_retry.txt" || break
  GEOMINE_RUN_ID="${MATERIAL_HARMONIZATION_FULL_PREFIX}-pass${pass}" \
    Rscript --max-connections=512 harmonization/materials/harmonize_parallel.R \
    --profile="$profile" --type="$type" --workers="$workers" \
    --input="$results_dir/material_retry.txt" --full
done

if test -s "$results_dir/material_retry.txt"; then
  echo "material harmonization still has unresolved retries after pass 3; refusing promotion/export" >&2
  exit 1
fi

GEOMINE_RUN_ID="${MATERIAL_HARMONIZATION_FULL_PREFIX}-promotion" \
  Rscript harmonization/materials/promote_mappings.R
Rscript harmonization/materials/export_harmonized.R
Rscript harmonization/export_all_harmonized.R
Rscript harmonization/materials/production_report.R
