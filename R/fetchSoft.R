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
##
## Downloads go through curl (not base url()) so that:
##   * a transfer that ends short of its Content-Length is an error, and the
##     .gz is integrity-checked before use (a truncated file used to parse
##     "successfully" -- e.g. the last sample silently losing its tail fields);
##   * HTTP status is explicit: 404/410/400... fail at once (withdrawn or
##     embargoed series), only 408/429/5xx and network errors are retried;
##   * error messages never contain the request URL (URLs can carry api_key).
#################################################################################

## ---- shared HTTP helpers ------------------------------------------------------

## statuses worth retrying: timeout, rate limit, transient server errors
.RETRY_STATUS <- c(408L, 429L, 500L, 502L, 503L, 504L)

## No total-time cap (a legitimately big array family.soft.gz may take minutes);
## instead abort a transfer that stalls below 1 kB/s for 60 s.
.http_handle <- function()
    curl::new_handle(connecttimeout = 30, low_speed_limit = 1000L,
                     low_speed_time = 60L, followlocation = TRUE)

## signal an HTTP status: "http_permanent" (do not retry) or a plain error
.http_check_status <- function(status) {
    if (identical(as.integer(status), 200L)) return(invisible(TRUE))
    cls <- if (status %in% .RETRY_STATUS) "http_retry" else "http_permanent"
    stop(structure(class = c(cls, "error", "condition"),
                   list(message = sprintf("HTTP %d", status), call = NULL)))
}

## run attempt(i) up to `tries` times with jittered backoff; an http_permanent
## condition (e.g. 404) stops at once. `what` labels the final error message.
.with_retries <- function(attempt, tries, what, wait = function(i) min(2^i, 8)) {
    last <- "unknown error"
    for (i in seq_len(tries)) {
        ## (tryCatch nests its handlers, so a stop() inside the http_permanent
        ## handler would be caught by the error one: flag it, stop outside)
        permanent <- FALSE
        res <- tryCatch(attempt(i),
            error = function(e) { last <<- conditionMessage(e)
                                  permanent <<- inherits(e, "http_permanent"); NULL })
        if (permanent) stop(sprintf("%s (%s, not retried)", what, last), call. = FALSE)
        if (!is.null(res)) return(res)
        if (i < tries) Sys.sleep(wait(i) + stats::runif(1, 0, 1))  # jitter: no synchronized retries
    }
    stop(sprintf("%s after %d tries (%s)", what, tries, last), call. = FALSE)
}

## ---- FTP ----------------------------------------------------------------------

## FTP path: samples bucket accessions in thousands, e.g. GSE250000 -> GSE250nnn,
## GSE8345 -> GSE8nnn, GSE810 -> GSEnnn.
.ftp_soft_url <- function(acc) {
    num <- sub("^GSE", "", acc)
    bucket <- if (nchar(num) <= 3) "GSEnnn"
              else paste0("GSE", substr(num, 1, nchar(num) - 3), "nnn")
    sprintf(paste0("https://ftp.ncbi.nlm.nih.gov/geo/series/%s/%s/soft/",
                   "%s_family.soft.gz"), bucket, acc, acc)
}

## Keep only metadata/entity lines (start with ! or ^) of a .gz file, dropping
## inline data tables -- 99%+ of big array files, and parseGeoSoft discards them
## anyway. Both paths FAIL on a corrupt/truncated gzip.
##
## fast path for big files: gzip|grep in C, so R reads only the metadata lines.
## A pipe's exit status is grep's, so a gzip failure is signalled in-band by a
## marker line (it starts with "!" to pass the grep, and is always last).
.GZ_FAIL <- "!__GEOMETADB_GZIP_FAILED__"
.gz_meta_pipe <- function(path) {
    ## (newline first: a truncated stream ends mid-line, without one)
    p <- pipe(sprintf("{ gzip -dc %s 2>/dev/null || printf '\\n%%s\\n' '%s'; } | grep '^[!^]'",
                      shQuote(path), .GZ_FAIL), open = "rt")
    on.exit(try(close(p), silent = TRUE), add = TRUE)
    x <- readLines(p, warn = FALSE)
    if (length(x) && x[length(x)] == .GZ_FAIL) stop("corrupt or truncated gzip")
    x
}
## portable path: decompress in R in chunks (never one multi-GB string).
## gzcon() silently stops at a truncation, so small files are first verified
## with memDecompress() (which errors on one); a big file reaches this path only
## where gzip/grep are absent (Windows), and there the curl length check is the
## guard.
.gz_meta_mem <- function(path, verify = TRUE) {
    raw <- readBin(path, "raw", file.size(path))
    if (verify) {
        ok <- tryCatch({ memDecompress(raw, "gzip"); TRUE }, error = function(e) FALSE)
        if (!ok) stop("corrupt or truncated gzip")
    }
    rc <- gzcon(rawConnection(raw, "rb")); on.exit(try(close(rc), silent = TRUE), add = TRUE)
    out <- list()
    repeat { ch <- readLines(rc, n = 100000L, warn = FALSE); if (!length(ch)) break
             k <- ch[startsWith(ch, "!") | startsWith(ch, "^")]
             if (length(k)) out[[length(out) + 1L]] <- k }
    unlist(out, use.names = FALSE)
}

