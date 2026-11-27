#!/usr/bin/env Rscript
# run_update.R -- THE command that updates GEOmetadb data, wherever it runs: in
# the container (.devcontainer/run.sh from cron, or a shell in the dev container),
# or directly with Rscript.
# Runs the package code straight from this checkout (sources R/), so a
# `git pull` is the whole code update.
#
#   Rscript inst/scripts/run_update.R [options]
#
#   --steps=LIST   comma list, run in this order (default update,enrich,repair,
#                  finalize -- plus publish when --dest is set):
#                    update    discover new GSE, harvest from FTP, load
#                    enrich    PubMed IDs refresh + bioproject/SRA/PubMed text
#                    repair    complete series whose samples are missing
#                    finalize  index, completeness, VACUUM, ANALYZE, integrity_check
#                    publish   gates vs last publish, then atomic swap into --dest
#                    label     OPTIONAL, never a default: GEOmine Stage-1 LLM curation
#                              of new/changed series, then annotations.csv. The same
#                              work as the separate curation command run_label.R,
#                              done here under this run's lock, after everything else
#   --db=FILE      working database (default <repo>/data/GEOmetadb_update.sqlite)
#   --dest=DIR     web directory to publish GEOmetadb.sqlite.gz (+ .md5, info.json) into
#   --target=N     series to load before stopping (default Inf)
#   --batch=N --cores=N --skip=N --source=ftp|cgi   harvest knobs (150 / 8 / 0 / ftp)
#   --worklist=FILE   harvest these accessions instead of discovering
#   --tolerance=N  publish gate: allowed growth in completeness gaps (default 50)
#   --keep-previous=N  old downloads kept in DIR/previous (default 1)
#   --force        publish even if the count/completeness gates fail
#                  (never if integrity is not ok)
#   --label        also run the label step (= adding label to the steps; env LABEL=1)
#
# Every option can also come from the environment (STEPS, DB, PUBLISH_DIR,
# TARGET, BATCH, CORES, SKIP, SOURCE, WORKLIST, COMPLETENESS_TOLERANCE,
# KEEP_PREVIOUS, FORCE, PUBLISH_NAME); a command-line option wins.
# NCBI_API_KEY / NCBI_EMAIL are read from the environment; the label step reads
# OPENAI_API_KEY and its settings there too (see inst/scripts/run_label.R).
#
# Each run gets a directory <db dir>/runs/<YYYYmmdd-HHMMSS>/ (worklists, logs,
# label.log, info.json -- written last, on every exit).
#
# Examples:
#   Rscript inst/scripts/run_update.R                       # update+enrich+repair+finalize
#   Rscript inst/scripts/run_update.R --steps=enrich,finalize
#   Rscript inst/scripts/run_update.R --steps=publish --dest=/var/www/geo --force
#   Rscript inst/scripts/run_update.R --label                # ... then curate the new series
#
# Exit status: 0 ok, 1 error, 3 publish gates failed (nothing published),
#              5 label gates refused the snapshot / 6 label step failed (only with
#              --label; the database part of the run is fine),
#              75 another run holds the lock (<db dir>/.update.lock).

## ---- locate the checkout ------------------------------------------------------
script <- normalizePath(sub("^--file=", "",
                            grep("^--file=", commandArgs(FALSE), value = TRUE)[1]))
repo <- dirname(dirname(dirname(script)))

## macOS (direct runs only; the container is Linux): mclapply forks crash unless
## OBJC_DISABLE_INITIALIZE_FORK_SAFETY is set BEFORE R starts -> set it, re-exec.
if (Sys.info()[["sysname"]] == "Darwin" &&
    Sys.getenv("OBJC_DISABLE_INITIALIZE_FORK_SAFETY") != "YES") {
    Sys.setenv(OBJC_DISABLE_INITIALIZE_FORK_SAFETY = "YES")
    quit(save = "no", status = system2(file.path(R.home("bin"), "Rscript"),
                                       c(shQuote(script), shQuote(commandArgs(trailingOnly = TRUE)))))
}

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R", "fetchSoft.R", "harvestGSE.R", "harvestGPL.R",
            "loadHarvest.R", "repairGSE.R", "discoverNewGSE.R", "enrichGSE.R",
            "updateGEOmetadb.R", "finalizeGEOmetadb.R", "publishGEOmetadb.R"))
    source(file.path(repo, "R", f))

## ---- options: --key=value > environment > default ----------------------------------
args <- commandArgs(trailingOnly = TRUE)
usage <- function(msg) { cat("run_update.R:", msg, "\n(see the header of", script, "for options)\n",
                             file = stderr()); quit(save = "no", status = 1) }
