#!/usr/bin/env Rscript

if (!exists("init_material_store", inherits = TRUE)) source("harmonization/core/store.R")

prepare_obo_bundle <- function(con, parsed, profile, release_id, source_path, source_url,
                               sha256, bundle_ver, approved_roots = character(), force = FALSE,
                               adapter_ver = "obo_graph_v1",
                               excluded_concepts = character()) {
  init_material_store(con)
  actual <- mh_sha256_file(source_path)
  if (!identical(actual, sha256))
    stop("ontology checksum mismatch: expected ", sha256, ", got ", actual, call. = FALSE)
  missing_roots <- setdiff(approved_roots, parsed$concepts$concept_id)
  missing_exclusions <- setdiff(excluded_concepts, parsed$concepts$concept_id)
  if (!nrow(parsed$concepts) || any(parsed$concepts$bundle_ver != bundle_ver) ||
      (nrow(parsed$aliases) && any(parsed$aliases$bundle_ver != bundle_ver)))
    stop("parsed ontology rows do not match bundle_ver ", bundle_ver, call. = FALSE)
  if (length(missing_roots)) stop("ontology is missing approved roots: ",
    paste(missing_roots, collapse = ", "), call. = FALSE)
  if (length(missing_exclusions)) stop("ontology is missing excluded concepts: ",
    paste(missing_exclusions, collapse = ", "), call. = FALSE)
  manifest <- mh_canonical_json(list(profile = profile, release_id = release_id,
    source_url = source_url, sha256 = sha256, bundle_ver = bundle_ver,
    approved_roots = sort(approved_roots), adapter_ver = adapter_ver,
    excluded_concepts = sort(unique(excluded_concepts))))
  manifest_hash <- mh_sha256_text(manifest)
  have <- dbGetQuery(con, "SELECT * FROM ontology_release WHERE bundle_ver=?", params = list(bundle_ver))
  if (nrow(have)) {
    same_identity <- identical(have$sha256[[1]], sha256) &&
      identical(have$manifest_hash[[1]], manifest_hash)
    if (!same_identity)
      stop("ontology bundle identity collision; choose a new bundle_ver", call. = FALSE)
    if (!force) return(invisible(have))
  }
  members <- if (length(approved_roots))
    setdiff(obo_descendants(parsed$concepts, approved_roots), excluded_concepts) else character()
  dbWithTransaction(con, {
    dbExecute(con, "DELETE FROM ontology_root_member WHERE bundle_ver=?", params = list(bundle_ver))
    dbExecute(con, "DELETE FROM ontology_alias WHERE bundle_ver=?", params = list(bundle_ver))
    dbExecute(con, "DELETE FROM ontology_concept WHERE bundle_ver=?", params = list(bundle_ver))
    dbExecute(con, "DELETE FROM ontology_release WHERE bundle_ver=?", params = list(bundle_ver))
    dbExecute(con, "INSERT INTO ontology_release VALUES (?,?,?,?,?,?,?,?,?,?,?)",
      params = list(bundle_ver, profile, release_id, normalizePath(source_path), source_url,
        sha256, manifest_hash, nrow(parsed$concepts), sum(parsed$concepts$active),
        nrow(parsed$aliases), mh_now()))
    dbWriteTable(con, "ontology_concept", parsed$concepts, append = TRUE, row.names = FALSE)
    dbWriteTable(con, "ontology_alias", parsed$aliases, append = TRUE, row.names = FALSE)
    if (length(members)) {
      root_rows <- do.call(rbind, lapply(approved_roots, function(root) {
        keep <- setdiff(obo_descendants(parsed$concepts, root), excluded_concepts)
        data.frame(bundle_ver = bundle_ver, root_id = root, concept_id = keep,
          stringsAsFactors = FALSE)
      }))
      dbWriteTable(con, "ontology_root_member", unique(root_rows), append = TRUE, row.names = FALSE)
    }
  })
  invisible(dbGetQuery(con, "SELECT * FROM ontology_release WHERE bundle_ver=?", params = list(bundle_ver)))
}

resolve_profile_exact <- function(con, normalized_term, bundle_ver, approved_roots = character()) {
  root_clause <- if (length(approved_roots)) "AND EXISTS (
    SELECT 1 FROM ontology_root_member r WHERE r.bundle_ver=a.bundle_ver
      AND r.concept_id=a.concept_id)" else ""
  hits <- dbGetQuery(con, paste0("SELECT DISTINCT a.concept_id,a.scope,a.active_concept,
      c.replaced_by_json,c.consider_json FROM ontology_alias a
      JOIN ontology_concept c ON c.bundle_ver=a.bundle_ver AND c.concept_id=a.concept_id
      WHERE a.bundle_ver=? AND a.alias_norm=? AND a.scope IN ('label','exact') ", root_clause),
    params = list(bundle_ver, normalized_term))
  active <- sort(unique(hits$concept_id[hits$active_concept == 1L]))
  if (length(active) == 1L) {
    scopes <- hits$scope[hits$concept_id == active]
    scope <- if ("label" %in% scopes) "label" else "exact"
    return(list(disposition = "accepted_exact", concept_id = active, match_scope = scope))
  }
  if (length(active) > 1L) return(list(disposition = "collision", concept_id = active,
    reason = "preferred/exact synonym collision"))
  if (!nrow(hits)) return(list(disposition = "unresolved", concept_id = character()))
  list(disposition = "obsolete_abstain", concept_id = character(),
       reason = "obsolete concepts are never accepted without an audited replacement")
}
