#!/usr/bin/env Rscript

if (!exists("mh_now", inherits = TRUE)) source("harmonization/core/common.R")

apply_promotion_decisions <- function(con, promotion_run_id, policy_ver,
                                      bundle_manifest_hash, decisions) {
  dbWithTransaction(con, {
    dbExecute(con, "INSERT INTO promotion_run VALUES (?,?,?,?,?,?,?,?,?)", params = list(
      promotion_run_id, policy_ver, bundle_manifest_hash, mh_now(), NA_character_,
      "in_progress", NA_integer_, NA_integer_, NA_character_))
    for (d in decisions) {
      dbExecute(con, "UPDATE material_mapping SET indexable=0 WHERE mapping_key=?",
        params = list(d$mapping_key))
      dbExecute(con, "UPDATE mapping_component SET indexable=0 WHERE mapping_key=?",
        params = list(d$mapping_key))
      dbExecute(con, "INSERT INTO mapping_promotion VALUES (?,?,?,?,?,?,?,?,?,?,?)",
        params = list(promotion_run_id, d$mapping_key, policy_ver, d$source_run_id %||% NA_character_,
          d$source_model %||% NA_character_, d$outcome, d$confidence %||% NA_character_,
          d$selected_json, as.integer(d$indexable), d$reason, mh_now()))
      if (isTRUE(d$indexable)) {
        dbExecute(con, "UPDATE material_mapping SET indexable=1 WHERE mapping_key=?",
          params = list(d$mapping_key))
        dbExecute(con, "UPDATE mapping_component SET indexable=1 WHERE mapping_key=?",
          params = list(d$mapping_key))
      }
    }
    promoted <- sum(vapply(decisions, function(x) isTRUE(x$indexable), logical(1)))
    dbExecute(con, "UPDATE promotion_run SET finished_at=?,status='completed',
      promoted_count=?,nonindexable_count=? WHERE promotion_run_id=?",
      params = list(mh_now(), promoted, length(decisions) - promoted, promotion_run_id))
  })
  invisible(list(promoted = promoted, nonindexable = length(decisions) - promoted))
}
