#################################################################################
## repairGSE: fill in missing sample / platform rows for series that are already
## in the database but incomplete.
##
## Two kinds of incomplete series (see findIncompleteGSE):
##   * "nolink"   -- a gse row with no gse_gsm rows at all (typically no gse_gpl
##                   and no gsm rows either);
##   * "dangling" -- gse_gsm rows pointing at a gsm accession absent from gsm.
## Most come from the 2024-03 source snapshot (its builder recorded the series
## but not the samples, overwhelmingly for series made public in 2024-02, just
## before the snapshot). Because loadHarvest() skips any series already present,
## the normal update never revisits them; this stage does.
##
## Strictly ADDITIVE and idempotent: the gse row is never modified; gsm, gpl,
## gse_gsm, gse_gpl and geoConvert rows are inserted only if absent. Series that
## GEO itself lists with zero samples (withdrawn/suppressed, sample-less
## reanalyses) harvest to nothing and are simply left as they are.
#################################################################################

## accessions of incomplete series, by kind
findIncompleteGSE <- function(con) {
    q <- function(sql) dbGetQuery(con, sql)[[1]]
    list(nolink   = q("SELECT gse FROM gse WHERE gse NOT IN (SELECT gse FROM gse_gsm) ORDER BY gse"),
         dangling = q("SELECT DISTINCT gse FROM gse_gsm WHERE gsm NOT IN (SELECT gsm FROM gsm) ORDER BY gse"))
}

## insert only the rows of `df` whose `key` columns are not already in `table`
## (via a temp table, so the check runs inside SQLite on the table's indexes)
.insert_missing <- function(con, table, df, key) {
    if (is.null(df) || !nrow(df)) return(0L)
    dbWriteTable(con, "repair_tmp", df, temporary = TRUE, overwrite = TRUE)
    on.exit(dbExecute(con, "DROP TABLE IF EXISTS temp.repair_tmp"))
    cols <- paste(names(df), collapse = ", ")
    cond <- paste(sprintf("t.%s = r.%s", key, key), collapse = " AND ")
    dbExecute(con, sprintf(
        "INSERT INTO %s (%s) SELECT DISTINCT %s FROM temp.repair_tmp r
         WHERE NOT EXISTS (SELECT 1 FROM %s t WHERE %s)",
        table, cols, paste0("r.", names(df), collapse = ", "), table, cond))
}

## write the missing rows of one batch of harvested records, in one transaction
.repair_load <- function(con, records, gpl_rows = list()) {
    records <- Filter(function(r) !is.null(r) && length(r$gsm), records)
    if (!length(records)) return(c(series = 0, gsm = 0, gpl = 0, gse_gsm = 0,
                                   gse_gpl = 0, geoConvert = 0))
    as_rows <- function(rows) do.call(rbind, lapply(rows, function(r)
        as.data.frame(r, stringsAsFactors = FALSE)))

    gsm_df <- as_rows(unlist(lapply(records, `[[`, "gsm"), recursive = FALSE))
    gsm_df <- gsm_df[!duplicated(gsm_df$gsm), , drop = FALSE]
    gsm_df <- gsm_df[!(gsm_df$gsm %in% .present(con, "gsm", "gsm", gsm_df$gsm)), , drop = FALSE]
    gpl_df <- if (length(gpl_rows)) as_rows(gpl_rows) else NULL
    if (!is.null(gpl_df)) {
        gpl_df <- gpl_df[!duplicated(gpl_df$gpl), , drop = FALSE]
        gpl_df <- gpl_df[!(gpl_df$gpl %in% .present(con, "gpl", "gpl", gpl_df$gpl)), , drop = FALSE]
    }
    gse_gsm <- do.call(rbind, lapply(records, function(r)
        data.frame(gse = r$accession, gsm = r$gse_gsm, stringsAsFactors = FALSE)))
    gse_gpl <- do.call(rbind, lapply(records, function(r)
        if (length(r$gse_gpl)) data.frame(gse = r$accession, gpl = r$gse_gpl,
                                          stringsAsFactors = FALSE)))
    geoconv <- do.call(rbind, lapply(records, .geoconvert_edges))

    dbBegin(con)
    ok <- FALSE
    on.exit(if (!ok) dbRollback(con))
    if (nrow(gsm_df)) { gsm_df$ID <- .next_id(con, "gsm", nrow(gsm_df)); .tbl_append(con, "gsm", gsm_df) }
    if (!is.null(gpl_df) && nrow(gpl_df)) {
        gpl_df$ID <- .next_id(con, "gpl", nrow(gpl_df)); .tbl_append(con, "gpl", gpl_df) }
    n <- c(series     = length(records),
           gsm        = nrow(gsm_df),
           gpl        = if (is.null(gpl_df)) 0 else nrow(gpl_df),
           gse_gsm    = .insert_missing(con, "gse_gsm", gse_gsm, c("gse", "gsm")),
           gse_gpl    = .insert_missing(con, "gse_gpl", gse_gpl, c("gse", "gpl")),
           geoConvert = .insert_missing(con, "geoConvert", geoconv,
                                        c("from_acc", "to_type", "to_acc")))
    dbCommit(con); ok <- TRUE
    n
}

