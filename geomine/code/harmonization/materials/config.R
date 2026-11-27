#!/usr/bin/env Rscript

if (!exists("mh_canonical_json", inherits = TRUE)) source("harmonization/core/common.R")

MATERIAL_SCHEMA_VER <- "material_harmonization_v1"
MATERIAL_NORMALIZATION_VER <- "material_normalization_v2_signed_markers"
MATERIAL_ROUTING_VER <- "material_routing_v2_ncbi_2026-07-01"
MATERIAL_RETRIEVAL_VER <- "material_tfidf_char3-5_word1-2_sapbert_rrf60_v6_fluid_universe"
MATERIAL_SELECTOR_PROMPT_VER <- "material_selector_v8_explicit_relation_contract"
MATERIAL_PROMOTION_POLICY_VER <- "material_exact_guard_pending_gold_v1"

MATERIAL_SELECTOR_MODEL <- "gpt-5.6-luna"
MATERIAL_SELECTOR_EFFORT <- "low"
MATERIAL_SAPBERT_MODEL <- "cambridgeltl/SapBERT-from-PubMedBERT-fulltext"
MATERIAL_SAPBERT_REVISION <- "090663c3ae57bf35ffe4d0d468a2a88d03051a4d"
MATERIAL_SAPBERT_DRIVER_VER <- "sapbert_embeddings_v2_unique_concepts"

UBERON_RELEASE <- "v2026-06-23"
UBERON_SHA256 <- "7fa4e85ce41dbccfba33996544a938315e44b536250e599fbfcc097e5e9d64bf"
UBERON_ADAPTER_VER <- "obo_graph_v5_biofluid_universe"
UBERON_URL <- paste0("https://github.com/obophenotype/uberon/releases/download/",
  UBERON_RELEASE, "/uberon-base.obo")
UBERON_BUNDLE_VER <- paste0("uberon_", UBERON_RELEASE, "_", substr(UBERON_SHA256, 1, 12),
                            "_", UBERON_ADAPTER_VER)
# UBERON places many ordinary biofluids (urine, saliva, semen, amniotic
# fluid, and follicular fluid among them) under `organism substance`, not
# under `bodily fluid`.  The structured Stage-1 material type provides the
# biofluid route; this root bounds retrieval to organism substances while
# retaining those valid targets.
UBERON_APPROVED_BIOFLUID_ROOTS <- "UBERON:0000463"
# `organism substance` is the smallest UBERON branch that retains the full
# observed fluid vocabulary, but it also contains a small number of entities
# that cannot be biofluids.  Exclusions are concept IDs (not label heuristics),
# participate in the bundle manifest, and are applied before exact matching or
# retrieval.
UBERON_EXCLUDED_BIOFLUID_CONCEPTS <- sort(c(
  "UBERON:0034874", # air in respiratory system
  "UBERON:0009757", # ambergris
  "UBERON:0010210", # blood clot
  "UBERON:0034873", # bodily gas
  "UBERON:0012113", # bolus of food
  "UBERON:0034948", # carbon dioxide in respiratory system
  "UBERON:0012114", # cud
  "UBERON:0016482", # dental plaque
  "UBERON:0034945", # excreted gas
  "UBERON:0000174", # excreta (fluid descendants remain eligible)
  "UBERON:0001988", # feces
  "UBERON:0034946", # gas excreted from digestive tract
  "UBERON:0034947", # gas in respiratory system
  "UBERON:0012112", # ingested food
  "UBERON:0010148", # mating plug
  "UBERON:0007109", # meconium
  "UBERON:0012352", # mesangial matrix
  "UBERON:0008269", # nacre
  "UBERON:0016927", # mucus cocoon
  "UBERON:0006312", # ocular refractive media (fluid descendants remain eligible)
  "UBERON:0000463", # organism substance (eligible descendants remain)
  "UBERON:0036018", # regurgitated pellet
  "UBERON:0036017", # regurgitated substance (vomit remains eligible)
  "UBERON:0012245", # silk
  "UBERON:0035784", # seminal clot
  "UBERON:0009755", # spermaceti
  "UBERON:0016484", # subgingival dental plaque
  "UBERON:0016485", # supragingival dental plaque
  "UBERON:0007108"  # vernix caseosa
))

