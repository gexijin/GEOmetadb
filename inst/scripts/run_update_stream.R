#!/usr/bin/env Rscript
# run_update_stream.R -- STREAMING harvest of new GSE series into a working copy
# of the GEOmetadb database. Prototype alternative to run_update.R.
#
#   Rscript inst/scripts/run_update_stream.R [TARGET] [CORES] [TIMEOUT] [FLUSH] [SKIP] [INTERVAL] [SOURCE]
#     TARGET   series to LOAD before stopping                (default 300)
#     CORES    persistent harvest workers (peak concurrency) (default 4)
#     TIMEOUT  per-series wall-clock cap, seconds            (default 120)
#     FLUSH    series buffered per DB commit                 (default 30)
#     SKIP     newest N accessions to avoid (FTP frontier)   (default 500)
#     INTERVAL min seconds between requests to NCBI          (default 1)
#     SOURCE   "ftp" (bulk) | "cgi" (backup pass)            (default ftp)
#
# CGI BACKUP PASS -----------------------------------------------------------
# The FTP run records every failed accession to failed.txt. Some fail because
# they are public but not yet on the FTP mirror (the SKIP frontier / scattered
# 404s) or hit a transient reset -- all recoverable via the GEO acc.cgi service,
# which reads the live database and returns metadata WITHOUT data tables. Run a
# second, gentler pass over those accessions:
#     GEO_WORKLIST=$SCRATCH_DIR/failed.txt \
#       Rscript inst/scripts/run_update_stream.R 100000 3 120 30 500 3 cgi
# CGI is throttled (the NCBI key does not apply), so use low CORES + larger
# INTERVAL. The CGI path fetches series+samples only; referenced-but-absent
# platforms are backfilled via harvestGPL. Embargoed series stay unavailable
# everywhere until released.
#
# BE POLITE TO NCBI ---------------------------------------------------------
# The main process hands out at most one task per INTERVAL seconds, so requests
# to the GEO FTP mirror are spaced >= INTERVAL apart (a global rate cap of
# 1/INTERVAL req/s, e.g. 1/s at the 1s default) regardless of worker count.
# In-flight tasks are also capped at CORES, bounding PEAK concurrent connections
# to CORES. A slow single-cell download occupies a background worker but does
# NOT delay the paced dispatch of the next series -- straggler-immunity is kept.
#
# ADAPTIVE BACKOFF: when workers report transient network stress (connection
# resets, timeouts, 5xx), the dispatcher doubles the current spacing (up to
# MAXBACKOFF seconds), then decays it back toward INTERVAL as requests succeed.
# So the pool automatically slows down when NCBI pushes back and speeds up again
# once it recovers, rather than hammering through a rough patch.
#
# WHY THIS EXISTS -----------------------------------------------------------
# run_update.R harvests each batch of 150 with mclapply, which is a *barrier*:
# the batch cannot load until its slowest member finishes. One big single-cell
# family.soft.gz then stalls 149 already-finished series (observed batches swing
# from 41s to 33min for the same 150). This script removes the barrier with a
# producer/consumer stream:
#   * a persistent pool of crew workers harvests series concurrently and returns
#     records as each one finishes (fast series never wait on slow ones);
#   * the MAIN process is the SOLE SQLite writer -- it drains completed records
#     and commits them in chunks. Honors "one writer at a time" by construction.
#   * a slow single-cell series simply stays in flight in the background; when
#     TARGET fast series are loaded we stop, cancelling any stragglers (they are
#     re-harvested next run -- loadHarvest is idempotent, the DB is the state).
#
# crew workers are spawned PROCESSES (via mirai/nanonext), not forks, so the
# macOS objc/CoreFoundation fork crash that plagues mclapply does not apply and
# OBJC_DISABLE_INITIALIZE_FORK_SAFETY is unnecessary here.

suppressPackageStartupMessages({ library(RSQLite); library(crew) })

a       <- commandArgs(trailingOnly = TRUE)
TARGET   <- if (length(a) >= 1) as.integer(a[1]) else 300L
CORES    <- if (length(a) >= 2) as.integer(a[2]) else 4L
TIMEOUT  <- if (length(a) >= 3) as.numeric(a[3]) else 120
FLUSH    <- if (length(a) >= 4) as.integer(a[4]) else 30L
SKIP     <- if (length(a) >= 5) as.integer(a[5]) else 500L
INTERVAL <- if (length(a) >= 6) as.numeric(a[6]) else 1
SOURCE   <- if (length(a) >= 7) a[7] else "ftp"   # "ftp" (bulk) | "cgi" (backup pass)
MAXBACKOFF <- 60                       # ceiling on the adaptive request spacing (s)
POOL     <- as.integer(TARGET * 2.5)   # candidates to enqueue (buffer for 404s + stragglers)

