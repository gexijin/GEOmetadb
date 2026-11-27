#!/usr/bin/env Rscript

# select_gses.R — choose the test set: GSEs present in BOTH an ARCHS4 organism
# matrix and GEOmetadb, sized so a DESeq2 reanalysis is meaningful but quick.
# Writes the accession list to data/selected_gses.txt (one per line).
#
# Sampling is seeded, so the set is reproducible across runs.
#
# Usage:
#   Rscript R/select_gses.R                                   100 human, overwrite
#   Rscript R/select_gses.R --organism mouse --n 200 --append
#   Rscript R/select_gses.R --n 250 --out data/stage2_first500_gses.txt
#
# --append keeps the existing file and adds to it, so the human and mouse halves
# of the set are built by two independent seeded runs.

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/geomine_common.R")

args <- commandArgs(trailingOnly = TRUE)
argv <- function(flag, default) {
  i <- which(args == flag)
  if (length(i) && length(args) > i[1]) args[i[1] + 1] else default
}

ORGANISM <- argv("--organism", "human")
N        <- as.integer(argv("--n", "100"))
SEED     <- as.integer(argv("--seed", "42"))
APPEND   <- "--append" %in% args
MIN_N    <- 6L     # enough samples for a two-group comparison with replication
MAX_N    <- 40L    # keep counts reads and DESeq2 fast across a large batch
OUT      <- argv("--out", "data/selected_gses.txt")

if (!ORGANISM %in% names(ARCHS4_H5))
  stop("unknown organism '", ORGANISM, "' (have: ",
       paste(names(ARCHS4_H5), collapse = ", "), ")", call. = FALSE)
if (!file.exists(ARCHS4_H5[[ORGANISM]]))
  stop("ARCHS4 ", ORGANISM, " h5 not found: ", ARCHS4_H5[[ORGANISM]], call. = FALSE)

msg("reading ARCHS4 %s series index ...", ORGANISM)
a4 <- archs4_series(ARCHS4_H5[[ORGANISM]])
a4 <- a4[a4$n_archs4 >= MIN_N & a4$n_archs4 <= MAX_N, ]
msg("  %d ARCHS4 %s series in [%d,%d] samples", nrow(a4), ORGANISM, MIN_N, MAX_N)

con <- open_geometadb()
in_geo <- dbGetQuery(con, "SELECT gse FROM gse")$gse
dbDisconnect(con)
cand <- a4[a4$gse %in% in_geo, ]
msg("  %d also in GEOmetadb", nrow(cand))

# Never re-select something already listed: a mixed-organism series appears in
# both ARCHS4 matrices, so appending mouse to a human set would otherwise
# duplicate accessions and annotate them twice.
existing <- if (APPEND && file.exists(OUT)) toupper(trimws(readLines(OUT))) else character()
existing <- unique(existing[grepl("^GSE[0-9]+$", existing)])
if (length(existing)) {
  cand <- cand[!cand$gse %in% existing, ]
  msg("  %d after excluding %d already listed", nrow(cand), length(existing))
}

set.seed(SEED)
sel <- cand[sample(nrow(cand), min(N, nrow(cand))), ]
sel <- sel[order(sel$gse), ]
if (nrow(sel) < N)
  msg("  WARNING: only %d candidates available, wanted %d", nrow(sel), N)

writeLines(c(existing, sel$gse), OUT)
msg("wrote %d new %s GSEs (%d total) to %s (ARCHS4 samples: median %d, range %d-%d)",
    nrow(sel), ORGANISM, length(existing) + nrow(sel), OUT,
    as.integer(median(sel$n_archs4)), min(sel$n_archs4), max(sel$n_archs4))