bad <- args[!grepl("^--[a-z-]+(=.*)?$", args)]
if (length(bad)) usage(paste("unrecognized argument(s):", paste(bad, collapse = " ")))
cli <- setNames(sub("^--[a-z-]+=?", "", args), sub("=.*$", "", sub("^--", "", args)))
known <- c("steps", "db", "dest", "target", "batch", "cores", "skip", "source", "worklist",
           "tolerance", "keep-previous", "force", "name", "label")
if (length(setdiff(names(cli), known))) usage(paste("unknown option(s):",
                                                    paste(setdiff(names(cli), known), collapse = " ")))
opt <- function(key, envvar, default) {
    if (key %in% names(cli)) return(cli[[key]])
    v <- Sys.getenv(envvar, ""); if (nzchar(v)) v else default
}
db        <- opt("db", "DB", file.path(repo, "data", "GEOmetadb_update.sqlite"))
dest      <- opt("dest", "PUBLISH_DIR", "")
steps     <- strsplit(opt("steps", "STEPS", paste0("update,enrich,repair,finalize",
                                                   if (nzchar(dest)) ",publish" else "")), ",")[[1]]
target    <- as.numeric(opt("target", "TARGET", "Inf"))
batch     <- as.integer(opt("batch", "BATCH", "150"))
cores     <- as.integer(opt("cores", "CORES", "8"))
skip      <- as.integer(opt("skip", "SKIP", "0"))
src       <- opt("source", "SOURCE", "ftp")
worklist  <- opt("worklist", "WORKLIST", "")
tolerance <- as.integer(opt("tolerance", "COMPLETENESS_TOLERANCE", "50"))
keep_prev <- as.integer(opt("keep-previous", "KEEP_PREVIOUS", "1"))
force     <- "force" %in% names(cli) || toupper(Sys.getenv("FORCE")) %in% c("1", "TRUE", "YES")
pub_name  <- opt("name", "PUBLISH_NAME", "GEOmetadb.sqlite.gz")
api_key   <- Sys.getenv("NCBI_API_KEY")
if ("label" %in% names(cli) || toupper(Sys.getenv("LABEL")) %in% c("1", "TRUE", "YES"))
    steps <- c(steps, "label")
label_dir <- Sys.getenv("LABEL_DIR", file.path(dirname(db), "geomine_label"))

all_steps <- c("update", "enrich", "repair", "finalize", "publish", "label")
steps <- intersect(all_steps, trimws(steps))           # canonical order
if (!length(steps)) usage("no valid --steps")
if ("publish" %in% steps && !nzchar(dest)) usage("publish needs --dest=DIR (or PUBLISH_DIR)")
if ("publish" %in% steps && !dir.exists(dest)) usage(paste("--dest does not exist:", dest))
## ---- one run at a time per data directory ----------------------------------------
## An EXCLUSIVE transaction on a small SQLite lock file, held until this process
## exits. The OS drops the lock when the process dies (POSIX file locks), so a
## killed run never leaves a stale lock behind. Taken before the run directory
## exists, so a refused run leaves no info.json. (Covers runs on one kernel: all
## Docker runs, or all direct runs; not a direct macOS run vs a Docker Desktop one.)
dir.create(dirname(db), recursive = TRUE, showWarnings = FALSE)
lock_con <- dbConnect(SQLite(), file.path(dirname(db), ".update.lock"), synchronous = NULL)
invisible(dbExecute(lock_con, "PRAGMA busy_timeout = 0"))
if (!isTRUE(tryCatch({ dbExecute(lock_con, "BEGIN EXCLUSIVE"); TRUE }, error = function(e) FALSE))) {
    cat(sprintf("[%s] another GEOmetadb update holds %s -- exiting\n",
                format(Sys.time(), "%Y-%m-%d %H:%M:%S"), file.path(dirname(db), ".update.lock")),
        file = stderr())
    quit(save = "no", status = 75)
}

cache   <- file.path(dirname(db), "enrich_cache.sqlite")
run_id  <- format(Sys.time(), "%Y%m%d-%H%M%S")
run_dir <- file.path(dirname(db), "runs", run_id)
dir.create(run_dir, recursive = TRUE, showWarnings = FALSE)
Sys.setenv(SCRATCH_DIR = run_dir)
version <- tryCatch(read.dcf(file.path(repo, "DESCRIPTION"), "Version")[1, 1],
                    error = function(e) NA_character_)

## ---- logging that never leaks the NCBI key ----------------------------------------
redact <- function(x) {
    x <- gsub("api_key=[^&'\" \t\r\n]+", "api_key=REDACTED", x)
    if (nchar(api_key) >= 8) x <- gsub(api_key, "REDACTED", x, fixed = TRUE)
    ok <- Sys.getenv("OPENAI_API_KEY")
    if (nchar(ok) >= 8) x <- gsub(ok, "REDACTED", x, fixed = TRUE)
    x
}
say <- function(...) cat(sprintf("[%s] %s\n", format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
                                 redact(sprintf(...))))
