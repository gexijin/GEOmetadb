#!/usr/bin/env Rscript

if (!exists("MATERIAL_ROUTING_VER", inherits = TRUE)) source("harmonization/materials/config.R")

MATERIAL_PROFILE_REGISTRY <- list(
  material_uberon = list(identity_context = "none", implemented = TRUE),
  material_cl = list(identity_context = "lineage", implemented = FALSE),
  material_cellosaurus = list(identity_context = "organism", implemented = FALSE),
  material_go_cc = list(identity_context = "none", implemented = FALSE),
  material_ncbi_taxonomy = list(identity_context = "organism", implemented = FALSE),
  material_po = list(identity_context = "lineage", implemented = FALSE),
  material_envo_taxonomy = list(identity_context = "organism", implemented = FALSE),
  material_complex_model = list(identity_context = "organism", implemented = FALSE),
  material_unsupported_v1 = list(identity_context = "organism", implemented = TRUE))

material_lineage_index <- local({
  cached_path <- NULL
  cached <- NULL
  function(path = MATERIAL_LINEAGE_TABLE) {
    if (!is.null(cached) && identical(path, cached_path)) return(cached)
    if (!file.exists(path))
      stop("missing frozen material lineage table: ", path,
           "; run harmonization/materials/prepare_lineage.R", call. = FALSE)
    x <- read.delim(path, stringsAsFactors = FALSE, check.names = FALSE,
                    colClasses = "character", quote = "")
    required <- c("normalized_name", "taxids", "taxid", "lineage", "match_status")
    if (!all(required %in% names(x)) || anyDuplicated(x$normalized_name))
      stop("invalid frozen material lineage table: ", path, call. = FALSE)
    cached_path <<- path
    cached <<- setNames(lapply(seq_len(nrow(x)), function(i)
      as.list(x[i, , drop = FALSE])), x$normalized_name)
    cached
  }
})

# This is a frozen, conservative lineage classifier for routing. Unknown,
# homonymous, and mixed strings remain explicit; prompt variant is never used
# as lineage evidence.
material_organism_context <- function(organism, lineage_index = material_lineage_index()) {
  raw <- sort(unique(trimws(unlist(strsplit(as.character(organism %||% ""),
    "[,;|]", perl = TRUE)))))
  raw <- raw[nzchar(raw)]
  norm <- mh_normalize(raw)
  hits <- unname(lineage_index[norm])
  lineage <- vapply(hits, function(z) if (is.null(z) ||
    !identical(z$match_status, "unique")) "unresolved" else z$lineage, character(1))
  taxids <- vapply(hits, function(z) if (is.null(z) ||
    !identical(z$match_status, "unique")) "" else z$taxid, character(1))
  list(organisms = raw, normalized = norm, lineages = sort(unique(lineage)),
       taxids = sort(unique(taxids[nzchar(taxids)])),
       resolved = length(raw) > 0L && all(lineage != "unresolved"))
}

route_material <- function(term_row) {
  type <- as.character(term_row$material_type %||% term_row$type %||% "")
  if (!type %in% MATERIAL_TYPES)
    return(list(profile = "material_unsupported_v1", reason = "unknown_material_type",
                identity_context = "organism"))
  org <- material_organism_context(term_row$organism %||% "")
  profile <- switch(type,
    biofluid = if (length(org$lineages) == 1L && org$lineages == "animal")
      "material_uberon" else "material_unsupported_v1",
    tissue_or_organ = if (length(org$lineages) == 1L && org$lineages == "animal")
      "material_uberon" else if (length(org$lineages) == 1L && org$lineages == "plant")
      "material_po" else "material_unsupported_v1",
    cell_type_or_population = "material_cl",
    cultured_primary_cells = "material_cl",
    cell_line = "material_cellosaurus",
    subcellular_fraction = "material_go_cc",
    whole_animal = "material_ncbi_taxonomy",
    whole_plant = "material_po",
    cell_culture_or_callus = "material_po",
    protoplast = if (length(org$lineages) == 1L && org$lineages == "plant")
      "material_po" else if (length(org$lineages) == 1L && org$lineages == "animal")
      "material_cl" else "material_unsupported_v1",
    organoid = "material_complex_model",
    xenograft = "material_complex_model",
    microbial_community = "material_envo_taxonomy",
    community_or_mixture = "material_envo_taxonomy",
    biofilm = "material_envo_taxonomy",
    "material_unsupported_v1")
  meta <- MATERIAL_PROFILE_REGISTRY[[profile]]
  reason <- if (profile == "material_unsupported_v1") {
    if (!org$resolved && type %in% c("biofluid", "tissue_or_organ")) "unresolved_lineage"
    else "unsupported_type_v1"
  } else if (!isTRUE(meta$implemented)) "profile_enumerated_not_implemented" else "routed"
  list(profile = profile, reason = reason, identity_context = meta$identity_context,
       organism_context = org)
}

material_mapping_key <- function(material_type, term, organism = "", route = NULL) {
  if (is.null(route)) route <- route_material(list(material_type = material_type, organism = organism))
  context <- switch(route$identity_context,
    none = list(),
    lineage = list(lineage = route$organism_context$lineages),
    organism = list(organism = route$organism_context$normalized),
    list(organism = route$organism_context$normalized))
  identity <- list(field = "biological_materials", material_type = material_type,
    normalized_term = mh_normalize(term), material_schema_ver = MATERIAL_SCHEMA_VER,
    normalization_ver = MATERIAL_NORMALIZATION_VER, routing_ver = MATERIAL_ROUTING_VER,
    resolver_profile = route$profile, semantic_context = context)
  paste0("mh_", substr(mh_sha256_text(mh_canonical_json(identity)), 1, 24))
}

material_query_key <- function(profile, normalized_query, taxon_constraint = NULL,
                               bundle_manifest_hash = NULL) {
  manifest <- material_bundle_manifest(profile)
  if (!is.null(bundle_manifest_hash)) manifest$hash <- bundle_manifest_hash
  identity <- list(profile = profile, normalized_query = mh_normalize(normalized_query),
    bundle_manifest_hash = manifest$hash,
    taxon_constraint = sort(unique(as.character(taxon_constraint %||% character()))),
    retrieval_ver = MATERIAL_RETRIEVAL_VER)
  paste0("mq_", substr(mh_sha256_text(mh_canonical_json(identity)), 1, 24))
}