## Args:
##   db          working-copy SQLite file (never the source snapshot).
##   accessions  series to repair; NULL (default) = findIncompleteGSE() on db.
##   batch, cores, source, api_key -- as in updateGEOmetadb().
##   log_file    optional progress log (appended).
## Returns (invisibly) a list: tried, repaired (series that gained rows),
## failed (fetch errors), empty (GEO lists no samples), inserted (row counts),
## and remaining (findIncompleteGSE() after the repair).
repairGSE <- function(db = file.path("data", "GEOmetadb_update.sqlite"),
                      accessions = NULL, batch = 150L, cores = 8L,
                      source = c("ftp", "cgi"),
                      api_key = Sys.getenv("NCBI_API_KEY"),
                      log_file = NULL, verbose = TRUE) {
    source <- match.arg(source)
    if (cores > 1L && Sys.info()[["sysname"]] == "Darwin" &&
        Sys.getenv("OBJC_DISABLE_INITIALIZE_FORK_SAFETY") != "YES") {
        warning("macOS without OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES: using cores=1",
                call. = FALSE)
        cores <- 1L
    }
    logmsg <- function(...) {
        line <- sprintf("[%s] repair: %s", format(Sys.time(), "%H:%M:%S"), sprintf(...))
        if (verbose) cat(line, "\n")
        if (!is.null(log_file)) cat(line, "\n", file = log_file, append = TRUE)
    }
    con <- dbConnect(SQLite(), db)
    on.exit(if (dbIsValid(con)) dbDisconnect(con), add = TRUE)
    if (is.null(accessions)) accessions <- unique(unlist(findIncompleteGSE(con)))
    logmsg("%d incomplete series to re-harvest", length(accessions))

    fetch1 <- function(acc) tryCatch(.harvest_one(acc, api_key, source),
                                     error = function(e) structure(conditionMessage(e), class = "repair_err"))
    tot <- c(series = 0, gsm = 0, gpl = 0, gse_gsm = 0, gse_gpl = 0, geoConvert = 0)
    failed <- character(0); empty <- character(0)
    batches <- if (length(accessions)) split(accessions, ceiling(seq_along(accessions) / batch)) else list()
    for (b in seq_along(batches)) {
        acc <- batches[[b]]
        res <- if (source == "cgi" || cores <= 1L) lapply(acc, fetch1)
               else parallel::mclapply(acc, fetch1, mc.cores = cores)
        bad <- vapply(res, function(r) inherits(r, "repair_err") || is.null(r), logical(1))
        failed <- c(failed, acc[bad])
        recs <- res[!bad]
        empty <- c(empty, vapply(Filter(function(r) !length(r$gsm), recs), `[[`, "", "accession"))
        gpl_rows <- unlist(lapply(recs, `[[`, "gpl"), recursive = FALSE)
        if (source == "cgi") {          # CGI records carry no platform: backfill new GPLs
            ref  <- unique(unlist(lapply(recs, `[[`, "gse_gpl")))
            need <- setdiff(ref[!is.na(ref)], .present(con, "gpl", "gpl", ref))
            if (length(need)) gpl_rows <- c(gpl_rows, tryCatch(
                harvestGPL(need, api_key = api_key, verbose = FALSE), error = function(e) list()))
        }
        n <- tryCatch(.repair_load(con, recs, gpl_rows), error = function(e) {
            logmsg("load error batch %d: %s", b, conditionMessage(e)); NULL })
        if (is.null(n)) failed <- c(failed, vapply(recs, `[[`, "", "accession"))
        else tot <- tot + n
        logmsg("batch %d/%d: fetched %d/%d | cumulative: %s", b, length(batches),
               length(recs), length(acc),
               paste(names(tot), tot, sep = "=", collapse = " "))
    }
    remaining <- findIncompleteGSE(con)
    logmsg("done: %d series repaired, %d with no samples on GEO, %d fetch failures; still incomplete: %d nolink, %d dangling",
           tot[["series"]], length(empty), length(failed),
           length(remaining$nolink), length(remaining$dangling))
    invisible(list(tried = accessions, repaired = tot[["series"]], failed = failed,
                   empty = empty, inserted = tot, remaining = remaining))
}
