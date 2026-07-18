#################################################################################
## discoverNewGSE function:
## Find GSE accessions that exist in NCBI GEO but are absent from a local
## GEOmetadb SQLite snapshot, so they can be harvested and added.
##
## Method (date-independent, exact):
##   1. Enumerate ALL current GSE UIDs via E-utilities esearch (db=gds,
##      GSE[ETYP]), paged at retmax=100000.
##   2. Derive accessions arithmetically: GSE<n> where n = UID - 200000000.
##      (GEO db=gds UID encoding: GSE = 2e8 + n, GPL = 1e8 + n, GSM = 3e8 + n.)
##   3. Set-difference against accessions already in the local database.
##
## Set-difference is preferred over a publication-date (pdat) filter because the
## local snapshot has a fuzzy calendar boundary (embargo lifts, partial-day
## cutoff): anything already present is skipped, anything missing is harvested,
## regardless of date semantics. db=gds does not index edat/mdat, so this
## discovers NEW series only (edits to pre-snapshot records are out of scope).
#################################################################################

discoverNewGSE <-
function(db_file = 'data/GEOmetadb.sqlite',
         out_file = NULL,
         api_key = Sys.getenv('NCBI_API_KEY'),
         verbose = TRUE) {

    eutils <- 'https://eutils.ncbi.nlm.nih.gov/entrez/eutils'
    GSE_OFFSET <- 200000000L
    PAGE  <- 100000L
    pause <- if (nzchar(api_key)) 0.11 else 0.34   # respect E-utilities rate limit
    say   <- function(...) if (verbose) message(sprintf(...))

    ## robust GET with exponential backoff
    http_get <- function(u, tries = 5L) {
        for (i in seq_len(tries)) {
            txt <- tryCatch(
                paste(readLines(url(u, method = 'libcurl', encoding = 'UTF-8'),
                                warn = FALSE), collapse = '\n'),
                error = function(e) NULL)
            if (!is.null(txt) && nzchar(txt)) return(txt)
            Sys.sleep(2^i)
        }
        stop('HTTP request failed after ', tries, ' tries:\n  ', u)
    }

    esearch_url <- function(retstart, retmax) {
        u <- sprintf('%s/esearch.fcgi?db=gds&term=%s&retstart=%d&retmax=%d',
                     eutils, utils::URLencode('GSE[ETYP]', reserved = TRUE),
                     retstart, retmax)
        if (nzchar(api_key)) u <- paste0(u, '&api_key=', api_key)
        u
    }

    ## ---- 1. enumerate all current GSE UIDs -------------------------------
    head_xml <- http_get(esearch_url(0L, 0L))
    count <- as.integer(sub('.*<Count>([0-9]+)</Count>.*', '\\1', head_xml))
    if (is.na(count)) stop('Could not read <Count> from esearch response.')
    say('GEO currently reports %d GSE series.', count)

    uids <- integer(0)
    for (start in seq(0L, count - 1L, by = PAGE)) {
        xml <- http_get(esearch_url(start, PAGE))
        ids <- as.integer(regmatches(
            xml, gregexpr('(?<=<Id>)[0-9]+(?=</Id>)', xml, perl = TRUE))[[1]])
        uids <- c(uids, ids)
        say('  ...%d / %d UIDs', length(uids), count)
        Sys.sleep(pause)
    }
    uids <- unique(uids)

    ## guard: every UID must be in the GSE band, else accession math is unsafe
    bad <- uids[uids < 200000000L | uids >= 300000000L]
    if (length(bad))
        stop(length(bad), ' UID(s) outside the GSE band [2e8,3e8), e.g. ', bad[1])

    current_acc <- paste0('GSE', uids - GSE_OFFSET)
    say('Derived %d unique current GSE accessions.', length(current_acc))

    ## ---- 2. load existing accessions from the local DB -------------------
    if (!file.exists(db_file)) stop('Database not found: ', db_file)
    con <- dbConnect(SQLite(), db_file)
    on.exit(dbDisconnect(con), add = TRUE)
    existing_acc <- dbGetQuery(con, 'SELECT gse FROM gse')$gse
    say('Local DB contains %d GSE accessions.', length(existing_acc))

    ## ---- 3. set-difference -> new accessions -----------------------------
    new_acc <- setdiff(current_acc, existing_acc)
    new_acc <- new_acc[order(as.integer(sub('^GSE', '', new_acc)))]

    say('New GSE to harvest: %d  (withdrawn/gone from GEO: %d)',
        length(new_acc), length(setdiff(existing_acc, current_acc)))

    if (!is.null(out_file)) {
        writeLines(new_acc, out_file)
        say('Wrote accession list to %s', out_file)
    }

    invisible(new_acc)
}
