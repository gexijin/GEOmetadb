#################################################################################
## loadHarvest: write a batch of harvested GEO records into a GEOmetadb SQLite
## database (gse, gsm, gpl, gse_gsm, gse_gpl, geoConvert), in one transaction.
##
## Idempotent at the series grain: series already present are skipped, so a
## re-run of the same batch is a no-op. Samples and platforms are inserted only
## if new (a new series may reuse an existing sample/platform). Integer "ID"
## columns continue the existing row serials. geoConvert is the accession
## cross-map with six directed edge types: GSE->{GSM,GPL}, GSM->{GSE,GPL},
## GPL->{GSE,GSM}.
#################################################################################

## which of `accs` already exist in <table>.<col> (chunked IN queries)
.present <- function(con, table, col, accs) {
    accs <- unique(accs[!is.na(accs)])
    if (!length(accs)) return(character(0))
    found <- character(0)
    for (chunk in split(accs, ceiling(seq_along(accs) / 500))) {
        q <- sprintf("SELECT %s FROM %s WHERE %s IN (%s)", col, table, col,
                     paste(sprintf("'%s'", chunk), collapse = ","))
        found <- c(found, dbGetQuery(con, q)[[1]])
    }
    found
}

## n consecutive ID serials continuing from the table's current max
.next_id <- function(con, table, n) {
    if (n <= 0) return(numeric(0))
    mx <- dbGetQuery(con, sprintf("SELECT MAX(ID) m FROM %s", table))$m
    if (is.na(mx)) mx <- 0
    as.numeric(seq(mx + 1, length.out = n))
}

## append a data.frame, reordered to the table's column order
.tbl_append <- function(con, table, df) {
    if (is.null(df) || !nrow(df)) return(invisible(0L))
    fields <- dbListFields(con, table)
    ## columns the harvest does not produce (e.g. the gse enrichment columns
    ## added by enrichGSE) are written as NULL; enrichGSE fills them later
    for (f in setdiff(fields, names(df))) df[[f]] <- NA
    df <- df[, fields, drop = FALSE]
    dbAppendTable(con, table, df)
}

## the six geoConvert edge types for one harvested record
.geoconvert_edges <- function(r) {
    gse  <- r$accession
    gsms <- vapply(r$gsm, function(x) x$gsm, character(1))
    gpl_of <- lapply(r$gsm, function(x)
        if (is.na(x$gpl)) character(0) else strsplit(x$gpl, .JOIN, fixed = TRUE)[[1]])
    gpls <- unique(c(unlist(gpl_of), r$gse_gpl))
    gpls <- gpls[!is.na(gpls) & nzchar(gpls)]

    e <- function(from, to, type) if (length(from) && length(to))
        data.frame(from_acc = from, to_acc = to, to_type = type, stringsAsFactors = FALSE)
    edges <- list(
        e(gse, gsms, "gsm"), e(gsms, gse, "gse"),         # series <-> samples
        e(gse, gpls, "gpl"), e(gpls, gse, "gse"))         # series <-> platforms
    for (i in seq_along(r$gsm)) {                          # sample <-> its platform(s)
        p <- gpl_of[[i]]
        if (length(p)) edges <- c(edges,
            list(e(gsms[i], p, "gpl"), e(p, gsms[i], "gsm")))
    }
    do.call(rbind, edges)
}

loadHarvest <- function(con, records, gpl_rows = list(), verbose = TRUE) {
    records <- Filter(Negate(is.null), records)
    if (!length(records)) return(invisible(0L))

    ## skip series already in the database (idempotency)
    accs <- vapply(records, function(r) r$accession, character(1))
    have <- .present(con, "gse", "gse", accs)
    records <- records[!(accs %in% have)]
    if (verbose && length(have))
        message(sprintf("  skipping %d series already present", length(have)))
    if (!length(records)) return(invisible(0L))

    as_rows <- function(rows) do.call(rbind, lapply(rows, function(r)
        as.data.frame(r, stringsAsFactors = FALSE)))

    gse_df <- as_rows(lapply(records, `[[`, "gse"))
    gsm_df <- as_rows(unlist(lapply(records, `[[`, "gsm"), recursive = FALSE))
    gsm_df <- gsm_df[!duplicated(gsm_df$gsm), , drop = FALSE]
    gpl_df <- if (length(gpl_rows)) as_rows(gpl_rows) else NULL

    gse_gsm <- do.call(rbind, lapply(records, function(r)
        if (length(r$gse_gsm)) data.frame(gse = r$accession, gsm = r$gse_gsm,
                                          stringsAsFactors = FALSE)))
    gse_gpl <- do.call(rbind, lapply(records, function(r)
        if (length(r$gse_gpl)) data.frame(gse = r$accession, gpl = r$gse_gpl,
                                          stringsAsFactors = FALSE)))
    gse_gpl <- gse_gpl[!duplicated(gse_gpl), , drop = FALSE]
    geoconv <- do.call(rbind, lapply(records, .geoconvert_edges))
    geoconv <- geoconv[!duplicated(geoconv), , drop = FALSE]

    ## insert samples / platforms only when new
    gsm_df <- gsm_df[!(gsm_df$gsm %in% .present(con, "gsm", "gsm", gsm_df$gsm)), , drop = FALSE]
    if (!is.null(gpl_df))
        gpl_df <- gpl_df[!(gpl_df$gpl %in% .present(con, "gpl", "gpl", gpl_df$gpl)), , drop = FALSE]

    dbBegin(con)
    ok <- FALSE
    on.exit(if (!ok) dbRollback(con))
    gse_df$ID <- .next_id(con, "gse", nrow(gse_df))
    if (nrow(gsm_df)) gsm_df$ID <- .next_id(con, "gsm", nrow(gsm_df))
    if (!is.null(gpl_df) && nrow(gpl_df)) gpl_df$ID <- .next_id(con, "gpl", nrow(gpl_df))

    .tbl_append(con, "gse", gse_df)
    .tbl_append(con, "gsm", gsm_df)
    if (!is.null(gpl_df)) .tbl_append(con, "gpl", gpl_df)
    if (!is.null(gse_gsm)) dbAppendTable(con, "gse_gsm", gse_gsm)
    if (!is.null(gse_gpl)) dbAppendTable(con, "gse_gpl", gse_gpl)
    if (!is.null(geoconv)) dbAppendTable(con, "geoConvert", geoconv)
    dbCommit(con); ok <- TRUE

    if (verbose)
        message(sprintf("  loaded %d series, %d new samples, %d new platforms, %d convert edges",
                        nrow(gse_df), nrow(gsm_df),
                        if (is.null(gpl_df)) 0 else nrow(gpl_df), nrow(geoconv)))
    invisible(nrow(gse_df))
}
