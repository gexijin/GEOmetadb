#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/promotion.R")

args <- commandArgs(trailingOnly = TRUE)
value <- function(name, default = NULL) {
  x <- args[startsWith(args, paste0(name, "="))]
  if (length(x)) sub(paste0(name, "="), "", x[[1]], fixed = TRUE) else default
}
promotion_run_id <- value("--run-id", Sys.getenv("GEOMINE_RUN_ID", sprintf(
  "disease-promotion-%s", format(Sys.time(), "%Y%m%dT%H%M%S"))))
con <- open_harmonization_store()
on.exit(dbDisconnect(con), add = TRUE)
print(promote_mappings(con, promotion_run_id))
