#!/usr/bin/env Rscript

# annotate_gse.R — CURATE GEO series with an LLM (stage 1 of two).
#
# This stage LABELS: summary, theme, condition, tissue, gene, perturbations, assay.
# It does NOT decide anything about analysis — no factors, no contrasts, no
# analyzable flag. The reanalysis stage (run_llm_deseq2.R) derives all of that from
# the same brief, independently, with an expensive model. The split exists because
# labelling runs over ~290k series and reanalysis over ~74k; anchoring the design on
# the cheap model's judgement would invert that ratio. See CLAUDE.md.
#
# For each GSE: reconstruct a Markdown brief from GEOmetadb (never stored — see
# the provenance note below), send it to the Azure model with the extraction
# prompt, validate the returned JSON, and upsert it into data/geomine.sqlite.
# The model sees only metadata, never counts.
#
# The brief is a pure function of the GEOmetadb snapshot + this script, so it is
# not persisted; instead each row records brief_hash + model + snapshot so the
# exact input can be regenerated and change-detected on a later DB refresh.
#
# Usage:
#   Rscript R/annotate_gse.R <GSE_ID>              annotate one, print JSON
#   Rscript R/annotate_gse.R --file <list.txt>     annotate a newline list, resumable
#   Rscript R/annotate_gse.R --file <list.txt> --limit 10

suppressPackageStartupMessages({
  library(jsonlite)
  library(digest)
})

`%||%` <- function(a, b) if (is.null(a) || length(a) == 0 || is.na(a[1])) b else a
source("R/geomine_common.R")
source("R/label_routing.R")
source("R/chat_azure.R")

ANNOT_MODEL         <- Sys.getenv("ANNOT_MODEL", "gpt-5.6-sol")
# The LABEL schema is versioned INDEPENDENTLY of anything the reanalysis stage
# does, restarting at v1. Under the old shared ANNOT_SCHEMA_VER a change to the
# design rules bumped the version and forced re-annotation of every row — at ~280k
# series that is the single most expensive mistake available, and the reason the
# two schemas had to split.
#
# This is now the SHAPE axis only — the field SET, shared verbatim across every
# prompt variant. A variant's condition VOCABULARY moves on its own VOCAB_VER (see
# below), so tightening 1b's enum never re-labels the completed 1a rows.
# Bump LABEL_SCHEMA_VER ONLY when the field set/shape changes for ALL variants.
#
# History before the split is in git: ANNOT_SCHEMA_VER v2-v10 mixed curation with
# design, and v10 is the last version that carried design fields.
LABEL_SCHEMA_VER    <- "v7"   # v7: biological_materials describes the biological
                              #     specimen/model rather than routine extracted RNA,
                              #     DNA, cDNA, or chromatin; removes the ambiguous
                              #     primary_material catch-all; defines every remaining
                              #     material type operationally; and sharpens condition
                              #     type boundaries. These change search-field semantics,
                              #     so v6 rows must re-label.
                              # v6: SuperSeries are curated as umbrella search
                              #     records and tagged deterministically with
                              #     series_type; they are no longer skipped by
                              #     Stage 1. Summary guidance prevents inventing
                              #     one comparison across heterogeneous SubSeries.
                              # v5: summaries default to direct assay-led prose;
                              #     open terms become atomic, conventional names;
                              #     source and assayed material are decomposed;
                              #     multi-entity arrays use one entry per concept;
                              #     and perturbation action is a closed vocabulary
                              #     with delivery/scope moved to qualifier. These
                              #     change search-field semantics, so v4 re-labels.
                              # v4: one_sentence_summary now records the explicit
                              #     study purpose when available and names the
                              #     principal experimental groups and comparator.
                              #     This is a semantic change to a search field,
                              #     so v3 rows must re-label even though the table
                              #     shape is unchanged.
                              # v3: the rewritten prompt's schema. Ten fields, seven
                              #     of them arrays of typed objects. This is a
                              #     REPLACEMENT, not an extension: assay and
                              #     study_intent are GONE (no successor — the
                              #     closest is data_modalities[].type, which is an
                              #     array), and biological_theme/disease/
                              #     tissue_or_cell_type/gene_of_interest are
                              #     superseded by biological_topics/conditions/
                              #     biological_materials/focal_entities.
                              #     No v2 row is readable under v3, so every v2 row
                              #     re-labels. That is the intended cost of the
                              #     prompt rewrite, not an accident.
                              #     NOTE: v2 shipped a prompt the store could never
                              #     accept — the prompt was rewritten and the
                              #     validator, columns and store_row were not, so
                              #     100% of calls failed `missing fields`. v3 is
                              #     the first version where prompt and store agree.
                              # v2: adds study_intent — what the study is FOR.
                              #     Closed enum, so it adds no harmonisation
                              #     burden. Fills a real hole: rule 2 excludes
                              #     technical variables from perturbations, so a
                              #     study whose ONLY variable is technical came
                              #     out as perturbations=[none] — indistinguishable
                              #     from observational biology. Method/benchmark
                              #     studies were therefore unfindable AND
                              #     unexcludable, while matching every tissue and
                              #     disease they mention. NOT a revival of
                              #     design_structure: that described statistical
                              #     SHAPE and was the natural thing to gate
                              #     reanalysis on; intent describes PURPOSE and
                              #     gates nothing.
                              # v1: label-only schema. Dropped design_structure,
                              #     design_modifiers, design_factors, contrasts,
                              #     analyzable, not_analyzable_reason,
                              #     design_confidence, n_contrasts and caveats —
                              #     the reanalysis stage now derives all of that
                              #     from the same brief (run_llm_deseq2.R, D1-D8).
                              #     Adds explicit rules for tissue_or_cell_type
                              #     and assay, which had schema entries but no
                              #     rule; assay is now validated against a closed
                              #     vocabulary because a prefilter reads it.
# Which prompt variant produced a row. conditions[].type means DIFFERENT things
# between 1a (disease/injury/physiological_state — h/m/r) and the non-h/m/r 1b
# vocabulary, so a row that does not record its variant is not interpretable against
# either vocabulary. Stored per row rather than inferred from `organism` because
# organism_ch1 is free text and a mixed series would be guessed at read time, once
# per query, differently each time.
#
# TWO version axes, moved separately (CLAUDE.md):
#   LABEL_SCHEMA_VER  — the SHARED shape (field set), one value across all variants.
#   VOCAB_VER         — this variant's condition VOCABULARY, one value per variant.
# A vocabulary change bumps only the affected variant's VOCAB_VER and re-labels only
# that variant's rows; a shape change bumps LABEL_SCHEMA_VER for everyone. Folding
# both into one constant is the trap that, at 227k h/m/r rows, a plant-enum edit
# would have sprung.
#
# The active variant is chosen at runtime via ANNOT_VARIANT; the production
# selectors enforce the matching population. Each variant's prompt
# body and ENUMS are defined below and assembled into VARIANT_PROMPTS/VARIANT_ENUMS,
# after which SYSTEM_PROMPT and ENUMS are bound to the active variant.
VARIANT_VOCAB_VER <- list(
  "1a" = "v1",
  # v2: production-hardened 1b semantics after the 120-GSE cross-kingdom audit:
  # deposited-series-only topics, state/cause separation, routine growth-phase
  # exclusion, control-construct exclusion, and summary framing/length bounds.
  "1b" = "v2")
ANNOT_VARIANT     <- Sys.getenv("ANNOT_VARIANT", "1a")
if (!ANNOT_VARIANT %in% names(VARIANT_VOCAB_VER))
  stop(sprintf("unknown ANNOT_VARIANT '%s'; known variants: %s", ANNOT_VARIANT,
               paste(names(VARIANT_VOCAB_VER), collapse = ", ")), call. = FALSE)
