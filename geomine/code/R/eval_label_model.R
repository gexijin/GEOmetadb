#!/usr/bin/env Rscript

# eval_label_model.R — compare a candidate Stage-1 label model against the
# production labels for the SAME GSEs, before the candidate is accepted into
# ACCEPTED_LABEL_MODELS (R/stage1_update_common.R). Makes no LLM call; reads two
# stores and the usage log, writes a markdown report.
#
# Both stores must carry the same label schema and per-variant vocabulary, or the
# comparison is between two different field definitions, not two models.
#
# Usage:
#   Rscript R/eval_label_model.R <candidate.sqlite> <candidate_run_id> <out.md>
#     [--baseline data/geomine.sqlite] [--seed 1]
#
# Metrics are deliberately simple and deterministic: validation pass rate, the
# summary-form rules the prompt enforces, field fill rates, agreement on the
# closed-vocabulary scalars, term overlap on the open fields, and tokens/cost per
# series. A side-by-side sample of summaries is included for human reading —
# overlap numbers cannot say which model is RIGHT where they differ.

suppressPackageStartupMessages({ library(DBI); library(RSQLite); library(jsonlite) })
source("R/llm_cost.R")
`%||%` <- function(a, b) if (is.null(a) || length(a) == 0) b else a

args <- commandArgs(trailingOnly = TRUE)
if (length(args) < 3)
  stop("usage: eval_label_model.R <candidate.sqlite> <run_id> <out.md> [--baseline db] [--seed n]",
       call. = FALSE)
cand_db <- args[[1]]; run_id <- args[[2]]; out_md <- args[[3]]
opt <- function(flag, default) if (flag %in% args) args[[which(args == flag) + 1]] else default
base_db <- opt("--baseline", "data/geomine.sqlite")
seed <- as.integer(opt("--seed", "1"))

COLS <- "gse,status,model,schema_ver,vocab_ver,prompt_variant,one_sentence_summary,
  topics_json,conditions_json,materials_json,focal_json,perturbations_json,comparisons_json,
  modalities_json,design_features_json,curation_status,primary_condition_type,
  primary_modality,resolution,series_type,error"
read_store <- function(path) {
  con <- dbConnect(SQLite(), path, flags = SQLITE_RO); on.exit(dbDisconnect(con))
  dbGetQuery(con, paste("SELECT", COLS, "FROM annotation"))
}
cand <- read_store(cand_db)
base <- read_store(base_db)
base <- base[base$gse %in% cand$gse, , drop = FALSE]
cand_model <- paste(unique(cand$model), collapse = ",")
base_model <- paste(unique(base$model), collapse = ",")

m <- merge(cand, base, by = "gse", suffixes = c(".c", ".b"))
if (any(m$schema_ver.c != m$schema_ver.b | m$vocab_ver.c != m$vocab_ver.b |
        m$prompt_variant.c != m$prompt_variant.b))
  stop("candidate and baseline differ in schema/vocabulary/variant for some GSEs; ",
       "not a model comparison", call. = FALSE)
both_ok <- m$status.c == "ok" & m$status.b == "ok"
k <- m[both_ok, , drop = FALSE]

arr <- function(x) if (is.na(x) || !nzchar(x)) list() else fromJSON(x, simplifyVector = FALSE)
terms <- function(x, field = "term") {
  v <- vapply(arr(x), function(e) if (is.list(e)) as.character(e[[field]] %||% NA) else as.character(e),
              character(1))
  unique(tolower(trimws(v[!is.na(v) & nzchar(v)])))
}
types <- function(x) vapply(arr(x), function(e) as.character(e$type %||% NA), character(1))
jacc <- function(a, b) if (!length(a) && !length(b)) 1 else length(intersect(a, b)) / length(union(a, b))
n_sentences <- function(s) {
  s <- gsub("\\b(e\\.g|i\\.e|vs|et al|approx|ca|cf|Dr|St|no|Fig)\\.", "\\1", s, ignore.case = TRUE)
  s <- gsub("[0-9]\\.[0-9]", "0", s)
  hits <- gregexpr("[.!?](\\s|$)", s, perl = TRUE)[[1]]
  sum(hits > 0)
}
pct <- function(x) sprintf("%.1f%%", 100 * mean(x))
mn <- function(x) sprintf("%.2f", mean(x))

