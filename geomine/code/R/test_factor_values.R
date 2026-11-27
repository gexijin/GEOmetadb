#!/usr/bin/env Rscript

# test_factor_values.R — unit tests for the metadata -> level assignment that
# every contrast ultimately rests on.
#
# These run on synthetic samples, not GEOmetadb, so they are fast and hermetic.
# The cases are the ones that actually went wrong in the 100-GSE runs; each
# encodes a rule that a later "simplification" of squash()/factor_values() would
# silently break, and every one of them failed silently in production rather
# than erroring.
#
# Usage: Rscript R/test_factor_values.R

suppressPackageStartupMessages(library(jsonlite))
source("R/geomine_common.R")

fails <- character(); passes <- 0L
check <- function(cond, what) {
  if (isTRUE(cond)) passes <<- passes + 1L
  else { fails <<- c(fails, what); cat("  FAIL: ", what, "\n", sep = "") }
}

# Build the (samples, attrs) pair factor_values expects from a characteristic.
mk <- function(values, key = "treatment", titles = NULL) {
  n <- length(values)
  gsm <- sprintf("GSM%03d", seq_len(n))
  samples <- data.frame(
    gsm = gsm,
    title = if (is.null(titles)) paste0("sample_", seq_len(n)) else titles,
    source_name_ch1 = "src", organism_ch1 = "Homo sapiens",
    molecule_ch1 = "total RNA", gpl = "GPL1",
    characteristics_ch1 = paste0(key, ": ", values),
    stringsAsFactors = FALSE)
  list(samples = samples, attrs = sample_attrs(samples))
}

assign_of <- function(factor, d) {
  v <- suppressMessages(factor_values(factor, d$samples, d$attrs))
  if (is.null(v)) NULL else unname(v)
}

pm <- function(map, absent = NULL, from = "characteristic", key = "treatment",
               levels = NULL, reference = NULL) {
  src <- list(type = "pattern_map", from = from, key = key, map = map)
  if (!is.null(absent)) src$absent_level <- absent
  list(name = "f", source = src, levels = levels, reference_level = reference)
}

cat("squash(): signs at a token boundary are part of the level name\n")
check(squash("Wnt+") != squash("Wnt-"), "Wnt+ and Wnt- must not collapse")
check(squash("CD4+") != squash("CD4-"), "CD4+ and CD4- must not collapse")
check(identical(squash("LCL-161"), squash("lcl 161")), "interior - is a separator")
check(identical(squash("MDA-MB-231"), squash("mda mb 231")), "interior - in a cell line")
check(identical(squash("LH+2"), "lh2"), "interior + is a separator (fetch_gse's case)")
check(identical(squash("Naïve"), squash("naive")), "diacritics fold to ASCII")

cat("\npattern_map: tolerant matching absorbs submitter spacing drift\n")
# GSE214654: the same characteristic holds "Day 90 Tomato+" and "Day90 Tomato+".
d <- mk(c("Day 90 Tomato+", "Day90 Tomato+", "Day 40 EGFP+"))
got <- assign_of(pm(list(`Day 90` = "day 90", `Day 40` = "day 40"), absent = NULL), d)
check(identical(got, c("day 90", "day 90", "day 40")),
      "inconsistent spacing must still match (absent_level null -> tolerant)")

cat("\npattern_map: an explicit absent_level is not eroded by fuzzy matching\n")
# GSE226982: squashing "l," to "l" made it match the l inside "CTRL".
d <- mk(c("CTRL", "L, 24 h", "M, 24h", "H, 24h"))
got <- assign_of(pm(list(`l,` = "low", `m,` = "medium", `h,` = "high"),
                    absent = "control"), d)
check(identical(got, c("control", "low", "medium", "high")),
      "control must not be swallowed by a punctuation-stripped token")

cat("\npattern_map: absent_level names the baseline arm of a rule-5c split\n")
d <- mk(c("DMSO, 6hrs", "DHA, 6hrs", "DHA/PRO, 24hrs"))
check(identical(assign_of(pm(list(DHA = "dha"), absent = "none"), d),
                c("none", "dha", "dha")), "unmatched samples take absent_level")
check(identical(assign_of(pm(list(`6hrs` = "6 hours", `24hrs` = "24 hours"),
                             absent = NULL, reference = "6 hours"), d),
                c("6 hours", "6 hours", "24 hours")),
      "a fully enumerated map needs no absent_level")

cat("\npattern_map: from=\"characteristic\" reads the characteristic, not the title\n")
d <- mk(c("DHA, 6hrs", "DMSO, 6hrs"), titles = c("s1 DMSO", "s2 DHA"))
check(identical(assign_of(pm(list(DHA = "dha"), absent = "none"), d), c("dha", "none")),
      "must read the named characteristic even when titles disagree")

cat("\npattern_map: ambiguity is refused, never guessed\n")
d <- mk(c("Wnt (a)", "wnt-a"))
check(is.null(assign_of(pm(list(`Wnt (a)` = "up", `wnt-a` = "down"), from = "title",
                           key = NULL), d)),
      "two patterns -> one token but different levels must drop the factor")
d <- mk(c("CTRL", "CTRL"))
check(is.null(assign_of(pm(list(ctrl = "treated"), absent = "control"), d)),
      "absent_level declared but nothing unmatched must drop the factor")

cat("\nabsent_level(): explicit wins, else inferred, else the NA sentinel\n")
check(identical(absent_level(pm(list(dha = "dha"), absent = "none")), "none"),
      "explicit absent_level is used")
check(identical(absent_level(pm(list(dha = "dha"), reference = "none")), "none"),
      "a reference the map never produces is inferred as the absent arm")
check(identical(absent_level(pm(list(`6hrs` = "6 hours"), reference = "6 hours")), ABSENT),
      "a reference the map DOES produce leaves non-matches missing")

cat(sprintf("\n%d passed, %d failed\n", passes, length(fails)))
if (length(fails)) quit(save = "no", status = 1)
