#!/usr/bin/env Rscript

# label_variants.R — the NON-h/m/r Stage-1 prompt variant (1b).
#
# Sourced (local=TRUE) by annotate_gse.R AFTER SYSTEM_PROMPT_1A / ENUMS_1A are
# defined; it exposes LABEL_VARIANTS_NONHMR, a list keyed by variant id with
# $prompt and $enums, which annotate_gse.R merges into the variant registry.
#
# DESIGN (see AGENTS.md "same schema shape, mutated vocabulary"):
#   * 1a and 1b share the SHAPE. The organism-agnostic prose below is written once;
#     1b replaces the condition/material vocabulary and examples.
#   * 1b is ONE exhaustive prompt for every GSE outside the exact h/m/r population.
#     Its animal, plant, microbe, and catch-all rules are branches inside that prompt,
#     never separate work queues or provenance variants.
#   * Shared ENUMS are inherited from ENUMS_1A via modifyList, so 1b can only differ
#     on paths it explicitly overrides.
#   * The output-schema JSON block is GENERATED from each variant's enums, so the
#     prompt copy and the validator copy of every vocabulary are one source. The
#     source-time drift check in annotate_gse.R still runs over each variant as a guard.
#
# 1a is NOT rebuilt here — it stays its frozen literal in annotate_gse.R. The shared
# prose below is a faithful copy of 1a's; future 1b prose improvements land here
# and leave the completed 1a corpus untouched by design.

# ------------------------------------------------------- shared prose blocks --

.SB_INTRO <- '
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
5. Each term names ONE atomic concept. Put action, state/model context, anatomy,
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

Write exactly one natural 28-35 word sentence (25-word hard minimum; 40 maximum)
describing the deposited series. Hyphenated compounds count as one word, so aim
above the minimum. Include, when supported: purpose/question; principal modality;
directly assayed material with organism/model context; explicit principal groups
and comparator; and at most one additional major dimension.

Preferred form:

> [Assay] of [assayed material and relevant context] examined [biological
> question or purpose] by comparing [principal experimental group or condition]
> with [principal comparator] [across one additional major factor].

Purpose means why the study was done, not what it discovered. Use labels such as
method-development, reference-atlas, or longitudinal only when explicit; never
default to "mechanistic". Otherwise start with assay and material.

State a downstream biological purpose without implying that the deposited modality
measured an endpoint it did not measure. For example, ATAC-seq may examine chromatin
accessibility at translation-associated genes, but it does not itself measure
translation or protein synthesis.

- Name both known comparison sides, including the control; never replace them
  with "multiple groups". For factorial designs use forms such as "wild-type and
  knockout with and without treatment"; for time/dose name the arms then axis.
- Summarize rather than enumerate many arms. Include secondary factors only when
  their meaning and levels are clear; put suspect/opaque factors in ambiguity.
- Do not infer groups, direction, or sample assignment. For an atlas with no
  comparator, describe coverage. For a SuperSeries, describe umbrella scope and
  name a comparison only if coherent across the combined record.
- Name assayed material rather than only its source. Preserve relevant model/
  clinical context and associate organisms correctly in mixed-organism studies.
- Omit results, claims, instruments, accessions, dates, and unhelpful secondary
  detail.

Examples:

'

.SB_TOPICS <- '
### 2. biological_topics

Record up to three central biological processes, mechanisms, pathways, or
regulatory phenomena, for example `innate immune signaling`, `enhancer regulation`,
or `rna splicing`. Exclude diseases, assays, generic omics phrases, result-inferred
pathways, and incidental background. Use `[]` for descriptive/technical studies
or when no topic is clear.

A topic from paper-level summary prose belongs here only when the DEPOSITED SERIES
directly addresses it through its samples, applied manipulation, or measured modality.
Do not import a phenotype, exposure response, host outcome, or mechanism established
only by experiments elsewhere in the paper. A Series comparing a bacterial regulator
knockout with control in ordinary culture supports regulator-dependent transcription;
it does not by itself support stress resistance or host virulence topics merely because
those phenotypes appear elsewhere in the summary.

Apply a strict deposited-evidence test to every topic: point to a compared or covered
sample state, an applied perturbation or assay target, or an explicit purpose of THIS
series that supports the topic without using the reported results. A transcriptome does
not directly assay a pathway merely because differentially expressed genes were later
assigned to it, and ChIP-seq in one fixed state does not directly assay a phenotype shown
by other experiments. For example, breed RNA-seq motivated by body size supports `body
growth regulation`, but not a WNT pathway named only among the results; histone-mark
ChIP-seq after HDAC inhibition does not support virulence or morphogenesis shown elsewhere.

