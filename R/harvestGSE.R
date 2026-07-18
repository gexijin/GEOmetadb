#################################################################################
## harvestGSE: fetch GEO SOFT metadata for a set of GSE accessions and map it to
## rows matching the GEOmetadb schema (gse, gsm, gpl, gse_gsm, gse_gpl).
##
## Two lightweight requests per series (form=text&view=brief, no data tables):
##   targ=self -> the series record  (-> one gse row)
##   targ=gsm  -> all sample records (-> gsm rows + gse_gsm links)
## gse_gpl links come from !Series_platform_id. New platform records referenced
## by these series can be fetched separately with harvestGPL().
##
## Parsing/formatting rules live in parseGeoSoft.R.
#################################################################################

.EUTILS_PAUSE <- function(api_key) if (nzchar(api_key)) 0.11 else 0.34

.geo_get <- function(acc, targ, tries = 5L) {
    op <- options(timeout = 600); on.exit(options(op))   # large series > default 60s
    u <- sprintf(paste0("https://www.ncbi.nlm.nih.gov/geo/query/acc.cgi",
                        "?acc=%s&targ=%s&form=text&view=brief"), acc, targ)
    for (i in seq_len(tries)) {
        txt <- tryCatch(
            paste(readLines(url(u, method = "libcurl", encoding = "UTF-8"),
                            warn = FALSE), collapse = "\n"),
            error = function(e) NULL)
        if (!is.null(txt) && nzchar(txt)) return(txt)
        Sys.sleep(2^i)
    }
    stop("GEO fetch failed after ", tries, " tries: ", acc, " (targ=", targ, ")")
}

## generic: map an entity's "<prefix>_<col>" keys to a named list of columns,
## applying ";\t" joining, ISO dates, numeric casts and the contact composite.
.map_entity <- function(ent, prefix, cols,
                        date_cols = c("submission_date", "last_update_date"),
                        num_cols  = character(0),
                        acc_col = NULL) {
    row <- setNames(as.list(rep(NA_character_, length(cols))), cols)
    for (col in cols) {
        if (!is.null(acc_col) && col == acc_col) { row[[col]] <- ent$accession; next }
        if (col == "contact")     { row[[col]] <- .contact(ent, prefix); next }
        if (col %in% date_cols)   { row[[col]] <- .iso_date(.vals(ent, paste0(prefix, "_", col))); next }
        if (col %in% num_cols)    { v <- .vals(ent, paste0(prefix, "_", col))
                                    row[[col]] <- if (length(v)) suppressWarnings(as.numeric(v[1])) else NA_real_; next }
        row[[col]] <- .join(.vals(ent, paste0(prefix, "_", col)))
    }
    ## GEO's "NONE" sentinel for supplementary_file is stored as an empty string
    if ("supplementary_file" %in% cols && identical(row[["supplementary_file"]], "NONE"))
        row[["supplementary_file"]] <- ""
    row
}

.GSE_COLS <- c("title","gse","status","submission_date","last_update_date",
               "pubmed_id","summary","type","contributor","web_link",
               "overall_design","repeats","repeats_sample_list","variable",
               "variable_description","contact","supplementary_file")
.GSM_COLS <- c("title","gsm","series_id","gpl","status","submission_date",
               "last_update_date","type","source_name_ch1","organism_ch1",
               "characteristics_ch1","molecule_ch1","label_ch1",
               "treatment_protocol_ch1","extract_protocol_ch1","label_protocol_ch1",
               "source_name_ch2","organism_ch2","characteristics_ch2","molecule_ch2",
               "label_ch2","treatment_protocol_ch2","extract_protocol_ch2",
               "label_protocol_ch2","hyb_protocol","description","data_processing",
               "contact","supplementary_file","data_row_count","channel_count")
.GPL_COLS <- c("title","gpl","status","submission_date","last_update_date",
               "technology","distribution","organism","manufacturer",
               "manufacture_protocol","coating","catalog_number","support",
               "description","web_link","contact","data_row_count",
               "supplementary_file","bioc_package")

.soft_to_gse <- function(ent)
    .map_entity(ent, "Series", .GSE_COLS, acc_col = "gse")

