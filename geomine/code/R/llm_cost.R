#!/usr/bin/env Rscript

# llm_cost.R — summarise LLM token usage and cost from results/llm_usage.tsv.
#
# chat_azure() appends one row per API call (see its "usage logging" section).
# This script aggregates those rows per run and per stage/model, and prices them
# with config/llm_rates.csv. Tokens are always reported; cost only for models
# whose rates are filled in, so an unpriced deployment is visible rather than
# silently counted as $0.
#
# Usage:
#   Rscript R/llm_cost.R                  every run, newest last, plus a total
#   Rscript R/llm_cost.R --run <RUN_ID>   one run
#   Rscript R/llm_cost.R --last           only the most recent run

USAGE_LOG <- Sys.getenv("GEOMINE_USAGE_LOG", "results/llm_usage.tsv")
RATES     <- Sys.getenv("GEOMINE_RATES", "config/llm_rates.csv")

# Rows written before Nov 2026 have 12 fields (no provider/tier/cache-write
# columns): fill=TRUE pads them, and blanks mean azure/standard, which is what
# every one of those calls was.
read_usage <- function(path = USAGE_LOG) {
  u <- read.delim(path, stringsAsFactors = FALSE, colClasses = "character",
                  fill = TRUE, na.strings = character())
  for (v in c("provider", "tier", "cache_write_tokens", "cache_write_30m_tokens",
              "cache_write_12h_tokens"))
    if (!v %in% names(u)) u[[v]] <- rep("", nrow(u))
  u$provider[is.na(u$provider) | !nzchar(u$provider)] <- "azure"
  u$tier[is.na(u$tier) | !nzchar(u$tier)] <- "standard"
  for (v in c("input_tokens", "cached_tokens", "output_tokens", "reasoning_tokens",
              "total_tokens", "elapsed_s", "cache_write_tokens",
              "cache_write_30m_tokens", "cache_write_12h_tokens")) {
    x <- suppressWarnings(as.numeric(u[[v]]))
    if (v %in% c("cache_write_tokens", "cache_write_30m_tokens", "cache_write_12h_tokens"))
      x[is.na(x)] <- 0
    u[[v]] <- x
  }
  u
}

read_rates <- function(path = RATES) {
  if (!file.exists(path)) return(NULL)
  r <- read.csv(path, comment.char = "#", stringsAsFactors = FALSE,
                colClasses = "character")
  if (!"provider" %in% names(r)) r$provider <- "azure"   # pre-Nov-2026 rate file
  if (!"tier" %in% names(r)) r$tier <- "standard"
  num <- function(x) suppressWarnings(as.numeric(ifelse(trimws(as.character(x)) == "", NA, x)))
  for (v in c("input_usd_per_1m", "cached_input_usd_per_1m", "output_usd_per_1m",
              "cache_write_30m_usd_per_1m", "cache_write_12h_usd_per_1m"))
    r[[v]] <- if (v %in% names(r)) num(r[[v]]) else rep(NA_real_, nrow(r))
  r$key <- paste(r$provider, r$model, r$tier, sep = "|")
  if (anyDuplicated(r$key)) stop("duplicate provider/model/tier in ", path, call. = FALSE)
  r
}

# cached_tokens and cache-write tokens are SUBSETS of input_tokens, and
# reasoning_tokens a subset of output_tokens — bill each token once. A cache write
# replaces the input rate for those tokens; writes without a TTL split are billed
# at the 12h rate (the higher one). An unset cached rate bills cached tokens at the
# full input rate, and an unset write rate bills writes at the input rate:
# over-reporting cost is the safe direction for a budget number.
cost_of <- function(rates, provider, model, tier, inp, cached, out,
                    cw = 0, cw30 = 0, cw12 = 0) {
  if (is.null(rates)) return(NA_real_)
  i <- match(paste(provider, model, tier, sep = "|"), rates$key)
  if (is.na(i)) return(NA_real_)
  k <- rates[i, ]
  if (is.na(k$input_usd_per_1m) || is.na(k$output_usd_per_1m)) return(NA_real_)
  or_inp <- function(x) if (is.na(x)) k$input_usd_per_1m else x
  r_cache <- or_inp(k$cached_input_usd_per_1m)
  r_w30 <- or_inp(k$cache_write_30m_usd_per_1m)
  r_w12 <- or_inp(k$cache_write_12h_usd_per_1m)
  w_other <- pmax(cw - cw30 - cw12, 0)
  writes <- cw30 + cw12 + w_other
  fresh <- pmax(inp - cached - writes, 0)
  (fresh * k$input_usd_per_1m + cached * r_cache +
     cw30 * r_w30 + (cw12 + w_other) * r_w12 +
     out * k$output_usd_per_1m) / 1e6
}

