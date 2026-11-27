#!/usr/bin/env Rscript

# select_label_gses.R — choose the test set for STAGE 1 (labelling).
#
# Deliberately NOT select_gses.R. That script samples the ARCHS4 intersection,
# which is the REANALYSIS population: human and mouse, RNA-seq only. Labelling
# covers all ~290k GEO series regardless of organism, platform, or whether a
# counts matrix exists, so testing a label-schema change on the ARCHS4 set would
# exercise it on ~25% of the corpus and none of its hard cases — no microarray,
# no non-model organisms, no plants or microbes. The two stages are independent
# (see CLAUDE.md), so their test sets are independent too.
#
# SPECIES CAP: no organism may exceed PCT of the set. Human and mouse are 77% of
# GEO (128k + 97k of 290k), so an unstratified random draw is ~77% those two and
# says almost nothing about how the schema behaves on the rest. The cap buys
# coverage at the cost of representativeness: this set answers "does the schema
# work across GEO's diversity", NOT "what does GEO look like". Do not read the
# marginal distribution of any label off this set as a corpus estimate.
#
# Usage:
#   Rscript R/select_label_gses.R                       100 GSEs, <=10% per organism
#   Rscript R/select_label_gses.R --n 200 --seed 7
#   Rscript R/select_label_gses.R --pop 1b --n 200      non-h/m/r prompt evaluation

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/geomine_common.R")

args <- commandArgs(trailingOnly = TRUE)
argv <- function(flag, default) {
  i <- which(args == flag)
  if (length(i) && length(args) > i[1]) args[i[1] + 1] else default
}

N      <- as.integer(argv("--n", "100"))
SEED   <- as.integer(argv("--seed", "2026"))
PCT    <- as.numeric(argv("--pct", "0.10"))
MIN_N  <- 3L    # a 1-2 sample series yields a brief too thin to test a label on
POP    <- argv("--pop", "all") # all = diversity set; hmr = 1a; 1b = exact complement
if (identical(POP, "nonhmr")) POP <- "1b"
OUT    <- argv("--out", if (POP == "hmr") "data/label_test_hmr_gses.txt"
                        else if (POP == "1b") "data/label_test_nonhmr_gses.txt"
                        else "data/label_test_gses.txt")
# Never reuse another test set. Each of these has already been drawn and (for the
# label sets) already annotated, so redrawing one tests the resume filter rather
# than the prompt.
EXCL   <- c("data/selected_gses.txt", "data/label_test_gses.txt",
            "data/label_test_hmr_gses.txt", "data/label_test_nonhmr_gses.txt")
EXCL   <- setdiff(EXCL, OUT)          # the file we are about to overwrite is not an exclusion

if (!POP %in% c("all", "hmr", "1b"))
  stop("--pop must be 'all', 'hmr', or '1b'")

CAP <- max(1L, as.integer(floor(N * PCT)))
if (POP == "hmr") {
  msg("target %d GSEs from variant 1a (any human/mouse/rat sample), unstratified", N)
} else if (POP == "1b") {
  msg("target %d GSEs from variant 1b, cap %d per organism (%.0f%%)",
      N, CAP, PCT * 100)
} else {
  msg("target %d GSEs, cap %d per organism (%.0f%%)", N, CAP, PCT * 100)
}

con <- open_geometadb()

