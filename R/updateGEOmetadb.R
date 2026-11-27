#################################################################################
## updateGEOmetadb function:
## One-call orchestrator that brings a local GEOmetadb SQLite snapshot up to date
## with current NCBI GEO. It (1) discovers GSE series present in GEO but missing
## from the DB, (2) harvests them from the GEO FTP mirror in parallel batches,
## (3) loads them into a WORKING COPY of the database, and (4) by default runs
## enrichGSE() on it -- bioproject / SRA study, PubMed IDs merged from NCBI for
## ALL series (catches papers linked after a series was first harvested), and
## PubMed title / abstract / MeSH. Additive, resumable, and idempotent -- a thin
## wrapper around discoverNewGSE(), the SOFT harvester (.harvest_one),
## loadHarvest() and enrichGSE().
##
## Reliability notes (learned the hard way -- see CLAUDE.md "Data-source facts"):
##  * Uses the BATCH (mclapply) path deliberately. On macOS the streaming
##    writer's frequent small commits provoke a Spotlight re-indexing storm on
##    the ~20GB DB (mds_stores pins the disk; harvest crawls). Bulk per-batch
##    commits avoid it. If the working DB lives under a Spotlight-indexed
##    directory, also exclude it once:  touch <db_dir>/.metadata_never_index
##  * Never writes the source DB: copies it to `db_out` on first run.
##  * The DB itself is the resume state -- loadHarvest skips series already
##    present -- so a killed run is safe to simply re-run.
##  * macOS fork safety for mclapply is handled here (OBJC_DISABLE_... is set
##    before forking); harmless on Linux.
##
## Args:
##   target    series to LOAD before stopping (default Inf = all available).
##   db_out    working copy to append to (never the source).
##   db_src    source snapshot; copied to db_out on first run.
##   batch     series fetched per DB commit (default 150).
##   cores     parallel FTP fetches (default 8; ignored for source="cgi").
##   skip      newest N accessions to hold back (FTP frontier; default 500).
##   source    "ftp" (bulk, primary) | "cgi" (gentle backup pass).
##   discover  re-run discoverNewGSE() to refresh the worklist (default TRUE).
##   worklist  explicit accession-list file; overrides discover (e.g. failed.txt).
##   scratch   dir for worklist/checkpoint/log (default $SCRATCH_DIR or tempdir()).
##   enrich    run enrichGSE(db_out, refresh_pubmed_id = TRUE) after loading
##             (default TRUE). Runs even when no new series were found. ~40 min
##             on a full DB (esummary for every series); incremental after that
##             for the same day, since its cache is kept in dirname(db_out).
##             A failure is logged, never undoes the harvest; rerun
##             inst/scripts/run_update.R --steps=enrich to resume.
##   repair    run repairGSE() after enrich (default TRUE): re-harvests series
##             already in the DB whose sample links disagree with GEO -- none
##             at all, links to absent gsm rows, or a link count different from
##             GEO's n_samples (cached by enrichGSE) -- inserts the missing
##             gsm / gpl / gse_gsm / gse_gpl / geoConvert rows and prunes links
##             to samples GEO no longer lists under the series. Needed because
##             loadHarvest() skips any series already present, so a series
##             loaded without (all) its samples would otherwise never be
##             completed. Series GEO lists with zero samples are re-checked
##             each run (a few hundred tiny FTP files, ~1-2 min).
##
## Returns (invisibly) a list: added_series, added_samples, total_series, db,
## repair (repairGSE()'s result, or NULL if skipped/failed),
## enrich (enrichGSE()'s result, or NULL if skipped/failed).
#################################################################################

