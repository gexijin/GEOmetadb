#################################################################################
## finalizeGEOmetadb function:
## Optimize a freshly-updated working copy for distribution and sanity-check it.
## Runs (in order): flush WAL -> VACUUM (defragment + reclaim free pages) ->
## ANALYZE (refresh query-planner statistics) -> integrity_check, then reports
## table counts and file size and optionally gzips the file.
##
## VACUUM rewrites the entire file, so it needs free scratch space ~= the DB size
## and is I/O-heavy; on a ~20GB DB it takes a few minutes. ANALYZE is cheap. The
## payoff is a defragmented file (faster reads for downloaders) with fresh stats
## (correct query plans after the row counts grew) -- verified: indexed lookups
## stay sub-millisecond; scans slow only in proportion to the added rows.
##
## The final SWAP + HOST steps are intentionally NOT automated (they change the
## public download); this function prints them instead.
##
## Args:
##   db       working copy to finalize.
##   vacuum   run VACUUM (default TRUE).
##   analyze  run ANALYZE (default TRUE).
##   gzip     also write <db>.gz for hosting (default FALSE; slow on big files).
##   cache    enrich_cache.sqlite with GEO's per-series sample counts (from
##            enrichGSE); lets the completeness check tell expected sample-less
##            series from real gaps and compare link counts with GEO.
##
## Completeness check (before VACUUM): counts series whose sample links
## disagree with GEO (none / dangling / fewer or more than GEO's n_samples),
## series with samples but no platform link, and samples in no series. The
## counts are written to metaInfo ("completeness: ..." rows, plus
## "completeness check date") and a warning is raised if any of the first five
## is non-zero -- run repairGSE() before distributing.
##
## Returns (invisibly): list(integrity, gse, gsm, gpl, size_bytes, gzip,
## completeness).
#################################################################################

finalizeGEOmetadb <-
function(db      = file.path("data", "GEOmetadb_update.sqlite"),
         vacuum  = TRUE,
         analyze = TRUE,
         gzip    = FALSE,
         cache   = file.path(dirname(db), "enrich_cache.sqlite"),
         verbose = TRUE) {

    say <- function(...) if (verbose) message(sprintf(...))
    if (!file.exists(db)) stop("DB not found: ", db)

    con <- dbConnect(SQLite(), db)
    on.exit(dbDisconnect(con), add = TRUE)

    dbExecute(con, "PRAGMA journal_mode=DELETE")   # flush WAL, drop -wal/-shm sidecars

    ## The upstream schema ships geoConvert (the largest table, ~39M rows) with
    ## NO index, so every geoConvert() call is a full scan. Add one matching the
    ## query shape in R/geoConvert.R (WHERE to_type=? AND from_acc IN (...)).
    ## Idempotent; SQLite maintains it automatically on later loads.
    say("ensuring index geoConvert_from_idx on geoConvert(from_acc, to_type)...")
    dbExecute(con, "CREATE INDEX IF NOT EXISTS geoConvert_from_idx ON geoConvert (from_acc, to_type)")

    ## ---- completeness: sample links vs GEO -------------------------------
    say("checking completeness (sample links vs GEO)...")
    comp <- .completeness_counts(con, cache)
    for (k in names(comp)) say("  %-40s %s", k, format(comp[[k]], big.mark = ","))
    if (!attr(comp, "geo_counts_known"))
        say("  (no GEO sample counts in %s: run enrichGSE() for the full check)", cache)
    dbExecute(con, "DELETE FROM metaInfo WHERE name LIKE 'completeness%'")
    dbAppendTable(con, "metaInfo", data.frame(
        name  = c("completeness check date", paste("completeness:", gsub("_", " ", names(comp)))),
        value = c(format(Sys.Date()), as.character(comp)), stringsAsFactors = FALSE))
    bad <- comp[1:5]; bad <- bad[!is.na(bad) & bad > 0]
    if (length(bad))
        warning("incomplete series: ", paste(names(bad), bad, sep = "=", collapse = ", "),
                " -- run repairGSE() before distributing.", call. = FALSE)

    if (vacuum)  { say("VACUUM (defragment/reclaim; rewrites the whole file)..."); dbExecute(con, "VACUUM") }
    if (analyze) { say("ANALYZE (refresh query-planner stats)...");                 dbExecute(con, "ANALYZE") }

    ic    <- dbGetQuery(con, "PRAGMA integrity_check")[1, 1]
    n_gse <- dbGetQuery(con, "SELECT COUNT(*) n FROM gse")$n
    n_gsm <- dbGetQuery(con, "SELECT COUNT(*) n FROM gsm")$n
    n_gpl <- dbGetQuery(con, "SELECT COUNT(*) n FROM gpl")$n
    size  <- file.info(db)$size
    say("integrity_check: %s | gse=%d gsm=%d gpl=%d | size=%.1f GB",
        ic, n_gse, n_gsm, n_gpl, size / 1e9)
    if (!identical(ic, "ok"))
        warning("integrity_check did NOT return 'ok' -- inspect before distributing.")

    gz_path <- NA_character_
    if (gzip) {
        gz_path <- paste0(db, ".gz")
        say("gzipping -> %s (streamed; slow on a ~20GB file)...", gz_path)
        status <- system2("gzip", c("-c", shQuote(db)), stdout = gz_path)
        if (!identical(status, 0L)) warning("gzip exited with status ", status)
        else say("wrote %s (%.1f GB)", gz_path, file.info(gz_path)$size / 1e9)
    }

    if (verbose) {
        message("\n---- NEXT (manual -- changes the public download) ----")
        message("1. Back up, then swap the working copy into place:")
        message("     mv data/GEOmetadb.sqlite data/GEOmetadb.sqlite.bak")
        message("     mv ", db, " data/GEOmetadb.sqlite")
        message("2. Host the gzipped file and update the URL in R/getSQLiteFile.R.")
    }

    invisible(list(integrity = ic, gse = n_gse, gsm = n_gsm, gpl = n_gpl,
                   size_bytes = size, gzip = gz_path, completeness = comp))
}