When summary or design prose describes several assays from the paper, attribute only
the assays represented among this GEO Series samples to the deposited series. For
example, plant RNA-seq discussed alongside root-exudate imaging and microbial-growth
measurements supports sugar-transporter transcription, not root exudation or microbial
dynamics, unless those measurements are themselves represented by deposited samples.
'

# focal_entities through curation_status — organism-agnostic, shared verbatim.
.SB_FOCAL_TO_CURATION <- '
### 5. focal_entities

Record central molecular/infectious entities not already represented as applied
perturbation targets, using schema `type`, atomic `term`, and `role`. Examples:
CTCF or H3K27ac ChIP-seq -> `assay_target`; an engineered fusion ->
`variant_or_fusion`; an infecting pathogen -> `pathogen`.

Exclude genes merely measured, used as markers, downstream/differentially
expressed, or mentioned only in conclusions. Do not duplicate a genetic
perturbation unless it also has a distinct assay role. Emit one entry per entity.
Use a recognized symbol explicitly present in the brief; never infer one from an alias.

### 6. perturbations

Record every experimentally applied biological or molecular manipulation.

Use one entry per applied agent/target, including combination components and
crossed gene-plus-treatment designs. Keep a named mixture as one only when it
is itself the intervention.

Follow schema `class` and normalized `action`. `term` is only the applied entity;
put delivery/mechanism/scope (`RNAi-mediated`, `conditional`, `agonist`) in
optional `qualifier`, never action, dose, duration, route, schedule, or comparator.
Examples: `{ "class":"genetic", "action":"knockout", "term":"a target gene" }`;
`{ "class":"chemical", "action":"treatment", "term":"an applied compound" }`;
`{ "class":"environmental", "action":"exposure", "term":"hypoxia" }`.

Exclude untreated/mock/vehicle controls, empty vectors, non-targeting or irrelevant
control constructs and agents, harvesting times, library/platform/dissociation/sorting/
pipeline/batch variables, naturally occurring state/age/sex/genotype, and prior treatment
unless experimentally applied within the study. Controls may remain dimension levels,
but they are not perturbations. Use `[]` when no biological or molecular perturbation
was applied.

Keep an induced STATE distinct from its applied CAUSE. Never emit the same normalized
term as both a condition and a perturbation. For example, condition `water deficit`
pairs with perturbation action `withdrawal`, term `water`; condition `oxidative stress`
pairs with applied `hydrogen peroxide`; and condition `nitrogen limitation` pairs with
action `withdrawal`, term `nitrogen`. If the brief names only a state and supplies no
distinct applied agent or operation, keep the state in conditions and its study axis in
comparison_dimensions rather than inventing a duplicate perturbation.

### 7. comparison_dimensions

Record major study-level dimensions using schema `type` and optional `levels`;
never assign values to samples or infer a reference. Include levels only when
explicit, concise, and reasonably complete. Omit them when unclear, continuous/
too numerous, atlas-scale, or misleadingly incomplete; `{ "type":"cell_type" }`
is valid. Do not imply full crossing.

Exclude technical variables unless the study evaluates them; then use `other`
with concise levels. Examples include condition `[control, stressed]`, genotype
`[wild type, mutant]`, or time `[0, 6, 24 hours]`.

`dose` is reserved for the amount or concentration of an APPLIED biological,
chemical, dietary, or environmental perturbation. Nucleic-acid input mass, library
concentration, sequencing depth, cell loading, read depth, and other assay/protocol
quantities are technical dimensions and must use `other`, even when their values
are expressed in pg, ng, molarity, or cell number.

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
'

# --------------------------------------------------------- prompt assembly --

.pipe <- function(x) paste(x, collapse = "|")