scratch   <- Sys.getenv("SCRATCH_DIR", unset = tempdir())
list_file <- file.path(scratch, "new_gse.txt")
done_file <- file.path(scratch, "harvested_done.txt")
log_file  <- file.path(scratch, "update_stream.log")
timing_file <- file.path(scratch, "timing.csv")   # per-series diagnostics
failed_file <- file.path(scratch, "failed.txt")   # accessions that failed this run
db_src    <- file.path("data", "GEOmetadb.sqlite")
## GEO_UPDATE_DB overrides the write target -- point it at a throwaway schema-only
## DB for tests so trial runs never touch the real working copy.
db_out    <- Sys.getenv("GEO_UPDATE_DB", unset = file.path("data", "GEOmetadb_update.sqlite"))
r_files   <- normalizePath(file.path("R",
    c("parseGeoSoft.R", "fetchSoft.R", "harvestGSE.R", "harvestGPL.R", "loadHarvest.R")))

logmsg <- function(...) {
    line <- sprintf("[%s] %s", format(Sys.time(), "%H:%M:%S"), sprintf(...))
    cat(line, "\n"); cat(line, "\n", file = log_file, append = TRUE)
}

## the loader needs loadHarvest in the MAIN process (workers never touch the DB)
invisible(lapply(r_files, source))

## ---- working copy (never touch the source) --------------------------------
if (!file.exists(db_out)) {
    ## never clone the 18GB source onto a custom (test) target by accident
    if (nzchar(Sys.getenv("GEO_UPDATE_DB")))
        stop("GEO_UPDATE_DB points to a missing file: ", db_out,
             "\n  create the throwaway first (schema-only), e.g.:",
             "\n  sqlite3 data/GEOmetadb_update.sqlite '.schema' | sqlite3 ", db_out)
    logmsg("copying %s -> %s (~18GB, one-time)...", db_src, db_out)
    file.copy(db_src, db_out, overwrite = FALSE)
}
con <- dbConnect(SQLite(), db_out)
dbExecute(con, "PRAGMA journal_mode=WAL")     # writer doesn't block readers; faster commits
dbExecute(con, "PRAGMA synchronous=NORMAL")

## ---- candidate worklist ---------------------------------------------------
## Default (FTP): newest-available first, minus SKIP frontier. GEO_WORKLIST (used
## by the CGI backup pass) overrides it with an explicit accession list, e.g.
## the FTP run's failed.txt plus the skipped frontier. Either way we drop series
## already loaded (done/in-DB) so re-runs resume.
worklist_file <- Sys.getenv("GEO_WORKLIST", unset = "")
if (nzchar(worklist_file)) {
    cand <- unique(readLines(worklist_file))
} else {
    all_acc <- readLines(list_file)
    avail   <- head(all_acc, max(0L, length(all_acc) - SKIP))
    cand    <- rev(tail(avail, POOL))
}
done    <- if (file.exists(done_file)) readLines(done_file) else character(0)
present <- .present(con, "gse", "gse", cand)
todo    <- setdiff(cand, c(done, present))
logmsg("source=%s goal=%d; candidates=%d, to try=%d (cores=%d, timeout=%.0fs, flush=%d, skip=%d%s)",
       SOURCE, TARGET, length(cand), length(todo), CORES, TIMEOUT, FLUSH, SKIP,
       if (nzchar(worklist_file)) sprintf(", worklist=%s", basename(worklist_file)) else "")
if (!file.exists(timing_file))
    cat("acc,status,n_samples,gz_bytes,meta_lines,net_secs,gunzip_secs,parse_secs,task_secs,tries,resets,err\n",
        file = timing_file)
logmsg("per-series timing -> %s", timing_file)

## ---- persistent worker pool ------------------------------------------------
ctrl <- crew_controller_local(workers = CORES, seconds_idle = 60, tasks_max = 250L)
ctrl$start()

