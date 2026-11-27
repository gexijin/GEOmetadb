#!/usr/bin/env Rscript
# run_label.R -- the CURATION command, separate from the update: GEOmine Stage-1
# LLM labelling of the series that are new or changed in the GEOmetadb database,
# then annotations.csv (+ annotations.info.json) published by atomic rename.
# Off by default everywhere: run it on its own (cron line, by hand), or let the
# update do the same work at its end with `run_update.R --label`.
#
#   Rscript inst/scripts/run_label.R [options]
#   (container: .devcontainer/run.sh label [options])
#
#   --db=FILE   GEOmetadb file (default <repo>/data/GEOmetadb_update.sqlite); only read
#   --check     no paid call, nothing registered: gates (dry run) + GEOmine preflight
#   --force     register the snapshot's partition even though the gates refused it
#               (after reading the GATES FAILED lines)
#
# Environment: OPENAI_API_KEY (required unless --check), DB, LABEL_DIR (default
# <db dir>/geomine_label), ANNOTATIONS_DIR (default <db dir>), LABEL_MAX_NEW,
# LABEL_MAX_DROP, STAGE1_UPDATE_MAX_RELABEL. The worker is geomine/label.sh
# (its header documents the steps and LABEL_DIR's layout).
#
# Takes the update's lock (<db dir>/.update.lock) for the whole run, so the DB
# cannot change while it is labelled, and an update and a labelling run never
# overlap. The OpenAI Batch wait is usually 1-2 h, at most ~24 h. Rerunning
# resumes: the run id comes from the DB timestamp, so in-flight batches are
# reattached, never paid twice. Each run gets <db dir>/runs/<id>-label/
# (label.log; info.json written last).
#
# Exit status: 0 done (a few unresolved GSEs are only a warning: the next run
#              retries them), 1 error, 5 the gates refused the snapshot (nothing
#              labelled), 6 the label step failed, 75 another run holds the lock.

script <- normalizePath(sub("^--file=", "",
                            grep("^--file=", commandArgs(FALSE), value = TRUE)[1]))
repo <- dirname(dirname(dirname(script)))
suppressPackageStartupMessages(library(RSQLite))

args <- commandArgs(trailingOnly = TRUE)
usage <- function(msg) { cat("run_label.R:", msg, "\n(see the header of", script, "for options)\n",
                             file = stderr()); quit(save = "no", status = 1) }
cli <- setNames(sub("^--[a-z-]+=?", "", args), sub("=.*$", "", sub("^--", "", args)))
if (length(args) && (any(!grepl("^--[a-z-]+(=.*)?$", args)) ||
                     length(setdiff(names(cli), c("db", "check", "force")))))
    usage(paste("unknown argument(s):", paste(args, collapse = " ")))
db <- if ("db" %in% names(cli)) cli[["db"]] else
    Sys.getenv("DB", file.path(repo, "data", "GEOmetadb_update.sqlite"))
mode <- if ("check" %in% names(cli)) "check" else if ("force" %in% names(cli)) "force" else "run"
if (!file.exists(db)) usage(paste("database not found:", db))
db <- normalizePath(db)

say <- function(...) cat(sprintf("[%s] %s\n", format(Sys.time(), "%Y-%m-%d %H:%M:%S"), sprintf(...)))

## ---- the update's lock (see run_update.R): one writer/labeller per data dir ------
lock_con <- dbConnect(SQLite(), file.path(dirname(db), ".update.lock"), synchronous = NULL)
invisible(dbExecute(lock_con, "PRAGMA busy_timeout = 0"))
if (!isTRUE(tryCatch({ dbExecute(lock_con, "BEGIN EXCLUSIVE"); TRUE }, error = function(e) FALSE))) {
    cat(sprintf("[%s] another GEOmetadb run holds %s -- exiting\n",
                format(Sys.time(), "%Y-%m-%d %H:%M:%S"), file.path(dirname(db), ".update.lock")),
        file = stderr())
    quit(save = "no", status = 75)
}

run_id  <- paste0(format(Sys.time(), "%Y%m%d-%H%M%S"), "-label")
run_dir <- file.path(dirname(db), "runs", run_id)
dir.create(run_dir, recursive = TRUE, showWarnings = FALSE)
label_dir <- Sys.getenv("LABEL_DIR", file.path(dirname(db), "geomine_label"))
t0 <- Sys.time()
say("label run %s (%s): db=%s; full output in runs/%s/label.log", run_id, mode, db, run_id)

Sys.setenv(GEOMETADB_DB = db, LABEL_DIR = label_dir, LABEL_LOG = file.path(run_dir, "label.log"))
st <- suppressWarnings(system2("bash", c(shQuote(file.path(repo, "geomine", "label.sh")), mode),
                               stdout = "", stderr = ""))
st <- if (is.null(st) || is.na(st)) 1L else as.integer(st)

status <- switch(as.character(st), "0" = "ok", "2" = "ok", "3" = "label_gates_failed", "error in label")
code   <- switch(as.character(st), "0" = 0L, "2" = 0L, "3" = 5L, 6L)
lr <- file.path(label_dir, "results", "label_run.json")
info <- list(status = status, run_id = run_id, steps = "label", mode = mode,
             started = format(t0, "%Y-%m-%dT%H:%M:%S%z"),
             finished = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
             minutes = round(as.numeric(difftime(Sys.time(), t0, units = "mins")), 1),
             label = list(exit = st, run = if (mode != "check" && st %in% c(0L, 2L) && file.exists(lr))
                                                jsonlite::read_json(lr)),
             warnings = if (st == 2L) "some GSEs unresolved (retried next run)" else list())
jsonlite::write_json(info, file.path(run_dir, "info.json"), auto_unbox = TRUE,
                     pretty = TRUE, null = "null", digits = NA)
say("label run %s: %s (%.0f min)", run_id, status, info$minutes)
quit(save = "no", status = code)