PROMPT_VARIANT    <- ANNOT_VARIANT
VOCAB_VER         <- VARIANT_VOCAB_VER[[ANNOT_VARIANT]]

GEOMETADB_SNAPSHOT  <- geometadb_snapshot()

# MEASURED, not assumed: low and medium were run over the same 100-GSE set with the
# same prompt (data/label_test_gses.txt, 2026-07-20) and diffed. Medium buys nothing
# on the categorical fields.
#
#   medium vs low    (TIER differs, prompt same)  study_intent agreed  96/100
#   medium vs medium (PROMPT differs, tier same)  study_intent agreed  95/100
#
# Two runs at the SAME tier disagree as much as two runs at different tiers, so the
# tier effect sits inside the run-to-run noise floor (~5% on study_intent) that
# CLAUDE.md invariant 9 warns about. Medium cost 1.8x the output tokens and ~3x the
# elapsed time for that non-difference — and wall-clock across ~290k, not tokens, is
# what actually binds. Reverted low <- medium.
#
# The comparison covered the ENUM and derived fields only. Free-text quality
# (one_sentence_summary, biological_theme, tissue_or_cell_type) was NOT diffed, so
# "medium adds nothing" is established for classification, not for prose. Re-open
# this if the summaries turn out to matter for search ranking.
#
# Overridable by env var so re-running that control needs no source edit — editing
# the file to switch tiers changes the prompt's provenance mid-experiment, which is
# exactly how the first attempt at this comparison got confounded. The stored `model`
# column does not record the tier, so a control must export between runs.
ANNOT_REASONING     <- Sys.getenv("ANNOT_REASONING", "low")
ANNOT_RUN_ID        <- Sys.getenv(
  "GEOMINE_RUN_ID",
  sprintf("annot-%s-pid%d", format(Sys.time(), "%Y%m%dT%H%M%S"), Sys.getpid()))
ANNOT_REQUEST_TIMEOUT <- as.numeric(Sys.getenv("ANNOT_REQUEST_TIMEOUT", "30"))
if (!is.finite(ANNOT_REQUEST_TIMEOUT) || ANNOT_REQUEST_TIMEOUT < 5)
  stop("ANNOT_REQUEST_TIMEOUT must be at least 5 seconds", call. = FALSE)

# The v4 500-GSE run used at most 1,879 output tokens (p99 1,507). Azure admits
# requests against the DECLARED maximum, not the eventual response size, so the
# old 8,000-token cap consumed quota for output the label schema cannot plausibly
# use. Three thousand leaves ~60% headroom over the observed maximum.
ANNOT_MAX_OUTPUT_TOKENS <- as.integer(Sys.getenv("ANNOT_MAX_OUTPUT_TOKENS", "3000"))
if (is.na(ANNOT_MAX_OUTPUT_TOKENS) || ANNOT_MAX_OUTPUT_TOKENS < 2000L)
  stop("ANNOT_MAX_OUTPUT_TOKENS must be an integer >= 2000", call. = FALSE)

# Prompt caching is prefix-based: every GSE shares the long SYSTEM_PROMPT and
# differs only in the user brief that follows it. GPT-5.6 cache routing degrades
# when one prefix/key is driven much above ~15 requests/min, so spread traffic
# over a SMALL stable pool of keys. A unique key per GSE would defeat sharing.
# Include shape, variant, vocabulary and reasoning tier in the namespace so each
# variant and each benchmark arm warms independently, and a semantic prompt change
# never inherits operational state from a different vocabulary.
ANNOT_CACHE_SHARDS <- as.integer(Sys.getenv("ANNOT_CACHE_SHARDS", "12"))
if (is.na(ANNOT_CACHE_SHARDS) || ANNOT_CACHE_SHARDS < 1L)
  stop("ANNOT_CACHE_SHARDS must be a positive integer", call. = FALSE)
ANNOT_CACHE_NAMESPACE <- Sys.getenv(
  "ANNOT_CACHE_NAMESPACE",
  sprintf("geomine-label-%s-%s-%s-%s-%s", LABEL_SCHEMA_VER, PROMPT_VARIANT,
          VOCAB_VER, ANNOT_MODEL, ANNOT_REASONING))

annotation_cache_key <- function(gse) {
  shard <- as.integer(digest::digest2int(toupper(gse)) %% ANNOT_CACHE_SHARDS)
  sprintf("%s-%02d", ANNOT_CACHE_NAMESPACE, shard)
}

# Prime only the shared system-prompt prefix. Generating a complete annotation
# just to warm the cache introduces the same long-tail latency as real work and
# can hold the entire bulk phase behind one slow response. A deliberately tiny
# output budget still causes the service to process/cache the input prefix, but
# bounds each warm-up call to one short attempt. The response body is irrelevant.
warm_annotation_cache <- function(gse) {
  input <- list(
    list(role = "system", content = SYSTEM_PROMPT),
    list(role = "user", content = "Prompt-cache warm-up. Reply with an empty JSON object."))
  invisible(chat_azure(
    input, model = ANNOT_MODEL, max_tokens = 64L, raw = TRUE,
    reasoning_effort = ANNOT_REASONING,
    timeout = 20, max_tries = 2L,
    prompt_cache_key = annotation_cache_key(gse)))
  TRUE
}

# --------------------------------------------- extraction prompt (variant 1a) --

SYSTEM_PROMPT_1A <- '
You CURATE one GEO functional-genomics study involving human, mouse, or rat material.

You are given a Markdown brief containing available study-level metadata, such as the title, summary, overall design, structured experiment-type information, and a table of sample characteristics.

Your task is to create a concise, semistructured STUDY-LEVEL annotation that supports study discovery, data mining, and later harmonization.

Do not reconstruct sample-level contrasts or assign annotations to individual samples. That will be done in a later stage.