fields <- c(topics = "topics_json", conditions = "conditions_json", materials = "materials_json",
            focal = "focal_json", perturbations = "perturbations_json",
            comparisons = "comparisons_json", modalities = "modalities_json",
            design_features = "design_features_json")

side <- function(suffix) {
  g <- function(f) k[[paste0(f, suffix)]]
  s <- g("one_sentence_summary")
  out <- list(
    "summary: exactly one sentence" = pct(vapply(s, n_sentences, integer(1)) == 1L),
    "summary: states comparator ('comparing ... against/with')" =
      pct(grepl("compar\\w* .+ (against|with|to|versus|vs\\.?) ", s, ignore.case = TRUE)),
    "summary: mean characters" = sprintf("%.0f", mean(nchar(s))))
  for (nm in names(fields)) {
    n <- vapply(g(fields[[nm]]), function(x) length(arr(x)), integer(1))
    out[[sprintf("%s: mean entries", nm)]] <- mn(n)
    out[[sprintf("%s: empty", nm)]] <- pct(n == 0L)
  }
  out[["curation_status = ambiguous"]] <- pct(g("curation_status") %in% "ambiguous")
  out
}
sc <- side(".c"); sb <- side(".b")

agree <- function(f) pct(mapply(identical, k[[paste0(f, ".c")]], k[[paste0(f, ".b")]]))
over <- function(f, field = "term") {
  j <- mapply(function(a, b) jacc(terms(a, field), terms(b, field)),
              k[[paste0(f, ".c")]], k[[paste0(f, ".b")]])
  sprintf("%.2f (median %.2f)", mean(j), median(j))
}
type_jacc <- function(f) {
  j <- mapply(function(a, b) jacc(unique(types(a)), unique(types(b))),
              k[[paste0(f, ".c")]], k[[paste0(f, ".b")]])
  sprintf("%.2f", mean(j))
}

cond_types <- function(suffix, v) {
  x <- unlist(lapply(k[[paste0("conditions_json", suffix)]][k$prompt_variant.c == v], types))
  if (!length(x)) return("(none)")
  t <- sort(table(x), decreasing = TRUE)
  paste(sprintf("%s %d", names(t), as.integer(t)), collapse = ", ")
}

# Tokens and cost for the candidate run, from the usage log.
u <- tryCatch(read_usage(), error = function(e) NULL)
cost_lines <- character()
if (!is.null(u)) {
  d <- u[u$run_id == run_id, , drop = FALSE]
  if (nrow(d)) {
    r <- read_rates()
    std <- usage_cost(d, r)
    d_b <- d; d_b$tier <- "batch"
    bat <- usage_cost(d_b, r)
    per <- function(x) sum(x, na.rm = TRUE) / max(1L, sum(cand$status == "ok"))
    cost_lines <- c(
      sprintf("- API calls: %d (%d not ok); series ok: %d", nrow(d), sum(d$status != "ok"),
              sum(cand$status == "ok")),
      sprintf("- mean per call: input %.0f (cached %.0f, cache-write %.0f), output %.0f, reasoning %.0f",
              mean(d$input_tokens), mean(d$cached_tokens), mean(d$cache_write_tokens),
              mean(d$output_tokens), mean(d$reasoning_tokens)),
      sprintf("- cost this run (standard): $%.2f, i.e. $%.4f per labelled series", sum(std, na.rm = TRUE), per(std)),
      sprintf("- same tokens at Batch rates: $%.2f, i.e. $%.4f per series", sum(bat, na.rm = TRUE), per(bat)))
  }
}
bu <- if (!is.null(u)) u[u$model %in% unique(base$model) & u$stage == "annotate" &
                         u$run_id %in% c("stage1-update-20260919"), , drop = FALSE] else NULL