usage_cost <- function(u, rates) mapply(cost_of, list(rates), u$provider, u$model, u$tier,
                                        u$input_tokens, u$cached_tokens, u$output_tokens,
                                        u$cache_write_tokens, u$cache_write_30m_tokens,
                                        u$cache_write_12h_tokens)

if (sys.nframe() == 0L) {
args   <- commandArgs(trailingOnly = TRUE)
one    <- if ("--run" %in% args) args[which(args == "--run") + 1] else NA
last   <- "--last" %in% args

if (!file.exists(USAGE_LOG)) {
  cat("no usage log at", USAGE_LOG, "- nothing has called chat_azure() yet.\n")
  quit(save = "no")
}

u <- read_usage(USAGE_LOG)
if (!nrow(u)) { cat("usage log is empty.\n"); quit(save = "no") }
u$cost <- usage_cost(u, read_rates(RATES))

fmt_n <- function(x) formatC(x, format = "f", digits = 0, big.mark = ",")  # "d" overflows past 2^31
fmt_c <- function(x) if (all(is.na(x))) "  (rates unset)" else sprintf("$%.2f", sum(x, na.rm = TRUE))

# ------------------------------------------------------------------- report --

runs <- unique(u$run_id)
if (!is.na(one)) runs <- runs[runs == one]
if (last) runs <- tail(runs, 1)
if (!length(runs)) { cat("no matching run.\n"); quit(save = "no") }

for (rid in runs) {
  d <- u[u$run_id == rid, ]
  cat(sprintf("\n=== run %s ===  %s .. %s\n", rid, min(d$ts), max(d$ts)))
  key <- paste(d$stage, d$provider, d$model, d$tier, sep = " | ")
  for (k in unique(key)) {
    s <- d[key == k, ]
    cat(sprintf("  %-28s calls %4d  in %11s (cached %9s)  out %10s  %s\n",
                k, nrow(s), fmt_n(sum(s$input_tokens)), fmt_n(sum(s$cached_tokens)),
                fmt_n(sum(s$output_tokens)), fmt_c(s$cost)))
  }
  bad <- sum(d$status != "ok")
  cat(sprintf("  %-28s calls %4d  in %11s (cached %9s)  out %10s  %s%s\n",
              "TOTAL", nrow(d), fmt_n(sum(d$input_tokens)), fmt_n(sum(d$cached_tokens)),
              fmt_n(sum(d$output_tokens)), fmt_c(d$cost),
              if (bad) sprintf("   [%d failed call(s)]", bad) else ""))
  cat(sprintf("  %-28s %.1f min of API wall time\n", "", sum(d$elapsed_s) / 60))
}

if (length(runs) > 1) {
  d <- u[u$run_id %in% runs, ]
  cat(sprintf("\n=== ALL %d RUNS ===\n", length(runs)))
  cat(sprintf("  calls %d  in %s (cached %s)  out %s  %s\n",
              nrow(d), fmt_n(sum(d$input_tokens)), fmt_n(sum(d$cached_tokens)),
              fmt_n(sum(d$output_tokens)), fmt_c(d$cost)))
}

unpriced <- unique(paste(u$provider, u$model, u$tier, sep = "/")[is.na(u$cost)])
if (length(unpriced))
  cat(sprintf("\nNOTE: no rates for %s - add them to %s to get cost.\n",
              paste(unpriced, collapse = ", "), RATES))
cat("\n")
}