warns <- character(0)
quiet_warnings <- function(expr) withCallingHandlers(expr, warning = function(w) {
    warns <<- c(warns, redact(conditionMessage(w))); say("WARNING: %s", conditionMessage(w))
    invokeRestart("muffleWarning")
})

## info.json is written LAST, on every exit path.
t0 <- Sys.time(); info <- list()
finish <- function(status, code) {
    info <- c(list(status = status, run_id = run_id, steps = steps,
                   started = format(t0, "%Y-%m-%dT%H:%M:%S%z"),
                   finished = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                   minutes = round(as.numeric(difftime(Sys.time(), t0, units = "mins")), 1),
                   package_version = version), info,
              list(warnings = unique(warns)))
    jsonlite::write_json(info, file.path(run_dir, "info.json"), auto_unbox = TRUE,
                         pretty = TRUE, null = "null", digits = NA)
    say("run %s: %s (%.0f min)", run_id, status, info$minutes)
    quit(save = "no", status = code)
}
step <- function(what, expr) tryCatch(quiet_warnings(expr), error = function(e) {
    say("ERROR in %s: %s", what, conditionMessage(e)); finish(paste("error in", what), 1L) })

## The optional label step: geomine/label.sh, the worker run_label.R also drives
## (see its header); this run already holds the lock. Output streams to this log;
## GEOmine's full output goes to <run dir>/label.log. Returns label.sh's exit code.
db_timestamp <- function() {
    con <- dbConnect(SQLite(), db, flags = SQLITE_RO); on.exit(dbDisconnect(con))
    dbGetQuery(con, "SELECT value FROM metaInfo WHERE name='creation timestamp'")$value[1]
}
run_label <- function(mode) {
    Sys.setenv(GEOMETADB_DB = db, LABEL_DIR = label_dir,
               LABEL_LOG = file.path(run_dir, "label.log"))
    st <- suppressWarnings(system2("bash", c(shQuote(file.path(repo, "geomine", "label.sh")), mode),
                                   stdout = "", stderr = ""))
    if (is.null(st) || is.na(st)) 1L else as.integer(st)
}

counts <- function() {
    con <- dbConnect(SQLite(), db); on.exit(dbDisconnect(con))
    vapply(c("gse", "gsm", "gpl"), function(t)
        dbGetQuery(con, sprintf("SELECT COUNT(*) n FROM %s", t))$n, numeric(1))
}

## ---- pre-clean: fold any WAL a killed run left behind back into the file -------
if (!file.exists(db) && !("update" %in% steps))
    usage(paste("database not found:", db))
for (f in c(db, cache)) if (file.exists(f)) {
    con <- dbConnect(SQLite(), f)
    dbExecute(con, "PRAGMA wal_checkpoint(TRUNCATE)")
    dbGetQuery(con, "PRAGMA journal_mode=DELETE")
    dbDisconnect(con)
}
before <- if (file.exists(db)) counts() else c(gse = 0, gsm = 0, gpl = 0)
say("run %s: steps=%s db=%s | gse=%d gsm=%d gpl=%d", run_id, paste(steps, collapse = ","),
    db, before[["gse"]], before[["gsm"]], before[["gpl"]])

## ---- an unfinished label run (killed while its Batch was out) goes first ----------
## Its run id comes from the DB timestamp. update/enrich/repair are about to write
## a new one, after which its in-flight (already paid) batches could never be
## collected. So resume it now, while the timestamp still matches -- whether or not
## this run labels: curation is normally the separate run_label.R job.
pending <- file.path(label_dir, "state", "pending.env")
if (any(c("update", "enrich", "repair") %in% steps) && file.exists(pending) && file.exists(db)) {
    p_ts <- sub("^SNAPSHOT_TS=", "", grep("^SNAPSHOT_TS=", readLines(pending, warn = FALSE), value = TRUE))
    cur  <- tryCatch(db_timestamp(), error = function(e) NA_character_)
    if (length(p_ts) && identical(p_ts[1], cur)) {
        if (nzchar(Sys.getenv("OPENAI_API_KEY"))) {
            say("resuming the unfinished label run for '%s' before changing the DB", p_ts[1])
            ex <- run_label("run")
            info$label_resumed <- list(snapshot = p_ts[1], exit = ex)
            if (!ex %in% c(0L, 2L))
                warns <- c(warns, sprintf("resumed label run for '%s' failed (exit %d); see label.log",
                                          p_ts[1], ex))
        } else {
            warns <- c(warns, sprintf(paste0("unfinished label run for '%s' is abandoned (no OPENAI_API_KEY): ",
                                             "its in-flight batches will not be collected"), p_ts[1]))
            say("WARNING: %s", tail(warns, 1))
        }
    }
}