## dispatch one harvest task (workers source our code once, then reuse it)
push_task <- function(acc) ctrl$push(
    command = {
        if (!exists(".harvest_one_ftp", envir = .GlobalEnv))
            for (f in files) sys.source(f, envir = .GlobalEnv)
        d <- function(a, b) as.numeric(difftime(b, a, units = "secs"))
        tryCatch({
            if (SOURCE == "cgi") {
                t0 <- Sys.time()                         # backup path: metadata via CGI,
                rec <- .harvest_one_cgi(acc, key)        # no data tables, no platform record
                list(rec = rec, diag = list(acc = acc, ok = TRUE, n_samples = length(rec$gsm),
                     gz_bytes = NA, meta_lines = NA, net_secs = NA, gunzip_secs = NA,
                     parse_secs = d(t0, Sys.time()), tries = NA, resets = NA, err = ""))
            } else {
                txt <- .geo_get_ftp(acc); t1 <- Sys.time()   # net+gunzip timed inside via attrs
                ents <- parseGeoSoft(txt)
                ser  <- Filter(function(e) e$type == "SERIES", ents)
                if (!length(ser)) stop("No SERIES record for ", acc)
                rec  <- .assemble_record(acc, ser[[1]],
                            Filter(function(e) e$type == "SAMPLE", ents),
                            Filter(function(e) e$type == "PLATFORM", ents))
                list(rec = rec, diag = list(acc = acc, ok = TRUE,
                     n_samples = length(rec$gsm),
                     gz_bytes  = as.numeric(attr(txt, "gz_bytes")),
                     meta_lines = as.numeric(attr(txt, "meta_lines")),
                     net_secs  = as.numeric(attr(txt, "net_secs")),
                     gunzip_secs = as.numeric(attr(txt, "gunzip_secs")),
                     parse_secs = d(t1, Sys.time()),
                     tries = as.integer(attr(txt, "tries")),
                     resets = as.integer(attr(txt, "resets")), err = ""))
            }
        }, error = function(e) list(rec = NULL, diag = list(acc = acc, ok = FALSE,
                 n_samples = NA, gz_bytes = NA, meta_lines = NA, net_secs = NA,
                 gunzip_secs = NA, parse_secs = NA, tries = NA, resets = NA,
                 err = conditionMessage(e))))
    },
    data = list(acc = acc, files = r_files, SOURCE = SOURCE, key = Sys.getenv("NCBI_API_KEY")),
    name = acc,
    seconds_timeout = TIMEOUT)

## ---- interleaved paced dispatch + drain; MAIN process is the only writer ---
## Requests are spaced >= INTERVAL apart and at most CORES are ever in flight.
buf <- list(); tot_series <- 0L; tot_sm <- 0L; skipped <- 0L; done_n <- 0L
slow <- data.frame(acc = character(0), sec = numeric(0))

flush <- function() {
    if (!length(buf)) return(invisible())
    gpl_rows <- unlist(lapply(buf, `[[`, "gpl"), recursive = FALSE)
    if (length(gpl_rows))
        gpl_rows <- gpl_rows[!duplicated(vapply(gpl_rows, function(x) x$gpl, character(1)))]
    ## CGI records carry no platform record, so a referenced brand-new GPL would
    ## have no gpl-table row. Backfill any GPL referenced here but absent from both
    ## this batch and the DB (fetched via CGI targ=self).
    if (SOURCE == "cgi") {
        have <- if (length(gpl_rows)) vapply(gpl_rows, function(x) x$gpl, "") else character(0)
        ref <- unique(unlist(lapply(buf, function(r) c(r$gse_gpl,
            unlist(lapply(r$gsm, function(x) if (is.na(x$gpl)) character(0)
                          else strsplit(x$gpl, .JOIN, fixed = TRUE)[[1]]))))))
        ref  <- ref[!is.na(ref) & nzchar(ref)]
        need <- setdiff(ref, c(have, .present(con, "gpl", "gpl", ref)))
        if (length(need)) {
            extra <- tryCatch(harvestGPL(need, verbose = FALSE), error = function(e) list())
            if (length(extra)) gpl_rows <- c(gpl_rows, extra)
        }
    }
    n <- tryCatch(loadHarvest(con, buf, gpl_rows, verbose = FALSE),
                  error = function(e) { logmsg("  load error: %s", conditionMessage(e)); -1L })
    if (n >= 0) {
        accs <- vapply(buf, function(r) r$accession, character(1))
        cat(paste0(accs, "\n"), file = done_file, append = TRUE, sep = "")
        tot_series <<- tot_series + n
        tot_sm     <<- tot_sm + sum(vapply(buf, function(r) length(r$gsm), integer(1)))
    }
    buf <<- list()
}

## a failure message worth slowing down for (transient network stress), as
## opposed to a permanent 404 (embargoed/withdrawn series -- just skip those)
is_transient <- function(msg) grepl(
    "reset|timed?\\s*out|timeout|recv failure|could not (resolve|connect)|refused|too slow|\\bssl\\b|50[023]",
    msg, ignore.case = TRUE)

