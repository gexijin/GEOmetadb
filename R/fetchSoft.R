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
    op <- options(timeout = 120); on.exit(options(op))   # per-attempt transfer cap
    u <- .ftp_soft_url(acc)
    ## Keep only metadata/entity lines (start with ! or ^) and DROP inline data
    ## tables -- 99%+ of big array files, and parseGeoSoft discards them anyway.
    ## A gzip|grep pipe does the inflate+filter in C so R only reads the few hundred
    ## metadata lines (~50x faster than reading every data-table row into R). Falls
    ## back to a chunked pure-R filter where gzip/grep are absent (e.g. Windows).
    have_pipe <- nzchar(Sys.which("gzip")) && nzchar(Sys.which("grep"))
    ## portable path: decompress in R, keep only metadata lines. Chunked so a big
    ## file (Windows fallback) never builds a multi-GB string.
    filter_mem <- function(raw) {
        rc <- gzcon(rawConnection(raw, "rb")); on.exit(try(close(rc), silent = TRUE), add = TRUE)
        out <- list()
        repeat { ch <- readLines(rc, n = 100000L, warn = FALSE); if (!length(ch)) break
                 k <- ch[startsWith(ch, "!") | startsWith(ch, "^")]
                 if (length(k)) out[[length(out) + 1L]] <- k }
        unlist(out, use.names = FALSE)
    }
    ## fast path for big files: let C tools do the inflate+filter so R only reads
    ## the few hundred metadata lines instead of millions of data-table rows.
    filter_pipe <- function(raw) {
        tf <- tempfile(fileext = ".gz"); on.exit(unlink(tf), add = TRUE); writeBin(raw, tf)
        p <- pipe(sprintf("gzip -dc %s | grep '^[!^]'", shQuote(tf)), open = "rt")
        on.exit(try(close(p), silent = TRUE), add = TRUE)
        readLines(p, warn = FALSE)
    }
    ## one attempt: download the .gz (measuring compressed size + network time),
    ## then inflate + keep only metadata/entity lines (! or ^), dropping inline
    ## data tables that parseGeoSoft discards anyway. Small files decompress in R
    ## (no process spawn); big files use the gzip|grep pipe. Times/sizes ride back
    ## as attributes; parseGeoSoft ignores them.
    attempt <- function() {
        con <- url(u, open = "rb"); on.exit(try(close(con), silent = TRUE), add = TRUE)
        t_a <- Sys.time()
        parts <- list()                                      # read to EOF, no size cap
        repeat {
            ch <- readBin(con, "raw", n = 33554432L)         # 32 MB chunks
            if (!length(ch)) break
            parts[[length(parts) + 1L]] <- ch
        }
        close(con)
        raw <- if (length(parts)) do.call(c, parts) else raw(0)
        t_b <- Sys.time()
        meta <- if (length(raw) > 5000000L && have_pipe) filter_pipe(raw) else filter_mem(raw)
        s <- paste(meta, collapse = "\n")
        t_c <- Sys.time()
        attr(s, "gz_bytes")    <- length(raw)                       # compressed download
        attr(s, "meta_lines")  <- length(meta)                     # metadata lines kept
        attr(s, "net_secs")    <- as.numeric(difftime(t_b, t_a, units = "secs"))
        attr(s, "gunzip_secs") <- as.numeric(difftime(t_c, t_b, units = "secs"))
        s
    }
    last_err <- "unknown error"; resets <- 0L
    for (i in seq_len(tries)) {
        txt <- tryCatch(attempt(), error = function(e) {
            last_err <<- conditionMessage(e)
            if (grepl("reset", last_err, ignore.case = TRUE)) resets <<- resets + 1L
            NULL })
        if (!is.null(txt) && nzchar(txt)) {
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