NCBI_TAXONOMY_RELEASE <- "2026-07-01"
NCBI_TAXONOMY_SHA256 <- "7afc2d0707abd481baff334bb5c345e9fbd36f4f0d1d912d2660ac18920def05"
NCBI_TAXONOMY_URL <- paste0(
  "https://ftp.ncbi.nlm.nih.gov/pub/taxonomy/taxdump_archive/taxdmp_",
  NCBI_TAXONOMY_RELEASE, ".zip")

MATERIAL_HARMONIZATION_DB <- Sys.getenv("GEOMINE_MATERIAL_HARMONIZATION_DB",
  "data/geomine_material_harmonization.sqlite")
MATERIAL_HARMONIZATION_RESULTS <- Sys.getenv("GEOMINE_MATERIAL_HARMONIZATION_RESULTS",
  "results/harmonization/materials")
MATERIAL_HARMONIZATION_CACHE_DIR <- Sys.getenv("MATERIAL_HARMONIZATION_CACHE_DIR",
  "data/harmonization/materials/cache")
MATERIAL_LINEAGE_TABLE <- Sys.getenv("MATERIAL_LINEAGE_TABLE", file.path(
  MATERIAL_HARMONIZATION_CACHE_DIR, "ncbi_lineage_2026-07-01.tsv"))
NCBI_TAXONOMY_ZIP <- Sys.getenv("NCBI_TAXONOMY_ZIP", file.path(
  "data/harmonization/materials/taxonomy", NCBI_TAXONOMY_RELEASE,
  paste0("taxdmp_", NCBI_TAXONOMY_RELEASE, ".zip")))
MATERIAL_TERMS_JSONL <- file.path(MATERIAL_HARMONIZATION_RESULTS, "material_terms.jsonl")
MATERIAL_ERRORS_JSONL <- file.path(MATERIAL_HARMONIZATION_RESULTS, "material_export_errors.jsonl")
UBERON_OBO <- Sys.getenv("UBERON_OBO", file.path(
  "data/harmonization/materials/ontologies/uberon", UBERON_RELEASE, "uberon-base.obo"))

MATERIAL_TYPES <- c(
  "whole_animal", "tissue_or_organ", "biofluid", "cell_type_or_population",
  "cultured_primary_cells", "cell_line", "organoid", "xenograft",
  "subcellular_fraction", "molecular_system", "other", "whole_plant",
  "cell_culture_or_callus", "protoplast", "cell_culture", "biofilm", "colony",
  "spore_or_dormant_form", "microbial_community", "organism_or_tissue",
  "cell_or_culture", "community_or_mixture")

MATERIAL_PROFILE_BUNDLES <- list(
  material_uberon = UBERON_BUNDLE_VER,
  material_cl = "unprepared_cl",
  material_cellosaurus = "unprepared_cellosaurus",
  material_go_cc = "unprepared_go_cc",
  material_ncbi_taxonomy = "unprepared_ncbi_taxonomy",
  material_po = "unprepared_po",
  material_envo_taxonomy = "unprepared_envo_taxonomy",
  material_complex_model = "unprepared_component_bundle",
  material_unsupported_v1 = "none")

MATERIAL_TERMINAL_STATUSES <- c("accepted_exact", "proposed", "rejected_narrower",
  "ambiguous", "none", "unsupported", "no_candidate", "unresolvable")

material_bundle_manifest <- function(profile) {
  bundle <- MATERIAL_PROFILE_BUNDLES[[profile]] %||% "none"
  manifest <- if (identical(profile, "material_uberon")) list(
    profile = profile, release_id = UBERON_RELEASE, source_url = UBERON_URL,
    sha256 = UBERON_SHA256, bundle_ver = bundle, adapter_ver = UBERON_ADAPTER_VER,
    approved_roots = sort(UBERON_APPROVED_BIOFLUID_ROOTS),
    excluded_concepts = UBERON_EXCLUDED_BIOFLUID_CONCEPTS) else
      list(profile = profile, bundle_ver = bundle)
  list(json = mh_canonical_json(manifest), hash = mh_sha256_text(mh_canonical_json(manifest)),
       bundle_ver = bundle)
}
