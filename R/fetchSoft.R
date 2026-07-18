#################################################################################
## fetchSoft: retrieve GEO SOFT metadata for a series.
##
## Two sources, both returning SOFT text for parseGeoSoft():
##   "ftp" (default, preferred for bulk): one gzipped family.soft file from the
##         GEO FTP mirror -- series + all samples + platform in a single request,
##         metadata-only for sequencing series, no web-CGI throttling, and no
##         API key needed (the key is an E-utilities credential; FTP ignores it).
##   "cgi": the GEO acc.cgi web service (targ=self + targ=gsm). Kept as a
##         fallback; subject to throttling, so not for large harvests.
##
## Old two-color array series carry inline data tables on FTP (large); modern
## sequencing series do not. Data-table lines are ignored by the parser.
#################################################################################

## FTP path: samples bucket accessions in thousands, e.g. GSE250000 -> GSE250nnn,
## GSE8345 -> GSE8nnn, GSE810 -> GSEnnn.
.ftp_soft_url <- function(acc) {
    num <- sub("^GSE", "", acc)
    bucket <- if (nchar(num) <= 3) "GSEnnn"
              else paste0("GSE", substr(num, 1, nchar(num) - 3), "nnn")
    sprintf(paste0("https://ftp.ncbi.nlm.nih.gov/geo/series/%s/%s/soft/",
                   "%s_family.soft.gz"), bucket, acc, acc)
}

## download + gunzip a family.soft.gz into text, with bounded backoff. Tries are
## kept low: FTP is reliable, and an embargoed/absent series should fail fast
## rather than burn minutes of backoff during a bulk run.
.geo_get_ftp <- function(acc, tries = 4L) {
    op <- options(timeout = 600); on.exit(options(op))
    u <- .ftp_soft_url(acc)
    last_err <- "unknown error"; resets <- 0L
    for (i in seq_len(tries)) {
        txt <- tryCatch({
            con <- gzcon(url(u, open = "rb"))
            on.exit(close(con), add = TRUE)
            paste(readLines(con, warn = FALSE), collapse = "\n")
        }, error = function(e) {
            last_err <<- conditionMessage(e)
            if (grepl("reset", last_err, ignore.case = TRUE)) resets <<- resets + 1L
            NULL })
        if (!is.null(txt) && nzchar(txt)) {
            ## diagnostics for the harvest timing log; string callers ignore attrs
            attr(txt, "bytes")  <- nchar(txt, type = "bytes")   # decompressed SOFT size
            attr(txt, "tries")  <- i
            attr(txt, "resets") <- resets
            return(txt)
        }
        Sys.sleep(min(2^i, 8) + stats::runif(1, 0, 1))   # jitter avoids synchronized retries
    }
    ## keep the underlying cause (e.g. "Connection reset by peer") in the message
    ## so callers can distinguish transient network stress from real 404s
    stop(sprintf("FTP SOFT fetch failed after %d tries: %s (%s)", tries, acc, last_err))
}
