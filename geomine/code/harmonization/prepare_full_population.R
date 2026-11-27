#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/harmonize_parallel.R")

args <- commandArgs(trailingOnly = TRUE)
value <- function(name, default = NULL) {
  x <- args[startsWith(args, paste0(name, "="))]
  if (length(x)) sub(paste0(name, "="), "", x[[1]], fixed = TRUE) else default
}
out <- value("--out", file.path(HARMONIZATION_RESULTS, "full_population.txt"))
canary_out <- value("--canary-out", file.path(HARMONIZATION_RESULTS,
                                               "canary_500_keys.txt"))
canary_n <- as.integer(value("--canary-size", "500"))
if (is.na(canary_n) || canary_n < 1L) stop("--canary-size must be positive", call. = FALSE)
con <- open_harmonization_store(readonly = TRUE)
on.exit(dbDisconnect(con), add = TRUE)
all_candidates <- selector_population(con)
existing <- dbGetQuery(con, "SELECT mapping_key,status,model,reasoning_effort,
  term_input_hash,candidate_hash,disease_schema_ver,ontology_bundle_ver,
  retrieval_ver,selector_prompt_ver FROM disease_mapping")
terminal_rows <- existing[existing$mapping_key %in% all_candidates &
  existing$status %in% terminal_mapping_statuses &
  existing$model == SELECTOR_MODEL & existing$reasoning_effort == SELECTOR_EFFORT &
  existing$disease_schema_ver == DISEASE_SCHEMA_VER &
  existing$ontology_bundle_ver == MONDO_BUNDLE_VER &
  existing$retrieval_ver == RETRIEVAL_VER &
  existing$selector_prompt_ver == SELECTOR_PROMPT_VER, , drop = FALSE]
current_terminal <- character()
if (nrow(terminal_rows)) for (i in seq_len(nrow(terminal_rows))) {
  key <- terminal_rows$mapping_key[[i]]
  task <- selector_task(con, key, FALSE)
  expanded_task <- selector_task(con, key, TRUE)
  if (mapping_is_current(terminal_rows[i, , drop = FALSE], task, expanded_task))
    current_terminal <- c(current_terminal, key)
}
population <- setdiff(all_candidates, current_terminal)
smoke_path <- file.path(HARMONIZATION_RESULTS, "smoke_50_keys.txt")
smoke <- if (file.exists(smoke_path)) unique(readLines(smoke_path, warn = FALSE)) else
  character()
smoke <- smoke[smoke %in% population]
ordered <- c(smoke, setdiff(population, smoke))
canary <- head(ordered, canary_n)
if (length(canary) != canary_n)
  stop("selector population is smaller than the requested canary", call. = FALSE)
atomic_write_lines(ordered, out)
atomic_write_lines(canary, canary_out)
manifest <- list(
  candidate_keys = length(all_candidates),
  prior_terminal_keys_skipped = length(current_terminal),
  population_keys = length(ordered), canary_keys = length(canary),
  prior_smoke_keys_first = length(smoke),
  population_sha256 = sha256_text(paste0(ordered, "\n")),
  canary_sha256 = sha256_text(paste0(canary, "\n")),
  output = out, canary_output = canary_out)
cat(canonical_json(manifest), "\n")
