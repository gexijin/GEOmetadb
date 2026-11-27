#!/usr/bin/env Rscript

if (!exists("MONDO_RELEASE", inherits = TRUE)) source("harmonization/common.R")

ensure_mondo_json <- function(path = MONDO_JSON, download = TRUE) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  if (!file.exists(path)) {
    if (!download) stop("MONDO JSON is missing: ", path, call. = FALSE)
    message("downloading ", MONDO_URL)
    download.file(MONDO_URL, path, mode = "wb", quiet = FALSE)
  }
  actual <- sha256_file(path)
  if (!identical(actual, MONDO_SHA256))
    stop("MONDO checksum mismatch: expected ", MONDO_SHA256,
         ", got ", actual, call. = FALSE)
  invisible(path)
}

meta_values <- function(meta, predicate) {
  bp <- meta$basicPropertyValues %||% list()
  vals <- vapply(bp, function(z) {
    if (identical(z$pred %||% "", predicate)) as.character(z$val %||% "") else ""
  }, character(1))
  unique(vals[nzchar(vals)])
}

parse_mondo_bundle <- function(path = MONDO_JSON, verify = TRUE) {
  if (verify) ensure_mondo_json(path)
  message("parsing frozen MONDO JSON (this can take a minute)")
  doc <- fromJSON(path, simplifyVector = FALSE)
  if (length(doc$graphs) != 1L) stop("expected exactly one MONDO graph", call. = FALSE)
  graph <- doc$graphs[[1]]
  nodes <- graph$nodes %||% list()
  keep <- vapply(nodes, function(z) !is.na(mondo_id(z$id)), logical(1))
  nodes <- nodes[keep]
  ids <- vapply(nodes, function(z) mondo_id(z$id), character(1))

  parent_map <- setNames(vector("list", length(ids)), ids)
  for (edge in graph$edges %||% list()) {
    if (!identical(edge$pred %||% "", "is_a")) next
    child <- mondo_id(edge$sub); parent <- mondo_id(edge$obj)
    if (is.na(child) || is.na(parent) || !(child %in% ids)) next
    parent_map[[child]] <- unique(c(parent_map[[child]], parent))
  }

  concepts <- vector("list", length(nodes))
  aliases <- list(); ai <- 0L
  replacement_pred <- "http://purl.obolibrary.org/obo/IAO_0100001"
  consider_pred <- "http://www.geneontology.org/formats/oboInOwl#consider"
  for (i in seq_along(nodes)) {
    z <- nodes[[i]]; meta <- z$meta %||% list(); id <- ids[[i]]
    active <- !isTRUE(meta$deprecated)
    label <- as.character(z$lbl %||% "")
    definition <- as.character((meta$definition %||% list())$val %||% "")
    xrefs <- unique(vapply(meta$xrefs %||% list(), function(q)
      as.character(q$val %||% ""), character(1)))
    xrefs <- sort(xrefs[nzchar(xrefs)])
    replaced_by <- sort(unique(na.omit(mondo_id(meta_values(meta, replacement_pred)))))
    consider <- sort(unique(na.omit(mondo_id(meta_values(meta, consider_pred)))))
    concepts[[i]] <- list(
      concept_id=id, preferred_label=if (nzchar(label)) label else NA_character_,
      label_norm=normalize_disease_term(label), active=as.integer(active),
      definition=definition, parents_json=canonical_json(json_array(sort(parent_map[[id]]))),
      xrefs_json=canonical_json(json_array(xrefs)),
      replaced_by_json=canonical_json(json_array(replaced_by)),
      consider_json=canonical_json(json_array(consider)), ontology_bundle_ver=MONDO_BUNDLE_VER)
    if (nzchar(label)) {
      ai <- ai + 1L
      aliases[[ai]] <- list(concept_id=id, alias=label,
        alias_norm=normalize_disease_term(label), scope="label",
        active_concept=as.integer(active), ontology_bundle_ver=MONDO_BUNDLE_VER)
    }
    for (syn in meta$synonyms %||% list()) {
      text <- as.character(syn$val %||% "")
      if (!nzchar(text)) next
      pred <- as.character(syn$pred %||% "hasRelatedSynonym")
      scope <- switch(pred,
        hasExactSynonym="exact", hasBroadSynonym="broad",
        hasNarrowSynonym="narrow", hasRelatedSynonym="related", "related")
      ai <- ai + 1L
      aliases[[ai]] <- list(concept_id=id, alias=text,
        alias_norm=normalize_disease_term(text), scope=scope,
        active_concept=as.integer(active), ontology_bundle_ver=MONDO_BUNDLE_VER)
    }
  }
  to_df <- function(xs) {
    nms <- names(xs[[1]])
    as.data.frame(setNames(lapply(nms, function(nm)
      vapply(xs, function(z) z[[nm]], if (is.integer(xs[[1]][[nm]])) integer(1)
                              else character(1))), nms), stringsAsFactors = FALSE)
  }
  list(concepts=to_df(concepts), aliases=to_df(aliases))
}

