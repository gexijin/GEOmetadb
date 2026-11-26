#################################################################################
## repairGSE: bring the sample links of series ALREADY in the database back in
## line with GEO.
##
## loadHarvest() skips any series already present, so a series stored without
## (all of) its samples is never completed by a normal update. The 2024-03
## source snapshot held ~4.4k such series (its gsm table stops at 2024-02-29),
## and series keep gaining samples after they are first harvested.
##
## findIncompleteGSE() finds four kinds of incomplete series:
##   nolink   -- a gse row with no gse_gsm rows at all;
##   dangling -- gse_gsm rows pointing at a gsm accession absent from gsm;
##   short    -- GEO lists MORE samples than the series' (>0) links } need the
##   extra    -- GEO lists FEWER samples than the series has links } enrich cache
## "short"/"extra" compare against GEO's sample count (esummary n_samples),
## which enrichGSE() caches in enrich_cache.sqlite for every series each run.
##
## repairGSE() re-harvests those series and
##   * inserts the missing gsm, gpl, gse_gsm, gse_gpl and geoConvert rows;
##   * with prune=TRUE, deletes gse_gsm links (and their gse<->gsm geoConvert
##     edges) to samples GEO no longer lists under the series -- but only when
##     the re-harvested sample list has exactly GEO's current n_samples, so a
##     stale or partial download can never remove a good link. gsm rows are
##     never deleted (a sample may belong to other series).
## The gse row itself is never modified. Series GEO lists with zero samples
## (withdrawn/suppressed, sample-less reanalyses) harvest to nothing and are
## left as they are. Idempotent: a second run changes nothing.
#################################################################################

