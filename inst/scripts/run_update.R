#!/usr/bin/env Rscript
# run_update.R -- harvest new GSE series from GEO (FTP) and load them into a
# WORKING COPY of the GEOmetadb database. Resumable and idempotent.
#
#   Rscript inst/scripts/run_update.R [N] [batch] [cores]
#     N      how many of the newest new-GSE accessions to target (default 5000)
#     batch  series per batch before a DB write             (default 150)
#     cores  parallel FTP fetches                           (default 8)
#
# Never writes the source DB: it copies data/GEOmetadb.sqlite ->
# data/GEOmetadb_update.sqlite on first run and appends only to the copy.
# Progress is logged to scratch/update_progress.log; harvested accessions are
# checkpointed to scratch/harvested_done.txt so a re-run continues where it left
# off. Loading is idempotent (series already present are skipped), so a crash
# mid-batch is safe.

# macOS forks (mclapply) crash in objc/CoreFoundation network init unless this
# is set before forking; harmless on Linux.
Sys.setenv(OBJC_DISABLE_INITIALIZE_FORK_SAFETY = "YES")
suppressPackageStartupMessages({ library(RSQLite); library(parallel) })
for (f in c("parseGeoSoft.R","fetchSoft.R","harvestGSE.R","harvestGPL.R","loadHarvest.R"))
    source(file.path("R", f))

a      <- commandArgs(trailingOnly = TRUE)
TARGET <- if (length(a) >= 1) as.integer(a[1]) else 5000L   # series to LOAD
BATCH  <- if (length(a) >= 2) as.integer(a[2]) else 150L
CORES  <- if (length(a) >= 3) as.integer(a[3]) else 8L
SKIP   <- if (length(a) >= 4) as.integer(a[4]) else 3000L   # newest N skipped (not on FTP yet)
POOL   <- as.integer(TARGET * 1.8)                          # candidate buffer for 404s

scratch   <- Sys.getenv("SCRATCH_DIR",
    unset = file.path(tempdir()))
list_file <- file.path(scratch, "new_gse.txt")
done_file <- file.path(scratch, "harvested_done.txt")
log_file  <- file.path(scratch, "update_progress.log")
db_src    <- file.path("data", "GEOmetadb.sqlite")
db_out    <- file.path("data", "GEOmetadb_update.sqlite")

logmsg <- function(...) {
    line <- sprintf("[%s] %s", format(Sys.time(), "%H:%M:%S"), sprintf(...))
    cat(line, "\n"); cat(line, "\n", file = log_file, append = TRUE)
}

## ---- working copy (never touch the source) --------------------------------
if (!file.exists(db_out)) {
    logmsg("copying %s -> %s (~18GB, one-time)...", db_src, db_out)
    file.copy(db_src, db_out, overwrite = FALSE)
    logmsg("copy complete.")
}

## ---- candidate worklist: newest-available first (skip the too-new FTP
## frontier), minus already-done/loaded. Ordered newest-first so we load the
## most recent series that actually exist on FTP. --------
all_acc <- readLines(list_file)
avail   <- head(all_acc, max(0L, length(all_acc) - SKIP))   # drop newest SKIP
cand    <- rev(tail(avail, POOL))                            # newest-available first
done    <- if (file.exists(done_file)) readLines(done_file) else character(0)
con <- dbConnect(SQLite(), db_out)
present <- .present(con, "gse", "gse", cand)
todo <- setdiff(cand, c(done, present))                      # setdiff keeps cand's order
logmsg("goal=%d loaded; candidates=%d, already done/in-DB=%d, to try=%d (cores=%d, batch=%d, skip=%d)",
       TARGET, length(cand), length(cand) - length(todo), length(todo), CORES, BATCH, SKIP)

## ---- process in batches until TARGET series are loaded ---------------------
fetch1 <- function(acc) tryCatch(.harvest_one_ftp(acc), error = function(e) NULL)
batches <- if (length(todo)) split(todo, ceiling(seq_along(todo) / BATCH)) else list()
t0 <- Sys.time(); tot_series <- 0L; tot_sm <- 0L

for (b in seq_along(batches)) {
    if (tot_series >= TARGET) { logmsg("reached goal of %d loaded series; stopping.", TARGET); break }
    acc  <- batches[[b]]
    recs <- Filter(Negate(is.null), mclapply(acc, fetch1, mc.cores = CORES))
    gpl_rows <- unlist(lapply(recs, `[[`, "gpl"), recursive = FALSE)
    if (length(gpl_rows))
        gpl_rows <- gpl_rows[!duplicated(vapply(gpl_rows, function(x) x$gpl, character(1)))]

    n <- tryCatch(loadHarvest(con, recs, gpl_rows, verbose = FALSE),
                  error = function(e) { logmsg("  load error batch %d: %s", b, conditionMessage(e)); -1L })
    if (n >= 0) {
        ok <- vapply(recs, function(r) r$accession, character(1))
        cat(paste0(ok, "\n"), file = done_file, append = TRUE, sep = "")
        tot_series <- tot_series + length(ok)
        tot_sm <- tot_sm + sum(vapply(recs, function(r) length(r$gsm), integer(1)))
    }
    rate <- tot_series / max(1, as.numeric(difftime(Sys.time(), t0, units = "secs")))
    logmsg("batch %d/%d: fetched %d/%d, loaded %d | cumulative %d series, %d samples (%.1f series/s)",
           b, length(batches), length(recs), length(acc), max(n,0), tot_series, tot_sm, rate)
}

## ---- refresh metaInfo timestamp on the copy --------------------------------
dbExecute(con, "UPDATE metaInfo SET value=? WHERE name='creation timestamp'",
          params = list(format(Sys.time(), "%Y-%m-%d %H:%M:%S")))
final_gse <- dbGetQuery(con, "SELECT COUNT(*) n FROM gse")$n
dbDisconnect(con)
logmsg("DONE. added %d series, %d samples this run; DB now holds %d series total.",
       tot_series, tot_sm, final_gse)
