#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/exports.R")
source("harmonization/reporting.R")

args <- commandArgs(trailingOnly = TRUE)
value <- function(name, default = NULL) {
  x <- args[startsWith(args, paste0(name, "="))]
  if (length(x)) sub(paste0(name, "="), "", x[[1]], fixed = TRUE) else default
}
prefix <- value("--prefix")
input <- value("--input")
run_dir <- value("--run-dir", HARMONIZATION_RESULTS)
if (is.null(prefix) || is.null(input)) stop("--prefix and --input are required", call. = FALSE)
run_ids <- paste(prefix, c("canary", "full", "retry1", "retry2"), sep = "-")
keys <- unique(trimws(readLines(input, warn = FALSE)))
keys <- keys[nzchar(keys)]
con <- open_harmonization_store()
on.exit(dbDisconnect(con), add = TRUE)
init_harmonization_store(con)
runs <- dbGetQuery(con, paste0("SELECT * FROM harmonization_run WHERE run_id IN (",
  paste(rep("?", length(run_ids)), collapse = ","), ") ORDER BY started_at"),
  params = as.list(run_ids))
usage <- usage_for_runs(run_ids)
reconciliation <- attempt_usage_reconciliation(con, run_ids, usage)
attempts <- reconciliation$attempts
violations <- selected_id_violations(con, keys)
outcomes <- mapping_outcomes(con, keys)
promotion_id <- paste0(prefix, "-promotion")
promotion <- dbGetQuery(con, "SELECT * FROM mapping_promotion_run
  WHERE promotion_run_id=?", params = list(promotion_id))

manifest1 <- export_harmonization(con)
export_files <- c("disease_mappings.csv", "annotations_harmonized.csv", "unresolved.csv")
hashes1 <- setNames(vapply(file.path(HARMONIZATION_RESULTS, export_files), sha256_file,
                           character(1)), export_files)
manifest2 <- export_harmonization(con)
hashes2 <- setNames(vapply(file.path(HARMONIZATION_RESULTS, export_files), sha256_file,
                           character(1)), export_files)
stage_reports <- list()
for (stage in c("canary", "full", "retry1", "retry2")) {
  path <- file.path(run_dir, paste0(stage, "_report.json"))
  if (file.exists(path)) stage_reports[[stage]] <- fromJSON(path, simplifyVector = FALSE)
}
lat <- attempts$elapsed_s[is.finite(attempts$elapsed_s)]
status_counts <- as.list(table(outcomes$status))
retryable <- sum(!outcomes$status %in% terminal_mapping_statuses)
acceptance <- list(
  all_stage_runs_recorded = nrow(runs) == length(run_ids),
  no_failed_stage_runs = nrow(runs) == length(run_ids) &&
    all(runs$status %in% c("completed", "completed_with_retry")),
  zero_unfinished_attempts = sum(attempts$status == "in_progress") == 0L,
  zero_inactive_selected_ids = violations$inactive == 0L,
  zero_out_of_candidate_selected_ids = violations$outside_candidates == 0L,
  usage_reconciled = reconciliation$reconciled,
  promotion_completed = nrow(promotion) == 1L && promotion$status[[1]] == "completed",
  exports_byte_reproducible = identical(hashes1, hashes2))
report <- list(
  prefix = prefix, generated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
  acceptance = acceptance, accepted = all(unlist(acceptance, use.names = FALSE)),
  population_keys = length(keys), population_sha256 = sha256_text(paste0(keys, "\n")),
  stage_runs = lapply(seq_len(nrow(runs)), function(i) as.list(runs[i, , drop = FALSE])),
  stage_reports = stage_reports, final_status_counts = status_counts,
  residual_retry_keys = retryable,
  selector_calls = nrow(attempts), repairs = sum(grepl("_repair$", attempts$phase)),
  expanded_calls = sum(grepl("^expanded", attempts$phase)),
  attempt_status_counts = as.list(table(attempts$status)),
  token_usage = list(rows = nrow(usage),
    input = if (nrow(usage)) sum(usage$input_tokens, na.rm = TRUE) else 0,
    cached = if (nrow(usage)) sum(usage$cached_tokens, na.rm = TRUE) else 0,
    output = if (nrow(usage)) sum(usage$output_tokens, na.rm = TRUE) else 0,
    total = if (nrow(usage)) sum(usage$total_tokens, na.rm = TRUE) else 0,
    estimated_cost_usd = usage_cost(usage)),
  usage_reconciliation = reconciliation[setdiff(names(reconciliation), "attempts")],
  latency_seconds = if (length(lat)) list(median = unname(median(lat)),
    p95 = unname(quantile(lat, .95)), p99 = unname(quantile(lat, .99)),
    max = max(lat)) else list(),
  invalid_selected_ids = violations,
  promotion = if (nrow(promotion)) as.list(promotion[1, , drop = FALSE]) else NULL,
  export_hashes = as.list(hashes2), exports_byte_reproducible = identical(hashes1, hashes2),
  provenance_manifest = manifest2)
json_path <- file.path(run_dir, "production_report.json")
md_path <- file.path(run_dir, "PRODUCTION_REPORT.md")
atomic_write_lines(canonical_json(report), json_path)
money <- report$token_usage$estimated_cost_usd
lines <- c("# Disease harmonization production report", "",
  paste0("Run prefix: `", prefix, "`"), "",
  paste0("- Population: ", length(keys), " keys; residual retryable: ", retryable),
  paste0("- Final outcomes: ", paste(names(table(outcomes$status)),
    as.integer(table(outcomes$status)), sep = "=", collapse = ", ")),
  paste0("- Selector calls: ", nrow(attempts), "; repairs: ",
    sum(grepl("_repair$", attempts$phase)), "; expanded calls: ",
    sum(grepl("^expanded", attempts$phase))),
  paste0("- Tokens input/cached/output: ", report$token_usage$input, " / ",
    report$token_usage$cached, " / ", report$token_usage$output,
    "; estimated cost: ", if (is.finite(money)) paste0("$", sprintf("%.2f", money)) else "unpriced"),
  paste0("- Received responses / usage rows: ", reconciliation$received_responses,
    " / ", reconciliation$usage_ok_rows, "; reconciled: ", reconciliation$reconciled),
  paste0("- Invalid selected IDs (inactive / outside candidates): ",
    violations$inactive, " / ", violations$outside_candidates),
  paste0("- Promotion policy: `", PROMOTION_POLICY_VER, "`; promoted Luna exact/high: ",
    if (nrow(promotion)) promotion$promoted_count[[1]] else "missing"),
  paste0("- Byte-reproducible CSV exports: ", identical(hashes1, hashes2)),
  paste0("- Production acceptance: ", report$accepted), "",
  "Promotion is deliberately limited to high-confidence exact mappings and is not an accuracy claim; primary gold review and the secondary audit remain pending.")
atomic_write_lines(lines, md_path)
cat(paste(lines, collapse = "\n"), "\n")
