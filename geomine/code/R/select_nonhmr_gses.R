#!/usr/bin/env Rscript

# Build the Stage-1b production work list: the exact complement of the completed
# 227,005-series Stage 1a population. This includes every GSE with no exact human,
# mouse, or rat sample and every GSE with no joinable samples at all.
#
# Usage:
#   Rscript R/select_nonhmr_gses.R
#   Rscript R/select_nonhmr_gses.R --rebuild

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/geomine_common.R")
source("R/label_routing.R")

args <- commandArgs(trailingOnly = TRUE)
REBUILD <- "--rebuild" %in% args
OUT <- "data/non_hmr_gses_all.txt"

con <- open_geometadb()
msg("building the shared exact Stage-1a/1b population index ...")
idx <- gse_label_index(con, db_path = GEOMETADB, rebuild = REBUILD)
dbDisconnect(con)

sel <- idx$gse[idx$prompt_variant == "1b"]

# The registered partition for this snapshot (KNOWN_LABEL_PARTITIONS) pins the
# population. Refuse a silently changed population instead of launching paid work
# over a partial or overlapping list.
assert_label_partition(idx, geometadb_snapshot())

writeLines(sel, OUT)
msg("  %d non-h/m/r Stage-1b series written to %s", length(sel), OUT)
