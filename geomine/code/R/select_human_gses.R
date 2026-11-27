#!/usr/bin/env Rscript

# select_human_gses.R — build the Stage-1a PRODUCTION work list for the full
# sweep, human first, in fixed accession order so it can be walked in batches.
#
# This is NOT select_label_gses.R (a small, species-capped DIVERSITY sample for
# testing a schema change) nor select_gses.R (the ARCHS4 reanalysis intersection).
# Here we want the real population, taken deterministically so batch N and batch
# N+1 never overlap and re-running is reproducible:
#
#   * population = every GEO series with at least one 'Homo sapiens' sample
#     (exact organism_ch1 equality, matching the CLAUDE.md h/m/r convention;
#     mixed human/mouse xenograft series are included — they carry human data).
#   * order      = ascending numeric accession (GSE7, GSE8, ... GSE12), so the
#     "first 10k" is a stable prefix and successive batches are the next slices.
#
# Writes the full ordered list once, then a per-batch slice. Stage 1a labels all
# series regardless of platform/organism, so no ARCHS4 or assay filter is applied.
#
# Usage:
#   Rscript R/select_human_gses.R                    # full list + batch 1 (first 10k)
#   Rscript R/select_human_gses.R --batch 2          # next 10k
#   Rscript R/select_human_gses.R --size 10000 --batch 1

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/geomine_common.R")

args <- commandArgs(trailingOnly = TRUE)
argv <- function(flag, default) {
  i <- which(args == flag)
  if (length(i) && length(args) > i[1]) args[i[1] + 1] else default
}

SIZE   <- as.integer(argv("--size", "10000"))
BATCH  <- as.integer(argv("--batch", "1"))
ALL    <- "data/human_gses_all.txt"          # full ordered population (built once)
OUTDIR <- "data"

con <- open_geometadb()
# One row per series that has ANY human sample. Numeric accession order is stored
# so downstream batch slicing is a pure prefix and never depends on re-querying.
msg("querying human-containing series (exact 'Homo sapiens') ...")
hum <- dbGetQuery(con, "
  SELECT DISTINCT g.gse AS gse
  FROM gse_gsm g JOIN gsm m ON m.gsm = g.gsm
  WHERE m.organism_ch1 = 'Homo sapiens'")$gse
dbDisconnect(con)

hum <- hum[grepl("^GSE[0-9]+$", hum)]
hum <- hum[order(as.numeric(sub("^GSE", "", hum)))]
writeLines(hum, ALL)
msg("  %d human series written to %s (ascending accession order)", length(hum), ALL)

n_batches <- ceiling(length(hum) / SIZE)
if (BATCH < 1L || BATCH > n_batches)
  stop(sprintf("--batch %d out of range 1..%d (%d series / %d per batch)",
               BATCH, n_batches, length(hum), SIZE), call. = FALSE)

lo <- (BATCH - 1L) * SIZE + 1L
hi <- min(BATCH * SIZE, length(hum))
slice <- hum[lo:hi]
out <- file.path(OUTDIR, sprintf("human_batch_%02d.txt", BATCH))
writeLines(slice, out)
msg("batch %d/%d: %d GSEs [%s .. %s] -> %s",
    BATCH, n_batches, length(slice), slice[1], slice[length(slice)], out)