## ---- update (+ enrich/repair, which updateGEOmetadb runs after loading) --------------
if ("update" %in% steps) {
    res <- step("update", updateGEOmetadb(
        target = target, db_out = db, db_src = file.path(dirname(db), "GEOmetadb.sqlite"),
        batch = batch, cores = cores, skip = skip, source = src,
        discover = !nzchar(worklist), worklist = if (nzchar(worklist)) worklist,
        scratch = run_dir, api_key = api_key,
        enrich = "enrich" %in% steps, repair = "repair" %in% steps, verbose = TRUE))
    if ("enrich" %in% steps && is.null(res$enrich))
        warns <- c(warns, "enrich failed (data keep the previous enrichment)")
    if ("repair" %in% steps && is.null(res$repair))
        warns <- c(warns, "repair failed")
} else {
    if ("enrich" %in% steps)
        step("enrich", enrichGSE(db, cache = cache, log_dir = run_dir,
                                 refresh_pubmed_id = TRUE, api_key = api_key))
    if ("repair" %in% steps)
        step("repair", repairGSE(db, cache = cache, batch = batch, cores = cores,
                                 source = src, api_key = api_key,
                                 log_file = file.path(run_dir, "update_progress.log")))
    ## A new data state gets a new timestamp (updateGEOmetadb sets it itself), so
    ## the label step never sees a changed file under an already-labelled timestamp.
    if (any(c("enrich", "repair") %in% steps)) {
        con <- dbConnect(SQLite(), db)
        dbExecute(con, "UPDATE metaInfo SET value=? WHERE name='creation timestamp'",
                  params = list(format(Sys.time(), "%Y-%m-%d %H:%M:%S")))
        dbDisconnect(con)
    }
}
after <- counts()
info$counts <- as.list(after)
info$added  <- as.list(after - before)

## ---- finalize ---------------------------------------------------------------------
fin <- NULL
if ("finalize" %in% steps) {
    say("finalizing (index, completeness, VACUUM, ANALYZE, integrity_check)...")
    fin <- step("finalize", finalizeGEOmetadb(db, gzip = FALSE, cache = cache, verbose = FALSE))
    for (k in names(fin$completeness)) say("  completeness %-40s %s", k, fin$completeness[[k]])
    info$integrity    <- fin$integrity
    info$db_bytes     <- fin$size_bytes
    info$completeness <- as.list(fin$completeness)
    if (!identical(fin$integrity, "ok")) {
        say("integrity_check: %s", fin$integrity); finish("integrity check failed", 1L)
    }
}
say("summary: +%d series, +%d samples, +%d platforms -> gse=%d gsm=%d gpl=%d",
    info$added$gse, info$added$gsm, info$added$gpl, after[["gse"]], after[["gsm"]], after[["gpl"]])

## ---- publish ----------------------------------------------------------------------
pub_failed <- FALSE
if ("publish" %in% steps) {
    pub <- step("publish", publishGEOmetadb(
        db, dest_dir = dest, name = pub_name, integrity = fin$integrity,
        tolerance = tolerance, force = force, keep_previous = keep_prev, cores = cores,
        extra = list(run_id = run_id, package_version = version)))
    info$publish <- list(status = pub$status, failures = pub$failures, file = pub$file)
    if (is.null(info$integrity) && !is.null(pub$info)) info$integrity <- pub$info$integrity
    if (pub$status != "published") {
        say("PUBLISH GATES FAILED -- nothing published:")
        for (f in pub$failures) say("  - %s", f)
        say("check runs/%s, then rerun with --steps=publish --force to publish anyway", run_id)
        pub_failed <- TRUE                     # still label: the data are fine
    }
}

## ---- label (last: the download is not held up by the OpenAI Batch wait) ---------------
lab <- 0L
if ("label" %in% steps) {
    mode <- "run"
    say("label (%s): GEOmine Stage-1 curation; full output in runs/%s/label.log", mode, run_id)
    lab <- run_label(mode)
    lr <- file.path(label_dir, "results", "label_run.json")
    info$label <- list(mode = mode, exit = lab,
                       run = if (mode != "check" && lab %in% c(0L, 2L) && file.exists(lr))
                                 jsonlite::read_json(lr))
    if (lab == 2L) warns <- c(warns, "label: some GSEs unresolved (retried next run)")
}
if (pub_failed) finish("gates_failed", 3L)
if (lab == 3L)  finish("label_gates_failed", 5L)
if (!lab %in% c(0L, 2L)) finish("error in label", 6L)
finish("ok", 0L)
