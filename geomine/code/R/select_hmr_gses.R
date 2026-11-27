#!/usr/bin/env Rscript

# Build the frozen Stage-1a production work list: every GEO series with at least
# one sample whose organism_ch1 is exactly human, mouse, or rat. Stage 1a has
# already been run over this population (227,005 series on the 2026-07-19 snapshot;
# the registered partition for the current snapshot is in KNOWN_LABEL_PARTITIONS);
# do not broaden its boundary. Incremental updates use R/select_stage1_update.R.
#
# Usage:
#   Rscript R/select_hmr_gses.R
#   Rscript R/select_hmr_gses.R --rebuild

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/geomine_common.R")
source("R/label_routing.R")

args <- commandArgs(trailingOnly = TRUE)
REBUILD <- "--rebuild" %in% args
OUT <- "data/hmr_gses_all.txt"

con <- open_geometadb()
msg("building the shared exact Stage-1a/1b population index ...")
idx <- gse_label_index(con, db_path = GEOMETADB, rebuild = REBUILD)
dbDisconnect(con)

sel <- idx$gse[idx$prompt_variant == "1a"]

# Refuse a silently changed population: the partition must match the registered
# triple for this snapshot (see KNOWN_LABEL_PARTITIONS in R/label_routing.R).
assert_label_partition(idx, geometadb_snapshot())

writeLines(sel, OUT)
msg("  %d h/m/r Stage-1a series written to %s", length(sel), OUT)
