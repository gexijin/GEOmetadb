#!/usr/bin/env Rscript
# Integration test for the download layer (R/fetchSoft.R). Needs network.
#   Rscript tests/test_fetchSoft.R
# Checks: truncated/corrupt .gz is rejected by both filter paths; an absent
# series (404) fails at once without retries; FTP and CGI fetches return text
# that parses to a series with all its samples.

for (f in c("parseGeoSoft.R", "fetchSoft.R", "harvestGSE.R")) source(file.path("R", f))
ok <- function(cond, msg) { cat(if (isTRUE(cond)) "PASS" else "FAIL", msg, "\n"); if (!isTRUE(cond)) quit(status = 1) }

## ---- gzip integrity, both paths ---------------------------------------------
lines <- c("^SERIES = GSE0", rep("!Series_title = x", 50000), rep("1\t2\t3", 50000), "!Sample_last = y")
gz <- tempfile(fileext = ".gz"); con <- gzfile(gz, "w"); writeLines(lines, con); close(con)
raw <- readBin(gz, "raw", file.size(gz))
cut <- tempfile(fileext = ".gz"); writeBin(raw[1:(length(raw) %/% 2)], cut)
meta <- lines[startsWith(lines, "!") | startsWith(lines, "^")]

ok(identical(.gz_meta_pipe(gz), meta),                 "pipe path keeps exactly the metadata lines")
ok(identical(.gz_meta_mem(gz), meta),                  "memory path keeps exactly the metadata lines")
ok(inherits(try(.gz_meta_pipe(cut), silent = TRUE), "try-error"), "pipe path rejects a truncated .gz")
ok(inherits(try(.gz_meta_mem(cut),  silent = TRUE), "try-error"), "memory path rejects a truncated .gz")

## ---- 404: fail fast, no retries, no URL in the message ----------------------
t0 <- Sys.time()
e  <- tryCatch(.geo_get_ftp("GSE999999999"), error = conditionMessage)
dt <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
ok(grepl("HTTP 404", e) && grepl("not retried", e), sprintf("absent series -> '%s'", e))
ok(dt < 10, sprintf("absent series fails fast (%.1f s)", dt))
ok(!grepl("https://", e, fixed = TRUE), "error message carries no URL")

## ---- real fetches -------------------------------------------------------------
for (acc in c("GSE1", "GSE810")) {                         # small + array w/ tables
    txt  <- .geo_get_ftp(acc)
    ents <- parseGeoSoft(txt)
    ser  <- Filter(function(x) x$type == "SERIES", ents)[[1]]
    n    <- length(Filter(function(x) x$type == "SAMPLE", ents))
    ok(n > 0 && n == length(unique(.vals(ser, "Series_sample_id"))),
       sprintf("%s via FTP: %d samples, %d kB gz, tries=%d", acc, n,
               attr(txt, "gz_bytes") %/% 1000, attr(txt, "tries")))
}
cgi <- .geo_get("GSE1", "self")
ok(grepl("^\\^SERIES = GSE1", cgi) && !grepl("\r", cgi, fixed = TRUE), "GSE1 via CGI: series record, no CR")
cat("ALL PASS\n")
