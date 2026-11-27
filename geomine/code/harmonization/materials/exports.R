#!/usr/bin/env Rscript

if (!exists("MATERIAL_HARMONIZATION_RESULTS", inherits = TRUE)) source("harmonization/materials/config.R")
if (!exists("open_material_store", inherits = TRUE)) source("harmonization/core/store.R")
if (!exists("route_material", inherits = TRUE)) source("harmonization/materials/routing.R")

material_route_cached <- local({
  cache <- new.env(hash = TRUE, parent = emptyenv())
  function(type, organism) {
    key <- mh_sha256_text(paste(type, as.character(organism %||% ""), sep = "\r"))
    if (!exists(key, envir = cache, inherits = FALSE))
      assign(key, route_material(list(material_type = type, organism = organism)), envir = cache)
    get(key, envir = cache, inherits = FALSE)
  }
})

material_mapping_export_frame <- function(con) {
  x <- dbGetQuery(con, "SELECT t.mapping_key,t.field,t.material_type,t.resolver_profile,
      t.route_reason,t.normalized_term,t.semantic_context_json,t.surface_forms_json,
      t.role_counts_json,t.mention_count,t.contexts_json,t.input_hash,
      COALESCE(m.status,'unmapped') status,m.outcome,m.operator,m.confidence,
      m.represented_role,m.selected_json,m.alternatives_json,m.qualifier_coverage_json,
      m.exactness_check,m.relation_summary,COALESCE(m.indexable,0) indexable,m.error,
      m.model,m.reasoning_effort,m.bundle_manifest_hash,m.retrieval_ver,
      m.selector_prompt_ver,m.candidate_hash,m.run_id,m.mapped_at,
      m.material_schema_ver mapping_material_schema_ver,
      m.normalization_ver mapping_normalization_ver,
      m.routing_ver mapping_routing_ver,m.term_input_hash mapping_term_input_hash
    FROM material_term t LEFT JOIN material_mapping m USING(mapping_key)
    WHERE t.active=1
    ORDER BY t.mapping_key")
  concepts <- dbGetQuery(con, "SELECT bundle_ver,concept_id,preferred_label FROM ontology_concept")
  label <- setNames(concepts$preferred_label, paste(concepts$bundle_ver, concepts$concept_id))
  components <- dbGetQuery(con, "SELECT * FROM mapping_component ORDER BY mapping_key,component_index")
  components_by_key <- split(components, components$mapping_key)
  current_candidates <- dbGetQuery(con, "SELECT DISTINCT tq.mapping_key,c.candidate_hash
    FROM material_term_query tq JOIN candidate c USING(query_key)
    JOIN retrieval_query q USING(query_key)
    WHERE c.retrieval_ver=? AND q.bundle_manifest_hash=?",
    params = list(MATERIAL_RETRIEVAL_VER,
      material_bundle_manifest('material_uberon')$hash))
  candidate_pairs <- paste(current_candidates$mapping_key, current_candidates$candidate_hash,
                           sep = "\r")
  keys_with_candidates <- unique(current_candidates$mapping_key)
  x$mapping_current <- vapply(seq_len(nrow(x)), function(i) {
    status <- x$status[[i]]
    if (identical(status, "unmapped") || is.na(x$mapping_term_input_hash[[i]])) return(FALSE)
    manifest <- material_bundle_manifest(x$resolver_profile[[i]])
    base <- identical(x$mapping_material_schema_ver[[i]], MATERIAL_SCHEMA_VER) &&
      identical(x$mapping_normalization_ver[[i]], MATERIAL_NORMALIZATION_VER) &&
      identical(x$mapping_routing_ver[[i]], MATERIAL_ROUTING_VER) &&
      identical(x$mapping_term_input_hash[[i]], x$input_hash[[i]]) &&
      identical(x$bundle_manifest_hash[[i]], manifest$hash) &&
      identical(x$retrieval_ver[[i]], MATERIAL_RETRIEVAL_VER)
    if (!base) return(FALSE)
    if (identical(status, "accepted_exact")) return(startsWith(x$candidate_hash[[i]], "exact:"))
    if (identical(status, "no_candidate")) return(
      identical(x$candidate_hash[[i]], "no_candidate") &&
        !x$mapping_key[[i]] %in% keys_with_candidates)
    if (identical(status, "unsupported")) return(
      identical(x$candidate_hash[[i]], "unsupported_profile"))
    if (!status %in% c("proposed", "rejected_narrower", "ambiguous", "none")) return(FALSE)
    identical(x$selector_prompt_ver[[i]], MATERIAL_SELECTOR_PROMPT_VER) &&
      identical(x$model[[i]], MATERIAL_SELECTOR_MODEL) &&
      identical(x$reasoning_effort[[i]], MATERIAL_SELECTOR_EFFORT) &&
      paste(x$mapping_key[[i]], x$candidate_hash[[i]], sep = "\r") %in% candidate_pairs
  }, logical(1))
  stale <- x$status != "unmapped" & !x$mapping_current
  x$status[stale] <- "stale"
  x$indexable[!x$mapping_current] <- 0L
  x$selected_concepts_json <- vapply(seq_len(nrow(x)), function(i) {
    key <- x$mapping_key[[i]]
    z <- components_by_key[[key]]
    if (is.null(z) || !nrow(z) || !x$mapping_current[[i]]) return("[]")
    mh_canonical_json(lapply(seq_len(nrow(z)), function(i) list(id = z$concept_id[[i]],
      bundle_ver = z$bundle_ver[[i]], label = label[[paste(z$bundle_ver[[i]], z$concept_id[[i]])]] %||% NA_character_,
      relation = z$relation[[i]])))
  }, character(1))
  x$strict_group_key <- vapply(seq_len(nrow(x)), function(i) {
    if (!x$mapping_current[[i]] || x$indexable[[i]] != 1L) return(NA_character_)
    z <- components_by_key[[x$mapping_key[[i]]]]
    if (is.null(z) || !nrow(z)) return(NA_character_)
    ids <- sort(paste(z$bundle_ver, z$concept_id, sep = "@"))
    if (length(ids) == 1L) ids else paste(x$operator[[i]], paste(ids, collapse = "+"), sep = ":")
  }, character(1))
  x$selected_json <- NULL
  x
}

material_annotation_json <- function(row, lookup) {
  gse <- as.character(row$gse %||% "<unknown GSE>")
  mats <- tryCatch(fromJSON(row$materials_json, simplifyVector = FALSE), error = function(e)
    stop(gse, " has invalid materials_json: ", conditionMessage(e), call. = FALSE))
  if (!is.list(mats) || (!is.null(names(mats)) && any(nzchar(names(mats)))))
    stop(gse, " materials_json must be an array", call. = FALSE)
  out <- list()
  for (z in mats) {
    if (!is.list(z) || !setequal(names(z), c("role", "type", "term")) ||
        length(z$role) != 1L || length(z$type) != 1L || length(z$term) != 1L ||
        !as.character(z$role) %in% c("source", "assayed") ||
        !as.character(z$type) %in% MATERIAL_TYPES || !nzchar(trimws(as.character(z$term))))
      stop(gse, " contains a malformed material object", call. = FALSE)
    route <- material_route_cached(z$type, row$organism)
    key <- material_mapping_key(z$type, z$term, row$organism, route); m <- lookup[[key]]
    parse <- function(v) if (is.null(v) || length(v) != 1L || is.na(v) || !nzchar(v)) list()
      else tryCatch(fromJSON(v, simplifyVector = FALSE), error = function(e)
        stop(gse, " has invalid stored material mapping JSON for ", key, ": ",
             conditionMessage(e), call. = FALSE))
    out[[length(out) + 1L]] <- list(raw_term = z$term, role = z$role, type = z$type,
      mapping_key = key, status = m$status %||% "unmapped", outcome = m$outcome %||% NULL,
      selected = parse(m$selected_concepts_json), strict_group_key = m$strict_group_key %||% NULL,
      indexable = isTRUE(as.integer(m$indexable %||% 0L) == 1L))
  }
  mh_canonical_json(out)
}

export_material_harmonization <- function(con, annotations_path = "results/annotations.csv",
                                          out_dir = MATERIAL_HARMONIZATION_RESULTS) {
  dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
  mappings <- material_mapping_export_frame(con)
  mh_atomic_write_csv(mappings, file.path(out_dir, "material_mappings.csv"))
  unresolved <- mappings[mappings$indexable != 1L,
    c("mapping_key", "material_type", "resolver_profile", "normalized_term", "mention_count",
      "status", "outcome", "error"), drop = FALSE]
  mh_atomic_write_csv(unresolved, file.path(out_dir, "material_unresolved.csv"))
  if (!file.exists(annotations_path)) stop("missing raw catalogue: ", annotations_path, call. = FALSE)
  ann <- read.csv(annotations_path, stringsAsFactors = FALSE, check.names = FALSE)
  lookup_fields <- c("mapping_key", "status", "outcome", "selected_concepts_json",
                     "strict_group_key", "indexable")
  lookup_frame <- mappings[, lookup_fields, drop = FALSE]
  lookup <- setNames(lapply(seq_len(nrow(lookup_frame)), function(i)
    as.list(lookup_frame[i, , drop = FALSE])), lookup_frame$mapping_key)
  attachment_path <- file.path(out_dir, "material_catalogue_attachment.jsonl")
  attachment_tmp <- tempfile("material-attachment-", tmpdir = out_dir)
  attachment_con <- file(attachment_tmp, open = "wb"); attachment_open <- TRUE
  on.exit({
    if (attachment_open) try(close(attachment_con), silent = TRUE)
    unlink(attachment_tmp)
  }, add = TRUE)
  # Stream bounded chunks. The catalogue has nearly 290k rows; retaining every
  # rendered JSON object simultaneously used more than a gigabyte for no gain.
  starts <- if (nrow(ann)) seq.int(1L, nrow(ann), by = 5000L) else integer()
  for (start in starts) {
    rows <- start:min(start + 4999L, nrow(ann))
    lines <- vapply(rows, function(i) mh_canonical_json(list(gse = ann$gse[[i]],
      materials = fromJSON(material_annotation_json(as.list(ann[i, , drop = FALSE]), lookup),
                           simplifyVector = FALSE))), character(1))
    writeLines(enc2utf8(lines), attachment_con, useBytes = TRUE)
  }
  close(attachment_con); attachment_open <- FALSE
  if (!file.rename(attachment_tmp, attachment_path))
    stop("could not replace ", attachment_path, call. = FALSE)
  manifest <- list(material_schema_ver = MATERIAL_SCHEMA_VER,
    normalization_ver = MATERIAL_NORMALIZATION_VER, routing_ver = MATERIAL_ROUTING_VER,
    ncbi_taxonomy_release = NCBI_TAXONOMY_RELEASE,
    ncbi_taxonomy_sha256 = NCBI_TAXONOMY_SHA256,
    lineage_table_sha256 = if (file.exists(MATERIAL_LINEAGE_TABLE))
      mh_sha256_file(MATERIAL_LINEAGE_TABLE) else NULL,
    retrieval_ver = MATERIAL_RETRIEVAL_VER, selector_prompt_ver = MATERIAL_SELECTOR_PROMPT_VER,
    promotion_policy_ver = MATERIAL_PROMOTION_POLICY_VER,
    term_export_sha256 = if (file.exists(MATERIAL_TERMS_JSONL)) mh_sha256_file(MATERIAL_TERMS_JSONL) else NULL,
    mappings_sha256 = mh_sha256_file(file.path(out_dir, "material_mappings.csv")),
    attachment_sha256 = mh_sha256_file(attachment_path),
    counts = as.list(table(mappings$status)),
    calibration = "No material mapping is indexable until gold review and blind audit approve a policy.")
  mh_atomic_write_lines(mh_canonical_json(manifest),
    file.path(out_dir, "material_provenance_manifest.json"))
  invisible(manifest)
}