if (!is.null(bu) && nrow(bu))
  cost_lines <- c(cost_lines, sprintf(
    "- baseline reference (%s, run stage1-update-20260919): mean output %.0f, reasoning %.0f tokens per call",
    base_model, mean(bu$output_tokens), mean(bu$reasoning_tokens)))

set.seed(seed)
samp <- k[sample(nrow(k), min(12L, nrow(k))), , drop = FALSE]

L <- c(
  sprintf("# Stage-1 label model evaluation: %s vs %s", cand_model, base_model), "",
  sprintf("Generated %s by `R/eval_label_model.R`. Candidate store `%s` (run `%s`); baseline `%s`.",
          format(Sys.time(), "%Y-%m-%d %H:%M"), basename(cand_db), run_id, base_db), "",
  sprintf("Same schema (%s) and per-variant vocabularies on both sides; %d GSEs compared (%d 1a, %d 1b).",
          paste(unique(k$schema_ver.c), collapse = ","), nrow(k),
          sum(k$prompt_variant.c == "1a"), sum(k$prompt_variant.c == "1b")), "",
  "## Validation", "",
  sprintf("- candidate status: %s", paste(sprintf("%s %d", names(table(cand$status)), table(cand$status)), collapse = ", ")),
  sprintf("- baseline status on these GSEs: %s", paste(sprintf("%s %d", names(table(base$status)), table(base$status)), collapse = ", ")),
  "", "## Form and fill (both ok)", "",
  sprintf("| metric | %s | %s |", cand_model, base_model), "|---|---|---|",
  vapply(names(sc), function(n) sprintf("| %s | %s | %s |", n, sc[[n]], sb[[n]]), character(1)),
  "", "## Agreement", "",
  "| field | agreement |", "|---|---|",
  sprintf("| primary_modality (exact) | %s |", agree("primary_modality")),
  sprintf("| resolution (exact) | %s |", agree("resolution")),
  sprintf("| primary_condition_type (exact) | %s |", agree("primary_condition_type")),
  sprintf("| curation_status (exact) | %s |", agree("curation_status")),
  sprintf("| series_type (exact; deterministic) | %s |", agree("series_type")),
  sprintf("| condition terms (Jaccard) | %s |", over("conditions_json")),
  sprintf("| condition types (Jaccard) | %s |", type_jacc("conditions_json")),
  sprintf("| material terms (Jaccard) | %s |", over("materials_json")),
  sprintf("| material types (Jaccard) | %s |", type_jacc("materials_json")),
  sprintf("| perturbation terms (Jaccard) | %s |", over("perturbations_json")),
  sprintf("| focal entities (Jaccard) | %s |", over("focal_json", "name")),
  sprintf("| topics (Jaccard) | %s |", over("topics_json")),
  sprintf("| modality types (Jaccard) | %s |", type_jacc("modalities_json")),
  "", "## Condition-type usage by variant", "",
  sprintf("- 1a %s: %s", cand_model, cond_types(".c", "1a")),
  sprintf("- 1a %s: %s", base_model, cond_types(".b", "1a")),
  sprintf("- 1b %s: %s", cand_model, cond_types(".c", "1b")),
  sprintf("- 1b %s: %s", base_model, cond_types(".b", "1b")),
  "", "## Tokens and cost", "", cost_lines,
  "", "## Side-by-side summaries (random sample)", "")
for (i in seq_len(nrow(samp)))
  L <- c(L, sprintf("**%s** (%s)", samp$gse[i], samp$prompt_variant.c[i]), "",
         sprintf("- %s: %s", cand_model, samp$one_sentence_summary.c[i]),
         sprintf("- %s: %s", base_model, samp$one_sentence_summary.b[i]), "")
bad <- cand[cand$status != "ok", c("gse", "prompt_variant", "status", "error"), drop = FALSE]
if (nrow(bad)) {
  L <- c(L, "## Candidate failures", "")
  for (i in seq_len(nrow(bad)))
    L <- c(L, sprintf("- %s (%s) %s: %s", bad$gse[i], bad$prompt_variant[i], bad$status[i],
                      substr(bad$error[i] %||% "", 1, 300)))
}
writeLines(L, out_md)
cat("wrote", out_md, "\n")
