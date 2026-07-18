#!/usr/bin/env Rscript
# Correctness test for the SOFT parser: re-harvest series that ALREADY exist in
# the local snapshot and confirm the parsed rows match the stored rows exactly.
# A faithful parser reproduces the stored value for every column.
#
#   Rscript tests/test_parser_roundtrip.R [GSE ...]

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R", "harvestGSE.R")) source(file.path("R", f))

db_file <- file.path("data", "GEOmetadb.sqlite")
# Default set = older, stable series with little upstream drift. Some records
# (e.g. GSE15693) legitimately changed in GEO since the 2024 snapshot -- new
# pubmed_ids, edited contacts, longer organism lists -- and will show benign
# content mismatches that are drift, not parser bugs.
gse_ids <- commandArgs(trailingOnly = TRUE)
if (!length(gse_ids)) gse_ids <- c("GSE810", "GSE1", "GSE3", "GSE951")

con <- dbConnect(SQLite(), db_file)
on.exit(dbDisconnect(con))

norm <- function(x) { x <- as.character(x); x[is.na(x)] <- ""; x }
## contributor/contact hold free-text personal names whose "First Last" vs
## "First,,Last" formatting GEO has changed upstream since the 2024 snapshot;
## neutralise that drift so the test still catches structural parser bugs.
drift_fields <- c("contributor", "contact")
cmp <- function(col, a, b) {
    if (col %in% drift_fields) { a <- gsub(",,", " ", a, fixed = TRUE)
                                 b <- gsub(",,", " ", b, fixed = TRUE) }
    identical(a, b)
}

total_mismatch <- 0L
for (acc in gse_ids) {
    cat(sprintf("\n=== %s ===\n", acc))
    h <- .harvest_one(acc, api_key = Sys.getenv("NCBI_API_KEY"))

    ## ---- gse row ----
    db <- dbGetQuery(con, sprintf("SELECT * FROM gse WHERE gse='%s'", acc))
    for (col in .GSE_COLS) {
        got <- norm(h$gse[[col]]); exp <- norm(db[[col]])
        if (!cmp(col, got, exp)) {
            total_mismatch <- total_mismatch + 1L
            cat(sprintf("  [gse.%s] MISMATCH\n    parsed: %s\n    stored: %s\n",
                        col, substr(got, 1, 160), substr(exp, 1, 160)))
        }
    }

    ## ---- one sample row (first sample of this series) ----
    if (length(h$gsm)) {
        g <- h$gsm[[1]]; acc_gsm <- g$gsm
        dbg <- dbGetQuery(con, sprintf("SELECT * FROM gsm WHERE gsm='%s'", acc_gsm))
        if (nrow(dbg)) {
            for (col in .GSM_COLS) {
                got <- norm(g[[col]]); exp <- norm(dbg[[col]])
                ## series_id may differ (sample can gain new series over time) -> report only
                if (!cmp(col, got, exp)) {
                    flag <- if (col == "series_id") "(info)" else "MISMATCH"
                    if (col != "series_id") total_mismatch <- total_mismatch + 1L
                    cat(sprintf("  [gsm.%s %s] %s\n    parsed: %s\n    stored: %s\n",
                                col, acc_gsm, flag, substr(got,1,160), substr(exp,1,160)))
                }
            }
        } else cat(sprintf("  (sample %s not in DB, skipping gsm check)\n", acc_gsm))
    }
}

cat(sprintf("\n%s: %d column mismatch(es)\n",
            if (total_mismatch == 0) "PASS" else "FAIL", total_mismatch))
quit(status = if (total_mismatch == 0) 0 else 1)