# Per-GSE organism, from the SAMPLES rather than from gpl.organism. gpl is missing
# rows for common platforms (GPL570 has none despite 5641 series — CLAUDE.md), so
# joining it would silently drop whole swathes of the corpus. MIN() just picks a
# deterministic representative for a series whose samples disagree; this is a
# stratification key, not a biological claim about the series.
#
# SuperSeries deliberately remain in the candidate population. Stage 1 labels all
# GEO records, including umbrella records; annotate_one() stores their deterministic
# series_type so they can be filtered or studied without dropping them here.
msg("building per-GSE organism index (one pass over gse_gsm x gsm, ~1 min) ...")
#
# h/m/r membership uses EXACT organism equality, not LIKE. LIKE also matches the
# mixed strings ("Homo sapiens; Mus musculus" — xenografts and co-culture) and
# yields 227,582 series against the 227,005 CLAUDE.md records for variant 1a. The
# 577-series gap is real and arguably belongs in 1a, but this selector's job is to
# sample the population as DEFINED, not to relitigate its boundary; matching the
# documented count keeps the partition arithmetic checkable.
cand <- dbGetQuery(con, sprintf("
  SELECT g.gse             AS gse,
         MIN(m.organism_ch1) AS organism,
         COUNT(*)          AS n_samples,
         MAX(m.organism_ch1 = 'Homo sapiens')       AS is_human,
         MAX(m.organism_ch1 = 'Mus musculus')       AS is_mouse,
         MAX(m.organism_ch1 = 'Rattus norvegicus')  AS is_rat
  FROM gse_gsm g
  JOIN gsm m ON m.gsm = g.gsm
  GROUP BY g.gse
  HAVING COUNT(*) >= %d", MIN_N))
dbDisconnect(con)
msg("  %d candidate series across %d organism strings",
    nrow(cand), length(unique(cand$organism)))

cand <- cand[!is.na(cand$organism) & nzchar(cand$organism), ]

# Never draw something the reanalysis set already holds: those rows may already be
# annotated, and a "fresh" test set that silently reuses them tests the resume
# filter rather than the schema.
for (f in EXCL) {
  if (!file.exists(f)) next
  prev <- toupper(trimws(readLines(f)))
  prev <- unique(prev[grepl("^GSE[0-9]+$", prev)])
  before <- nrow(cand)
  cand <- cand[!cand$gse %in% prev, ]
  msg("  excluded %d already in %s (%d -> %d)",
      before - nrow(cand), f, before, nrow(cand))
}

set.seed(SEED)

if (POP == "hmr") {
  # Variant 1a: any human, mouse, or rat sample. Drawn UNSTRATIFIED, unlike the
  # all-GEO set above, because within 1a the three organisms share one condition
  # vocabulary (disease/injury/physiological_state) and one prompt — rat is not a
  # distinct failure mode the way a plant is in 1b. Capping species here would buy
  # coverage of a boundary that does not exist and cost representativeness of the
  # population the prompt actually runs against.
  #
  # Consequence to read the results with: at the natural mix (human 54%, mouse 41%,
  # rat 2.7%, multi 1.9%) a 500-draw holds only ~13 rat and ~9 mixed-organism
  # series. That is enough to spot a systematic rat failure, NOT enough to estimate
  # a per-organism error rate. Draw a rat-only set if that is the question.
  cand <- cand[cand$is_human == 1 | cand$is_mouse == 1 | cand$is_rat == 1, ]
  msg("  variant 1a population after filters: %d series", nrow(cand))
  if (nrow(cand) < N) stop(sprintf("only %d candidates, wanted %d", nrow(cand), N))

  sel <- sample(cand$gse, N)
  used <- unique(cand$organism[match(sel, cand$gse)])

  n_lab <- function(v) sum(v[match(sel, cand$gse)] == 1)
  msg("  drew %d: %d human, %d mouse, %d rat (labels overlap on mixed series)",
      length(sel), n_lab(cand$is_human), n_lab(cand$is_mouse), n_lab(cand$is_rat))
} else {

if (POP == "1b") {
  cand <- cand[cand$is_human == 0 & cand$is_mouse == 0 & cand$is_rat == 0, ]
  msg("  variant 1b population after test-only MIN_N/metadata filters: %d series",
      nrow(cand))
  if (nrow(cand) < N) stop(sprintf("only %d candidates, wanted %d", nrow(cand), N))
}

# Organism visiting order: random, weighted by sqrt(count). Weighting by raw count
# would put human and mouse first every time and then fill the rest arbitrarily;
# uniform weighting would make a 3-series organism as likely as a 128k one and the
# set would be almost entirely obscure. sqrt splits the difference — the major
# model organisms usually appear, but so does the tail, which is where an
# all-species schema actually breaks.
by_org  <- split(cand$gse, cand$organism)
sizes   <- lengths(by_org)
order_w <- sample(names(by_org), length(by_org), prob = sqrt(sizes))

sel <- character()
used <- character()
for (org in order_w) {
  if (length(sel) >= N) break
  pool <- by_org[[org]]
  take <- min(CAP, length(pool), N - length(sel))
  sel  <- c(sel, sample(pool, take))
  used <- c(used, org)
}

if (length(sel) < N)
  msg("  WARNING: only %d selected, wanted %d", length(sel), N)
}

sel <- sort(sel)
writeLines(sel, OUT)

tab <- table(cand$organism[match(sel, cand$gse)])
tab <- sort(tab, decreasing = TRUE)
msg("wrote %d GSEs from %d organisms to %s", length(sel), length(used), OUT)
msg("max share: %.0f%% (%s)", 100 * max(tab) / length(sel), names(tab)[1])
for (i in seq_along(tab))
  msg("  %-45s %d", names(tab)[i], tab[i])