## accessions of incomplete series, by kind. With `cache` (an enrich_cache.sqlite
## path holding GEO's n_samples) also the count mismatches, and `geo_empty`:
## the no-link series that GEO itself lists with no samples (expected).
findIncompleteGSE <- function(con, cache = NULL) {
    q <- function(sql) dbGetQuery(con, sql)[[1]]
    out <- list(
        nolink   = q("SELECT gse FROM gse WHERE gse NOT IN (SELECT gse FROM gse_gsm) ORDER BY gse"),
        dangling = q("SELECT DISTINCT gse FROM gse_gsm WHERE gsm NOT IN (SELECT gsm FROM gsm) ORDER BY gse"))
    if (is.null(cache) || !file.exists(cache)) return(out)
    dbExecute(con, sprintf("ATTACH DATABASE '%s' AS ec", gsub("'", "''", cache)))
    on.exit(dbExecute(con, "DETACH DATABASE ec"))
    if (!"n_samples" %in% dbGetQuery(con, "PRAGMA ec.table_info(gds_summary)")$name)
        return(out)                               # cache predates n_samples
    cmp <- dbGetQuery(con, "
        SELECT s.gse, s.n_samples AS geo, COALESCE(l.n, 0) AS links
        FROM ec.gds_summary s
        JOIN main.gse g ON g.gse = s.gse
        LEFT JOIN (SELECT gse, COUNT(*) n FROM main.gse_gsm GROUP BY gse) l ON l.gse = s.gse
        WHERE s.n_samples IS NOT NULL AND s.n_samples <> COALESCE(l.n, 0)
        ORDER BY s.gse")
    has_samples <- q("SELECT gse FROM ec.gds_summary WHERE n_samples > 0")
    out$short     <- cmp$gse[cmp$geo > cmp$links & cmp$links > 0]   # 0 links = nolink
    out$extra     <- cmp$gse[cmp$geo < cmp$links & cmp$geo > 0]
    out$geo_empty <- setdiff(out$nolink, has_samples)
    out
}

## GEO sample counts from the enrich cache (named integer; empty if unavailable)
.geo_n_samples <- function(cache, accs) {
    if (is.null(cache) || !file.exists(cache) || !length(accs)) return(integer(0))
    cc <- dbConnect(SQLite(), cache, flags = SQLITE_RO)
    on.exit(dbDisconnect(cc))
    if (!"n_samples" %in% dbListFields(cc, "gds_summary")) return(integer(0))
    d <- dbGetQuery(cc, "SELECT gse, n_samples FROM gds_summary WHERE n_samples IS NOT NULL")
    d <- d[d$gse %in% accs, , drop = FALSE]
    setNames(as.integer(d$n_samples), d$gse)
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

## delete gse_gsm links of the series in `keep` that are not in `keep` (the
## authoritative harvested gse<->gsm pairs), plus their gse<->gsm geoConvert
## edges. Returns the deleted (gse, gsm) pairs.
.prune_links <- function(con, keep) {
    if (is.null(keep) || !nrow(keep)) return(keep[0, , drop = FALSE])
    dbWriteTable(con, "repair_keep", keep, temporary = TRUE, overwrite = TRUE)
    on.exit(dbExecute(con, "DROP TABLE IF EXISTS temp.repair_keep"))
    stale <- dbGetQuery(con, "
        SELECT gse, gsm FROM gse_gsm
        WHERE gse IN (SELECT DISTINCT gse FROM temp.repair_keep)
          AND NOT EXISTS (SELECT 1 FROM temp.repair_keep k
                          WHERE k.gse = gse_gsm.gse AND k.gsm = gse_gsm.gsm)")
    if (!nrow(stale)) return(stale)
    for (i in seq_len(nrow(stale))) {
        p <- list(stale$gse[i], stale$gsm[i])
        dbExecute(con, "DELETE FROM gse_gsm WHERE gse = ? AND gsm = ?", params = p)
        dbExecute(con, "DELETE FROM geoConvert WHERE from_acc = ? AND to_type = 'gsm' AND to_acc = ?",
                  params = p)
        dbExecute(con, "DELETE FROM geoConvert WHERE from_acc = ? AND to_type = 'gse' AND to_acc = ?",
                  params = rev(p))
    }
    stale
}

## write the missing rows of one batch of harvested records, in one transaction.
## `prune_ok`: accessions whose links may be pruned (harvest matches GEO count).
.repair_load <- function(con, records, gpl_rows = list(), prune_ok = character(0)) {
    zero <- c(series = 0, gsm = 0, gpl = 0, gse_gsm = 0, gse_gpl = 0,
              geoConvert = 0, pruned = 0)
    records <- Filter(function(r) !is.null(r) && length(r$gsm), records)
    if (!length(records)) return(list(n = zero, pruned = NULL))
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
    pruned <- .prune_links(con, gse_gsm[gse_gsm$gse %in% prune_ok, , drop = FALSE])
    n <- c(series     = length(records),
           gsm        = nrow(gsm_df),
           gpl        = if (is.null(gpl_df)) 0 else nrow(gpl_df),
           gse_gsm    = .insert_missing(con, "gse_gsm", gse_gsm, c("gse", "gsm")),
           gse_gpl    = .insert_missing(con, "gse_gpl", gse_gpl, c("gse", "gpl")),
           geoConvert = .insert_missing(con, "geoConvert", geoconv,
                                        c("from_acc", "to_type", "to_acc")),
           pruned     = nrow(pruned))
    dbCommit(con); ok <- TRUE
    list(n = n, pruned = pruned)
}

## Args:
##   db          working-copy SQLite file (never the source snapshot).
##   accessions  series to repair; NULL (default) = every series
##               findIncompleteGSE() reports (all kinds).
##   cache       enrich_cache.sqlite holding GEO's n_samples per series (written
##               by enrichGSE()); enables the short/extra checks and pruning.
##   prune       delete links to samples GEO no longer lists (default TRUE; only
##               when the harvest's sample count equals GEO's n_samples).
##   batch, cores, source, api_key -- as in updateGEOmetadb().
##   log_file    optional progress log (appended); pruned links are written to
##               repair_pruned.tsv next to it.
## Returns (invisibly) a list: tried, repaired (series GEO returned samples for),
## failed (fetch errors), empty (GEO lists no samples), inserted (row counts,
## incl. pruned links), and remaining (findIncompleteGSE() after the repair).
repairGSE <- function(db = file.path("data", "GEOmetadb_update.sqlite"),
                      accessions = NULL,
                      cache = file.path(dirname(db), "enrich_cache.sqlite"),
                      prune = TRUE, batch = 150L, cores = 8L,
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
    if (is.null(accessions)) {
        inc <- findIncompleteGSE(con, cache)
        logmsg("incomplete: %s", paste(names(inc), lengths(inc), sep = "=", collapse = " "))
        accessions <- sort(unique(unlist(inc[c("nolink", "dangling", "short", "extra")])))
    }
    geo_n <- if (prune) .geo_n_samples(cache, accessions) else integer(0)
    logmsg("%d series to re-harvest (GEO sample count known for %d)",
           length(accessions), length(geo_n))

    fetch1 <- function(acc) tryCatch(.harvest_one(acc, api_key, source),
                                     error = function(e) structure(conditionMessage(e), class = "repair_err"))
    tot <- c(series = 0, gsm = 0, gpl = 0, gse_gsm = 0, gse_gpl = 0, geoConvert = 0, pruned = 0)
    failed <- character(0); empty <- character(0)
    pruned_file <- if (!is.null(log_file)) file.path(dirname(log_file), "repair_pruned.tsv")
    batches <- if (length(accessions)) split(accessions, ceiling(seq_along(accessions) / batch)) else list()
    for (b in seq_along(batches)) {
        acc <- batches[[b]]
        res <- if (source == "cgi" || cores <= 1L) lapply(acc, fetch1)
               else parallel::mclapply(acc, fetch1, mc.cores = cores)
        bad <- vapply(res, function(r) inherits(r, "repair_err") || is.null(r), logical(1))
        failed <- c(failed, acc[bad])
        recs <- res[!bad]
        empty <- c(empty, vapply(Filter(function(r) !length(r$gsm), recs), `[[`, "", "accession"))
        ## prune only where the harvested sample list has exactly GEO's count
        prune_ok <- vapply(Filter(function(r) {
            n <- geo_n[r$accession]
            length(r$gsm) && !is.na(n) && length(unique(r$gse_gsm)) == n
        }, recs), `[[`, "", "accession")
        gpl_rows <- unlist(lapply(recs, `[[`, "gpl"), recursive = FALSE)
        if (source == "cgi") {          # CGI records carry no platform: backfill new GPLs
            ref  <- unique(unlist(lapply(recs, `[[`, "gse_gpl")))
            need <- setdiff(ref[!is.na(ref)], .present(con, "gpl", "gpl", ref))
            if (length(need)) gpl_rows <- c(gpl_rows, tryCatch(
                harvestGPL(need, api_key = api_key, verbose = FALSE), error = function(e) list()))
        }
        r <- tryCatch(.repair_load(con, recs, gpl_rows, prune_ok), error = function(e) {
            logmsg("load error batch %d: %s", b, conditionMessage(e)); NULL })
        if (is.null(r)) failed <- c(failed, vapply(recs, `[[`, "", "accession"))
        else {
            tot <- tot + r$n
            if (!is.null(pruned_file) && !is.null(r$pruned) && nrow(r$pruned))
                write.table(r$pruned, pruned_file, sep = "\t", quote = FALSE, row.names = FALSE,
                            append = file.exists(pruned_file), col.names = !file.exists(pruned_file))
        }
        logmsg("batch %d/%d: fetched %d/%d | cumulative: %s", b, length(batches),
               length(recs), length(acc),
               paste(names(tot), tot, sep = "=", collapse = " "))
    }
    remaining <- findIncompleteGSE(con, cache)
    logmsg("done: %d series repaired, %d with no samples on GEO, %d fetch failures; still: %s",
           tot[["series"]], length(empty), length(failed),
           paste(names(remaining), lengths(remaining), sep = "=", collapse = " "))
    invisible(list(tried = accessions, repaired = tot[["series"]], failed = failed,
                   empty = empty, inserted = tot, remaining = remaining))
}

## Completeness counts for a finished database (used by finalizeGEOmetadb).
## With the enrich cache, series GEO lists with no samples are counted
## separately as expected; everything in `unexpected` should be 0.
.completeness_counts <- function(con, cache = NULL) {
    inc <- findIncompleteGSE(con, cache)
    known <- !is.null(inc$geo_empty)
    geo_has <- if (known) {
        dbExecute(con, sprintf("ATTACH DATABASE '%s' AS ec", gsub("'", "''", cache)))
        on.exit(dbExecute(con, "DETACH DATABASE ec"))
        dbGetQuery(con, "SELECT gse FROM ec.gds_summary WHERE n_samples > 0")$gse
    }
    q1 <- function(sql) dbGetQuery(con, sql)[[1]]
    n <- c(
        series_without_samples_geo_has_samples =
            length(if (known) setdiff(inc$nolink, inc$geo_empty) else inc$nolink),
        series_dangling_links_geo_has_samples =
            length(if (known) intersect(inc$dangling, geo_has) else inc$dangling),
        series_fewer_samples_than_geo = length(inc$short %||% integer(0)),
        series_more_samples_than_geo  = length(inc$extra %||% integer(0)),
        series_samples_without_platform =
            q1("SELECT COUNT(DISTINCT gse) FROM gse_gsm WHERE gse NOT IN (SELECT gse FROM gse_gpl)"),
        series_without_samples_geo_empty = length(inc$geo_empty %||% integer(0)),
        series_dangling_links_geo_empty =
            if (known) length(setdiff(inc$dangling, geo_has)) else NA_integer_,
        samples_in_no_series =
            q1("SELECT COUNT(*) FROM gsm WHERE gsm NOT IN (SELECT gsm FROM gse_gsm)"))
    attr(n, "geo_counts_known") <- known
    n
}

`%||%` <- function(a, b) if (is.null(a)) b else a
