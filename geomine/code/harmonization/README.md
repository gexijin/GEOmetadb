# Stage-1 disease harmonization pilot

Biological-material harmonization is implemented as a separate store and code path; see
[`materials/README.md`](materials/README.md). The files documented below remain the frozen
disease-v1 implementation.

This subsystem refines the Stage-1 search catalogue without becoming a Stage-2
input. It maps raw `conditions[].term` disease mentions to the frozen MONDO
`v2026-07-06` release, preserves every raw mention and context, and keeps model
judgments non-indexable until calibration.

Only `R/make_report.R` reads the Stage-1 storage table. It calls the pure exporter
in this directory and writes `results/harmonization/disease_terms.jsonl`. All
remaining commands consume that hand-off or the independent harmonization store.

## Local preparation and retrieval

```sh
Rscript R/make_report.R
Rscript harmonization/prepare_mondo.R

python3 -m venv data/harmonization/python
data/harmonization/python/bin/pip install -r harmonization/requirements-sapbert.txt
./harmonization/run_sapbert.sh

Rscript harmonization/build_candidates.R \
  --sapbert-hits=data/harmonization/cache/sapbert_query_hits.jsonl
Rscript harmonization/test_harmonization.R
Rscript harmonization/generate_gold.R
```

SapBERT is pinned to
`cambridgeltl/SapBERT-from-PubMedBERT-fulltext` revision
`090663c3ae57bf35ffe4d0d468a2a88d03051a4d`, with CLS pooling, a 25-token
maximum, L2 normalization, and blockwise Torch top-k. MPS is used when available;
CPU is the fallback. Python performs only transformer embedding and semantic
retrieval. R owns ontology parsing, lexical TF-IDF, RRF, SQLite, selection, and
exports.

Generated review files comprise a stratified `gold_1000.csv`, a disjoint
`audit_blind_200.csv`, and the paid-smoke `smoke_50.csv` / `smoke_50_keys.txt`.

## Paid smoke and export

```sh
GEOMINE_RUN_ID=disease-smoke-20260722 \
  Rscript --max-connections=64 harmonization/harmonize_parallel.R --smoke=50 --workers=8
Rscript harmonization/export_harmonized.R
Rscript harmonization/smoke_report.R
```

The smoke command makes one fail-fast selector request before dynamic PSOCK
dispatch. Workers make Azure calls only; the master is the sole SQLite writer.
Every response and attempt is durable, retry files are runnable, and the shared
`R/chat_azure.R` logger records usage and rate telemetry.

A run without `--smoke` exits unless explicitly enabled. Production runners can
also take `--input`, `--max-keys`, `--workers`, `--retry-csv`, `--retry-list`,
and `--report`. Work is constructed only when a persistent PSOCK worker is ready;
the master starts that key's attempt at dispatch and commits its result as soon
as it returns.

```sh
DISEASE_HARMONIZATION_ENABLE_FULL=yes \
  Rscript harmonization/harmonize_parallel.R --workers=8
```

The safety-gated staged production wrapper runs a deterministic 500-key canary,
checks its durable outcomes and accounting, runs the remaining population and two
shrinking retry sweeps, then promotes and exports:

```sh
DISEASE_HARMONIZATION_ENABLE_FULL=yes \
HARMONIZATION_FULL_PREFIX=disease-full-20260722 \
HARMONIZATION_WORKERS=180 \
./harmonization/run_full_harmonization.sh
```

Selector v3 makes exactness a qualifier-preservation contract. Requests include
the original surface forms, up to 12 relevant MONDO aliases, parent labels,
definitions, and deterministic qualifier hints. Responses must report assertion
role, exhaustive qualifier coverage with verbatim candidate evidence, an
exactness check, and a concise relation summary. Validation rejects an `exact`
result that omits an obvious stage/course/response/acuity qualifier, treats an
infection as a disease without matching label/exact-alias evidence, or composes
direct parent/child concepts.

Unique preferred-label/exact-synonym matches are `accepted_exact` and remain
indexable. The separately versioned `luna_exact_qualifier_guard_v2` policy adds
only Luna `exact` / `high` mappings whose stored qualifier coverage is entirely
entailed and whose exactness check passes. All other Luna outputs remain
non-indexable. Promotion is not an accuracy claim: primary gold review and the
independent secondary audit remain pending.

Selector v2 changed both `DISEASE_SCHEMA_VER` and `SELECTOR_PROMPT_VER`. Selector
v3 changes only `SELECTOR_PROMPT_VER`: it makes the validator's evidence-source
enums and nullability rules explicit after the v2 canary exposed systematic
shorthand values. A v1-to-v3 clean rerun must regenerate the term hand-off,
SapBERT inputs/hits, and candidates, then use a new full-run prefix; reusing an
older run directory would reuse its frozen population manifest.

Additive outputs leave `results/annotations.csv` untouched: `disease_mappings.csv`,
`annotations_harmonized.csv`, unresolved/retry diagnostics, and a provenance
manifest are written under `results/harmonization/`.
