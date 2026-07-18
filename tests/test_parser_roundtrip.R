#!/usr/bin/env Rscript
# Correctness test for the SOFT parser: re-harvest series that ALREADY exist in
# the local snapshot and confirm the parsed rows reproduce the stored rows.
#
#   Rscript tests/test_parser_roundtrip.R [GSE ...]
#
# GEO records change after a snapshot is taken, so a raw diff is noisy. Two
# kinds of difference are expected and NOT parser bugs:
#   * dynamic fields -- "contact" is rendered from the submitter's LIVE profile
#     and "series_id" grows as a sample joins new series; both vary over time
#     independently of the record. Reported as (info), never fail.
#   * revised records -- if a row's last_update_date now differs from the stored
#     value, the record was edited in GEO since the snapshot (new pubmed_id,
#     retitled, added files, ...). Content diffs on such rows are (drift).
# A content mismatch on an UNCHANGED row, in a non-dynamic field, is a real BUG.

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R", "fetchSoft.R", "harvestGSE.R", "harvestGPL.R"))
    source(file.path("R", f))

db_file <- file.path("data", "GEOmetadb.sqlite")
gse_ids <- commandArgs(trailingOnly = TRUE)
if (!length(gse_ids)) gse_ids <- c("GSE810", "GSE1", "GSE3", "GSE951")

con <- dbConnect(SQLite(), db_file)
on.exit(dbDisconnect(con))

norm    <- function(x) { x <- as.character(x); x[is.na(x)] <- ""; x }
dynamic <- c("contact", "series_id")            # vary over time, independent of record
## personal-name format ("First Last" vs "First,,Last") drifted upstream; ignore it
name_norm <- function(x) gsub(",,", " ", x, fixed = TRUE)

bugs <- 0L; drifts <- 0L; infos <- 0L
check <- function(tbl, acc, col, got, exp, revised) {
    a <- name_norm(got); b <- name_norm(exp)
    if (identical(a, b)) return(invisible())
    kind <- if (col %in% dynamic) "info" else if (revised) "drift" else "BUG"
    if (kind == "BUG")   bugs   <<- bugs   + 1L
    if (kind == "drift") drifts <<- drifts + 1L
    if (kind == "info")  infos  <<- infos  + 1L
    cat(sprintf("  [%s.%s %s] %s\n    parsed: %s\n    stored: %s\n",
                tbl, col, acc, kind, substr(got, 1, 150), substr(exp, 1, 150)))
}

for (acc in gse_ids) {
    cat(sprintf("\n=== %s ===\n", acc))
    h  <- .harvest_one(acc, api_key = Sys.getenv("NCBI_API_KEY"))
    db <- dbGetQuery(con, sprintf("SELECT * FROM gse WHERE gse='%s'", acc))

    revised <- !identical(norm(h$gse$last_update_date), norm(db$last_update_date))
    if (revised) cat("  (record revised since snapshot: last_update ",
                     norm(db$last_update_date), " -> ", norm(h$gse$last_update_date), ")\n", sep = "")
    for (col in .GSE_COLS)
        check("gse", acc, col, norm(h$gse[[col]]), norm(db[[col]]), revised)

    if (length(h$gsm)) {
        g <- h$gsm[[1]]; ga <- g$gsm
        dbg <- dbGetQuery(con, sprintf("SELECT * FROM gsm WHERE gsm='%s'", ga))
        if (nrow(dbg)) {
            grev <- !identical(norm(g$last_update_date), norm(dbg$last_update_date))
            for (col in .GSM_COLS)
                check("gsm", ga, col, norm(g[[col]]), norm(dbg[[col]]), grev)
        } else cat(sprintf("  (sample %s not in DB, skipping gsm check)\n", ga))
    }
}

cat(sprintf("\n%s: %d real bug(s); %d drift + %d dynamic diff(s) ignored\n",
            if (bugs == 0) "PASS" else "FAIL", bugs, drifts, infos))
quit(status = if (bugs == 0) 0 else 1)
