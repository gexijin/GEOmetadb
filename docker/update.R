#!/usr/bin/env Rscript
# update.R -- one unattended GEOmetadb update inside the container.
#
#   pre-clean -> updateGEOmetadb() (discover, harvest, enrich, repair)
#   -> finalizeGEOmetadb() (index, completeness, VACUUM, ANALYZE, integrity)
#   -> publish gates -> $RUN_DIR/info.json
#
# It never touches the web directory: publish.sh does that, and only when this
# script exits 0. Called by entrypoint.sh; all settings come from the env.
#
# Exit status: 0 = gates passed (publish), 3 = gates failed (do not publish),
#              1 = error.

suppressPackageStartupMessages({ library(GEOmetadb); library(RSQLite) })

env  <- function(k, d) { v <- Sys.getenv(k, ""); if (nzchar(v)) v else d }
flag <- function(k, d) toupper(env(k, d)) %in% c("TRUE", "T", "1", "YES")

data_dir <- env("DATA_DIR", "/data")
db       <- file.path(data_dir, env("DB_FILE", "GEOmetadb.sqlite"))
cache    <- file.path(dirname(db), "enrich_cache.sqlite")
run_dir  <- env("RUN_DIR", file.path(data_dir, "runs", format(Sys.time(), "%Y%m%d-%H%M%S")))
state    <- file.path(data_dir, "state", "last_published.json")
target   <- as.numeric(env("TARGET", "Inf"))
cores    <- as.integer(env("CORES", "8"))
batch    <- as.integer(env("BATCH", "150"))
skip     <- as.integer(env("SKIP", "0"))
tol      <- as.integer(env("COMPLETENESS_TOLERANCE", "50"))
dir.create(run_dir, recursive = TRUE, showWarnings = FALSE)

say <- function(...) cat(sprintf("[%s] %s\n", format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
                                 sprintf(...)))
warns <- character(0)
keep_warnings <- function(expr) withCallingHandlers(expr, warning = function(w) {
    warns <<- c(warns, conditionMessage(w)); say("WARNING: %s", conditionMessage(w))
    invokeRestart("muffleWarning")
})
counts <- function() {
    con <- dbConnect(SQLite(), db); on.exit(dbDisconnect(con))
    vapply(c("gse", "gsm", "gpl", "gse_gsm", "gse_gpl", "geoConvert"), function(t)
        dbGetQuery(con, sprintf("SELECT COUNT(*) n FROM %s", t))$n, numeric(1))
}

if (!file.exists(db))
    stop("database not found: ", db, " -- bootstrap /data first (see docker/README.md)")

## ---- pre-clean: fold any WAL left by a killed run back into the file -------
for (f in c(db, cache)) if (file.exists(f)) {
    con <- dbConnect(SQLite(), f)
    dbExecute(con, "PRAGMA wal_checkpoint(TRUNCATE)")
    dbGetQuery(con, "PRAGMA journal_mode=DELETE")
    dbDisconnect(con)
}
before <- counts()
say("start: db=%s gse=%d gsm=%d gpl=%d (cores=%d batch=%d skip=%d target=%s)",
    db, before[["gse"]], before[["gsm"]], before[["gpl"]], cores, batch, skip, format(target))
t0 <- Sys.time()

## ---- update -----------------------------------------------------------------
res <- keep_warnings(updateGEOmetadb(
    target = target, db_out = db, db_src = db, batch = batch, cores = cores,
    skip = skip, source = "ftp", discover = TRUE, scratch = run_dir,
    enrich = flag("ENRICH", "TRUE"), repair = flag("REPAIR", "TRUE"), verbose = TRUE))

## ---- finalize (no gzip here: publish.sh compresses with pigz) -------------
say("finalizing (index, completeness, VACUUM, ANALYZE, integrity_check)...")
fin <- keep_warnings(finalizeGEOmetadb(db, gzip = FALSE, cache = cache, verbose = FALSE))
after <- counts()
comp  <- fin$completeness
gaps  <- sum(comp[1:5], na.rm = TRUE)           # real gaps (GEO has samples we lack)
for (k in names(comp)) say("  completeness %-40s %s", k, comp[[k]])

## ---- gates: integrity ok, nothing shrank, completeness not worse -----------
prev <- if (file.exists(state)) jsonlite::fromJSON(state) else NULL
fail <- character(0)
if (!identical(fin$integrity, "ok"))
    fail <- c(fail, paste("integrity_check:", fin$integrity))
if (is.null(res$enrich) && flag("ENRICH", "TRUE"))
    warns <- c(warns, "enrich failed or was skipped (published data keep last week's enrichment)")
base <- if (!is.null(prev)) prev$counts else as.list(before)
for (t in c("gse", "gsm", "gpl"))
    if (after[[t]] < base[[t]])
        fail <- c(fail, sprintf("%s count shrank: %d -> %d", t, base[[t]], after[[t]]))
prev_gaps <- if (!is.null(prev$completeness_gaps)) prev$completeness_gaps else 0
if (gaps > prev_gaps + tol)
    fail <- c(fail, sprintf("completeness gaps %d > last published %d + tolerance %d",
                            gaps, prev_gaps, tol))

info <- list(
    status            = if (length(fail)) "gates_failed" else "ok",
    run_id            = basename(run_dir),
    started           = format(t0, "%Y-%m-%dT%H:%M:%S%z"),
    finished          = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    minutes           = round(as.numeric(difftime(Sys.time(), t0, units = "mins")), 1),
    package_version   = as.character(packageVersion("GEOmetadb")),
    counts            = as.list(after),
    added             = as.list(after - before),
    integrity         = fin$integrity,
    db_bytes          = fin$size_bytes,
    completeness      = as.list(comp),
    completeness_gaps = gaps,
    enrich            = if (is.null(res$enrich)) NULL else
                            res$enrich[vapply(res$enrich, function(x) is.atomic(x) && length(x) == 1, TRUE)],
    gate_failures     = fail,
    warnings          = unique(warns))
jsonlite::write_json(info, file.path(run_dir, "info.json"), auto_unbox = TRUE,
                     pretty = TRUE, null = "null", digits = NA)

say("summary: +%d series, +%d samples, +%d platforms -> gse=%d gsm=%d gpl=%d; %.1f GB; %.0f min",
    info$added$gse, info$added$gsm, info$added$gpl, after[["gse"]], after[["gsm"]],
    after[["gpl"]], fin$size_bytes / 1e9, info$minutes)
if (length(fail)) {
    say("GATES FAILED -- NOT publishing:"); for (f in fail) say("  - %s", f)
    quit(save = "no", status = 3)
}
say("gates passed")
