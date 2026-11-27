#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/reporting.R")

args <- commandArgs(trailingOnly = TRUE)
value <- function(name, default = NULL) {
  x <- args[startsWith(args, paste0(name, "="))]
  if (length(x)) sub(paste0(name, "="), "", x[[1]], fixed = TRUE) else default
}
run_id <- value("--run-id")
input <- value("--input")
out <- value("--report", file.path(HARMONIZATION_RESULTS, "canary_acceptance.json"))
expected <- as.integer(value("--expected", "500"))
if (is.null(run_id) || is.null(input)) stop("--run-id and --input are required", call. = FALSE)
keys <- head(unique(trimws(readLines(input, warn = FALSE))), expected)
keys <- keys[nzchar(keys)]
con <- open_harmonization_store(readonly = TRUE)
on.exit(dbDisconnect(con), add = TRUE)
outcomes <- mapping_outcomes(con, keys)
attempts <- dbGetQuery(con, "SELECT status FROM selector_attempt WHERE run_id=?",
                       params = list(run_id))
usage <- usage_for_runs(run_id)
reconciliation <- attempt_usage_reconciliation(con, run_id, usage)
violations <- selected_id_violations(con, keys)
retryable <- sum(!outcomes$status %in% terminal_mapping_statuses)
checks <- list(
  exactly_500_requested = length(keys) == expected,
  durable_outcomes = nrow(outcomes) == expected && all(outcomes$status != "missing"),
  zero_unfinished_attempts = sum(attempts$status == "in_progress") == 0L,
  zero_inactive_selected_ids = violations$inactive == 0L,
  zero_out_of_candidate_selected_ids = violations$outside_candidates == 0L,
  usage_reconciled = reconciliation$reconciled,
  retryable_at_most_5_percent = retryable <= floor(expected * 0.05))
passed <- all(unlist(checks, use.names = FALSE))
report <- list(
  run_id = run_id, passed = passed, checks = checks,
  expected_keys = expected, durable_outcomes = sum(outcomes$status != "missing"),
  outcome_counts = as.list(table(outcomes$status)), retryable_keys = retryable,
  retryable_fraction = retryable / expected,
  unfinished_attempts = sum(attempts$status == "in_progress"),
  inactive_selected_ids = violations$inactive,
  out_of_candidate_selected_ids = violations$outside_candidates,
  received_responses = reconciliation$received_responses,
  usage_ok_rows = reconciliation$usage_ok_rows,
  usage_rows = reconciliation$usage_rows,
  estimated_cost_usd = usage_cost(usage))
atomic_write_lines(canonical_json(report), out)
cat(canonical_json(report), "\n")
if (!passed) quit(status = 1L)