## append one per-series diagnostic row (blank for missing numbers)
w_timing <- function(dg, task_secs) {
    num <- function(x, dp = 2) if (is.null(x) || length(x) == 0 || is.na(x)) "" else
                               formatC(x, format = "f", digits = dp)
    cat(sprintf('%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n',
        dg$acc, if (isTRUE(dg$ok)) "ok" else "fail",
        num(dg$n_samples, 0), num(dg$gz_bytes, 0), num(dg$meta_lines, 0),
        num(dg$net_secs), num(dg$gunzip_secs), num(dg$parse_secs),
        num(task_secs), num(dg$tries, 0), num(dg$resets, 0),
        gsub('"', "'", substr(if (is.null(dg$err)) "" else dg$err, 1, 120))),
      file = timing_file, append = TRUE)
}

t0 <- Sys.time()
idx <- 1L; n_todo <- length(todo)
cur_int <- INTERVAL; backoffs <- 0L         # adaptive request spacing
last_push <- Sys.time() - cur_int           # allow the first dispatch immediately
while (tot_series < TARGET && (idx <= n_todo || (idx - 1L) > done_n)) {
    ## dispatch: >= cur_int since the last request, and < CORES already in flight
    if (idx <= n_todo && ((idx - 1L) - done_n) < CORES &&
        as.numeric(difftime(Sys.time(), last_push, units = "secs")) >= cur_int) {
        push_task(todo[idx]); last_push <- Sys.time(); idx <- idx + 1L
    }
    ## drain whatever finished (non-blocking)
    repeat {
        tk <- ctrl$pop()
        if (is.null(tk)) break
        done_n <- done_n + 1L
        res  <- tk$result[[1]]
        tsec <- tryCatch(as.numeric(tk$seconds), error = function(e) NA_real_)
        ## a crew-level timeout/crash carries no diag of its own -- synthesize one
        dg <- if (is.list(res) && !is.null(res$diag)) res$diag
              else list(acc = tk$name, ok = FALSE, n_samples = NA, gz_bytes = NA,
                        meta_lines = NA, net_secs = NA, gunzip_secs = NA, parse_secs = NA,
                        tries = NA, resets = NA,
                        err = if (length(tk$error)) as.character(tk$error) else "worker died")
        w_timing(dg, tsec)
        if (!is.na(tsec) && tsec >= 60)
            slow <- rbind(slow, data.frame(acc = dg$acc, sec = tsec))
        if (isTRUE(dg$ok) && !is.null(res$rec)) {
            buf[[length(buf) + 1L]] <- res$rec
            if (cur_int > INTERVAL) cur_int <- max(INTERVAL, cur_int * 0.8)  # recover
        } else {
            skipped <- skipped + 1L
            cat(dg$acc, "\n", file = failed_file, append = TRUE, sep = "")   # for CGI backup pass
            if (is_transient(dg$err)) {
                cur_int <- min(MAXBACKOFF, max(cur_int * 2, INTERVAL * 2))   # back off
                backoffs <- backoffs + 1L
                logmsg("  backoff %s (%s) -> spacing %.1fs", dg$acc,
                       substr(dg$err, 1, 60), cur_int)
            } else {
                logmsg("  skip %s: %s", dg$acc, substr(dg$err, 1, 80))
            }
        }
        if (length(buf) >= FLUSH) {
            flush()
            rate <- tot_series / max(1, as.numeric(difftime(Sys.time(), t0, units = "secs")))
            logmsg("loaded %d series, %d samples | dispatched=%d done=%d skip=%d backoff=%d spacing=%.1fs (%.2f series/s)",
                   tot_series, tot_sm, idx - 1L, done_n, skipped, backoffs, cur_int, rate)
        }
    }
    Sys.sleep(0.2)                          # yield; the cur_int gate sets the true pace
}
flush()

## ---- report + cleanup ------------------------------------------------------
elapsed <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
logmsg("STREAM DONE: %d series, %d samples in %.0fs (%.2f series/s); processed=%d skipped=%d backoffs=%d final_spacing=%.1fs",
       tot_series, tot_sm, elapsed, tot_series / max(1, elapsed), done_n, skipped, backoffs, cur_int)
if (nrow(slow)) {
    slow <- slow[order(-slow$sec), ][seq_len(min(5, nrow(slow))), ]
    logmsg("slowest series (ran in background, did not block the stream):")
    for (i in seq_len(nrow(slow))) logmsg("    %s  %.0fs", slow$acc[i], slow$sec[i])
}
ctrl$terminate()
dbExecute(con, "PRAGMA wal_checkpoint(TRUNCATE)")
dbExecute(con, "PRAGMA journal_mode=DELETE")   # flush WAL and remove -wal/-shm sidecars
dbDisconnect(con)
