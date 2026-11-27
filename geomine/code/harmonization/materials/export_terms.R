#!/usr/bin/env Rscript

# Pure Stage-1 hand-off. It receives annotation rows from R/make_report.R and
# never opens any SQLite database.
if (!exists("route_material", inherits = TRUE)) source("harmonization/materials/routing.R")

mh_parse_array_strict <- function(x, field, gse) {
  if (is.na(x) || !nzchar(x)) return(list())
  tryCatch(fromJSON(x, simplifyVector = FALSE), error = function(e)
    stop(gse, " has invalid ", field, " JSON: ", conditionMessage(e), call. = FALSE))
}

mh_export_scalar <- function(x) {
  if (is.null(x) || length(x) != 1L || is.list(x) || is.na(x[[1]])) ""
  else as.character(x[[1]])
}

mh_object_field <- function(x, name) if (is.list(x)) x[[name]] else NULL

export_material_terms <- function(annotation_rows, path = MATERIAL_TERMS_JSONL,
                                  error_path = MATERIAL_ERRORS_JSONL,
                                  max_contexts = 8L,
                                  quarantine_policy = NULL) {
  if (!is.null(quarantine_policy))
    stop("no material quarantine policy is implemented", call. = FALSE)
  needed <- c("gse", "status", "organism", "one_sentence_summary", "materials_json",
    "conditions_json", "modalities_json", "snapshot", "schema_ver", "vocab_ver",
    "prompt_variant")
  missing <- setdiff(needed, names(annotation_rows))
  if (length(missing)) stop("material export missing: ", paste(missing, collapse = ", "), call. = FALSE)
  rows <- annotation_rows[annotation_rows$status == "ok", , drop = FALSE]
  rows <- rows[order(rows$gse), , drop = FALSE]
  # Spool by the first hash nibble. Processing one lexicographic partition at a
  # time bounds memory without using SQLite or making output depend on row order.
  spool_dir <- tempfile("material-export-spool-"); dir.create(spool_dir)
  on.exit(unlink(spool_dir, recursive = TRUE, force = TRUE), add = TRUE)
  prefixes <- c(as.character(0:9), letters[1:6])
  spool_paths <- file.path(spool_dir, paste0(prefixes, ".jsonl"))
  spool <- lapply(spool_paths, file, open = "wb")
  spool_open <- TRUE
  on.exit(if (spool_open) lapply(spool, function(x) try(close(x), silent = TRUE)), add = TRUE)
  errors <- list(); n <- 0L; en <- 0L
  route_cache <- new.env(hash = TRUE, parent = emptyenv())
  for (i in seq_len(nrow(rows))) {
    mats <- mh_parse_array_strict(rows$materials_json[[i]], "materials", rows$gse[[i]])
    conditions <- mh_parse_array_strict(rows$conditions_json[[i]], "conditions", rows$gse[[i]])
    modalities <- mh_parse_array_strict(rows$modalities_json[[i]], "modalities", rows$gse[[i]])
    mat_terms <- vapply(mats, function(z) mh_export_scalar(mh_object_field(z, "term")), character(1))
    condition_terms <- vapply(conditions, function(z)
      mh_export_scalar(mh_object_field(z, "term")), character(1))
    modality_types <- vapply(modalities, function(z)
      mh_export_scalar(mh_object_field(z, "type")), character(1))
    for (j in seq_along(mats)) {
      z <- mats[[j]]; reason <- NULL
      if (!is.list(z) || is.null(names(z)) || !setequal(names(z), c("role", "type", "term")))
        reason <- "object must contain exactly role,type,term"
      role <- mh_export_scalar(mh_object_field(z, "role"))
      type <- mh_export_scalar(mh_object_field(z, "type"))
      term <- mh_export_scalar(mh_object_field(z, "term"))
      if (is.null(reason) && !role %in% c("source", "assayed")) reason <- "invalid role"
      if (is.null(reason) && !type %in% MATERIAL_TYPES) reason <- "unknown material type"
      if (is.null(reason) && !nzchar(trimws(term))) reason <- "term must be one nonempty string"
      if (!is.null(reason)) {
        en <- en + 1L
        errors[[en]] <- list(gse = rows$gse[[i]], raw_object = z, reason = reason,
          snapshot = rows$snapshot[[i]], label_schema = rows$schema_ver[[i]],
          vocab_version = rows$vocab_ver[[i]], prompt_variant = rows$prompt_variant[[i]])
        next
      }
      route_cache_key <- mh_sha256_text(paste(type,
        as.character(rows$organism[[i]] %||% ""), sep = "\r"))
      if (exists(route_cache_key, envir = route_cache, inherits = FALSE))
        route <- get(route_cache_key, envir = route_cache, inherits = FALSE)
      else {
        route <- route_material(list(material_type = type, organism = rows$organism[[i]]))
        assign(route_cache_key, route, envir = route_cache)
      }
      key <- material_mapping_key(type, term, rows$organism[[i]], route)
      context_value <- switch(route$identity_context,
        none = list(), lineage = list(lineage = route$organism_context$lineages),
        organism = list(organism = route$organism_context$normalized), list())
      context <- list(gse = rows$gse[[i]], organism = rows$organism[[i]] %||% "",
        summary = rows$one_sentence_summary[[i]] %||% "", role = role,
        associated_materials = mh_json_array(sort(setdiff(unique(mat_terms[nzchar(mat_terms)]), term))),
        conditions = mh_json_array(sort(unique(condition_terms[nzchar(condition_terms)]))),
        modalities = mh_json_array(sort(unique(modality_types[nzchar(modality_types)]))))
      mention <- list(mapping_key = key, material_type = type, resolver_profile = route$profile,
        route_reason = route$reason, normalized_term = mh_normalize(term), term = term,
        semantic_context = context_value, role = role, context = context,
        snapshot = rows$snapshot[[i]] %||% "", label_schema = rows$schema_ver[[i]] %||% "",
        vocab_version = rows$vocab_ver[[i]] %||% "",
        prompt_variant = rows$prompt_variant[[i]] %||% "")
      partition <- match(substr(key, 4L, 4L), prefixes)
      writeLines(mh_canonical_json(mention), spool[[partition]], useBytes = TRUE)
      n <- n + 1L
    }
  }
  lapply(spool, close); spool_open <- FALSE
  error_lines <- if (length(errors)) vapply(errors, mh_canonical_json, character(1)) else character()
  mh_atomic_write_lines(error_lines, error_path)
  if (length(errors) && is.null(quarantine_policy))
    stop("material export found ", length(errors), " malformed entries; see ", error_path, call. = FALSE)
  if (!n) {
    mh_atomic_write_lines(character(), path)
    return(invisible(list(path = path, error_path = error_path, keys = 0L, mentions = 0L,
      errors = length(errors), sha256 = mh_sha256_file(path))))
  }
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("material-terms-", tmpdir = dirname(path))
  con <- file(tmp, open = "wb"); output_open <- TRUE
  on.exit({ if (output_open) try(close(con), silent = TRUE); unlink(tmp) }, add = TRUE)
  key_count <- 0L
  for (spool_path in spool_paths) {
    groups <- new.env(hash = TRUE, parent = emptyenv())
    for (line in readLines(spool_path, warn = FALSE, encoding = "UTF-8")) {
      z <- fromJSON(line, simplifyVector = FALSE); key <- z$mapping_key
      if (exists(key, envir = groups, inherits = FALSE)) state <- get(key, envir = groups)
      else state <- list(mapping_key = key, material_type = z$material_type,
        resolver_profile = z$resolver_profile, route_reason = z$route_reason,
        normalized_term = z$normalized_term, semantic_context = z$semantic_context,
        surfaces = integer(), roles = c(source = 0L, assayed = 0L), mention_count = 0L,
        contexts = new.env(hash = TRUE, parent = emptyenv()), snapshots = character(),
        label_schemas = character(),
        vocab_versions = character(), prompt_variants = character())
      if (!z$term %in% names(state$surfaces)) state$surfaces[[z$term]] <- 0L
      state$surfaces[[z$term]] <- state$surfaces[[z$term]] + 1L
      state$roles[[z$role]] <- state$roles[[z$role]] + 1L
      state$mention_count <- state$mention_count + 1L
      context_id <- mh_sha256_text(mh_canonical_json(z$context))
      assign(context_id, z$context, envir = state$contexts)
      state$snapshots <- union(state$snapshots, z$snapshot)
      state$label_schemas <- union(state$label_schemas, z$label_schema)
      state$vocab_versions <- union(state$vocab_versions, z$vocab_version)
      state$prompt_variants <- union(state$prompt_variants, z$prompt_variant)
      assign(key, state, envir = groups)
    }
    keys <- sort(ls(groups, all.names = TRUE)); key_count <- key_count + length(keys)
    for (key in keys) {
      g <- get(key, envir = groups)
      surface_rows <- lapply(order(-as.integer(g$surfaces), names(g$surfaces)), function(k)
        list(term = names(g$surfaces)[[k]], count = unname(as.integer(g$surfaces[[k]]))))
      payload <- list(mapping_key = key, field = "biological_materials",
        material_type = g$material_type, resolver_profile = g$resolver_profile,
        route_reason = g$route_reason, normalized_term = g$normalized_term,
        semantic_context = g$semantic_context, surface_forms = surface_rows,
        role_counts = list(source = unname(as.integer(g$roles[["source"]])),
                           assayed = unname(as.integer(g$roles[["assayed"]]))),
        mention_count = g$mention_count,
        contexts = mh_select_diverse_contexts(unname(as.list.environment(
          g$contexts, all.names = TRUE)), max_contexts),
        snapshots = mh_json_array(sort(unique(g$snapshots))),
        label_schemas = mh_json_array(sort(unique(g$label_schemas))),
        vocab_versions = mh_json_array(sort(unique(g$vocab_versions))),
        prompt_variants = mh_json_array(sort(unique(g$prompt_variants))),
        material_schema_ver = MATERIAL_SCHEMA_VER,
        normalization_ver = MATERIAL_NORMALIZATION_VER, routing_ver = MATERIAL_ROUTING_VER)
      payload$input_hash <- mh_sha256_text(mh_canonical_json(payload))
      writeLines(mh_canonical_json(payload), con, useBytes = TRUE)
    }
  }
  close(con); output_open <- FALSE
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(list(path = path, error_path = error_path, keys = key_count,
    mentions = n, errors = length(errors), sha256 = mh_sha256_file(path)))
}