prepare_mondo <- function(con, path = MONDO_JSON, force = FALSE) {
  init_harmonization_store(con)
  ensure_mondo_json(path)
  have <- dbGetQuery(con,
    "SELECT sha256 FROM ontology_release WHERE bundle_ver=?", MONDO_BUNDLE_VER)
  if (nrow(have) && identical(have$sha256[[1]], MONDO_SHA256) && !force)
    return(invisible(dbGetQuery(con,
      "SELECT * FROM ontology_release WHERE bundle_ver=?", MONDO_BUNDLE_VER)))
  parsed <- parse_mondo_bundle(path)
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  dbWithTransaction(con, {
    dbExecute(con, "DELETE FROM ontology_alias WHERE ontology_bundle_ver=?",
              MONDO_BUNDLE_VER)
    dbExecute(con, "DELETE FROM ontology_concept WHERE ontology_bundle_ver=?",
              MONDO_BUNDLE_VER)
    dbExecute(con, "DELETE FROM ontology_release WHERE bundle_ver=?", MONDO_BUNDLE_VER)
    dbWriteTable(con, "ontology_concept", parsed$concepts, append=TRUE, row.names=FALSE)
    dbWriteTable(con, "ontology_alias", parsed$aliases, append=TRUE, row.names=FALSE)
    dbExecute(con, "INSERT INTO ontology_release
      (bundle_ver,release_id,source_path,source_url,sha256,concept_count,
       active_count,alias_count,parsed_at)
      VALUES (?,?,?,?,?,?,?,?,?)",
      params=list(MONDO_BUNDLE_VER,MONDO_RELEASE,normalizePath(path),MONDO_URL,
                  MONDO_SHA256,nrow(parsed$concepts),sum(parsed$concepts$active),
                  nrow(parsed$aliases),now))
  })
  invisible(dbGetQuery(con,
    "SELECT * FROM ontology_release WHERE bundle_ver=?", MONDO_BUNDLE_VER))
}

# Return deterministic exact-match disposition without mutating mappings.
resolve_unique_exact <- function(con, normalized_term) {
  hits <- dbGetQuery(con, "SELECT DISTINCT a.concept_id,a.scope,a.active_concept,
         c.replaced_by_json,c.consider_json
       FROM ontology_alias a JOIN ontology_concept c USING(concept_id)
       WHERE a.alias_norm=? AND a.scope IN ('label','exact')
         AND a.ontology_bundle_ver=?", params=list(normalized_term, MONDO_BUNDLE_VER))
  active <- sort(unique(hits$concept_id[hits$active_concept == 1L]))
  if (length(active) == 1L)
    return(list(disposition="accepted_exact", concept_id=active,
                match_scope=hits$scope[hits$concept_id == active][1]))
  if (length(active) > 1L)
    return(list(disposition="collision", concept_id=active,
                reason="preferred/exact synonym collision"))
  if (!nrow(hits)) return(list(disposition="unresolved", concept_id=character()))

  redirected <- character(); blocked <- FALSE
  for (i in which(hits$active_concept == 0L)) {
    repl <- unlist(fromJSON(hits$replaced_by_json[[i]], simplifyVector=TRUE),
                   use.names=FALSE)
    cons <- unlist(fromJSON(hits$consider_json[[i]], simplifyVector=TRUE),
                   use.names=FALSE)
    if (length(cons) || length(repl) != 1L) { blocked <- TRUE; next }
    is_active <- dbGetQuery(con,
      "SELECT active FROM ontology_concept WHERE concept_id=? AND ontology_bundle_ver=?",
      params=list(repl[[1]], MONDO_BUNDLE_VER))$active
    if (length(is_active) && identical(is_active[[1]], 1L)) redirected <- c(redirected,repl)
  }
  redirected <- sort(unique(redirected))
  if (!blocked && length(redirected) == 1L)
    return(list(disposition="accepted_exact", concept_id=redirected,
                match_scope="obsolete_replaced_by"))
  list(disposition="obsolete_abstain", concept_id=redirected,
       reason="obsolete match has consider, multiple replacements, or conflicting redirects")
}
