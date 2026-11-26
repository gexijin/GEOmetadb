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

    ## POST (so api_key travels in the body, never in a URL that could end up in
    ## a warning, log or e-mail) with backoff. A response only counts if it is
    ## HTTP 200, carries no <ERROR>, and passes `ok` -- E-utilities can answer
    ## 200 with an error document or a short IdList under load.
    esearch <- function(retstart, retmax, ok, tries = 5L) {
        p <- list(db = 'gds', term = 'GSE[ETYP]', retstart = retstart,
                  retmax = retmax, tool = 'GEOmetadb', api_key = api_key)
        p <- p[nzchar(unlist(p))]
        body <- paste(names(p), vapply(p, function(v) curl::curl_escape(as.character(v)), ''),
                      sep = '=', collapse = '&')
        last <- 'unknown error'
        for (i in seq_len(tries)) {
            h <- curl::new_handle(post = TRUE, postfields = body, timeout = 300L,
                                  connecttimeout = 30L)
            curl::handle_setheaders(h, 'Content-Type' = 'application/x-www-form-urlencoded')
            res <- tryCatch(curl::curl_fetch_memory(paste0(eutils, '/esearch.fcgi'), handle = h),
                            error = function(e) { last <<- conditionMessage(e); NULL })
            if (!is.null(res)) {
                txt <- rawToChar(res$content)
                if (res$status_code != 200L)               last <- sprintf('HTTP %d', res$status_code)
                else if (grepl('<ERROR>', txt, fixed = TRUE)) last <- substr(sub('.*<ERROR>([^<]*)</ERROR>.*', '\\1', txt), 1, 200)
                else if (!isTRUE(ok(txt)))                  last <- 'incomplete response'
                else return(txt)
            }
            Sys.sleep(2^i)
        }
        stop(sprintf('esearch (retstart=%d) failed after %d tries: %s', retstart, tries, last))
    }
    ## the TOTAL count is the first <Count> (later ones belong to the
    ## translation stack); ids are the <Id> elements of the IdList
    first_count <- function(xml)
        as.integer(gsub('</?Count>', '', regmatches(xml, regexpr('<Count>[0-9]+</Count>', xml))))
    get_ids <- function(xml)
        as.integer(regmatches(xml, gregexpr('(?<=<Id>)[0-9]+(?=</Id>)', xml, perl = TRUE))[[1]])

    ## ---- 1. enumerate all current GSE UIDs -------------------------------
    head_xml <- esearch(0L, 0L, ok = function(x) { n <- first_count(x); length(n) == 1L && !is.na(n) && n > 0L })
    count <- first_count(head_xml)
    say('GEO currently reports %d GSE series.', count)

    uids <- integer(0)
    for (start in seq(0L, count - 1L, by = PAGE)) {
        ## every page but the last must be full; the last may drift a little
        ## if series appear or are withdrawn while we page
        want <- min(PAGE, count - start)
        xml <- esearch(start, PAGE, ok = function(x) {
            n <- length(get_ids(x))
            if (want == PAGE) n == PAGE else n > 0L })
        uids <- c(uids, get_ids(xml))
        say('  ...%d / %d UIDs', length(uids), count)
        Sys.sleep(pause)
    }
    uids <- unique(uids)
    ## pages can shift by a few if GEO changes mid-enumeration; a larger
    ## shortfall means a lost page -- fail rather than silently miss series
    if (length(uids) < count - 1000L)
        stop(sprintf('esearch returned %d unique UIDs but reported %d -- incomplete enumeration',
                     length(uids), count))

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
