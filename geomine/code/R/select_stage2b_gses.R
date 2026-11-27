#!/usr/bin/env Rscript

# Enumerate Stage-2b candidates directly from the supported platform matrices.
# Stage 1 and the Stage-2a store are deliberately not consulted.

source("R/stage2b_common.R")

atomic_write_table <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("stage2b-units-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.table(x, tmp, sep = "\t", quote = FALSE, row.names = FALSE, na = "")
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
}

atomic_write_lines <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("stage2b-gses-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(x, tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
}

args <- commandArgs(trailingOnly = TRUE)
units_path <- if (length(args) >= 1L) args[[1]] else "data/stage2b_units_all.tsv"
gses_path <- if (length(args) >= 2L) args[[2]] else "data/stage2b_gses_all.txt"

geo <- open_geometadb()
on.exit(dbDisconnect(geo), add = TRUE)
units <- enumerate_analysis_units(geo)
cfg_i <- match(units$platform, STAGE2B_PLATFORM_MAP$platform)
out <- data.frame(
  analysis_id = units$analysis_id,
  gse = units$gse,
  platform = units$platform,
  gpl = STAGE2B_PLATFORM_MAP$gpl[cfg_i],
  array = STAGE2B_PLATFORM_MAP$array[cfg_i],
  organism = units$organism,
  n_samples = units$n_matrix,
  gsms_json = units$gsms_json,
  stringsAsFactors = FALSE)
atomic_write_table(out, units_path)
atomic_write_lines(sort(unique(out$gse)), gses_path)

summary <- aggregate(cbind(units = rep(1L, nrow(out)), samples = out$n_samples),
                     list(gpl = out$gpl, organism = out$organism), sum)
cat(sprintf("wrote %d platform-specific units (%d unique GSEs)\n",
            nrow(out), length(unique(out$gse))))
print(summary, row.names = FALSE)
cat("units: ", units_path, "\nGSEs:  ", gses_path, "\n", sep = "")
