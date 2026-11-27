#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")

store_material_terminal <- function(con, term, status, error = NA_character_,
                                    outcome = NULL, selected = list(), bundle_hash = NULL,
                                    candidate_hash = "not_applicable", transaction = TRUE) {
  manifest <- material_bundle_manifest(term$resolver_profile)
  if (!is.null(bundle_hash)) manifest$hash <- bundle_hash
  write_terminal <- function() {
    dbExecute(con, "INSERT INTO material_mapping
      (mapping_key,status,outcome,operator,confidence,represented_role,selected_json,
       alternatives_json,missing_candidate_terms_json,qualifier_coverage_json,
       exactness_check,relation_summary,indexable,error,model,reasoning_effort,
       material_schema_ver,normalization_ver,routing_ver,bundle_manifest_hash,
       retrieval_ver,selector_prompt_ver,term_input_hash,candidate_hash,run_id,mapped_at)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(mapping_key) DO UPDATE SET status=excluded.status,outcome=excluded.outcome,
       operator=excluded.operator,confidence=excluded.confidence,
       represented_role=excluded.represented_role,selected_json=excluded.selected_json,
       alternatives_json=excluded.alternatives_json,
       missing_candidate_terms_json=excluded.missing_candidate_terms_json,
       qualifier_coverage_json=excluded.qualifier_coverage_json,
       exactness_check=excluded.exactness_check,relation_summary=excluded.relation_summary,
       indexable=excluded.indexable,error=excluded.error,model=excluded.model,
       reasoning_effort=excluded.reasoning_effort,
       material_schema_ver=excluded.material_schema_ver,normalization_ver=excluded.normalization_ver,
       routing_ver=excluded.routing_ver,bundle_manifest_hash=excluded.bundle_manifest_hash,
       retrieval_ver=excluded.retrieval_ver,selector_prompt_ver=excluded.selector_prompt_ver,
       term_input_hash=excluded.term_input_hash,candidate_hash=excluded.candidate_hash,
       run_id=excluded.run_id,mapped_at=excluded.mapped_at",
      params = list(term$mapping_key, status, outcome %||% NA_character_, NA_character_,
        if (!is.null(outcome)) "high" else NA_character_, NA_character_, mh_canonical_json(selected),
        "[]", "[]", "[]", if (identical(outcome, "exact")) "pass" else "not_applicable",
        if (identical(outcome, "exact")) "Unique active route-compatible label or exact synonym." else NA_character_,
        0L, error, NA_character_, NA_character_, MATERIAL_SCHEMA_VER,
        MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, manifest$hash,
        MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER, term$input_hash,
        candidate_hash, NA_character_, mh_now()))
    dbExecute(con, "DELETE FROM mapping_component WHERE mapping_key=?", params = list(term$mapping_key))
    if (length(selected)) for (i in seq_along(selected)) dbExecute(con,
      "INSERT INTO mapping_component VALUES (?,?,?,?,?,0)", params = list(
        term$mapping_key, i, manifest$bundle_ver, selected[[i]]$id, selected[[i]]$relation))
  }
  if (transaction) dbWithTransaction(con, write_terminal()) else write_terminal()
}

prepare_material_population <- function(con, terms_path = MATERIAL_TERMS_JSONL) {
  ingest_material_terms(con, terms_path)
  terms <- dbGetQuery(con, "SELECT * FROM material_term WHERE active=1 ORDER BY mapping_key")
  unsupported <- terms$resolver_profile != "material_uberon" | terms$material_type != "biofluid"
  terminal_reason <- terms$route_reason
  terminal_reason[terms$resolver_profile == "material_uberon" &
                  terms$material_type != "biofluid"] <- "profile_route_not_implemented_v1"
  dbWithTransaction(con, for (i in which(unsupported))
    store_material_terminal(con, as.list(terms[i, , drop = FALSE]), "unsupported",
      error = terminal_reason[[i]], candidate_hash = "unsupported_profile",
      transaction = FALSE))
  report <- aggregate(mention_count ~ resolver_profile + material_type + route_reason,
    data = terms, FUN = sum)
  keys <- aggregate(mapping_key ~ resolver_profile + material_type + route_reason,
    data = terms, FUN = length)
  names(keys)[names(keys) == "mapping_key"] <- "mapping_keys"
  report <- merge(report, keys, sort = TRUE)
  list(terms = terms, report = report, unsupported_keys = sum(unsupported))
}

if (sys.nframe() == 0L) {
  con <- open_material_store(); on.exit(dbDisconnect(con), add = TRUE)
  x <- prepare_material_population(con)
  print(x$report)
}