updateGEOmetadb <-
function(target   = Inf,
         db_out   = file.path("data", "GEOmetadb_update.sqlite"),
         db_src   = file.path("data", "GEOmetadb.sqlite"),
         batch    = 150L,
         cores    = 8L,
         skip     = 500L,
         source   = c("ftp", "cgi"),
         discover = TRUE,
         worklist = NULL,
         scratch  = Sys.getenv("SCRATCH_DIR", unset = tempdir()),
         api_key  = Sys.getenv("NCBI_API_KEY"),
         enrich   = TRUE,
         repair   = TRUE,
         verbose  = TRUE) {

    source <- match.arg(source)
    ## macOS: mclapply forks crash in objc/CoreFoundation during libcurl init
    ## unless OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES is in the environment BEFORE
    ## R starts (Sys.setenv here is too late -- objc reads it only at first init).
    ## The run_update.R wrapper guarantees this via re-exec; a direct caller must
    ## set it themselves. If it is missing on macOS, fall back to serial fetch so
    ## we never hit the cryptic objc crash.
    if (cores > 1L && Sys.info()[["sysname"]] == "Darwin" &&
        Sys.getenv("OBJC_DISABLE_INITIALIZE_FORK_SAFETY") != "YES") {
        warning("macOS + cores>1 without OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES ",
                "set before R started: mclapply forks would crash. Falling back to ",
                "cores=1. For full parallelism, start R with that env var set (or ",
                "use the run_update.R wrapper, which handles it).", call. = FALSE)
        cores <- 1L
    }

    if (!dir.exists(scratch)) dir.create(scratch, recursive = TRUE)
    list_file <- if (!is.null(worklist)) worklist else file.path(scratch, "new_gse.txt")
    done_file <- file.path(scratch, "harvested_done.txt")
    log_file  <- file.path(scratch, "update_progress.log")

    logmsg <- function(...) {
        line <- sprintf("[%s] %s", format(Sys.time(), "%H:%M:%S"), sprintf(...))
        if (verbose) cat(line, "\n")
        cat(line, "\n", file = log_file, append = TRUE)
    }

    ## ---- working copy (never touch the source) ----------------------------
    if (!file.exists(db_out)) {
        if (!file.exists(db_src))
            stop("source DB not found: ", db_src,
                 " (and working copy ", db_out, " does not exist)")
        logmsg("copying %s -> %s (one-time, large)...", db_src, db_out)
        file.copy(db_src, db_out, overwrite = FALSE)
    }

    ## ---- discover (optional): regenerate the new-GSE worklist -------------
    if (discover && is.null(worklist)) {
        logmsg("discovering new GSE via E-utilities...")
        discoverNewGSE(db_out, list_file, api_key = api_key, verbose = verbose)
    }
    if (!file.exists(list_file))
        stop("worklist not found: ", list_file,
             " (set discover=TRUE or pass worklist=)")

    ## ---- candidate worklist: newest-available first, minus frontier & done -
    all_acc <- readLines(list_file)
    avail   <- head(all_acc, max(0L, length(all_acc) - skip))   # drop newest `skip`
    pool    <- if (is.finite(target)) min(length(avail), as.integer(target * 1.8))
               else length(avail)
    cand    <- rev(tail(avail, pool))                           # newest-available first
    con <- dbConnect(SQLite(), db_out)
    on.exit(if (dbIsValid(con)) dbDisconnect(con), add = TRUE)
    done    <- if (file.exists(done_file)) readLines(done_file) else character(0)
    present <- .present(con, "gse", "gse", cand)
    todo    <- setdiff(cand, c(done, present))                  # keeps cand's order
    logmsg("goal=%s loaded; candidates=%d, already done/in-DB=%d, to try=%d (cores=%d, batch=%d, skip=%d, source=%s)",
           if (is.finite(target)) as.character(target) else "ALL",
           length(cand), length(cand) - length(todo), length(todo),
           cores, batch, skip, source)

    ## ---- process in batches until `target` series are loaded --------------
    fetch1  <- function(acc) tryCatch(.harvest_one(acc, api_key, source),
                                      error = function(e) NULL)
    batches <- if (length(todo)) split(todo, ceiling(seq_along(todo) / batch)) else list()
    t0 <- Sys.time(); tot_series <- 0L; tot_sm <- 0L

    for (b in seq_along(batches)) {
        if (tot_series >= target) {
            logmsg("reached goal of %s loaded; stopping.", target); break
        }
        acc  <- batches[[b]]
        recs <- if (source == "cgi")                 # CGI is throttled: be gentle, serial
                    Filter(Negate(is.null), lapply(acc, fetch1))
                else
                    Filter(Negate(is.null), parallel::mclapply(acc, fetch1, mc.cores = cores))

        gpl_rows <- unlist(lapply(recs, `[[`, "gpl"), recursive = FALSE)
        if (length(gpl_rows))
            gpl_rows <- gpl_rows[!duplicated(vapply(gpl_rows, function(x) x$gpl, character(1)))]

        ## CGI series records carry no platform record, so a referenced brand-new
        ## GPL would have no gpl-table row. Backfill any GPL referenced here but
        ## absent from both this batch and the DB (fetched via CGI targ=self).
        if (source == "cgi") {
            have <- if (length(gpl_rows)) vapply(gpl_rows, function(x) x$gpl, "") else character(0)
            ref  <- unique(unlist(lapply(recs, function(r) c(r$gse_gpl,
                        unlist(lapply(r$gsm, function(x) if (is.na(x$gpl)) character(0)
                                      else strsplit(x$gpl, .JOIN, fixed = TRUE)[[1]]))))))
            ref  <- ref[!is.na(ref) & nzchar(ref)]
            need <- setdiff(ref, c(have, .present(con, "gpl", "gpl", ref)))
            if (length(need)) {
                extra <- tryCatch(harvestGPL(need, api_key = api_key, verbose = FALSE),
                                  error = function(e) list())
                if (length(extra)) gpl_rows <- c(gpl_rows, extra)
            }
        }

        n <- tryCatch(loadHarvest(con, recs, gpl_rows, verbose = FALSE),
                      error = function(e) {
                          logmsg("  load error batch %d: %s", b, conditionMessage(e)); -1L
                      })
        if (n >= 0) {
            ok <- vapply(recs, function(r) r$accession, character(1))
            cat(paste0(ok, "\n"), file = done_file, append = TRUE, sep = "")
            tot_series <- tot_series + length(ok)
            tot_sm     <- tot_sm + sum(vapply(recs, function(r) length(r$gsm), integer(1)))
        }
        rate <- tot_series / max(1, as.numeric(difftime(Sys.time(), t0, units = "secs")))
        logmsg("batch %d/%d: fetched %d/%d, loaded %d | cumulative %d series, %d samples (%.1f series/s)",
               b, length(batches), length(recs), length(acc), max(n, 0),
               tot_series, tot_sm, rate)
    }

    ## ---- refresh metaInfo timestamp on the copy ---------------------------
    dbExecute(con, "UPDATE metaInfo SET value=? WHERE name='creation timestamp'",
              params = list(format(Sys.time(), "%Y-%m-%d %H:%M:%S")))
    final_gse <- dbGetQuery(con, "SELECT COUNT(*) n FROM gse")$n
    logmsg("DONE. added %d series, %d samples this run; DB now holds %d series total.",
           tot_series, tot_sm, final_gse)

    dbDisconnect(con)                           # repair/enrich open their own writer

    ## ---- enrich: SRA/BioProject + PubMed (incl. new PMIDs for OLD series) --
    en <- NULL
    if (enrich) {
        logmsg("enriching (bioproject/sra_study, pubmed_id refresh, PubMed text)...")
        en <- tryCatch(enrichGSE(db_out, log_dir = scratch, refresh_pubmed_id = TRUE,
                                 api_key = api_key, verbose = verbose),
                       error = function(e) {
                           logmsg("ENRICH FAILED: %s -- harvest is unaffected; rerun inst/scripts/run_update.R --steps=enrich to resume",
                                  conditionMessage(e)); NULL })
        if (!is.null(en))
            logmsg("enrich done: %d series gained PubMed IDs, %d gse rows changed%s",
                   en$pubmed_id_refreshed, en$changed,
                   if (en$sra_failed || en$pubmed_failed)
                       sprintf(" (%d series / %d PMIDs uncached -- withdrawn series never resolve; rerun run_update.R --steps=enrich for the rest)",
                               en$sra_failed, en$pubmed_failed) else "")
    }

    ## ---- repair: series present without (all) their samples, after enrich
    ## so the GEO sample counts it compares against (esummary n_samples, cached
    ## by enrichGSE) are fresh. Without a cache it still fixes no-link/dangling.
    rp <- NULL
    if (repair) {
        logmsg("repairing series present without (all) their samples...")
        rp <- tryCatch(repairGSE(db_out, cache = file.path(dirname(db_out), "enrich_cache.sqlite"),
                                 batch = batch, cores = cores, source = source,
                                 api_key = api_key, log_file = log_file,
                                 verbose = verbose),
                       error = function(e) {
                           logmsg("REPAIR FAILED: %s -- harvest is unaffected; rerun repairGSE()",
                                  conditionMessage(e)); NULL })
    }


    invisible(list(added_series = tot_series, added_samples = tot_sm,
                   total_series = final_gse, db = db_out, repair = rp, enrich = en))
}