# The "## Output schema" JSON block, generated from a variant's enums so the prompt
# copy and the validator copy are one source. Shared paths take ENUMS_1A's values
# (inherited via modifyList when the variant's enums are built), variant paths take
# the override.
build_output_schema <- function(e) paste0(
'```json
{
  "one_sentence_summary": "string",

  "biological_topics": ["string"],

  "conditions": [
    {
      "type": "', .pipe(e[["conditions.type"]]), '",
      "term": "string",
      "context": "', .pipe(e[["conditions.context"]]), '"
    }
  ],

  "biological_materials": [
    {
      "role": "', .pipe(e[["biological_materials.role"]]), '",
      "type": "', .pipe(e[["biological_materials.type"]]), '",
      "term": "string"
    }
  ],

  "focal_entities": [
    {
      "type": "', .pipe(e[["focal_entities.type"]]), '",
      "term": "string",
      "role": "', .pipe(e[["focal_entities.role"]]), '"
    }
  ],

  "perturbations": [
    {
      "class": "', .pipe(e[["perturbations.class"]]), '",
      "action": "', .pipe(e[["perturbations.action"]]), '",
      "term": "string",
      "qualifier": "optional string"
    }
  ],

  "comparison_dimensions": [
    {
      "type": "', .pipe(e[["comparison_dimensions.type"]]), '",
      "levels": ["string"]
    }
  ],

  "data_modalities": [
    {
      "type": "', .pipe(e[["data_modalities.type"]]), '",
      "method": "string",
      "resolution": "', .pipe(e[["data_modalities.resolution"]]), '"
    }
  ],

  "design_features": ["', .pipe(e[["design_features"]]), '"],

  "curation_status": {
    "status": "', .pipe(e[["curation_status.status"]]), '",
    "ambiguous_fields": ["string"]
  }
}
```')

# Assemble one variant's full SYSTEM_PROMPT from its spec + the shared skeleton.
build_label_prompt <- function(spec) paste0(
  "\nYou CURATE ", spec$opening, "\n",
  .SB_INTRO,
  spec$summary_examples,
  .SB_TOPICS,
  spec$conditions_section,
  spec$materials_section,
  .SB_FOCAL_TO_CURATION,
  "\n## Output schema\n\n",
  build_output_schema(spec$enums),
  "\n\n## Final validation\n\nBefore returning the JSON, verify that:\n\n",
  spec$final_validation,
  "\n")

# ==================================================================== 1b ====
# ANIMALIA (non-h/m/r animals): fly, worm, fish, frog, bird, livestock, companion
# animal, non-human primate. Near-copy of 1a — the condition TYPES are unchanged
# (they describe any animal); only `context` drops the human-specific value, and the
# examples move to non-mammalian models.

.enums_animal <- modifyList(ENUMS_1A, list(
  # context: no `human`; the state is spontaneous, an induced/engineered model, or in vitro.
  "conditions.context" = c("spontaneous_animal", "animal_model", "in_vitro_model",
                           "not_applicable", "unclear")))

.summary_examples_animal <- '> Bulk RNA-seq of zebrafish caudal fin tissue examined regeneration dynamics by
> comparing regenerating fins with intact fins across 1, 2, and 4 days post-amputation.

> This reference-atlas study used single-cell RNA-seq to profile cell populations
> across Drosophila embryonic development without a single comparator.

'

.conditions_animal <- '
### 3. conditions

Record named non-baseline biological states central to the study. Each entry has
`type`, atomic `term`, and representation `context` as specified in the output
schema. Type boundaries:

- `disease`: named disease/disorder/syndrome or a modeled disease, including
  infectious disease (a tumor, avian influenza infection).
- `injury`: damage from physical, surgical, or traumatic injury (fin amputation,
  optic-nerve crush, wounding).
- `physiological_state`: other biological state (tissue regeneration, cellular
  senescence, diapause, hibernation, molting).
- `developmental_or_age_state`: embryonic/larval/pupal stage, metamorphosis,
  maturation, or aging.
- `treatment_response`: sensitivity, resistance, responder status, or outcome
  explicitly relative to a treatment.
- `phenotype`: discrete observed trait that is not disease or treatment response
  (a color morph, a behavioral phenotype).

Do not use `phenotype` as a fallback for a named disease. When the metadata do
not establish which category applies, omit the unsupported condition and record
`conditions` in `curation_status.ambiguous_fields` rather than guessing.

`context` distinguishes a spontaneous/naturally-occurring animal state, an
engineered or experimentally-induced animal model, and an in-vitro model (a cell
line or organoid); use `not_applicable` or `unclear` only as defined in the schema.
Example: a spontaneously arising tumor is `spontaneous_animal`, one driven by an
engineered oncogene is `animal_model`, and disease modeled in a derived cell line
is `in_vitro_model`.

Do not record baseline healthy/normal/untreated/vehicle/wild-type/sham controls as
conditions. A state may also be a perturbation when experimentally induced: here
record WHAT STATE; perturbations records WHAT WAS APPLIED.

The term contains no tissue, organism, model, treatment, or molecular variant.
Preserve supported subtypes.
'

# biological_materials: identical to 1a — every animal material type applies to a
# fly, fish, or livestock study just as to a mouse one. Verbatim from SYSTEM_PROMPT_1A.
.materials_animal <- '
### 4. biological_materials

Record the biologically informative specimen, cell population, model, compartment,
or experimental system using `role`, `type`, and atomic `term` from the schema.

Routine total RNA, genomic DNA, cDNA, amplified RNA, and extracted chromatin are
assay inputs, NOT materials. Record the originating biological specimen. Use
`molecular_system` only when a purified/synthetic/reconstituted acellular system
is itself under study.

Type boundaries:

- `whole_animal`: intact animal; `tissue_or_organ`: anatomy, solid specimen/tumor,
  or biopsy; `biofluid`: blood/plasma/serum/hemolymph/CSF/urine or other body fluid.
- `cell_type_or_population`: fresh/uncultured cells or culture status unstated.
- `cultured_primary_cells`: explicitly cultured cells not stated to be an
  established, immortalized, or transformed line; includes donor-derived and
  ex-vivo differentiated cultures.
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
even if the assayed term repeats it. Split origins embedded in cell names too.
Never invent a source.

Examples—blood-derived cells:

```json
[
  {"role":"source","type":"biofluid","term":"peripheral blood"},
  {"role":"assayed","type":"cell_type_or_population","term":"monocyte"}
]
```

Whole-animal profiling:

```json
[
  {"role":"assayed","type":"whole_animal","term":"whole adult fly"}
]
```

Split compound material such as `head kidney macrophage` into source
`head kidney` and assayed `macrophage`. Remove treatment, infection, genotype,
disease, and model qualifiers represented elsewhere, but retain markers defining a
population. For broad atlases use a supported collective term rather than inventing
or enumerating hundreds of members.
'

# final_validation: verbatim from 1a — the material-routing rule still applies to animals.
.final_validation_animal <- '1. JSON contains only schema fields and exact enum values; unsupported facts are
   omitted.
2. Each applied perturbing entity has an entry and no technical method does.
3. Diseases are in conditions, not only topics; focal entities exclude downstream/
   differentially expressed genes.
4. Comparison dimensions never assign samples; every known modality has an entry.
5. Materials exclude routine RNA/DNA/cDNA/chromatin inputs and qualifiers stored
   elsewhere; supported distinct source and assayed material are both present.
6. Explicitly cultured cells are `cultured_primary_cells`, unless established/
   immortalized/transformed `cell_line`; never `cell_type_or_population` or `other`.'

.spec_animal <- list(
  opening = "one GEO functional-genomics study of a non-human, non-mouse, non-rat ANIMAL (for example a fruit fly, nematode, zebrafish or other fish, frog, bird, livestock or companion animal, or non-human primate).",
  summary_examples = .summary_examples_animal,
  conditions_section = .conditions_animal,
  materials_section = .materials_animal,
  final_validation = .final_validation_animal,
  enums = .enums_animal)

# =========================================================== plant branch ====
# VIRIDIPLANTAE (land plants, mosses, green algae). New condition vocabulary: the
# stresses and states that structure plant biology, which the animal disease vocab
# cannot describe.

.enums_plant <- modifyList(ENUMS_1A, list(
  "conditions.type" = c("abiotic_stress", "biotic_stress",
                        "developmental_or_age_state", "physiological_state",
                        "nutrient_status", "trait"),
  "conditions.context" = c("spontaneous", "experimentally_induced", "in_vitro_model",
                           "not_applicable", "unclear"),
  "biological_materials.type" = c("whole_plant", "tissue_or_organ",
                                  "cell_culture_or_callus", "protoplast",
                                  "subcellular_fraction", "molecular_system", "other")))

.spec_plant <- list(
  opening = "one GEO functional-genomics study of a PLANT or green alga (for example Arabidopsis, rice, maize, soybean, wheat, or another land plant, moss, or green alga).",
  summary_examples = '> Bulk RNA-seq of Arabidopsis rosette leaves examined the drought response by comparing
> well-watered plants with plants under a controlled water-withholding treatment.

> This reference-atlas study used single-cell RNA-seq to profile cell types across the
> maize root without a single comparator.

',
  conditions_section = '
### 3. conditions

Record named non-baseline biological states central to the study. Each entry has
`type`, atomic `term`, and representation `context`. Type boundaries:

- `abiotic_stress`: a non-living environmental stress — drought, heat, cold/chilling,
  salinity, flooding/submergence/hypoxia, high or low light, UV, oxidative, or
  heavy-metal/toxicity stress.
- `biotic_stress`: a living-agent challenge — infection by a pathogen (fungal,
  bacterial, viral, oomycete, or nematode), herbivory/insect attack, or a named
  plant disease.
- `developmental_or_age_state`: germination, the vegetative-to-reproductive
  transition, flowering, fruit ripening, seed maturation, senescence, or dormancy.
- `physiological_state`: another whole-plant state not driven by stress or
  development — circadian/diurnal state, photoperiod response, or water/turgor status.
- `nutrient_status`: a nutritional state such as nitrogen, phosphate, potassium, or
  iron deficiency or sufficiency (the STATE; an applied nutrient is a perturbation).
- `trait`: a heritable phenotypic characteristic under study — yield, grain/fruit
  quality, disease resistance, plant architecture, or flowering time as a trait.

When the metadata do not establish which category applies, omit the unsupported
condition and record `conditions` in `curation_status.ambiguous_fields`.

`context` distinguishes a spontaneous/naturally-occurring state, an
experimentally-induced state (a stress or condition imposed by the investigators),
and an in-vitro model (a cell-suspension, callus, or protoplast system); use
`not_applicable` or `unclear` only as defined. Example: drought in a field accession
is `spontaneous`, a controlled water-withholding treatment is `experimentally_induced`,
and a stress applied to a cell-suspension culture is `in_vitro_model`.

Do not record baseline well-watered/untreated/mock/wild-type controls as conditions. A
state may also be a perturbation when experimentally imposed: here record WHAT STATE;
perturbations records WHAT WAS APPLIED.

The term contains no tissue, organism, cultivar, treatment, or molecular variant.
Preserve supported subtypes.
',
  materials_section = '
### 4. biological_materials

Record the biologically informative specimen, organ, cell population, or system using
`role`, `type`, and atomic `term`.

Routine total RNA, genomic DNA, cDNA, amplified RNA, and extracted chromatin are assay
inputs, NOT materials. Record the originating biological specimen.

Type boundaries:

- `whole_plant`: an intact plant or whole seedling.
- `tissue_or_organ`: a plant organ or tissue — leaf, root, stem, shoot apex, flower,
  anther/pollen, seed, grain, fruit, tuber, or a defined tissue (mesophyll, phloem,
  meristem).
- `cell_culture_or_callus`: dedifferentiated callus or a cell-suspension culture.
- `protoplast`: enzymatically isolated protoplasts.
- `subcellular_fraction`: isolated nucleus, chloroplast, mitochondrion, or another
  compartment—not routine extracted RNA/DNA/chromatin alone.
- `molecular_system`: a purified/synthetic/reconstituted acellular system itself under study.
- `other`: only when no specific type fits.

`source` is material from which a more specific assayed material was obtained; `assayed`
is the most informative material directly profiled. When the brief states a whole-organ
source for an isolated cell type or fraction, record that source. Never invent a source.
Remove treatment, stress, genotype, and cultivar qualifiers represented elsewhere.

Examples—leaf mesophyll protoplasts:

```json
[
  {"role":"source","type":"tissue_or_organ","term":"leaf"},
  {"role":"assayed","type":"protoplast","term":"mesophyll protoplast"}
]
```

Whole-seedling profiling:

```json
[
  {"role":"assayed","type":"whole_plant","term":"whole seedling"}
]
```
',
  final_validation = '1. JSON contains only schema fields and exact enum values; unsupported facts are
   omitted.
2. Each applied perturbing entity has an entry and no technical method does.
3. Named plant diseases and pathogen challenges are conditions (biotic_stress), not
   only topics; focal entities exclude downstream/differentially expressed genes.
4. Comparison dimensions never assign samples; every known modality has an entry.
5. Materials exclude routine RNA/DNA/cDNA/chromatin inputs; supported distinct source
   and assayed material are both present.
6. An imposed stress or nutrient regime is a perturbation; the resulting plant STATE is
   the condition — do not record the same fact in both.',
  enums = .enums_plant)

# ========================================================= microbe branch ====
# MICROBE — fungi + bacteria + archaea + protist/parasite, one variant (KINGDOM_POP
# collapses them). Vocabulary centers on growth state, stress, life cycle, and host
# interaction, which describe a yeast, an E. coli, and a Plasmodium alike.

.enums_microbe <- modifyList(ENUMS_1A, list(
  "conditions.type" = c("growth_or_physiological_state", "stress_response",
                        "life_cycle_state", "host_interaction", "treatment_response",
                        "trait"),
  "conditions.context" = c("in_culture", "in_host", "environmental",
                           "not_applicable", "unclear"),
  "biological_materials.type" = c("cell_culture", "biofilm", "colony",
                                  "spore_or_dormant_form", "microbial_community",
                                  "subcellular_fraction", "molecular_system", "other")))

.spec_microbe <- list(
  opening = "one GEO functional-genomics study of a MICROORGANISM — a fungus (including yeast), bacterium, archaeon, or protist/parasite (for example Saccharomyces, Escherichia coli, Aspergillus, or Plasmodium).",
  summary_examples = '> Bulk RNA-seq of Saccharomyces cerevisiae cells examined the oxidative-stress response
> by comparing untreated cultures with cultures exposed to hydrogen peroxide.

> This study used RNA-seq to profile Plasmodium falciparum expression across
> intraerythrocytic life-cycle stages without a single comparator.

',
  conditions_section = '
### 3. conditions

Record named non-baseline biological states central to the study. Each entry has
`type`, atomic `term`, and representation `context`. Type boundaries:

- `growth_or_physiological_state`: growth phase (exponential/log, stationary),
  starvation, quiescence/dormancy, or a defined metabolic/nutritional state (a carbon
  or nitrogen source state).
- `stress_response`: a state induced by stress — heat/cold, oxidative, osmotic/salt,
  acid or alkaline pH, nutrient, DNA-damage, cell-envelope, or antimicrobial stress.
- `life_cycle_state`: a developmental or life-cycle stage — sporulation, germination,
  a morphological switch (yeast-to-hypha), or a parasite stage (ring, trophozoite,
  schizont, gametocyte, cyst).
- `host_interaction`: a host-associated state — virulence/pathogenicity, colonization
  or infection of a host, or a symbiotic/commensal association.
- `treatment_response`: sensitivity, resistance, tolerance, or persistence explicitly
  relative to an antimicrobial or other treatment.
- `trait`: a heritable strain characteristic under study (a resistance trait, a
  metabolic capability).

When the metadata do not establish which category applies, omit the unsupported
condition and record `conditions` in `curation_status.ambiguous_fields`.

`context` distinguishes an organism studied in laboratory culture (`in_culture`),
within or in association with a host (`in_host`), or sampled from a natural environment
(`environmental`); use `not_applicable` or `unclear` only as defined. Example: log-phase
cells in broth are `in_culture`, a pathogen recovered from infected tissue is `in_host`,
and cells from a soil or marine sample are `environmental`.

Do not record baseline untreated/reference/wild-type controls as conditions. A state may
also be a perturbation when experimentally imposed: here record WHAT STATE; perturbations
records WHAT WAS APPLIED.

A routine invariant culture phase is preparation context, not a condition. Do not emit
log, mid-log, early-log, exponential, or stationary phase merely because every sample was
harvested there. Include a growth phase only when phases are compared or the phase itself
is an explicit biological focus. Thus RNAPII-depletion ChIP-seq performed uniformly in
log-phase yeast has no growth-phase condition, whereas a log-versus-stationary comparison
records both states.

The term contains no strain, medium, treatment, or molecular variant. Preserve supported
subtypes.
',
  materials_section = '
### 4. biological_materials

Record the biologically informative material or system using `role`, `type`, and atomic
`term`.

Routine total RNA, genomic DNA, cDNA, amplified RNA, and extracted chromatin are assay
inputs, NOT materials. Record the originating biological material.

Type boundaries:

- `cell_culture`: planktonic/suspension or plate-grown cells of a single organism (the
  default for a laboratory culture).
- `biofilm`: cells in a biofilm or other structured aggregate.
- `colony`: cells sampled from a solid-medium colony where that is the studied form.
- `spore_or_dormant_form`: spores, cysts, or another dormant/resting form.
- `microbial_community`: a consortium, co-culture, or environmental/host microbiome community.
- `subcellular_fraction`: an isolated ribosome, membrane, or another compartment—not
  routine extracted RNA/DNA/chromatin alone.
- `molecular_system`: a purified/synthetic/reconstituted acellular system itself under study.
- `other`: only when no specific type fits.

`source` is material from which a more specific assayed material was obtained; `assayed`
is the most informative material directly profiled. When cells are recovered from a host
or environment, record that source. Never invent a source. Remove strain, medium,
treatment, and genotype qualifiers represented elsewhere.

Examples—biofilm cells:

```json
[
  {"role":"assayed","type":"biofilm","term":"biofilm"}
]
```

Environmental community sample:

```json
[
  {"role":"assayed","type":"microbial_community","term":"gut microbial community"}
]
```
',
  final_validation = '1. JSON contains only schema fields and exact enum values; unsupported facts are
   omitted.
2. Each applied perturbing entity has an entry and no technical method does.
3. Virulence, infection, and resistance STATES are conditions, not only topics; focal
   entities exclude downstream/differentially expressed genes.
4. Comparison dimensions never assign samples; every known modality has an entry.
5. Materials exclude routine RNA/DNA/cDNA/chromatin inputs; supported distinct source
   and assayed material are both present.
6. An imposed stress, medium, or antimicrobial is a perturbation; the resulting cellular
   STATE is the condition — do not record the same fact in both.',
  enums = .enums_microbe)

# ================================================================= other ====
# CATCH-ALL — synthetic constructs, environmental/mixed samples, no-organism series,
# and organisms outside the three groupings. Deliberately generic; empty `conditions`
# is expected and correct for the many reagent/technical series here.

.enums_other <- modifyList(ENUMS_1A, list(
  "conditions.type" = c("biological_state", "stress_or_perturbation",
                        "developmental_state", "phenotype", "trait"),
  "conditions.context" = c("natural", "experimentally_induced", "in_vitro_model",
                           "not_applicable", "unclear"),
  "biological_materials.type" = c("organism_or_tissue", "cell_or_culture",
                                  "community_or_mixture", "subcellular_fraction",
                                  "molecular_system", "other")))

.spec_other <- list(
  opening = "one GEO functional-genomics study whose organism is a synthetic construct, an environmental or mixed sample, or an organism outside the animal, plant, and microbe groupings (or whose organism is not stated). Describe whatever biology the brief supports; when the material is a construct, library, or reagent system rather than an organism, say so plainly.",
  summary_examples = '> This study used high-throughput sequencing to characterize a synthetic construct
> library rather than an organism, profiling designed elements across variants.

> Bulk RNA-seq profiled a mixed environmental community sample without a single comparator.

',
  conditions_section = '
### 3. conditions

Record named non-baseline biological states central to the study, when any apply. Each
entry has `type`, atomic `term`, and representation `context`. This population is
heterogeneous, so the types are broad:

- `biological_state`: any named non-baseline physiological, metabolic, or cellular state.
- `stress_or_perturbation`: a stress or challenge state (environmental, chemical, or biotic).
- `developmental_state`: a developmental, life-cycle, or age state.
- `phenotype`: a discrete observed trait that is not a disease or treatment response.
- `trait`: a heritable characteristic under study.

Many series in this population (synthetic constructs, reagent systems, technical or
reference data) have NO applicable condition; use `[]` freely rather than forcing one.
When the metadata do not establish which category applies, omit it and record
`conditions` in `curation_status.ambiguous_fields`.

`context` distinguishes a naturally-occurring state, an experimentally-induced one, and
an in-vitro model; use `not_applicable` or `unclear` as defined. Do not record
baseline/control states as conditions.

The term contains no tissue, organism, treatment, or molecular variant.
',
  materials_section = '
### 4. biological_materials

Record the biologically informative material or system using `role`, `type`, and atomic
`term`. Routine total RNA, genomic DNA, cDNA, and extracted chromatin are assay inputs,
NOT materials.

Type boundaries:

- `organism_or_tissue`: a whole organism, tissue, or organ.
- `cell_or_culture`: cells, a cell line, or a culture of a single organism.
- `community_or_mixture`: a mixed/community sample, co-culture, or pooled multi-organism
  material.
- `subcellular_fraction`: an isolated cellular compartment—not routine extracted
  RNA/DNA/chromatin.
- `molecular_system`: a purified/synthetic/reconstituted acellular system (including a
  synthetic construct, library, or reagent system) itself under study.
- `other`: only when no specific type fits.

`source` is material from which a more specific assayed material was obtained; `assayed`
is the most informative material directly profiled. Never invent a source.

Example—a synthetic reporter library:

```json
[
  {"role":"assayed","type":"molecular_system","term":"synthetic reporter construct library"}
]
```
',
  final_validation = '1. JSON contains only schema fields and exact enum values; unsupported facts are
   omitted.
2. Each applied perturbing entity has an entry and no technical method does.
3. States are in conditions, not only topics; focal entities exclude downstream/
   differentially expressed genes.
4. Comparison dimensions never assign samples; every known modality has an entry.
5. Materials exclude routine RNA/DNA/cDNA/chromatin inputs; a synthetic construct or
   reagent system is `molecular_system`.
6. When no biological condition applies (a construct, reagent, or purely technical
   series), use `[]` rather than inventing one.',
  enums = .enums_other)

# --------------------------------------------------------- unified 1b prompt --
#
# The detailed specs above are branches, not independently runnable variants. A
# single enum is their union, and the prompt tells the model to choose the branch
# supported by the brief. This preserves the 62,741-row 1b population as one
# resumable unit while giving plants and microbes a vocabulary that can describe
# them instead of forcing the animal disease ontology onto them.

.union_enum <- function(...) unique(unlist(list(...), use.names = FALSE))
.enums_1b <- modifyList(ENUMS_1A, list(
  "conditions.type" = .union_enum(
    .enums_animal[["conditions.type"]], .enums_plant[["conditions.type"]],
    .enums_microbe[["conditions.type"]], .enums_other[["conditions.type"]]),
  "conditions.context" = .union_enum(
    .enums_animal[["conditions.context"]], .enums_plant[["conditions.context"]],
    .enums_microbe[["conditions.context"]], .enums_other[["conditions.context"]]),
  "biological_materials.type" = .union_enum(
    .enums_animal[["biological_materials.type"]],
    .enums_plant[["biological_materials.type"]],
    .enums_microbe[["biological_materials.type"]],
    .enums_other[["biological_materials.type"]])))

.without_section_heading <- function(x, number, name) {
  sub(sprintf("^\\n### %s\\. %s\\n+", number, name), "", x)
}

.conditions_1b <- paste0(
  "\n### 3. conditions\n\n",
  "First identify the biological kind supported by the brief, then use ONLY its ",
  "branch below. A mixed host-pathogen study normally uses the host branch for the ",
  "host state and records the pathogen in focal_entities; do not force every ",
  "available enum into one study. If the organism is unclear, omit conditions ",
  "rather than guessing a branch.\n\n",
  "#### Non-h/m/r animals\n\n",
  .without_section_heading(.conditions_animal, 3, "conditions"), "\n",
  "#### Plants and green algae\n\n",
  .without_section_heading(.spec_plant$conditions_section, 3, "conditions"), "\n",
  "#### Fungi, bacteria, archaea, and protists\n\n",
  .without_section_heading(.spec_microbe$conditions_section, 3, "conditions"), "\n",
  "#### Synthetic, environmental, mixed, unknown, or otherwise unplaced records\n\n",
  .without_section_heading(.spec_other$conditions_section, 3, "conditions"))

.materials_1b <- paste0(
  "\n### 4. biological_materials\n\n",
  "Use the material branch matching the organism or system explicitly supported ",
  "by the brief. In mixed-organism work, associate each source and assayed material ",
  "with the correct organism in the open term.\n\n",
  "#### Non-h/m/r animals\n\n",
  .without_section_heading(.materials_animal, 4, "biological_materials"), "\n",
  "#### Plants and green algae\n\n",
  .without_section_heading(.spec_plant$materials_section, 4, "biological_materials"), "\n",
  "#### Fungi, bacteria, archaea, and protists\n\n",
  .without_section_heading(.spec_microbe$materials_section, 4, "biological_materials"), "\n",
  "#### Synthetic, environmental, mixed, unknown, or otherwise unplaced records\n\n",
  .without_section_heading(.spec_other$materials_section, 4, "biological_materials"))

.spec_1b <- list(
  opening = paste(
    "one GEO functional-genomics study with NO sample whose organism is exactly",
    "Homo sapiens, Mus musculus, or Rattus norvegicus. The series may involve",
    "another animal, a plant, a fungus, a bacterium, an archaeon, a protist, a",
    "synthetic or environmental system, mixed material, an unplaced organism, or",
    "no joinable sample record."),
  summary_examples = paste0(
    .summary_examples_animal,
    .spec_plant$summary_examples,
    .spec_microbe$summary_examples,
    .spec_other$summary_examples),
  conditions_section = .conditions_1b,
  materials_section = .materials_1b,
  final_validation = paste0(
    "1. JSON contains only schema fields and exact enum values; unsupported facts ",
    "are omitted.\n",
    "2. Condition and material types come from the organism branch supported by ",
    "the brief; branches are never guessed from an unfamiliar name.\n",
    "3. Each applied perturbing entity has an entry and no technical method does.\n",
    "4. Comparison dimensions never assign samples; every known modality has an entry.\n",
    "5. Materials exclude routine RNA/DNA/cDNA/chromatin inputs and keep supported ",
    "source and assayed material distinct.\n",
    "6. A sample-less, synthetic, reagent, or purely technical record uses empty ",
    "arrays where biology is unsupported rather than inventing an organism or state.\n",
    "7. No focal_entities entry duplicates a perturbation target unless the brief ",
    "explicitly gives it a distinct assay_target, variant_or_fusion, or pathogen role.\n",
    "8. A technical input quantity is comparison type other, never dose; and the ",
    "summary never implies that a modality measured an unmeasured downstream endpoint.\n",
    "9. Count whitespace-separated summary words before replying: aim for 28 to 35 ",
    "and never use fewer than 25 or more than 40; a hyphenated compound counts as ",
    "one word. Use purpose verbs rather than identified/revealed/found/demonstrated ",
    "result claims.\n",
    "10. No condition term duplicates a perturbation term: conditions name states; ",
    "perturbations name their explicitly supported applied causes.\n",
    "11. Every topic passes the deposited-evidence test; results and assays present ",
    "only elsewhere in the paper contribute no topics."),
  enums = .enums_1b)

# Exactly one non-h/m/r provenance variant. Keep this registry aligned with the
# two-value VARIANT_VOCAB_VER in annotate_gse.R.
LABEL_VARIANTS_NONHMR <- list(
  "1b" = list(prompt = build_label_prompt(.spec_1b), enums = .enums_1b))
