#################################################################################
## publishGEOmetadb function:
## Publish a finalized working copy as the public download, safely.
##
##   1. checks (the "gates") against the last publish recorded in `state`:
##        integrity ok (`integrity` from finalizeGEOmetadb(), else PRAGMA quick_check);
##        gse / gsm / gpl counts did not shrink;
##        completeness gaps (from finalizeGEOmetadb()'s metaInfo rows) grew by
##        no more than `tolerance` (on the first publish there is no baseline:
##        the current gaps become it).
##      If any fails, nothing is written and status "gates_failed" is returned
##      (unless force = TRUE; integrity is never overridden).
##   2. compresses into `dest_dir` under a temporary name (pigz when available,
##      else gzip), verifies the archive, then renames it over `name` -- on the
##      same filesystem a rename is atomic, so a download in progress never
##      sees a half-written file.
##   3. keeps the replaced download in dest_dir/previous/ (hard link, else copy;
##      the newest `keep_previous` are kept), writes `<name>.md5` and
##      GEOmetadb.info.json (counts, completeness, date), and records the
##      published counts in `state` as next time's baseline.
##
## Reads the database; never modifies it.
##
## Returns (invisibly) list(status = "published" | "gates_failed", failures,
## info, file).
#################################################################################

publishGEOmetadb <-
function(db        = file.path("data", "GEOmetadb_update.sqlite"),
         dest_dir,
         name      = "GEOmetadb.sqlite.gz",
         state     = file.path(dirname(db), "state", "last_published.json"),
         integrity = NULL,
         tolerance = 50L,
         force     = FALSE,
         keep_previous = 1L,
         cores     = 4L,
         extra     = list(),
         verbose   = TRUE) {

    say <- function(...) if (verbose) message(format(Sys.time(), "[%H:%M:%S] "), sprintf(...))
    if (!file.exists(db)) stop("DB not found: ", db)
    if (!dir.exists(dest_dir)) stop("destination directory not found: ", dest_dir)

    ## ---- what is being published ------------------------------------------
    con <- dbConnect(SQLite(), db, flags = SQLITE_RO)
    on.exit(dbDisconnect(con), add = TRUE)
    if (is.null(integrity)) {
        say("PRAGMA quick_check (pass integrity= from finalizeGEOmetadb() to skip)...")
        integrity <- dbGetQuery(con, "PRAGMA quick_check")[1, 1]
    }
    tabs   <- c("gse", "gsm", "gpl", "gse_gsm", "gse_gpl", "geoConvert")
    counts <- lapply(setNames(tabs, tabs), function(t)
        dbGetQuery(con, sprintf("SELECT COUNT(*) n FROM %s", t))$n)
    mi   <- dbGetQuery(con, "SELECT name, value FROM metaInfo")
    meta <- function(k) { v <- mi$value[mi$name == k]; if (length(v)) v[1] else NA_character_ }
    comp_rows <- mi[startsWith(mi$name, "completeness: "), , drop = FALSE]
    completeness <- setNames(as.list(suppressWarnings(as.numeric(comp_rows$value))),
                             gsub(" ", "_", sub("^completeness: ", "", comp_rows$name)))
    gap_keys <- c("series_without_samples_geo_has_samples", "series_dangling_links_geo_has_samples",
                  "series_fewer_samples_than_geo", "series_more_samples_than_geo",
                  "series_samples_without_platform")
    gaps <- if (all(gap_keys %in% names(completeness)))
                sum(unlist(completeness[gap_keys]), na.rm = TRUE) else NA_real_
    dbDisconnect(con); on.exit()

    ## ---- gates ----------------------------------------------------------------
    prev <- if (file.exists(state)) jsonlite::fromJSON(state) else NULL
    fail <- character(0)
    if (!identical(integrity, "ok")) {
        say("integrity is '%s' -- refusing to publish (force does not override this)", integrity)
        return(invisible(list(status = "gates_failed",
                              failures = paste("integrity:", integrity), info = NULL, file = NA)))
    }
    if (!is.null(prev)) for (t in c("gse", "gsm", "gpl"))
        if (counts[[t]] < prev$counts[[t]])
            fail <- c(fail, sprintf("%s count shrank: %d -> %d", t, prev$counts[[t]], counts[[t]]))
    if (is.na(gaps))
        fail <- c(fail, "no completeness counts in metaInfo -- run finalizeGEOmetadb() first")
    else if (is.null(prev))
        ## first publish: nothing to compare with -- today's gaps become the baseline
        say("first publish: %d completeness gap(s) recorded as the baseline", gaps)
    else {
        prev_gaps <- if (!is.null(prev$completeness_gaps)) prev$completeness_gaps else 0
        if (gaps > prev_gaps + tolerance)
            fail <- c(fail, sprintf("completeness gaps %d > last published %d + tolerance %d",
                                    gaps, prev_gaps, tolerance))
    }
    if (length(fail)) {
        for (f in fail) say("GATE: %s", f)
        if (!force) return(invisible(list(status = "gates_failed", failures = fail,
                                          info = NULL, file = NA)))
        say("publishing despite failed gates (force = TRUE)")
    }

    ## ---- compress, verify, swap in ----------------------------------------------
    dest <- file.path(dest_dir, name)
    say("compressing %s (%.1f GB) -> %s ...", db, file.info(db)$size / 1e9, dest)
    tmp <- .gzip_file(db, dest, cores = cores)
    on.exit(unlink(tmp), add = TRUE)
    md5 <- unname(tools::md5sum(tmp))

    if (file.exists(dest) && keep_previous > 0) {
        pdir <- file.path(dest_dir, "previous"); dir.create(pdir, showWarnings = FALSE)
        old  <- file.path(pdir, sprintf("%s_%s.sqlite.gz", sub("\\.sqlite\\.gz$", "", name),
                                        format(file.info(dest)$mtime, "%Y%m%d")))
        unlink(old)
        if (!suppressWarnings(file.link(dest, old))) file.copy(dest, old)
        olds <- sort(list.files(pdir, "\\.sqlite\\.gz$", full.names = TRUE))
        unlink(head(olds, max(0L, length(olds) - keep_previous)))
    }

    info <- c(list(status = "ok", published = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                   creation_timestamp = meta("creation timestamp"),
                   counts = counts, integrity = integrity,
                   db_bytes = file.info(db)$size, gz_bytes = file.info(tmp)$size, md5 = md5,
                   completeness = completeness, completeness_gaps = gaps,
                   gates_forced = if (length(fail)) fail else NULL), extra)
    put <- function(lines_or_json, file, json = FALSE) {      # write via temp + rename
        t <- file.path(dest_dir, paste0(".", file, ".tmp"))
        if (json) jsonlite::write_json(lines_or_json, t, auto_unbox = TRUE, pretty = TRUE,
                                       null = "null", digits = NA)
        else writeLines(lines_or_json, t)
        Sys.chmod(t, "0644"); file.rename(t, file.path(dest_dir, file))
    }
    Sys.chmod(tmp, "0644")
    if (!file.rename(tmp, dest)) stop("could not rename ", tmp, " -> ", dest)
    put(sprintf("%s  %s", md5, name), paste0(name, ".md5"))
    put(info, "GEOmetadb.info.json", json = TRUE)

    dir.create(dirname(state), recursive = TRUE, showWarnings = FALSE)
    jsonlite::write_json(info, state, auto_unbox = TRUE, pretty = TRUE, null = "null", digits = NA)
    say("published %s (%.2f GB, md5 %s)", dest, info$gz_bytes / 1e9, md5)
    invisible(list(status = "published", failures = fail, info = info, file = dest))
}

## gzip `src` to a temporary file next to `dest` (same filesystem, so the caller
## can rename it into place atomically); pigz when available. Verifies the
## archive and returns the temporary path.
.gzip_file <- function(src, dest, cores = 4L) {
    tmp  <- file.path(dirname(dest), paste0(".", basename(dest), ".tmp"))
    pigz <- nzchar(Sys.which("pigz"))
    prog <- if (pigz) "pigz" else "gzip"
    args <- c(if (pigz) c("-p", as.integer(cores)), "-c", shQuote(src))
    st <- system2(prog, args, stdout = tmp)
    if (!identical(st, 0L)) { unlink(tmp); stop(prog, " exited with status ", st) }
    if (!identical(system2(prog, c("-t", shQuote(tmp))), 0L)) {
        unlink(tmp); stop(prog, " -t: the compressed file does not verify")
    }
    tmp
}
