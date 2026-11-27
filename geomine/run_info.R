#!/usr/bin/env Rscript
# run_info.R RUN_ID -- write results/label_run.json: the provenance of the
# annotations.csv that geomine/label.sh publishes (as annotations.info.json).
# Runs from the label working directory after run_stage1_update.sh.

suppressPackageStartupMessages({ library(DBI); library(RSQLite); library(jsonlite) })
run_id <- commandArgs(TRUE)[[1]]
n <- function(p) if (file.exists(p)) sum(nzchar(readLines(p, warn = FALSE))) else 0L

geo <- dbConnect(SQLite(), Sys.getenv("GEOMINE_GEOMETADB"), flags = SQLITE_RO)
snap <- dbGetQuery(geo, "SELECT value FROM metaInfo WHERE name='creation timestamp'")$value
dbDisconnect(geo)

con <- dbConnect(SQLite(), Sys.getenv("GEOMINE_STORE_DB", "data/geomine.sqlite"), flags = SQLITE_RO)
by_status <- dbGetQuery(con, "SELECT status, COUNT(*) n FROM annotation GROUP BY status")
by_model  <- dbGetQuery(con, "SELECT model, COUNT(*) n FROM annotation WHERE status='ok' GROUP BY model")
dbDisconnect(con)

cost <- sprintf("results/label_runs/%s.cost.txt", run_id)
total <- if (file.exists(cost)) grep("TOTAL", readLines(cost, warn = FALSE), value = TRUE) else character(0)

info <- list(
  run_id                = run_id,
  snapshot              = snap,
  geometadb_file        = basename(Sys.getenv("GEOMINE_GEOMETADB")),
  finished              = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
  geomine_code_revision = Sys.getenv("GEOMINE_CODE_REVISION"),
  labelled_1a           = n("data/stage1_update_1a.txt"),
  labelled_1b           = n("data/stage1_update_1b.txt"),
  unresolved            = as.integer(Sys.getenv("UNRESOLVED", "0")),
  annotation_rows       = setNames(as.list(by_status$n), by_status$status),
  ok_rows_by_model      = setNames(as.list(by_model$n), by_model$model),
  annotations_csv_md5   = unname(tools::md5sum("results/annotations.csv")),
  cost                  = if (length(total)) gsub("\\s+", " ", trimws(total[[1]])) else NULL)

dir.create("results/label_runs", showWarnings = FALSE)
write_json(info, "results/label_run.json", auto_unbox = TRUE, pretty = TRUE, null = "null")
file.copy("results/label_run.json", sprintf("results/label_runs/%s.json", run_id), overwrite = TRUE)
cat(sprintf("wrote results/label_run.json (%s, %d + %d labelled)\n",
            snap, info$labelled_1a, info$labelled_1b))
