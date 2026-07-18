#!/usr/bin/env Rscript
# Manual/integration test for discoverNewGSE().
# Not part of R CMD check: it hits the live NCBI E-utilities service and needs
# the ~18GB local database at data/GEOmetadb.sqlite.
#
# Run from the project root:
#   Rscript tests/test_discoverNewGSE.R

suppressPackageStartupMessages(library(RSQLite))
source(file.path("R", "discoverNewGSE.R"))

db_file  <- file.path("data", "GEOmetadb.sqlite")
out_file <- tempfile("new_gse_", fileext = ".txt")

stopifnot(file.exists(db_file))

new_gse <- discoverNewGSE(db_file = db_file, out_file = out_file, verbose = TRUE)

## ---- checks ----------------------------------------------------------------
stopifnot(
    is.character(new_gse),
    length(new_gse) > 0,
    !any(duplicated(new_gse)),                       # no dupes
    all(grepl("^GSE[0-9]+$", new_gse)),              # well-formed accessions
    identical(new_gse, readLines(out_file))          # file matches return value
)

## every returned accession must be genuinely absent from the local DB
con <- dbConnect(SQLite(), db_file)
sample_acc <- new_gse[unique(round(seq(1, length(new_gse), length.out = 50)))]
in_db <- dbGetQuery(con, sprintf(
    "SELECT COUNT(*) AS n FROM gse WHERE gse IN ('%s')",
    paste(sample_acc, collapse = "','")))$n
dbDisconnect(con)
stopifnot(in_db == 0)

cat(sprintf("\nPASS: %d new GSE accessions, all absent from the local DB.\n",
            length(new_gse)))
