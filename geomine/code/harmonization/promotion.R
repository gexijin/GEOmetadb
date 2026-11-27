#!/usr/bin/env Rscript

if (!exists("PROMOTION_POLICY_VER", inherits = TRUE))
  source("harmonization/common.R")

promotion_eligible <- function(row) {
  scalar <- function(name) {
    value <- row[[name]]
    if (is.null(value) || length(value) != 1L || is.na(value)) "" else
      as.character(value[[1]])
  }
  if (scalar("status") != "proposed" || scalar("outcome") != "exact" ||
      scalar("confidence") != "high" || scalar("model") != "gpt-5.6-luna" ||
      scalar("reasoning_effort") != "low" ||
      scalar("disease_schema_ver") != DISEASE_SCHEMA_VER ||
      scalar("ontology_bundle_ver") != MONDO_BUNDLE_VER ||
      scalar("retrieval_ver") != RETRIEVAL_VER ||
      scalar("selector_prompt_ver") != SELECTOR_PROMPT_VER ||
      scalar("exactness_check") != "pass") return(FALSE)
  selected <- tryCatch(fromJSON(scalar("selected_json"), simplifyVector = FALSE),
                       error = function(e) list())
  coverage <- tryCatch(fromJSON(scalar("qualifier_coverage_json"), simplifyVector = FALSE),
                       error = function(e) NULL)
  coverage_ok <- is.list(coverage) && (!length(coverage) || all(vapply(coverage,
    function(z) identical(as.character(z$status %||% ""), "entailed"), logical(1))))
  coverage_ok && length(selected) == 1L &&
    identical(names(selected[[1]]), c("id", "relation")) &&
    identical(as.character(selected[[1]]$relation), "exact") &&
    grepl("^MONDO:[0-9]{7}$", as.character(selected[[1]]$id))
}

promote_mappings <- function(con, promotion_run_id = sprintf("promotion-%s-pid%d",
                             format(Sys.time(), "%Y%m%dT%H%M%S"), Sys.getpid())) {
  init_harmonization_store(con)
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  dbExecute(con, "INSERT OR REPLACE INTO mapping_promotion_run
    (promotion_run_id,policy_ver,started_at,status) VALUES (?,?,?,'running')",
    params = list(promotion_run_id, PROMOTION_POLICY_VER, now))
  caught <- NULL
  counts <- NULL
  tryCatch({
    mappings <- dbGetQuery(con, "SELECT * FROM disease_mapping ORDER BY mapping_key")
    eligible <- if (nrow(mappings)) vapply(seq_len(nrow(mappings)), function(i)
      promotion_eligible(as.list(mappings[i, , drop = FALSE])), logical(1)) else logical()
    deterministic <- mappings$status == "accepted_exact"
    deterministic[is.na(deterministic)] <- FALSE
    indexable <- deterministic | eligible
    promoted <- mappings[eligible, , drop = FALSE]
    dbWithTransaction(con, {
      dbExecute(con, "UPDATE disease_mapping SET indexable=0")
      dbExecute(con, "UPDATE mapping_component SET indexable=0")
      keys <- mappings$mapping_key[indexable]
      if (length(keys)) for (chunk_start in seq.int(1L, length(keys), by = 500L)) {
        chunk <- keys[chunk_start:min(length(keys), chunk_start + 499L)]
        marks <- paste(rep("?", length(chunk)), collapse = ",")
        dbExecute(con, paste0("UPDATE disease_mapping SET indexable=1 WHERE mapping_key IN (",
          marks, ")"), params = as.list(chunk))
        dbExecute(con, paste0("UPDATE mapping_component SET indexable=1 WHERE mapping_key IN (",
          marks, ")"), params = as.list(chunk))
      }
      if (nrow(promoted)) for (i in seq_len(nrow(promoted))) dbExecute(con,
        "INSERT INTO mapping_promotion
         (promotion_run_id,mapping_key,policy_ver,source_run_id,source_model,outcome,
          confidence,selected_json,promoted_at) VALUES (?,?,?,?,?,?,?,?,?)",
        params = list(promotion_run_id, promoted$mapping_key[[i]], PROMOTION_POLICY_VER,
          promoted$run_id[[i]], promoted$model[[i]], promoted$outcome[[i]],
          promoted$confidence[[i]], promoted$selected_json[[i]], now))
    })
    counts <- list(
      deterministic_exact = sum(deterministic),
      promoted = sum(eligible),
      nonindexable = nrow(mappings) - sum(indexable))
    dbExecute(con, "UPDATE mapping_promotion_run SET finished_at=?,status='completed',
      deterministic_exact_count=?,promoted_count=?,nonindexable_count=?
      WHERE promotion_run_id=?", params = list(now, counts$deterministic_exact,
      counts$promoted, counts$nonindexable, promotion_run_id))
  }, error = function(e) {
    caught <<- e
    dbExecute(con, "UPDATE mapping_promotion_run SET finished_at=?,status='failed',error=?
      WHERE promotion_run_id=?", params = list(format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
      conditionMessage(e), promotion_run_id))
  })
  if (!is.null(caught)) stop(conditionMessage(caught), call. = FALSE)
  c(list(promotion_run_id = promotion_run_id,
         policy_ver = PROMOTION_POLICY_VER), counts)
}
