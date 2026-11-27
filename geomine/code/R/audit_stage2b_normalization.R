#!/usr/bin/env Rscript

# Quick, reproducible scale audit. Value ranges can distinguish log2/RMA-like
# matrices from raw-intensity matrices, but cannot prove that RMA specifically
# was used, so the report keeps processing-text evidence separate.

source("R/execute_limma.R")

n_units <- as.integer(Sys.getenv("STAGE2B_AUDIT_UNITS_PER_PLATFORM", "30"))
n_samples <- as.integer(Sys.getenv("STAGE2B_AUDIT_SAMPLES_PER_UNIT", "4"))
n_probes <- as.integer(Sys.getenv("STAGE2B_AUDIT_PROBES", "1024"))
if (anyNA(c(n_units, n_samples, n_probes)) || any(c(n_units, n_samples, n_probes) < 1L))
  stop("audit sample sizes must be positive integers", call. = FALSE)

atomic_write_table <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("stage2b-audit-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.table(x, tmp, sep = "\t", quote = FALSE, row.names = FALSE, na = "")
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
}

geo <- open_geometadb()
on.exit(dbDisconnect(geo), add = TRUE)
units <- enumerate_analysis_units(geo)
set.seed(20260722)
chosen <- do.call(rbind, lapply(split(units, units$platform), function(x)
  x[sample.int(nrow(x), min(n_units, nrow(x))), , drop = FALSE]))

rows <- vector("list", nrow(chosen))
for (platform in unique(chosen$platform)) {
  cfg <- stage2b_platform(platform)
  h5 <- cfg$h5file[[1]]
  h5_gsms <- as.character(rhdf5::h5read(h5, "meta/samples/geo_accession"))
  processing <- as.character(rhdf5::h5read(h5, "meta/samples/data_processing"))
  dims <- rhdf5::h5ls(h5)$dim[rhdf5::h5ls(h5)$name == "expression"]
  n_probe_total <- as.integer(strsplit(dims, " x ", fixed = TRUE)[[1]][2])
  probe_i <- sort(sample.int(n_probe_total, min(n_probes, n_probe_total)))
  for (i in which(chosen$platform == platform)) {
    gsms <- as.character(fromJSON(chosen$gsms_json[[i]]))
    gsms <- sample(gsms, min(n_samples, length(gsms)))
    sample_i <- match(gsms, h5_gsms)
    if (anyNA(sample_i)) stop("audit GSM missing from matrix", call. = FALSE)
    ord <- order(sample_i)
    x <- rhdf5::h5read(h5, "data/expression",
                       index = list(sample_i[ord], probe_i))
    x <- x[order(ord), , drop = FALSE]
    row_class <- vapply(seq_len(nrow(x)),function(j)
      stage2b_sample_scale(x[j,])$scale_class,character(1))
    unit_class <- stage2b_combine_sample_classes(row_class)
    finite <- as.numeric(x[is.finite(x)])
    dp <- processing[sample_i]
    rows[[i]] <- data.frame(
      analysis_id = chosen$analysis_id[[i]], gse = chosen$gse[[i]],
      platform = platform, gpl = cfg$gpl[[1]], organism = cfg$organism[[1]],
      sampled_samples = nrow(x), sampled_probes = ncol(x),
      scale_class = unit_class,
      rma_text = any(grepl("rma|robust multi", dp, ignore.case = TRUE)),
      normalization_text = any(grepl(
        "rma|robust multi|normali|quantile|mas[ -]?5|log2|log 2|gcrma",
        dp, ignore.case = TRUE)),
      fraction_nonfinite = mean(!is.finite(x)),
      fraction_negative = if (length(finite)) mean(finite < 0) else NA_real_,
      minimum = if (length(finite)) min(finite) else NA_real_,
      q01 = if (length(finite)) unname(quantile(finite, 0.01)) else NA_real_,
      median = if (length(finite)) median(finite) else NA_real_,
      q99 = if (length(finite)) unname(quantile(finite, 0.99)) else NA_real_,
      maximum = if (length(finite)) max(finite) else NA_real_,
      stringsAsFactors = FALSE)
  }
  rhdf5::H5close()
}
audit <- do.call(rbind, rows)
audit <- audit[order(audit$gpl, audit$analysis_id), , drop = FALSE]
summary <- as.data.frame.matrix(table(audit$gpl, audit$scale_class))
summary$gpl <- rownames(summary); rownames(summary) <- NULL
summary <- summary[, c("gpl", setdiff(names(summary), "gpl")), drop = FALSE]
summary$rma_text_units <- as.integer(tapply(audit$rma_text, audit$gpl, sum)[summary$gpl])
summary$normalization_text_units <- as.integer(
  tapply(audit$normalization_text, audit$gpl, sum)[summary$gpl])
summary$sampled_units <- as.integer(table(audit$gpl)[summary$gpl])

detail_path <- Sys.getenv("STAGE2B_AUDIT_DETAIL",
                          "results/stage2b_normalization_sample.tsv")
summary_path <- Sys.getenv("STAGE2B_AUDIT_SUMMARY",
                           "results/stage2b_normalization_summary.tsv")
atomic_write_table(audit, detail_path)
atomic_write_table(summary, summary_path)
print(summary, row.names = FALSE)
cat("detail:  ", detail_path, "\nsummary: ", summary_path, "\n", sep = "")
