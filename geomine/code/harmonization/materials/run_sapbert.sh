#!/bin/sh
set -eu

PYTHON_BIN=${MATERIAL_SAPBERT_PYTHON:-data/harmonization/python/bin/python}
CACHE=${MATERIAL_HARMONIZATION_CACHE_DIR:-data/harmonization/materials/cache}
MODEL=cambridgeltl/SapBERT-from-PubMedBERT-fulltext
REVISION=090663c3ae57bf35ffe4d0d468a2a88d03051a4d
BATCH=${MATERIAL_SAPBERT_BATCH_SIZE:-256}

test -x "$PYTHON_BIN" || { echo "missing SapBERT environment: $PYTHON_BIN" >&2; exit 1; }
mkdir -p "$CACHE/model"

"$PYTHON_BIN" harmonization/core/sapbert_embeddings.py build-corpus \
  --input "$CACHE/uberon_biofluid_aliases.tsv" \
  --output "$CACHE/uberon_biofluid_embeddings.npz" \
  --manifest "$CACHE/uberon_biofluid_embeddings.manifest.json" \
  --cache "$CACHE/model" --model "$MODEL" --revision "$REVISION" --batch-size "$BATCH"

"$PYTHON_BIN" harmonization/core/sapbert_embeddings.py retrieve \
  --input "$CACHE/uberon_biofluid_embeddings.npz" \
  --queries "$CACHE/biofluid_queries.jsonl" \
  --output "$CACHE/biofluid_sapbert_hits.jsonl" \
  --manifest "$CACHE/biofluid_sapbert_hits.manifest.json" \
  --corpus-manifest "$CACHE/uberon_biofluid_embeddings.manifest.json" \
  --cache "$CACHE/model" --model "$MODEL" --revision "$REVISION" --batch-size "$BATCH"
