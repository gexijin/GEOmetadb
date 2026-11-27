#!/usr/bin/env Rscript

if (!exists("HARMONIZATION_RESULTS", inherits = TRUE))
  source("harmonization/common.R")

usage_for_runs <- function(run_ids,
                           path = Sys.getenv("GEOMINE_USAGE_LOG",
                                             "results/llm_usage.tsv")) {
  if (!length(run_ids) || !file.exists(path)) return(data.frame())
  x <- read.delim(path, stringsAsFactors = FALSE, quote = "", comment.char = "",
                  fill = TRUE, check.names = FALSE)
  x <- x[x$run_id %in% run_ids & x$stage == "disease_harmonization", , drop = FALSE]
  numeric_columns <- intersect(c("input_tokens", "cached_tokens", "output_tokens",
    "reasoning_tokens", "total_tokens", "elapsed_s"), names(x))
  for (name in numeric_columns) x[[name]] <- suppressWarnings(as.numeric(x[[name]]))
  x
}

usage_cost <- function(usage, rates_path = "config/llm_rates.csv") {
  if (!nrow(usage) || !file.exists(rates_path)) return(NA_real_)
  rates <- read.csv(rates_path, comment.char = "#", stringsAsFactors = FALSE)
  total <- 0
  priced <- FALSE
  for (i in seq_len(nrow(usage))) {
    rate <- rates[rates$model == usage$model[[i]], , drop = FALSE]
    if (!nrow(rate)) next
    input_rate <- suppressWarnings(as.numeric(rate$input_usd_per_1m[[1]]))
    cached_rate <- suppressWarnings(as.numeric(rate$cached_input_usd_per_1m[[1]]))
    output_rate <- suppressWarnings(as.numeric(rate$output_usd_per_1m[[1]]))
    if (!is.finite(input_rate) || !is.finite(output_rate)) next
    if (!is.finite(cached_rate)) cached_rate <- input_rate
    fresh <- max(usage$input_tokens[[i]] - usage$cached_tokens[[i]], 0, na.rm = TRUE)
    total <- total + (fresh * input_rate + usage$cached_tokens[[i]] * cached_rate +
      usage$output_tokens[[i]] * output_rate) / 1e6
    priced <- TRUE
  }
  if (priced) total else NA_real_
}

selected_id_violations <- function(con, keys) {
  if (!length(keys)) return(list(inactive = 0L, outside_candidates = 0L))
  components <- dbGetQuery(con, "SELECT mc.mapping_key,mc.concept_id,
      CASE WHEN o.concept_id IS NULL OR o.active<>1 THEN 1 ELSE 0 END AS inactive,
      CASE WHEN EXISTS(SELECT 1 FROM candidate c
        WHERE c.mapping_key=mc.mapping_key AND c.concept_id=mc.concept_id
          AND c.ontology_bundle_ver=? AND c.retrieval_ver=?) THEN 0 ELSE 1 END AS outside
    FROM mapping_component mc
    LEFT JOIN ontology_concept o ON o.concept_id=mc.concept_id
      AND o.ontology_bundle_ver=?",
    params = list(MONDO_BUNDLE_VER, RETRIEVAL_VER, MONDO_BUNDLE_VER))
  components <- components[components$mapping_key %in% keys, , drop = FALSE]
  list(inactive = sum(components$inactive == 1L),
       outside_candidates = sum(components$outside == 1L))
}

usage_reconciliation_complete <- function(received, usage_ok, stale,
                                          max_responses_per_stale_key = 3L) {
  unassigned <- as.integer(usage_ok) - as.integer(received)
  identical(as.integer(received), as.integer(usage_ok)) ||
    (stale > 0L && unassigned >= 0L &&
       unassigned <= as.integer(stale) * as.integer(max_responses_per_stale_key))
}

attempt_usage_reconciliation <- function(con, run_ids, usage = usage_for_runs(run_ids)) {
  attempts <- if (length(run_ids)) dbGetQuery(con, paste0(
    "SELECT run_id,phase,status,elapsed_s FROM selector_attempt WHERE run_id IN (",
    paste(rep("?", length(run_ids)), collapse = ","), ") ORDER BY attempt_id"),
    params = as.list(run_ids)) else data.frame()
  received <- if (nrow(attempts)) sum(attempts$status %in% c("validated", "invalid_schema")) else 0L
  stale <- if (nrow(attempts)) sum(attempts$status == "stale") else 0L
  usage_ok <- if (nrow(usage)) sum(usage$status == "ok") else 0L
  unassigned <- usage_ok - received
  list(attempts = attempts, received_responses = received,
       usage_ok_rows = usage_ok, usage_rows = nrow(usage),
       stale_interrupted_keys = stale,
       interrupted_unassigned_response_rows = max(unassigned, 0L),
       max_responses_per_stale_key = 3L,
       reconciled = usage_reconciliation_complete(received, usage_ok, stale))
}

mapping_outcomes <- function(con, keys) {
  all <- dbGetQuery(con, "SELECT mapping_key,status,outcome,confidence,indexable
    FROM disease_mapping")
  out <- all[match(keys, all$mapping_key), , drop = FALSE]
  out$mapping_key <- keys
  out$status[is.na(out$status)] <- "missing"
  out
}
