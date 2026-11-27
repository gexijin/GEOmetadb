#!/bin/sh
set -eu

PYTHON_BIN=${HARMONIZATION_PYTHON:-data/harmonization/python/bin/python}
if [ ! -x "$PYTHON_BIN" ]; then
  echo "missing SapBERT Python environment: $PYTHON_BIN" >&2
  echo "create it with: python3 -m venv data/harmonization/python && data/harmonization/python/bin/pip install -r harmonization/requirements-sapbert.txt" >&2
  exit 1
fi

Rscript harmonization/prepare_sapbert_inputs.R
"$PYTHON_BIN" harmonization/sapbert_embeddings.py build-corpus \
  --aliases data/harmonization/cache/sapbert_aliases.tsv \
  --output data/harmonization/cache/sapbert_alias_embeddings.npz
"$PYTHON_BIN" harmonization/sapbert_embeddings.py retrieve \
  --corpus data/harmonization/cache/sapbert_alias_embeddings.npz \
  --queries data/harmonization/cache/sapbert_queries.jsonl \
  --output data/harmonization/cache/sapbert_query_hits.jsonl

