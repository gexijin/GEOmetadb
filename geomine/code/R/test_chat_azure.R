#!/usr/bin/env Rscript

# Hermetic tests for retry bounds and telemetry helpers. No network calls.

source("R/chat_azure.R")

check <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("  ok -", label, "\n")
}

cat("Azure retry bounds\n")
ms <- httr2::response(status_code = 429,
  headers = list(`retry-after-ms` = "1255000"))
sec <- httr2::response(status_code = 429,
  headers = list(`Retry-After` = "7"))
none <- httr2::response(status_code = 503)
check(identical(azure_retry_after(ms), 1255),
      "retry-after-ms is parsed as seconds")
check(identical(azure_retry_after(sec), 7),
      "Retry-After seconds are parsed")
check(is.na(azure_retry_after(none)),
      "missing server delay falls back to jittered backoff")
check(AZURE_MAX_RETRY_AFTER <= AZURE_MAX_BACKOFF,
      "server-requested waits cannot exceed the normal backoff ceiling by default")

cat("Retry telemetry\n")
path <- tempfile(fileext = ".tsv")
log_retry("model", "medium", "retry", 2L, 3.25, path)
z <- read.delim(path, check.names = FALSE)
unlink(c(path, paste0(path, ".lock")))
check(nrow(z) == 1L && z$event == "retry" && z$try == 2L && z$delay_s == 3.25,
      "retry events are durably tabulated")

cat("All chat_azure tests passed.\n")