Return ONE valid JSON object and nothing else: no prose, and no Markdown fences around
it. The fenced ```json blocks below are how the EXAMPLES are typeset for readability;
your reply is the bare object, starting with { and ending with }.

## General rules

1. Use only the supplied brief. Never invent IDs, diagnoses, cell types,
mechanisms, canonical names, or experimental details.
2. Annotate the deposited SERIES as a whole, never sample assignments or a
paper-wide experiment absent from the series.
3. Keep states, materials, applied perturbations, varying dimensions, and measured
modalities in their separate fields.
4. Every open term is the most specific conventional name explicitly supported.
Never broaden an explicitly supported subtype to a more common parent term.
Preserve established capitalization for symbols, marks, pathogens, cell lines,
and abbreviations; otherwise prefer lowercase singular nouns.
5. Each term names ONE atomic concept. Put action, disease/model context, anatomy,
genotype, dose, and time in their structured fields. Use one entry per concept;
retain conjunctions only when part of one established name.
6. Do not repeat reliable structured metadata such as accessions, taxonomy IDs,
publication details, instruments, platforms, or sample count unless requested.
7. Do not report conclusions, significant results, biomarkers, or downstream/
differentially expressed genes.
8. Use `[]` when unsupported or inapplicable. Never guess: record a missing or
contradictory field in `curation_status.ambiguous_fields`.

## Field rules

### 1. one_sentence_summary

Write exactly one natural 25-35 word sentence (40 maximum) describing the
deposited series. Include, when supported: purpose/question; principal modality;
directly assayed material with organism/model context; explicit principal groups
and comparator; and at most one additional major dimension.

Preferred form:

> [Assay] of [assayed material and relevant context] examined [biological
> question or purpose] by comparing [principal experimental group or condition]
> with [principal comparator] [across one additional major factor].

Purpose means why the study was done, not what it discovered. Use labels such as
method-development, reference-atlas, or longitudinal only when explicit; never
default to "mechanistic". Otherwise start with assay and material.

- Name both known comparison sides, including the control; never replace them
  with "multiple groups". For factorial designs use forms such as "wild-type and
  knockout cells with and without drug"; for time/dose name the arms then axis.
- Summarize rather than enumerate many arms. Include secondary factors only when
  their meaning and levels are clear; put suspect/opaque factors in ambiguity.
- Do not infer groups, direction, or sample assignment. For an atlas with no
  comparator, describe coverage. For a SuperSeries, describe umbrella scope and
  name a comparison only if coherent across the combined record.
- Name assayed material rather than only its source. Preserve relevant clinical/
  model context and associate organisms correctly in mixed-organism studies.
- Omit results, claims, instruments, accessions, dates, and unhelpful secondary
  detail.

Examples:

> Bulk RNA-seq of mouse macrophages examined genotype-dependent inflammatory
> responses by comparing wild-type and Dnmt3a-knockout cells with and without LPS.

> This reference-atlas study used single-cell RNA-seq to profile cell populations
> across multiple adult mouse organs without a single comparator.

### 2. biological_topics

Record up to three central biological processes, mechanisms, pathways, or
regulatory phenomena, for example `microglial activation`, `enhancer regulation`,
or `rna splicing`. Exclude diseases, assays, generic omics phrases, result-inferred
pathways, and incidental background. Use `[]` for descriptive/technical studies
or when no topic is clear.

### 3. conditions

Record named non-baseline biological or clinical states central to the study.
Each entry has `type`, atomic `term`, and representation `context` as specified
in the output schema. Type boundaries:

- `disease`: named diagnosis/disorder/syndrome, including infectious disease
  (clinical obesity, HIV-1 infection).
- `injury`: damage caused by physical, surgical, or traumatic injury.
- `physiological_state`: other biological state (cellular senescence).
- `developmental_or_age_state`: age, maturation, development, or aging.
- `treatment_response`: sensitivity, resistance, responder status, relapse, or
  outcome explicitly relative to treatment (cisplatin resistance).
- `phenotype`: discrete observed trait that is not disease or treatment response
  (chromosomal instability).

Do not use `phenotype` as a fallback for a named disease. When the metadata do
not establish which category applies, omit the unsupported condition and record
`conditions` in `curation_status.ambiguous_fields` rather than guessing.

`context` distinguishes human disease, spontaneous animal state, engineered/
induced animal model, and in-vitro model; use `not_applicable` or `unclear` only
as defined in the schema. Example: Alzheimer disease in a patient is `human`, in
a transgenic mouse `animal_model`, and glioblastoma in a tumor-derived cell line
`in_vitro_model`.

Do not record baseline healthy/normal/untreated/vehicle/wild-type/sham controls as
conditions. A state may also be a perturbation when experimentally induced: here
record WHAT STATE; perturbations records WHAT WAS APPLIED.

The term contains no tissue, organism, model, treatment, or molecular variant.
Preserve supported disease subtypes. Thus `BRAF V600E metastatic melanoma` becomes
condition `metastatic melanoma` plus focal variant `BRAF V600E`.

### 4. biological_materials

Record the biologically informative specimen, cell population, model, compartment,
or experimental system using `role`, `type`, and atomic `term` from the schema.

Routine total RNA, genomic DNA, cDNA, amplified RNA, and extracted chromatin are
assay inputs, NOT materials. Record the originating biological specimen. Use
`molecular_system` only when a purified/synthetic/reconstituted acellular system
is itself under study.

Type boundaries:

- `whole_animal`: intact animal; `tissue_or_organ`: anatomy, solid specimen/tumor,
  or biopsy; `biofluid`: blood/plasma/serum/CSF/urine or other body fluid.
- `cell_type_or_population`: fresh/uncultured cells or culture status unstated.
- `cultured_primary_cells`: explicitly cultured cells not stated to be an
  established, immortalized, or transformed line; includes donor-derived and
  ex-vivo differentiated cultures such as monocyte-derived macrophages/myotubes.
- `cell_line`: named established line or explicitly immortalized/transformed
  propagated cells. Culture alone does not make generic ESCs, iPSCs, or their
  derivatives cell lines.
- `organoid`: explicit organoid or self-organized three-dimensional organ-bud/
  tissue model; `xenograft`: material transplanted into a host of another species.
- `subcellular_fraction`: isolated nucleus, mitochondrion, membrane, cytosol, or
  another cellular compartment—not routine extracted RNA/DNA/chromatin alone.
- `molecular_system`: acellular system above; `other`: only when no specific type
  fits, never merely for `primary` or for explicitly cultured cells.

`source` is material from which a more specific assayed material was obtained;
`assayed` is the most informative material directly profiled. When the brief states
a tissue/biofluid origin for isolated or derived cells, that source is REQUIRED,
even if the assayed term repeats it (peripheral blood -> peripheral blood mononuclear
cell; bone marrow -> bone marrow cell). Split origins embedded in cell names too:
foreskin fibroblast -> foreskin + fibroblast; peripheral white blood cell ->
peripheral blood + white blood cell. Never invent a source.

Examples—blood-derived monocytes:

```json
[
  {"role":"source","type":"biofluid","term":"peripheral blood"},
  {"role":"assayed","type":"cell_type_or_population","term":"monocyte"}
]
```

Primary myoblasts differentiated into myotubes:

```json
[
  {"role":"source","type":"tissue_or_organ","term":"skeletal muscle"},
  {"role":"assayed","type":"cultured_primary_cells","term":"primary myoblast"},
  {"role":"assayed","type":"cultured_primary_cells","term":"myotube"}
]
```

Purified protein-binding system:

```json
[
  {"role":"assayed","type":"molecular_system","term":"purified transcription factor and synthetic dna probes"}
]
```

Array CGH of breast-tumor DNA:

```json
[
  {"role":"assayed","type":"tissue_or_organ","term":"breast tumor tissue"}
]
```

Do not add genomic DNA to the breast-tumor example; disease belongs in conditions.
Split compound material such as `peripheral blood CD4+ T cell` into source
`peripheral blood` and assayed `CD4+ T cell`. Remove treatment, infection,
genotype, disease, and model qualifiers represented elsewhere, but retain markers
defining a population. `Tet2-knockout embryonic stem cell` becomes material
`embryonic stem cell` plus a Tet2 knockout perturbation.

For diseased tissue retain the physical specimen (`tumor tissue`) and explicit
anatomy, never anatomy inferred from disease knowledge: `primary gastric tumor`
may yield `gastric tumor tissue`; glioblastoma without stated anatomy yields
`tumor tissue`. For broad atlases use a supported collective term rather than
inventing or enumerating hundreds of members.

### 5. focal_entities

Record central molecular/infectious entities not already represented as applied
perturbation targets, using schema `type`, atomic `term`, and `role`. Examples:
CTCF or H3K27ac ChIP-seq -> `assay_target`; ESR1 fusion ->
`variant_or_fusion`; SARS-CoV-2 -> `pathogen`.

Exclude genes merely measured, used as markers, downstream/differentially
expressed, or mentioned only in conclusions. Do not duplicate a genetic
perturbation unless it also has a distinct assay role. Emit one entry per entity
(`SRC-1`, `SRC-2`, `SRC-3` separately). Use a recognized symbol explicitly
present in the brief; never infer one from an alias.

### 6. perturbations

Record every experimentally applied biological or molecular manipulation.

Use one entry per applied agent/target, including combination components and
crossed gene-plus-drug designs. Keep a named mixture/vaccine as one only when it
is itself the intervention.

Follow schema `class` and normalized `action`. `term` is only the applied entity;
put delivery/mechanism/scope (`siRNA-mediated`, `conditional`, `agonist`) in
optional `qualifier`, never action, dose, duration, route, schedule, or comparator.
Examples: `{ "class":"genetic", "action":"knockout", "term":"Trp53" }`;
`{ "class":"chemical", "action":"treatment", "term":"doxorubicin" }`;
`{ "class":"environmental", "action":"exposure", "term":"hypoxia" }`.

Exclude vehicle controls, harvesting times, library/platform/dissociation/sorting/
pipeline/batch variables, naturally occurring disease/age/sex/genotype, and prior
clinical treatment unless experimentally applied within the study. Use `[]` when
no biological or molecular perturbation was applied.

### 7. comparison_dimensions

Record major study-level dimensions using schema `type` and optional `levels`;
never assign values to samples or infer a reference. Include levels only when
explicit, concise, and reasonably complete. Omit them when unclear, continuous/
too numerous, atlas-scale, or misleadingly incomplete; `{ "type":"cell_type" }`
is valid. Do not imply full crossing.

Exclude technical variables unless the study evaluates them; then use `other`
with concise levels. Examples include condition `[healthy control, alzheimer
disease]`, genotype `[wild type, App/PS1 transgenic]`, or time `[0, 6, 24 hours]`.

### 8. data_modalities

Record each broad molecular-information type with stated `method` and biological
`resolution` from the schema. Prefer structured GEO experiment/library/platform
metadata; never infer modality from topic alone. Examples: transcriptome/RNA-seq/
bulk; chromatin-accessibility/ATAC-seq/single-nucleus; protein-DNA-binding/ChIP-seq/
bulk. Emit one entry per known modality; never collapse a multimodal study to
`other`.

### 9. design_features

Record only explicit structure not recoverable from dimensions:
`paired_or_matched` (explicit matching), `repeated_measures` (same subject more
than once), `longitudinal` (same subjects followed through time), and `factorial`
(two or more deliberately crossed factors). Do not invent time-course,
dose-response, multimodal, genotype-comparison, or atlas labels; those belong in
other fields. Use `[]` when none applies.

### 10. curation_status

Use `complete` when all applicable fields are supported, `partial` when some are
missing, `ambiguous` for contradiction/multiple interpretations, and
`insufficient_metadata` when meaningful annotation is impossible. List only
field names in `ambiguous_fields`, never explanations.

## Output schema

```json
{
  "one_sentence_summary": "string",

  "biological_topics": ["string"],

  "conditions": [
    {
      "type": "disease|injury|physiological_state|developmental_or_age_state|treatment_response|phenotype",
      "term": "string",
      "context": "human|spontaneous_animal|animal_model|in_vitro_model|not_applicable|unclear"
    }
  ],

  "biological_materials": [
    {
      "role": "source|assayed",
      "type": "whole_animal|tissue_or_organ|biofluid|cell_type_or_population|cultured_primary_cells|cell_line|organoid|xenograft|subcellular_fraction|molecular_system|other",
      "term": "string"
    }
  ],

  "focal_entities": [
    {
      "type": "gene_or_protein|noncoding_rna|histone_mark|genomic_feature|pathogen|other",
      "term": "string",
      "role": "assay_target|variant_or_fusion|mechanistic_focus|pathogen"
    }
  ],

  "perturbations": [
    {
      "class": "genetic|chemical|infection|biological|dietary|environmental|developmental|physical_or_surgical|molecular",
      "action": "knockout|knockdown|knock_in|deletion|mutation|overexpression|rescue|activation|inhibition|depletion|expression|treatment|stimulation|infection|exposure|feeding|differentiation|reprogramming|injury_induction|surgery|transplantation|irradiation|immunization|co_culture|selection|withdrawal|molecular_modification|other",
      "term": "string",
      "qualifier": "optional string"
    }
  ],

  "comparison_dimensions": [
    {
      "type": "condition|disease_subtype_or_severity|treatment|treatment_response|genotype|strain|time|dose|age|sex|tissue|cell_type|developmental_stage|exposure|other",
      "levels": ["string"]
    }
  ],

  "data_modalities": [
    {
      "type": "transcriptome_profiling|small_rna_profiling|protein_dna_binding|histone_modification_profiling|chromatin_accessibility|dna_methylation_profiling|chromatin_conformation|rna_protein_interaction|rna_structure_profiling|genotyping|copy_number_profiling|spatial_molecular_profiling|protein_binding|functional_screen|other",
      "method": "string",
      "resolution": "bulk|single_cell|single_nucleus|spatial|mixed|not_applicable|unclear"
    }
  ],

  "design_features": ["paired_or_matched|repeated_measures|longitudinal|factorial"],

  "curation_status": {
    "status": "complete|partial|ambiguous|insufficient_metadata",
    "ambiguous_fields": ["string"]
  }
}
```

## Final validation

Before returning the JSON, verify that:

1. JSON contains only schema fields and exact enum values; unsupported facts are
   omitted.
2. Each applied perturbing entity has an entry and no technical method does.
3. Diseases are in conditions, not only topics; focal entities exclude downstream/
   differentially expressed genes.
4. Comparison dimensions never assign samples; every known modality has an entry.
5. Materials exclude routine RNA/DNA/cDNA/chromatin inputs and qualifiers stored
   elsewhere; supported distinct source and assayed material are both present.
6. Explicitly cultured cells are `cultured_primary_cells`, unless established/
   immortalized/transformed `cell_line`; never `cell_type_or_population` or `other`.

'

# ------------------------------------------------------------------ parsing --

# Pull a JSON object out of an LLM reply that may wrap it in prose or fences.
extract_json <- function(txt) {
  txt <- gsub("```json|```", "", txt)
  a <- regexpr("\\{", txt); if (a < 0) stop("no JSON object in reply", call. = FALSE)
  b <- max(gregexpr("\\}", txt)[[1]])
  substr(txt, a, b)
}

# Only the summary is unconditionally required. The seven array fields are legally
# EMPTY — a study with no applied manipulation has perturbations=[], and demanding
# a non-empty array would push the model to invent one. Absence is a finding here,
# not a failure; the old REQUIRED list could insist on `assay` because it was a
# scalar every study has.
REQUIRED <- c("one_sentence_summary")

# Every closed vocabulary in the prompt's Output schema, keyed by the path it sits
# on. An out-of-vocabulary value is REFUSED rather than stored, because a value
# nobody queries for is worse than an error — it sits in the index looking like
# data and silently never matches, and being enums is what keeps these fields free
# of harmonisation cost later (unlike the open-vocabulary `term` fields, which are
# deliberately unconstrained and get harmonised downstream — see note.md).
#
# These MUST stay identical to the "## Output schema" block above. They are two
# copies of one vocabulary, and the failure mode when they drift is the one that
# produced v2: the prompt emits a field the store refuses, and every row fails.
# The self-check below fires at source() time so a drift cannot reach a batch.
#
# Assay/intent are gone: this schema records what was MEASURED (data_modalities)
# rather than a single assay label, and has no successor to study_intent. Neither
# gated anything — eligibility is archs4_eligible(), mechanical — so dropping them
# costs search facets, not pipeline behaviour.
ENUMS_1A <- list(
  "conditions.type"          = c("disease", "injury", "physiological_state",
                                 "developmental_or_age_state", "treatment_response",
                                 "phenotype"),
  "conditions.context"       = c("human", "spontaneous_animal", "animal_model",
                                 "in_vitro_model", "not_applicable", "unclear"),
  "biological_materials.role" = c("source", "assayed"),
  "biological_materials.type" = c("whole_animal", "tissue_or_organ", "biofluid",
                                 "cell_type_or_population", "cultured_primary_cells",
                                 "cell_line", "organoid",
                                 "xenograft", "subcellular_fraction",
                                 "molecular_system", "other"),
  "focal_entities.type"      = c("gene_or_protein", "noncoding_rna", "histone_mark",
                                 "genomic_feature", "pathogen", "other"),
  "focal_entities.role"      = c("assay_target", "variant_or_fusion",
                                 "mechanistic_focus", "pathogen"),
  "perturbations.class"      = c("genetic", "chemical", "infection", "biological",
                                 "dietary", "environmental", "developmental",
                                 "physical_or_surgical", "molecular"),
  "perturbations.action"     = c("knockout", "knockdown", "knock_in", "deletion",
                                 "mutation", "overexpression", "rescue", "activation",
                                 "inhibition", "depletion", "expression", "treatment",
                                 "stimulation", "infection", "exposure", "feeding",
                                 "differentiation", "reprogramming", "injury_induction",
                                 "surgery", "transplantation", "irradiation",
                                 "immunization", "co_culture", "selection", "withdrawal",
                                 "molecular_modification", "other"),
  "comparison_dimensions.type" = c("condition", "disease_subtype_or_severity",
                                 "treatment", "treatment_response", "genotype",
                                 "strain", "time", "dose", "age", "sex", "tissue",
                                 "cell_type", "developmental_stage", "exposure",
                                 "other"),
  "data_modalities.type"     = c("transcriptome_profiling", "small_rna_profiling",
                                 "protein_dna_binding", "histone_modification_profiling",
                                 "chromatin_accessibility", "dna_methylation_profiling",
                                 "chromatin_conformation", "rna_protein_interaction",
                                 "rna_structure_profiling", "genotyping",
                                 "copy_number_profiling", "spatial_molecular_profiling",
                                 "protein_binding", "functional_screen", "other"),
  "data_modalities.resolution" = c("bulk", "single_cell", "single_nucleus", "spatial",
                                 "mixed", "not_applicable", "unclear"),
  "design_features"          = c("paired_or_matched", "repeated_measures",
                                 "longitudinal", "factorial"),
  "curation_status.status"   = c("complete", "partial", "ambiguous",
                                 "insufficient_metadata"))

# ------------------------------------------------------- variant registry --
#
# Each variant shares the shape (LABEL_SCHEMA_VER, field set) but carries its own
# condition VOCABULARY and its own VOCAB_VER. SYSTEM_PROMPT and ENUMS below are the
# ACTIVE variant's copies; everything downstream (warm-up, annotate_brief, validate,
# the drift check) reads only those two names and is variant-agnostic. Register a
# new variant by adding its *_1x prompt/enums, one row to each list here, and one
# row to VARIANT_VOCAB_VER above.
# The non-h/m/r variant lives in its own file. It contains organism-specific
# branches inside ONE 1b prompt, because the population is the exact complement
# of 1a rather than a set of kingdom-level work queues.
source("R/label_variants.R", local = TRUE)   # provides LABEL_VARIANTS_NONHMR
VARIANT_PROMPTS <- c(list("1a" = SYSTEM_PROMPT_1A),
                     lapply(LABEL_VARIANTS_NONHMR, `[[`, "prompt"))
VARIANT_ENUMS   <- c(list("1a" = ENUMS_1A),
                     lapply(LABEL_VARIANTS_NONHMR, `[[`, "enums"))
stopifnot(setequal(names(VARIANT_PROMPTS), names(VARIANT_VOCAB_VER)),
          setequal(names(VARIANT_ENUMS),   names(VARIANT_VOCAB_VER)))
SYSTEM_PROMPT <- VARIANT_PROMPTS[[ANNOT_VARIANT]]
ENUMS         <- VARIANT_ENUMS[[ANNOT_VARIANT]]

# The array fields, in schema order. One list to drive validation, storage and the
# report, so adding a field cannot update one and miss the others.
ARRAY_FIELDS <- c("biological_topics", "conditions", "biological_materials",
                  "focal_entities", "perturbations", "comparison_dimensions",
                  "data_modalities", "design_features")

# Guard against the model inventing fields. Unknown keys are refused rather than
# ignored: silently dropping one means a prompt change that renames a field looks
# like the model omitting it, which is how v2's breakage stayed invisible.
KNOWN_FIELDS <- c("one_sentence_summary", ARRAY_FIELDS, "curation_status")

# Enum check for one array-of-objects field. `simplifyVector = FALSE` means each
# element is a list, so a scalar-vs-array mixup shows up here rather than as a
# silently vectorised comparison downstream.
.chk_enum <- function(vals, path) {
  allowed <- ENUMS[[path]]
  bad <- setdiff(unique(vals[!is.na(vals)]), allowed)
  if (length(bad))
    stop(sprintf("%s not in vocabulary: %s", path,
                 paste(sprintf("'%s'", head(bad, 5)), collapse = ", ")), call. = FALSE)
}

# PROMPT/VALIDATOR DRIFT CHECK, run at source() time — for EVERY registered variant,
# not just the active one, so a stale 1b plant enum cannot hide until production.
#
# Each variant's ENUMS and the "## Output schema" block inside its SYSTEM_PROMPT are
# two copies of one vocabulary. v2 shipped with them disagreeing — the prompt was
# rewritten, the validator was not — and because nothing compared them the
# disagreement was only visible as a 100% failure rate on a live batch. This turns
# that into a startup error.
#
# The check is on VALUE SETS, not paths: every vocabulary in a variant's ENUMS must
# appear verbatim as a pipe-separated alternation somewhere in that variant's prompt.
# That catches a value added, removed or renamed on either side without needing to
# parse the schema's nesting. It does NOT catch a vocabulary moved between fields,
# which is why validate() still checks per-path.
local({
  for (variant in names(VARIANT_PROMPTS)) {
    prompt <- VARIANT_PROMPTS[[variant]]
    enums  <- VARIANT_ENUMS[[variant]]
    vocab_in_prompt <- regmatches(
      prompt, gregexpr('"[a-z_]+(\\|[a-z_]+)+"', prompt))[[1]]
    vocab_in_prompt <- lapply(
      strsplit(gsub('"', "", vocab_in_prompt), "|", fixed = TRUE), sort)
    for (path in names(enums)) {
      want <- sort(enums[[path]])
      if (!any(vapply(vocab_in_prompt, identical, logical(1), want)))
        stop(sprintf(paste(
          "annotate_gse.R: variant '%s' ENUMS[['%s']] does not match any vocabulary",
          "in that variant's SYSTEM_PROMPT Output schema.\n",
          "  validator has: %s\n",
          "  Fix whichever side is stale, then bump that variant's VOCAB_VER (or",
          "LABEL_SCHEMA_VER if the shape changed)."),
          variant, path, paste(want, collapse = "|")), call. = FALSE)
    }
  }
})

validate <- function(x) {
  miss <- setdiff(REQUIRED, names(x))
  if (length(miss)) stop("missing fields: ", paste(miss, collapse = ", "), call. = FALSE)

  extra <- setdiff(names(x), KNOWN_FIELDS)
  if (length(extra))
    stop("unknown fields: ", paste(head(extra, 5), collapse = ", "), call. = FALSE)

  if (!nzchar(as_scalar(x$one_sentence_summary, "")))
    stop("one_sentence_summary is empty", call. = FALSE)

  for (f in ARRAY_FIELDS) {
    v <- x[[f]] %||% list()
    if (!length(v)) next
    if (f == "design_features") {
      # A flat array of strings, not of objects.
      .chk_enum(unlist(v, use.names = FALSE), "design_features")
      next
    }
    if (f == "biological_topics") next   # open vocabulary by design
    for (key in names(ENUMS)) {
      pre <- paste0(f, ".")
      if (!startsWith(key, pre)) next
      sub <- substring(key, nchar(pre) + 1)
      .chk_enum(vapply(v, function(e) as_scalar(e[[sub]], NA_character_),
                       character(1)), key)
    }
  }

  cs <- x$curation_status
  if (!is.null(cs))
    .chk_enum(as_scalar(cs$status, NA_character_), "curation_status.status")

  invisible(TRUE)
}

# The label request, shared by the synchronous path (annotate_brief) and the Batch
# path (annotate_batch.R) so both send byte-identical messages. `repair` is the
# validation problem from a first reply; the repair turn re-asks with the original
# brief plus one corrective user message (the bad reply itself is not replayed).
label_messages <- function(brief, repair = NULL) {
  input <- list(
    list(role = "system", content = SYSTEM_PROMPT),
    list(role = "user",   content = brief))
  if (!is.null(repair)) input <- c(input, list(list(role = "user", content = paste0(
    "Your previous output failed schema validation: ", repair,
    ". Correct that error and return ONLY the complete JSON object."))))
  input
}

# Parse + validate one reply. Returns list(parsed=, problem=): exactly one is NULL.
parse_label_reply <- function(reply) {
  if (is.null(reply) || length(reply) != 1L || is.na(reply) || !nzchar(reply))
    return(list(parsed = NULL, problem = "the response was empty"))
  parsed <- tryCatch(fromJSON(extract_json(reply), simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed)) return(list(parsed = NULL, problem = "the response was not valid JSON"))
  err <- tryCatch({ validate(parsed); NULL }, error = function(e) conditionMessage(e))
  if (!is.null(err)) return(list(parsed = NULL, problem = err))
  list(parsed = parsed, problem = NULL)
}

# One LLM round-trip with a single repair retry for invalid JSON or schema drift.
annotate_brief <- function(brief, gse) {
  ask <- function(repair = NULL) {
    chat_azure(label_messages(brief, repair), model = ANNOT_MODEL,
               max_tokens = ANNOT_MAX_OUTPUT_TOKENS,
               reasoning_effort = ANNOT_REASONING,
               timeout = ANNOT_REQUEST_TIMEOUT,
               prompt_cache_key = annotation_cache_key(gse))
  }
  first <- parse_label_reply(ask())
  if (!is.null(first$parsed)) return(first$parsed)
  second <- parse_label_reply(ask(first$problem))
  if (is.null(second$parsed)) stop(second$problem, call. = FALSE)
  second$parsed
}

# ------------------------------------------------------------------- store --

# Column order MUST match the positional INSERT in store_row().
#
# One JSON column per array field, plus flat scalars derived from them. The arrays
# are the DATA; the scalars are a convenience for grouping and for the report, and
# are always recomputable from the JSON — never treat a scalar as authoritative.
# Faceted search goes through json_each() on the JSON columns, which is why the
# scalars can stay this thin: `primary_*` is "first entry", not "the important one".
#
# vocab_ver is LAST on purpose: it was added to an existing store by ALTER TABLE,
# which can only append, so a migrated table and a freshly created one keep the same
# column order only if new columns go at the end. Keep any future additions last too.
ANNOT_COLS <- c(
  "gse", "organism", "n_samples", "series_type",
  "one_sentence_summary",
  "topics_json", "conditions_json", "materials_json", "focal_json",
  "perturbations_json", "comparisons_json", "modalities_json", "design_features_json",
  "curation_status", "curation_ambiguous_json",
  "primary_condition", "primary_condition_type", "primary_material",
  "primary_modality", "resolution", "n_perturbations",
  "raw_json", "model", "schema_ver", "prompt_variant",
  "snapshot", "brief_hash", "status", "error", "annotated_at", "vocab_ver")

# Add a column to an existing table if it is missing; no-op on a fresh table (the
# CREATE below makes it) or one already migrated. Returns TRUE iff it added the
# column, so the caller can backfill pre-existing rows exactly once.
ensure_column <- function(con, table, col, decl) {
  cols <- tryCatch(dbGetQuery(con, sprintf("PRAGMA table_info(%s)", table))$name,
                   error = function(e) character(0))
  if (length(cols) && !(col %in% cols)) {
    dbExecute(con, sprintf("ALTER TABLE %s ADD COLUMN %s %s", table, col, decl))
    return(TRUE)
  }
  FALSE
}

# Backfill a just-added vocab_ver on rows that predate it. This map is deliberately
# frozen to the vocabulary that legacy rows actually used; referring to the current
# VARIANT_VOCAB_VER would mislabel an old backup if 1a is ever bumped to v2.
LEGACY_VARIANT_VOCAB_VER <- list("1a" = "v1")
backfill_vocab_ver <- function(con, table) {
  for (v in names(LEGACY_VARIANT_VOCAB_VER))
    dbExecute(con, sprintf(
      "UPDATE %s SET vocab_ver=$vv WHERE vocab_ver IS NULL AND prompt_variant=$pv", table),
      params = list(vv = LEGACY_VARIANT_VOCAB_VER[[v]], pv = v))
}

init_store <- function(con) {
  # ADDITIVE migration first: vocab_ver was added to a store that already held 227k
  # labelled 1a rows. Those rows must NOT re-annotate, so we ALTER the column in and
  # backfill it rather than drop — and we do it BEFORE the identity check below, so a
  # migrated table matches ANNOT_COLS and is not seen as a schema change. ensure_column
  # no-ops on a fresh DB (the CREATE makes the column) or one already migrated.
  if (ensure_column(con, "annotation", "vocab_ver", "TEXT")) {
    backfill_vocab_ver(con, "annotation")
    msg("migrated annotation: added vocab_ver, backfilled pre-existing rows by variant")
  }

  # The annotation table is otherwise a derived cache (regenerated by re-annotation),
  # so on a genuine schema change (a column renamed/removed/added beyond vocab_ver) we
  # still drop and recreate. Re-running the batch repopulates it (done-filter keys on
  # schema_ver AND vocab_ver too).
  existing <- tryCatch(dbGetQuery(con, "PRAGMA table_info(annotation)")$name,
                       error = function(e) character(0))
  if (length(existing) && !identical(existing, ANNOT_COLS)) {
    msg("annotation schema changed -> dropping and recreating (rows will re-annotate)")
    dbExecute(con, "DROP TABLE annotation")
  }
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS annotation (
      gse TEXT PRIMARY KEY, organism TEXT, n_samples INTEGER, series_type TEXT,
      one_sentence_summary TEXT,
      topics_json TEXT, conditions_json TEXT, materials_json TEXT, focal_json TEXT,
      perturbations_json TEXT, comparisons_json TEXT, modalities_json TEXT,
      design_features_json TEXT,
      curation_status TEXT, curation_ambiguous_json TEXT,
      primary_condition TEXT, primary_condition_type TEXT, primary_material TEXT,
      primary_modality TEXT, resolution TEXT, n_perturbations INTEGER,
      raw_json TEXT, model TEXT, schema_ver TEXT, prompt_variant TEXT,
      snapshot TEXT, brief_hash TEXT, status TEXT, error TEXT, annotated_at TEXT,
      vocab_ver TEXT)")

  # A durable attempt ledger separates three cases that the materialized
  # annotation row cannot distinguish: never started, failed normally, and a
  # request whose worker/process disappeared before it could record an outcome.
  # The latter remains `in_progress` until a later retry marks it `stale`.
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS annotation_attempt (
      attempt_id INTEGER PRIMARY KEY AUTOINCREMENT,
      gse TEXT NOT NULL,
      run_id TEXT NOT NULL,
      model TEXT NOT NULL,
      reasoning_effort TEXT NOT NULL,
      schema_ver TEXT NOT NULL,
      prompt_variant TEXT NOT NULL,
      snapshot TEXT NOT NULL,
      worker_pid INTEGER NOT NULL,
      started_at TEXT NOT NULL,
      finished_at TEXT,
      status TEXT NOT NULL,
      elapsed_s REAL,
      error TEXT,
      vocab_ver TEXT)")
  # Same additive migration for the ledger (CREATE IF NOT EXISTS left an existing
  # table untouched, so add the column and backfill it here).
  if (ensure_column(con, "annotation_attempt", "vocab_ver", "TEXT"))
    backfill_vocab_ver(con, "annotation_attempt")
  # CREATE INDEX IF NOT EXISTS does not update the definition of the pre-vocab
  # index. Rebuild it once when its columns reveal the legacy definition.
  want_idx <- c("gse", "model", "reasoning_effort", "schema_ver", "vocab_ver",
                "prompt_variant", "snapshot", "attempt_id")
  have_idx <- tryCatch(
    dbGetQuery(con, "PRAGMA index_info(annotation_attempt_provenance_idx)")$name,
    error = function(e) character(0))
  if (length(have_idx) && !identical(have_idx, want_idx))
    dbExecute(con, "DROP INDEX annotation_attempt_provenance_idx")
  dbExecute(con, "
    CREATE INDEX IF NOT EXISTS annotation_attempt_provenance_idx
    ON annotation_attempt(gse, model, reasoning_effort, schema_ver, vocab_ver,
                          prompt_variant, snapshot, attempt_id)")
  dbExecute(con, "
    CREATE INDEX IF NOT EXISTS annotation_attempt_run_idx
    ON annotation_attempt(run_id, status)")
}

annotation_lock_path <- function(store_db = STORE_DB) {
  Sys.getenv("ANNOT_RUN_LOCK", paste0(store_db, ".annotate.lock"))
}

acquire_annotation_lock <- function(store_db = STORE_DB) {
  path <- annotation_lock_path(store_db)
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  lock <- filelock::lock(path, timeout = 0)
  if (is.null(lock))
    stop("another annotation run already holds the store lock: ", path,
         call. = FALSE)
  lock
}

current_annotation_done <- function(con) {
  dbGetQuery(con,
    "SELECT gse FROM annotation
     WHERE status = 'ok'
       AND model=$model AND schema_ver=$sv AND vocab_ver=$vv
       AND prompt_variant=$pv AND snapshot=$snap",
    params = list(model = ANNOT_MODEL, sv = LABEL_SCHEMA_VER, vv = VOCAB_VER,
                  pv = PROMPT_VARIANT, snap = GEOMETADB_SNAPSHOT))$gse
}

start_annotation_attempt <- function(con, gse) {
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  dbWithTransaction(con, {
    # A new attempt proves that any older unfinished attempt for this same work
    # is no longer live. Do not guess at staleness from elapsed wall time.
    dbExecute(con,
      "UPDATE annotation_attempt
       SET status='stale', finished_at=$now,
           error=COALESCE(error, 'superseded by a later attempt')
       WHERE gse=$gse AND model=$model AND reasoning_effort=$effort
         AND schema_ver=$sv AND vocab_ver=$vv AND prompt_variant=$pv
         AND snapshot=$snap AND status='in_progress'",
      params = list(now = now, gse = gse, model = ANNOT_MODEL,
                    effort = ANNOT_REASONING, sv = LABEL_SCHEMA_VER, vv = VOCAB_VER,
                    pv = PROMPT_VARIANT, snap = GEOMETADB_SNAPSHOT))
    dbExecute(con,
      "INSERT INTO annotation_attempt
       (gse,run_id,model,reasoning_effort,schema_ver,vocab_ver,prompt_variant,snapshot,
        worker_pid,started_at,status)
       VALUES ($gse,$run,$model,$effort,$sv,$vv,$pv,$snap,$pid,$started,'in_progress')",
      params = list(gse = gse, run = ANNOT_RUN_ID, model = ANNOT_MODEL,
                    effort = ANNOT_REASONING, sv = LABEL_SCHEMA_VER, vv = VOCAB_VER,
                    pv = PROMPT_VARIANT, snap = GEOMETADB_SNAPSHOT,
                    pid = Sys.getpid(), started = now))
    dbGetQuery(con, "SELECT last_insert_rowid() AS id")$id[[1]]
  })
}

finish_annotation_attempt <- function(con, attempt_id, status, elapsed_s,
                                      error = NA_character_) {
  dbExecute(con,
    "UPDATE annotation_attempt
     SET finished_at=$finished, status=$status, elapsed_s=$elapsed, error=$error
     WHERE attempt_id=$id",
    params = list(
      finished = format(Sys.time(), "%Y-%m-%d %H:%M:%S"), status = status,
      elapsed = as.numeric(elapsed_s),
      error = if (is.na(error)) NA_character_ else substr(error, 1, 500),
      id = attempt_id))
  invisible(status)
}

as_scalar <- function(x, default = NA) if (is.null(x) || length(x) == 0) default else x[[1]]
as_jsonarr <- function(x) if (is.null(x) || length(x) == 0) "[]" else
  # These columns are arrays by schema, including when they contain one string.
  # auto_unbox=TRUE silently stored singleton arrays as JSON text, so consumers
  # saw two shapes for one field depending only on cardinality.
  toJSON(unlist(x, use.names = FALSE), auto_unbox = FALSE)

# Serialise one array-of-objects field. Empty stays "[]" rather than NULL so a
# json_each() facet query never has to special-case a missing array.
as_objarr <- function(x) if (is.null(x) || length(x) == 0) "[]" else
  toJSON(x, auto_unbox = TRUE, null = "null")

store_row <- function(con, gse, organism, n, parsed, raw, brief_hash,
                      status = "ok", error = NA, series_type = NA_character_) {
  arr <- function(f) parsed[[f]] %||% list()

  conds  <- arr("conditions")
  mats   <- arr("biological_materials")
  perts  <- arr("perturbations")
  mods   <- arr("data_modalities")

  # Derived scalars. Each is "the FIRST entry", which the prompt does not order by
  # importance — so these are grouping keys, not judgements about what the study is
  # mainly about. A report that needs the real answer reads the JSON.
  #
  # primary_condition prefers a type=="disease" entry over first-listed, because
  # disease is the facet the meta-analysis actually pivots on and a study that
  # lists an age state first would otherwise look disease-free.
  cond_i <- which(vapply(conds, function(e) identical(as_scalar(e$type), "disease"),
                         logical(1)))
  cond_i <- if (length(cond_i)) cond_i[1] else if (length(conds)) 1L else integer(0)

  # For material, prefer role=="assayed" — what was measured, not where it came
  # from. A blood-derived monocyte study should group under monocyte.
  mat_i <- which(vapply(mats, function(e) identical(as_scalar(e$role), "assayed"),
                        logical(1)))
  mat_i <- if (length(mat_i)) mat_i[1] else if (length(mats)) 1L else integer(0)

  cs <- parsed$curation_status

  dbExecute(con,
    "INSERT OR REPLACE INTO annotation VALUES
     ($gse,$org,$n,$series_type,$sum,
      $topics,$conds,$mats,$focal,$perts,$comps,$mods,$design,
      $cstat,$camb,
      $pcond,$pcondt,$pmat,$pmod,$res,$npert,
      $raw,$model,$sv,$pv,$snap,$bh,$st,$err,$ts,$vocabv)",
    params = list(
      gse = gse, org = organism, n = n, series_type = series_type,
      sum    = as_scalar(parsed$one_sentence_summary, NA),
      topics = as_jsonarr(parsed$biological_topics),
      conds  = as_objarr(conds),
      mats   = as_objarr(mats),
      focal  = as_objarr(arr("focal_entities")),
      perts  = as_objarr(perts),
      comps  = as_objarr(arr("comparison_dimensions")),
      mods   = as_objarr(mods),
      design = as_jsonarr(parsed$design_features),
      cstat  = as_scalar(cs$status, NA),
      camb   = as_jsonarr(cs$ambiguous_fields),
      pcond  = if (length(cond_i)) as_scalar(conds[[cond_i]]$term, NA) else NA,
      pcondt = if (length(cond_i)) as_scalar(conds[[cond_i]]$type, NA) else NA,
      pmat   = if (length(mat_i))  as_scalar(mats[[mat_i]]$term, NA)  else NA,
      pmod   = if (length(mods))   as_scalar(mods[[1]]$type, NA)       else NA,
      res    = if (length(mods))   as_scalar(mods[[1]]$resolution, NA) else NA,
      npert  = length(perts),
      raw = raw, model = ANNOT_MODEL, sv = LABEL_SCHEMA_VER, pv = PROMPT_VARIANT,
      snap = GEOMETADB_SNAPSHOT, bh = brief_hash, st = status,
      err = if (is.na(error)) NA else substr(error, 1, 500),
      ts = format(Sys.time(), "%Y-%m-%d %H:%M:%S"), vocabv = VOCAB_VER))
}

# One GSE end-to-end. Errors are recorded, not thrown, so a batch continues.
annotate_one <- function(geo_con, store_con, gse, verbose = FALSE) {
  attempt_started <- Sys.time()
  attempt_id <- start_annotation_attempt(store_con, gse)
  attempt_finished <- FALSE
  finish <- function(status, error = NA_character_) {
    finish_annotation_attempt(
      store_con, attempt_id, status,
      as.numeric(difftime(Sys.time(), attempt_started, units = "secs")), error)
    attempt_finished <<- TRUE
    status
  }
  on.exit({
    if (!attempt_finished) invisible(try(finish_annotation_attempt(
      store_con, attempt_id, "worker_error",
      as.numeric(difftime(Sys.time(), attempt_started, units = "secs")),
      "annotate_one exited before recording an outcome"), silent = TRUE))
  }, add = TRUE)

  li <- label_input(geo_con, gse)
  if (li$status == "brief_fail") {
    store_row(store_con, gse, NA, 0, list(), NA, NA, "brief_fail", li$error)
    return(finish("brief_fail", li$error))
  }
  if (li$status == "routing_fail") return(finish("routing_fail", li$error))
  parsed <- tryCatch(annotate_brief(li$brief, gse), error = function(e) e)
  if (inherits(parsed, "error")) {
    store_row(store_con, gse, li$organism, li$n_samples, list(), NA, li$brief_hash,
              "llm_fail", conditionMessage(parsed), series_type = li$series_type)
    return(finish("llm_fail", conditionMessage(parsed)))
  }
  raw <- toJSON(parsed, auto_unbox = TRUE, null = "null")
  if (verbose) cat(prettify(raw), "\n")
  store_row(store_con, gse, li$organism, li$n_samples, parsed, raw, li$brief_hash,
            series_type = li$series_type)
  finish("ok")
}

# Everything about one GSE that is decided BEFORE the model is asked: the label
# brief and the deterministic row fields stored beside the model's output. Shared by
# annotate_one() and the Batch path, so both store the same organism / n_samples /
# brief_hash / series_type for the same brief.
#   status: "ok", "brief_fail" (no brief could be built), or "routing_fail" (the GSE
#   belongs to the other prompt variant and must not be labelled by this runner).
label_input <- function(geo_con, gse) {
  # LABEL mode: no ARCHS4 involvement, no design analysis, capped sample table.
  # Curation covers every series in GEO — gating it on counts availability would
  # drop ~74% of the corpus and describe the rest by its analysable subset.
  b <- tryCatch(brief_for(geo_con, gse, mode = "label"), error = function(e) e)
  if (inherits(b, "error"))
    return(list(status = "brief_fail", error = conditionMessage(b)))
  expected_variant <- label_prompt_variant(b$samples$organism_ch1)
  if (!identical(expected_variant, PROMPT_VARIANT))
    return(list(status = "routing_fail", error = sprintf(
      "routing mismatch: %s belongs to prompt variant %s, runner is %s",
      gse, expected_variant, PROMPT_VARIANT)))
  list(
    status = "ok",
    brief = b$brief,
    brief_hash = digest::digest(b$brief, algo = "xxhash64"),
    organism = paste(unique(na.omit(b$samples$organism_ch1)), collapse = ", "),
    n_samples = nrow(b$samples),
    # A SuperSeries is a legitimate umbrella record in the search index. Label it,
    # but tag it deterministically so search/reporting can distinguish it from a
    # conventional Series. Stage 2 applies its own independent SuperSeries gate;
    # this field is never a reanalysis input.
    series_type = if (is_superseries(b$study)) "superseries" else "series")
}

# -------------------------------------------------------------------- main --

main <- function(args) {
  if (length(args) == 0) {
    cat("Usage: Rscript R/annotate_gse.R <GSE_ID> | --file <list.txt> [--limit N]\n")
    quit(save = "no")
  }
  limit <- Inf
  if ("--limit" %in% args) limit <- as.integer(args[which(args == "--limit") + 1])

  run_lock <- acquire_annotation_lock(STORE_DB)
  on.exit(filelock::unlock(run_lock), add = TRUE)

  geo_con <- open_geometadb()
  if (!dir.exists(dirname(STORE_DB))) dir.create(dirname(STORE_DB), recursive = TRUE)
  store_con <- dbConnect(SQLite(), STORE_DB)
  dbExecute(store_con, "PRAGMA journal_mode=WAL")
  init_store(store_con)
  on.exit({ dbDisconnect(geo_con); dbDisconnect(store_con) }, add = TRUE)

  if ("--file" %in% args) {
    lst <- args[which(args == "--file") + 1]
    gses <- toupper(trimws(readLines(lst)))
    gses <- gses[grepl("^GSE[0-9]+$", gses)]
    done <- current_annotation_done(store_con)
    todo <- setdiff(gses, done)
    if (length(todo) > limit) todo <- todo[seq_len(limit)]
    msg("=== annotating %d GSEs (%d already done) ===", length(todo),
        length(gses) - length(todo))
    t0 <- Sys.time()
    for (i in seq_along(todo)) {
      st <- annotate_one(geo_con, store_con, todo[i])
      el <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
      msg("  [%d/%d] %s -> %s (%.0fs elapsed)", i, length(todo), todo[i], st, el)
    }
    ok <- dbGetQuery(store_con, "SELECT COUNT(*) n FROM annotation WHERE status='ok'")$n
    msg("=== done: %d rows ok in %s ===", ok, STORE_DB)
  } else {
    annotate_one(geo_con, store_con, toupper(args[1]), verbose = TRUE)
  }
}

if (sys.nframe() == 0) main(commandArgs(trailingOnly = TRUE))
