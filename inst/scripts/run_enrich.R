#!/usr/bin/env Rscript
# run_enrich.R -- thin CLI wrapper around enrichGSE() for detached runs.
# Adds bioproject / sra_study / pubmed_title / pubmed_abstract / pubmed_mesh to
# `gse`. Run after updateGEOmetadb() and before finalizeGEOmetadb(). Resumable:
# progress is committed to the cache after every request.
#
#   Rscript inst/scripts/run_enrich.R [DB] [CACHE] [REFRESH_PMID]
#     DB            working copy to enrich   (default data/GEOmetadb_update.sqlite)
#     CACHE         fetch cache              (default data/enrich_cache.sqlite)
#     REFRESH_PMID  TRUE merges NCBI's current PubMed IDs into gse.pubmed_id
#                   before fetching papers   (default FALSE)
#
# Set NCBI_API_KEY (from your login shell) first; NCBI_EMAIL is optional.
#   nohup Rscript inst/scripts/run_enrich.R > "$SCRATCH_DIR/enrich.log" 2>&1 < /dev/null & disown

suppressPackageStartupMessages(library(RSQLite))
source(file.path("R", "enrichGSE.R"))

a     <- commandArgs(trailingOnly = TRUE)
db    <- if (length(a) >= 1) a[1] else file.path("data", "GEOmetadb_update.sqlite")
cache <- if (length(a) >= 2) a[2] else file.path(dirname(db), "enrich_cache.sqlite")
log_dir <- Sys.getenv("SCRATCH_DIR", dirname(cache))
refresh <- length(a) >= 3 && toupper(a[3]) %in% c("TRUE", "T", "1", "YES")

enrichGSE(db = db, cache = cache, log_dir = log_dir, refresh_pubmed_id = refresh)
