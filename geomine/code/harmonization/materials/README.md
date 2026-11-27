# Biological-material harmonization

This isolated subsystem refines `biological_materials[].term` in the Stage-1 search
catalogue. It never supplies a Stage-2 work list, gate, or design input, and it never opens
the disease harmonization store for writing.

Material state lives in `data/geomine_material_harmonization.sqlite`; generated artifacts
live under `results/harmonization/materials/`. The frozen initial ontology is UBERON
`v2026-06-23` (`uberon-base.obo`, SHA-256 recorded in `config.R`). Organism routing uses
the frozen NCBI Taxonomy archive dated `2026-07-01`; `prepare_lineage.R` reduces it to the
organism names actually present in `results/annotations.csv` and records the archive and
output hashes. Only animal `biofluid` retrieval is implemented in the initial resolver.
Its UBERON universe is rooted at `organism substance`, which includes blood, urine, saliva,
cerebrospinal fluid, semen, and other bona fide fluids, then removes a frozen explicit set
of non-fluid descendants such as gases, clots, plaque, and feces. Every other material type
is still exported, routed, and stored with an explicit unsupported or not-yet-implemented
outcome.

## Local preparation (no model calls)

```sh
Rscript harmonization/materials/prepare_lineage.R
Rscript R/make_report.R --materials-only
Rscript harmonization/materials/prepare_population.R
Rscript harmonization/materials/prepare_ontologies.R
Rscript harmonization/materials/prepare_sapbert_inputs.R
./harmonization/materials/run_sapbert.sh
Rscript harmonization/materials/build_candidates.R \
  --sapbert-hits=data/harmonization/materials/cache/biofluid_sapbert_hits.jsonl
Rscript harmonization/materials/production_report.R
Rscript harmonization/materials/generate_gold.R
Rscript harmonization/tests/test_core_harmonization.R
Rscript harmonization/tests/test_material_harmonization.R
```

The Python embedding driver takes explicit input, output, manifest, cache, model, revision,
and batch arguments. `--lexical-only` on `build_candidates.R` is reserved for hermetic tests;
production preparation fails when semantic hits are absent.

The reviewed local build on the current catalogue contains 102,381 active mapping keys for
all 550,679 mentions. The implemented animal-biofluid route has 462 keys: 43 deterministic
unique exact matches and 419 candidate-backed keys. Its frozen UBERON universe contains 105
eligible concepts after exclusions. The remaining 101,919 keys are explicit unsupported or
not-yet-implemented records. On 2026-07-23, one frozen key was first exercised across four
versioned live hardening runs (10 durable calls), then the formal frozen 50-key Phase-3
smoke was run. The current v8 smoke and its two bounded shrinking retries used 119 calls
and left 49 current terminal mappings: 43 `target_broader`, four `exact`, one `composite`,
and one `none`, all non-indexable. `Grevy's zebra blood`
remains the explicit one-key validation retry tail because the conservative verbatim guard
does not accept a common-name/scientific-name substitution. The smoke therefore ran but
has not passed acceptance or become an accuracy claim.

`harmonize_parallel.R --smoke=N` uses the frozen review smoke-key file generated
by `generate_gold.R`; it does not take the first N hash-ordered rows. All terminal records
are resumable only when their complete term, ontology, retrieval, candidate, prompt, model,
and effort provenance still matches.

## Paid gates

No selector call is possible unless `MATERIAL_HARMONIZATION_ENABLE_PAID=yes`. A non-smoke
run additionally requires `MATERIAL_HARMONIZATION_ENABLE_FULL=yes`. The staged production
wrapper also requires a unique `MATERIAL_HARMONIZATION_FULL_PREFIX`; it freezes a population,
runs a deterministic 500-key canary, checks it, runs the remainder, and makes at most two
shrinking retry passes.

Promotion currently records an exhaustive audit and keeps every mapping non-indexable.
Gold review and the disjoint blind audit must approve a separately versioned policy before
this behavior can change.

The combined catalogue command is:

```sh
Rscript harmonization/export_all_harmonized.R
```

It reads `results/annotations.csv` plus both stores read-only and appends exactly
`disease_mapping_json` and `material_mapping_json`. The legacy disease-only exporter remains
available for disease-v1 reproduction but is not the combined catalogue owner.