.soft_to_gsm <- function(ent) {
    row <- .map_entity(ent, "Sample", .GSM_COLS,
                       num_cols = c("data_row_count","channel_count"), acc_col = "gsm")
    ## series_id joins multiple series with a plain comma (not ";\t")
    sid <- .vals(ent, "Sample_series_id")
    row[["series_id"]] <- if (length(sid)) paste(sid, collapse = ",") else NA_character_
    ## a sample's platform comes from !Sample_platform_id, not "Sample_gpl"
    pid <- .vals(ent, "Sample_platform_id")
    row[["gpl"]] <- if (length(pid)) paste(pid, collapse = .JOIN) else NA_character_
    row
}

.soft_to_gpl <- function(ent)
    .map_entity(ent, "Platform", .GPL_COLS,
                num_cols = c("data_row_count"), acc_col = "gpl")

## assemble a harvest record from parsed SOFT entities (source-independent).
## Verifies the sample count against the series' declared !Series_sample_id to
## catch a truncated fetch. Returns platform rows too when present (FTP includes
## the ^PLATFORM record; the CGI self/gsm views do not).
.assemble_record <- function(acc, ser, smp, plt = list()) {
    expected <- unique(.vals(ser, "Series_sample_id"))
    if (length(expected) && length(smp) != length(expected))
        stop(sprintf("%s: got %d samples, expected %d (truncated fetch)",
                     acc, length(smp), length(expected)))
    gsm_rows <- lapply(smp, .soft_to_gsm)
    list(gse = .soft_to_gse(ser),
         gsm = gsm_rows,
         gpl = lapply(plt, .soft_to_gpl),
         gse_gsm = vapply(gsm_rows, function(r) r$gsm, character(1)),
         gse_gpl = unique(.vals(ser, "Series_platform_id")),
         accession = acc)
}

## ---- harvest one series, FTP (one gzipped family.soft: series+samples+platform)
.harvest_one_ftp <- function(acc) {
    ents <- parseGeoSoft(.geo_get_ftp(acc))
    ser  <- Filter(function(e) e$type == "SERIES", ents)
    if (!length(ser)) stop("No SERIES record for ", acc)
    .assemble_record(acc,
        ser[[1]],
        Filter(function(e) e$type == "SAMPLE", ents),
        Filter(function(e) e$type == "PLATFORM", ents))
}

## ---- harvest one series, CGI (targ=self + retried targ=gsm) -----------------
.harvest_one_cgi <- function(acc, api_key) {
    ser <- Filter(function(e) e$type == "SERIES", parseGeoSoft(.geo_get(acc, "self")))
    if (!length(ser)) stop("No SERIES record for ", acc)
    ser <- ser[[1]]
    expected <- unique(.vals(ser, "Series_sample_id"))
    smp <- NULL
    for (t in seq_len(3L)) {                       # retry truncated sample fetch
        Sys.sleep(.EUTILS_PAUSE(api_key))
        s <- Filter(function(e) e$type == "SAMPLE", parseGeoSoft(.geo_get(acc, "gsm")))
        if (!length(expected) || length(s) == length(expected)) { smp <- s; break }
    }
    if (is.null(smp))
        stop(sprintf("%s: truncated targ=gsm fetch", acc))
    .assemble_record(acc, ser, smp)               # CGI self/gsm carry no platform
}

.harvest_one <- function(acc, api_key, source = "ftp")
    if (source == "ftp") .harvest_one_ftp(acc) else .harvest_one_cgi(acc, api_key)

## ---- public: harvest many series ------------------------------------------
## source="ftp" (default) fetches one gzipped family.soft per series from the GEO
## FTP mirror -- preferred for bulk. source="cgi" uses the throttled web service.
harvestGSE <- function(accessions, source = c("ftp", "cgi"),
                       api_key = Sys.getenv("NCBI_API_KEY"), verbose = TRUE) {
    source <- match.arg(source)
    out <- vector("list", length(accessions))
    for (i in seq_along(accessions)) {
        acc <- accessions[i]
        out[[i]] <- tryCatch(.harvest_one(acc, api_key, source), error = function(e) {
            if (verbose) message("  ! ", acc, ": ", conditionMessage(e)); NULL
        })
        if (verbose && (i %% 50 == 0 || i == length(accessions)))
            message(sprintf("  harvested %d / %d series", i, length(accessions)))
        if (source == "cgi") Sys.sleep(.EUTILS_PAUSE(api_key))
    }
    Filter(Negate(is.null), out)
}
