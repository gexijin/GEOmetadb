#!/usr/bin/env Rscript

# label_routing.R — the single source of truth for the Stage-1a/1b partition.
#
# The population boundary is intentionally the exact one used for the completed
# Stage 1a sweep and documented in AGENTS.md:
#
#   1a: at least one sample whose organism_ch1 is exactly human, mouse, or rat
#   1b: every other GSE, including mixed organism strings and GSEs with no samples
#
# Do not normalize genera or infer hosts here. Doing so would move already-labelled
# rows across the boundary. The two selectors below consume the same index so the
# populations cannot drift apart.

HMR_ORGANISMS <- c("Homo sapiens", "Mus musculus", "Rattus norvegicus")
LABEL_PROMPT_VARIANTS <- c("1a", "1b")

# The measured 1a/1b partition of every GEOmetadb snapshot Stage 1 has been run
# against, keyed by the metaInfo creation timestamp that geometadb_snapshot() reads.
# GEOmetadb updates are additive (series already present are never modified), so
# each newer snapshot is a superset of the previous one. Registering a snapshot
# here is a deliberate act: measure the triple with build_gse_label_index() and
# record it, so selectors and preflights can still refuse a silently changed
# population instead of launching paid work over a partial or overlapping list.
KNOWN_LABEL_PARTITIONS <- list(
  "2026-07-19 18:53:21" = c(total = 289746L, "1a" = 227005L, "1b" = 62741L),
  "2026-09-14 14:14:50" = c(total = 295925L, "1a" = 232474L, "1b" = 63451L),
  # The 2026-11-25 file was REPAIRED IN PLACE without changing its metaInfo
  # timestamp: the upstream 2024-03-06 snapshot lacked gsm rows for ~4,100 series
  # made public Feb-Mar 2024, and the repair added them (gsm 8,814,077 -> 8,852,718).
  # 1,390 sample-less series then route 1b -> 1a. Pre-repair the triple was
  # 301634/237400/64234; that copy is deliberately REFUSED now, because labelling
  # against it would undo the relabel of the repaired series.
  "2026-11-25 11:32:45" = c(total = 301634L, "1a" = 238790L, "1b" = 62844L))

label_partition_counts <- function(idx) {
  c(total = nrow(idx),
    "1a" = sum(idx$prompt_variant == "1a"),
    "1b" = sum(idx$prompt_variant == "1b"))
}

# Stop unless `idx` reproduces the registered partition for `snapshot`. Returns the
# expected triple invisibly so callers can print it.
assert_label_partition <- function(idx, snapshot) {
  got <- label_partition_counts(idx)
  fmt <- function(x) sprintf("total=%d 1a=%d 1b=%d", x[["total"]], x[["1a"]], x[["1b"]])
  # Registration stays a deliberate hand edit; print the exact entry so it is a paste.
  entry <- sprintf('  "%s" = c(total = %dL, "1a" = %dL, "1b" = %dL)',
                   snapshot, got[["total"]], got[["1a"]], got[["1b"]])
  expected <- KNOWN_LABEL_PARTITIONS[[snapshot]]
  if (is.null(expected))
    stop(sprintf(paste0(
      "GEOmetadb snapshot '%s' is not registered in KNOWN_LABEL_PARTITIONS ",
      "(measured %s); measure and register it before launching paid Stage-1 work. ",
      "After checking the counts, add to R/label_routing.R:\n%s"),
      snapshot, fmt(got), entry), call. = FALSE)
  if (!identical(as.integer(got[names(expected)]), as.integer(expected)))
    stop(sprintf(paste0(
      "unexpected snapshot partition for '%s': measured %s, registered %s. ",
      "Usually the file changed under the same metaInfo timestamp (an in-place repair); ",
      "otherwise suspect the routing code. ",
      "If that is understood, replace the entry in R/label_routing.R with:\n%s"),
      snapshot, fmt(got), fmt(expected), entry), call. = FALSE)
  invisible(expected)
}

# Classify a sample vector using the frozen exact-match boundary. Empty vectors
# are valid and route to 1b: Stage 1 labels every GEO Series, including records
# that have study metadata but no joinable GSM rows.
label_prompt_variant <- function(organisms) {
  if (any(organisms %in% HMR_ORGANISMS, na.rm = TRUE)) "1a" else "1b"
}

build_gse_label_index <- function(con) {
  all_gses <- DBI::dbGetQuery(con, "SELECT gse FROM gse")$gse
  hmr <- DBI::dbGetQuery(con, "
    SELECT DISTINCT x.gse
    FROM gse_gsm x
    JOIN gsm s ON s.gsm=x.gsm
    WHERE s.organism_ch1 IN ('Homo sapiens','Mus musculus','Rattus norvegicus')")$gse

  all_gses <- unique(all_gses[grepl("^GSE[0-9]+$", all_gses)])
  hmr <- unique(hmr[grepl("^GSE[0-9]+$", hmr)])
  if (!all(hmr %in% all_gses))
    stop("Stage-1 routing found an h/m/r GSE absent from the gse table", call. = FALSE)

  out <- data.frame(
    gse = all_gses,
    prompt_variant = ifelse(all_gses %in% hmr, "1a", "1b"),
    stringsAsFactors = FALSE)
  out <- out[order(as.numeric(sub("^GSE", "", out$gse))), , drop = FALSE]
  rownames(out) <- NULL
  out
}

# The full join is expensive and the source DB is a fixed snapshot. Cache the
# exact partition against the GEOmetadb mtime; a different snapshot rebuilds it.
# The cache file is named after the database file, so the labelled snapshot that
# Stage 2 stays pinned to and a newer snapshot used for incremental Stage-1 updates
# each keep their own index instead of rebuilding the join every time GEOMINE_GEOMETADB
# switches between them.
label_index_cache_path <- function(db_path) {
  stem <- sub("\\.sqlite$", "", basename(db_path))
  if (identical(stem, "GEOmetadb")) return("data/cache/gse_label_index.rds")
  file.path("data/cache", sprintf("gse_label_index_%s.rds", stem))
}

gse_label_index <- function(con, db_path = "data/GEOmetadb/GEOmetadb.sqlite",
                            cache_path = label_index_cache_path(db_path),
                            rebuild = FALSE) {
  key <- tryCatch(as.character(file.mtime(db_path)), error = function(e) NA_character_)
  if (!rebuild && file.exists(cache_path)) {
    idx <- tryCatch(readRDS(cache_path), error = function(e) NULL)
    if (!is.null(idx) && identical(attr(idx, "db_mtime"), key) &&
        identical(names(idx), c("gse", "prompt_variant")) &&
        !anyDuplicated(idx$gse) &&
        all(idx$prompt_variant %in% LABEL_PROMPT_VARIANTS)) return(idx)
  }

  idx <- build_gse_label_index(con)
  attr(idx, "db_mtime") <- key
  dir.create(dirname(cache_path), recursive = TRUE, showWarnings = FALSE)
  tryCatch(saveRDS(idx, cache_path), error = function(e) NULL)
  idx
}