## download + gunzip a family.soft.gz into metadata text, with bounded backoff.
## Tries are kept low: FTP is reliable, and an absent series (404) fails at once.
## Times/sizes ride back as attributes; parseGeoSoft ignores them.
.geo_get_ftp <- function(acc, tries = 4L) {
    u <- .ftp_soft_url(acc)
    have_pipe <- nzchar(Sys.which("gzip")) && nzchar(Sys.which("grep"))
    resets <- 0L
    attempt <- function(i) {
        tf <- tempfile(fileext = ".gz"); on.exit(unlink(tf), add = TRUE)
        t_a <- Sys.time()
        res <- tryCatch(curl::curl_fetch_disk(u, tf, handle = .http_handle()),
                        error = function(e) {
                            if (grepl("reset", conditionMessage(e), ignore.case = TRUE))
                                resets <<- resets + 1L
                            stop(e) })
        .http_check_status(res$status_code)
        n   <- file.size(tf)
        t_b <- Sys.time()
        big <- n > 5000000L
        meta <- if (big && have_pipe) .gz_meta_pipe(tf) else .gz_meta_mem(tf, verify = !big)
        if (!length(meta)) stop("no metadata lines in file")
        s <- paste(meta, collapse = "\n")
        t_c <- Sys.time()
        attr(s, "gz_bytes")    <- n                               # compressed download
        attr(s, "meta_lines")  <- length(meta)                    # metadata lines kept
        attr(s, "net_secs")    <- as.numeric(difftime(t_b, t_a, units = "secs"))
        attr(s, "gunzip_secs") <- as.numeric(difftime(t_c, t_b, units = "secs"))
        attr(s, "tries")       <- i
        attr(s, "resets")      <- resets
        s
    }
    ## the cause (e.g. "Connection reset by peer", "HTTP 404") stays in the
    ## message so callers can tell transient network stress from absent series
    .with_retries(attempt, tries, sprintf("FTP SOFT fetch failed: %s", acc))
}

## ---- web CGI (acc.cgi) ---------------------------------------------------------

## one SOFT view of an accession from acc.cgi as UTF-8 text (brief: no data
## tables). Used by the CGI backup pass and harvestGPL().
.geo_get <- function(acc, targ, tries = 5L) {
    u <- sprintf(paste0("https://www.ncbi.nlm.nih.gov/geo/query/acc.cgi",
                        "?acc=%s&targ=%s&form=text&view=brief"), acc, targ)
    attempt <- function(i) {
        h <- .http_handle(); curl::handle_setopt(h, timeout = 300L)
        res <- curl::curl_fetch_memory(u, handle = h)
        .http_check_status(res$status_code)
        raw <- res$content; raw <- raw[raw != as.raw(0L)]      # rawToChar rejects NULs
        ## same lines as readLines() gave: any of \n, \r\n, \r ends a line
        txt <- paste(strsplit(rawToChar(raw), "\r\n|\r|\n")[[1]], collapse = "\n")
        Encoding(txt) <- "UTF-8"
        if (!nzchar(txt)) stop("empty response")
        txt
    }
    .with_retries(attempt, tries, sprintf("GEO fetch failed: %s (targ=%s)", acc, targ),
                  wait = function(i) 2^i)
}
