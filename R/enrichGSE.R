#################################################################################
## enrichGSE: add BioProject / SRA study and linked-publication text to `gse`.
##
## Five additive TEXT columns on `gse` (NULL = nothing; never ""):
##   bioproject       BioProject accession          (esummary db=gds)
##   sra_study        SRA study accession           (esummary extrelations "SRA")
##   pubmed_title     ArticleTitle of linked paper(s)   (efetch db=pubmed)
##   pubmed_abstract  AbstractText parts, "LABEL: text", joined "\n"
##   pubmed_mesh      JSON [{"ui":..,"name":..,"major":true|false}, ...]
##
## Two phases, so a run can be stopped and resumed at any point:
##   A. FETCH into a separate cache SQLite (not the delivered DB), committing
##      after every request. A failed request leaves its items uncached.
##        - esummary for EVERY series, re-asked once the cached answer is older
##          than `sra_max_age` days (SRA links appear late; cheap to re-ask).
##        - efetch for every PMID not yet cached, plus cached papers PubMed has
##          not finished indexing (Status In-Process / In-Data-Review /
##          Publisher, no MeSH yet) whose answer is older than
##          `pubmed_recheck_days`.
##   B. MATERIALIZE: rebuild all five columns for every series from the cache
##      in one transaction (only rows whose values change are written).
##
## The esummary record also lists the series' current PubMed IDs. With
## refresh_pubmed_id = TRUE (the default), NCBI's IDs are MERGED into
## gse.pubmed_id first (existing IDs kept in their order, IDs only
## NCBI lists appended; never removes one), logged to pubmed_id_refreshed.tsv,
## and the PubMed columns are then built from the merged list. This catches
## papers GEO linked after the series was first harvested (the harvest is
## additive-only and never revisits pubmed_id). With FALSE, gse.pubmed_id is
## left untouched. Remaining disagreements are reported in
## pubmed_id_discrepancies.tsv either way.
#################################################################################

.ENRICH_COLS <- c(bioproject = "BioProject accession linked to this series (NCBI esummary db=gds)",
                  sra_study = "SRA study accession linked to this series (NCBI esummary db=gds, extrelations SRA)",
                  pubmed_title = "[Values separated by a blank line, if more than one paper] Article title of the paper(s) in pubmed_id (NCBI PubMed)",
                  pubmed_abstract = "[Values separated by a blank line, if more than one paper] Abstract of the paper(s) in pubmed_id; structured parts as 'LABEL: text', one per line (NCBI PubMed)",
                  pubmed_mesh = "JSON array of MeSH descriptors of the paper(s) in pubmed_id: [{\"ui\":..,\"name\":..,\"major\":true|false}], union over papers (NCBI PubMed)")

.EUTILS <- "https://eutils.ncbi.nlm.nih.gov/entrez/eutils"
.UNINDEXED <- c("In-Process", "In-Data-Review", "Publisher")

## POST to an E-utilities endpoint; returns the body as UTF-8 text, or NULL
## after `tries` failures. `ok` validates the body (E-utilities can answer 200
## with an error document).
.eutils_post <- function(endpoint, params, ok = function(txt) TRUE,
                         tries = 3L, timeout = 180) {
    params <- params[nzchar(unlist(params))]
    body <- paste(names(params),
                  vapply(params, function(v) curl::curl_escape(v), ""),
                  sep = "=", collapse = "&")
    for (i in seq_len(tries)) {
        h <- curl::new_handle()
        curl::handle_setopt(h, post = TRUE, postfields = body,
                            timeout = timeout, connecttimeout = 30)
        curl::handle_setheaders(h, "Content-Type" =
                                    "application/x-www-form-urlencoded")
        res <- tryCatch(curl::curl_fetch_memory(
                            sprintf("%s/%s.fcgi", .EUTILS, endpoint), handle = h),
                        error = function(e) NULL)
        if (!is.null(res) && res$status_code == 200) {
            txt <- rawToChar(res$content); Encoding(txt) <- "UTF-8"
            if (isTRUE(tryCatch(ok(txt), error = function(e) FALSE))) return(txt)
        }
        if (i < tries) Sys.sleep(5 * i)
    }
    NULL
}

.na_if_empty <- function(x) { x[!is.na(x) & !nzchar(x)] <- NA_character_; x }
.squish <- function(x) trimws(gsub("[[:space:]]+", " ", x))

## split a gse.pubmed_id cell ("123;\t456") into clean, unique PMIDs
.split_pmids <- function(x) {
    lapply(strsplit(ifelse(is.na(x), "", as.character(x)), "[;[:space:],]+"),
           function(p) unique(p[grepl("^[0-9]+$", p)]))
}

## ---- esummary db=gds -> data.frame(gse, bioproject, sra_study, pubmedids,
## n_samples). n_samples is GEO's current sample count for the series; it is
## cached for repairGSE()/findIncompleteGSE(), not written to the gse table.
.parse_gds_summary <- function(txt) {
    res <- jsonlite::fromJSON(txt, simplifyVector = FALSE)$result
    uids <- unlist(res$uids)
    rows <- lapply(uids, function(u) {
        r <- res[[u]]
        if (is.null(r$accession) || !grepl("^GSE", r$accession)) return(NULL)
        sra <- unique(unlist(lapply(r$extrelations, function(e)
            if (identical(e$relationtype, "SRA")) e$targetobject)))
        data.frame(gse = r$accession,
                   bioproject = if (is.null(r$bioproject)) NA_character_
                                else as.character(r$bioproject),
                   sra_study = if (length(sra)) paste(sra, collapse = ";\t")
                               else NA_character_,
                   pubmedids = paste(unlist(r$pubmedids), collapse = ";\t"),
                   n_samples = if (is.null(r$n_samples)) NA_integer_
                               else as.integer(r$n_samples),
                   stringsAsFactors = FALSE)
    })
    df <- do.call(rbind, rows)
    if (is.null(df)) return(NULL)
    df$bioproject <- .na_if_empty(df$bioproject)
    df$sra_study  <- .na_if_empty(df$sra_study)
    df
}

## ---- efetch db=pubmed XML -> data.frame(pmid, status, title, abstract, mesh) ----
.parse_pubmed_xml <- function(txt) {
    doc <- xml2::read_xml(txt)
    one <- function(a, base, status) {
        node_text <- function(xp) {
            n <- xml2::xml_find_first(a, xp)
            if (inherits(n, "xml_missing")) NA_character_ else .squish(xml2::xml_text(n))
        }
        pmid  <- node_text(paste0(base, "/PMID"))
        title <- node_text(paste0(base, "/Article/ArticleTitle"))
        if (is.na(title)) title <- node_text(paste0(base, "/ArticleTitle"))
        if (is.na(title)) title <- node_text(paste0(base, "/Book/BookTitle"))
        parts <- xml2::xml_find_all(a, paste0(base, c("/Article/Abstract/AbstractText",
                                                      "/Abstract/AbstractText"),
                                              collapse = " | "))
        abs <- NA_character_
        if (length(parts)) {
            txt   <- .squish(xml2::xml_text(parts))
            label <- xml2::xml_attr(parts, "Label")
            txt   <- ifelse(!is.na(label) & nzchar(label) & nzchar(txt),
                            paste0(label, ": ", txt), txt)
            txt   <- txt[nzchar(txt)]
            if (length(txt)) abs <- paste(txt, collapse = "\n")
        }
        heads <- xml2::xml_find_all(a, paste0(base, "/MeshHeadingList/MeshHeading"))
        mesh <- NA_character_
        if (length(heads)) {
            d <- xml2::xml_find_first(heads, "./DescriptorName")
            major <- vapply(heads, function(h) any(xml2::xml_attr(
                xml2::xml_find_all(h, "./DescriptorName | ./QualifierName"),
                "MajorTopicYN") == "Y"), logical(1))
            m <- data.frame(ui = xml2::xml_attr(d, "UI"),
                            name = .squish(xml2::xml_text(d)),
                            major = major, stringsAsFactors = FALSE)
            mesh <- as.character(jsonlite::toJSON(m, dataframe = "rows"))
        }
        data.frame(pmid = pmid, status = status, title = .na_if_empty(title),
                   abstract = .na_if_empty(abs), mesh = mesh,
                   stringsAsFactors = FALSE)
    }
    arts  <- xml2::xml_find_all(doc, "/PubmedArticleSet/PubmedArticle")
    books <- xml2::xml_find_all(doc, "/PubmedArticleSet/PubmedBookArticle")
    st <- xml2::xml_attr(xml2::xml_find_first(arts, "./MedlineCitation"), "Status")
    rows <- c(Map(function(a, s) one(a, "./MedlineCitation", s), arts, st),
              lapply(books, one, base = "./BookDocument", status = "Book"))
    if (!length(rows))
        return(data.frame(pmid = character(0), status = character(0),
                          title = character(0), abstract = character(0),
                          mesh = character(0), stringsAsFactors = FALSE))
    do.call(rbind, rows)
}

## ---- cache ----
.enrich_cache_open <- function(path) {
    cc <- dbConnect(SQLite(), path)
    dbExecute(cc, "PRAGMA journal_mode=WAL")
    dbExecute(cc, "CREATE TABLE IF NOT EXISTS gds_summary (gse TEXT PRIMARY KEY,
                   bioproject TEXT, sra_study TEXT, pubmedids TEXT, fetched TEXT,
                   n_samples INTEGER)")
    ## caches made before n_samples was kept: add the column (rows without it
    ## count as stale, so the next esummary pass fills them)
    if (!"n_samples" %in% dbListFields(cc, "gds_summary"))
        dbExecute(cc, "ALTER TABLE gds_summary ADD COLUMN n_samples INTEGER")
    dbExecute(cc, "CREATE TABLE IF NOT EXISTS pubmed (pmid TEXT PRIMARY KEY,
                   status TEXT, title TEXT, abstract TEXT, mesh TEXT, fetched TEXT)")
    cc
}

.cache_put <- function(cc, table, df) {
    df$fetched <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
    dbWithTransaction(cc, {
        dbExecute(cc, sprintf("INSERT OR REPLACE INTO %s (%s) VALUES (%s)", table,
                              paste(names(df), collapse = ","),
                              paste(rep("?", ncol(df)), collapse = ",")),
                  params = unname(as.list(df)))
    })
}

enrichGSE <-
function(db = "data/GEOmetadb_update.sqlite",
         cache = file.path(dirname(db), "enrich_cache.sqlite"),
         log_dir = dirname(cache),
         sra = TRUE, pubmed = TRUE, refresh_pubmed_id = TRUE,
         sra_max_age = 1, pubmed_recheck_days = 30,
         sra_batch = 500L, pubmed_batch = 200L,
         api_key = Sys.getenv("NCBI_API_KEY"),
         email = Sys.getenv("NCBI_EMAIL"),
         verbose = TRUE) {

    if (!file.exists(db)) stop("Database not found: ", db)
    say <- function(...) if (verbose)
        message(format(Sys.time(), "[%H:%M:%S] "), sprintf(...))
    pause <- if (nzchar(api_key)) 0.11 else 0.34
    common <- list(tool = "GEOmetadb", email = email, api_key = api_key)
    run_date <- format(Sys.Date())

    con <- dbConnect(SQLite(), db)
    on.exit(dbDisconnect(con), add = TRUE)
    cc <- .enrich_cache_open(cache)
    on.exit(dbDisconnect(cc), add = TRUE)

    g <- dbGetQuery(con, "SELECT gse, CAST(pubmed_id AS TEXT) AS pubmed_id, type FROM gse")
    say("%d series in %s", nrow(g), db)

    ## ================= A1. esummary db=gds (bioproject / sra_study) ==========
    n_sra_fail <- 0L
    if (sra) {
        fresh <- dbGetQuery(cc, sprintf(
            "SELECT gse FROM gds_summary WHERE fetched >= datetime('now','localtime','-%f days')
             AND n_samples IS NOT NULL",
            as.numeric(sra_max_age)))$gse
        todo <- setdiff(g$gse, fresh)
        todo <- todo[order(as.integer(sub("^GSE", "", todo)))]
        batches <- split(todo, ceiling(seq_along(todo) / sra_batch))
        say("esummary: %d series to ask (%d fresh in cache), %d requests",
            length(todo), length(fresh), length(batches))
        for (i in seq_along(batches)) {
            b <- batches[[i]]
            uids <- 200000000 + as.numeric(sub("^GSE", "", b))
            txt <- .eutils_post("esummary", c(list(db = "gds", retmode = "json",
                                    id = paste(format(uids, scientific = FALSE,
                                                      trim = TRUE), collapse = ",")),
                                    common),
                                ok = function(t) !is.null(jsonlite::fromJSON(
                                    t, simplifyVector = FALSE)$result$uids))
            df <- if (is.null(txt)) NULL else
                tryCatch(.parse_gds_summary(txt), error = function(e) NULL)
            if (is.null(txt) || (is.null(df) && length(b))) {
                n_sra_fail <- n_sra_fail + length(b)
                cat(b, file = file.path(log_dir, "sra_failed.txt"),
                    sep = "\n", append = TRUE)
                say("  esummary request %d FAILED (%d series left uncached)",
                    i, length(b))
            } else {
                df <- df[df$gse %in% b, , drop = FALSE]
                .cache_put(cc, "gds_summary", df)
            }
            if (i %% 20 == 0 || i == length(batches))
                say("  esummary %d/%d requests", i, length(batches))
            Sys.sleep(pause)
        }
    }

    ## ================= A1b. merge NCBI's PubMed IDs into gse.pubmed_id =======
    n_refreshed <- 0L
    if (refresh_pubmed_id) {
        gs0 <- dbGetQuery(cc, "SELECT gse, pubmedids FROM gds_summary")
        k   <- match(g$gse, gs0$gse)
        old <- .split_pmids(g$pubmed_id)
        es  <- .split_pmids(gs0$pubmedids[k])           # NA k -> character(0)
        merged <- Map(function(a, b) c(a, setdiff(b, a)), old, es)
        upd <- which(lengths(merged) > lengths(old))   # only rows that GAIN an ID
        if (length(upd)) {
            new_val <- vapply(merged[upd], paste, "", collapse = ";\t")
            write.table(data.frame(gse = g$gse[upd],
                                   old_pubmed_id = ifelse(is.na(g$pubmed_id[upd]), "",
                                                          gsub("\t", "", g$pubmed_id[upd])),
                                   new_pubmed_id = gsub("\t", "", new_val)),
                        file.path(log_dir, "pubmed_id_refreshed.tsv"),
                        sep = "\t", quote = FALSE, row.names = FALSE)
            ## a lone ID goes in as text "123" and INTEGER affinity stores it as
            ## an integer, like the harvested rows; several stay "123;\t456" text
            dbWithTransaction(con, {
                dbWriteTable(con, "pmid_tmp", data.frame(gse = g$gse[upd],
                             pubmed_id = new_val, stringsAsFactors = FALSE),
                             temporary = TRUE, overwrite = TRUE)
                n_refreshed <- dbExecute(con, "UPDATE gse SET pubmed_id = p.pubmed_id
                                               FROM pmid_tmp p WHERE gse.gse = p.gse")
                dbExecute(con, "DROP TABLE pmid_tmp")
            })
            g$pubmed_id[upd] <- new_val
        }
        say("pubmed_id refresh: %d series gained PubMed IDs from NCBI (logged to pubmed_id_refreshed.tsv)",
            n_refreshed)
    }

    ## ================= A2. efetch db=pubmed ==================================
    pm_list  <- .split_pmids(g$pubmed_id)
    all_pmid <- unique(unlist(pm_list))
    not_found <- character(0); failed_pm <- character(0)
    if (pubmed) {
        cached <- dbGetQuery(cc, "SELECT pmid, status, mesh, fetched FROM pubmed")
        recheck <- cached$pmid[is.na(cached$mesh) & cached$status %in% .UNINDEXED &
                               as.Date(substr(cached$fetched, 1, 10)) <=
                               Sys.Date() - pubmed_recheck_days]
        todo <- c(setdiff(all_pmid, cached$pmid), intersect(recheck, all_pmid))
        batches <- split(todo, ceiling(seq_along(todo) / pubmed_batch))
        say("efetch: %d distinct PMIDs; %d to fetch (%d new, %d unindexed rechecks), %d requests",
            length(all_pmid), length(todo), length(todo) - length(intersect(recheck, all_pmid)),
            length(intersect(recheck, all_pmid)), length(batches))
        for (i in seq_along(batches)) {
            b <- batches[[i]]
            txt <- .eutils_post("efetch", c(list(db = "pubmed", retmode = "xml",
                                                 id = paste(b, collapse = ",")), common),
                                ok = function(t) grepl("<PubmedArticleSet", t, fixed = TRUE))
            df <- if (is.null(txt)) NULL else
                tryCatch(.parse_pubmed_xml(txt), error = function(e) {
                    say("  parse error: %s", conditionMessage(e)); NULL })
            if (is.null(df)) {                       # request or parse failed
                failed_pm <- c(failed_pm, b)
                cat(b, file = file.path(log_dir, "pubmed_failed.txt"),
                    sep = "\n", append = TRUE)
                say("  efetch request %d FAILED (%d PMIDs left uncached)", i, length(b))
            } else {
                df <- df[df$pmid %in% b & !duplicated(df$pmid), , drop = FALSE]
                if (nrow(df)) .cache_put(cc, "pubmed", df)
            }
            if (i %% 50 == 0 || i == length(batches))
                say("  efetch %d/%d requests", i, length(batches))
            Sys.sleep(pause)
        }
        ## never-cached PMIDs that PubMed does not return (also from earlier runs)
        not_found <- setdiff(setdiff(all_pmid, dbGetQuery(cc, "SELECT pmid FROM pubmed")$pmid),
                             failed_pm)
        writeLines(not_found, file.path(log_dir, "pubmed_not_found.txt"))
        say("PMIDs not returned by PubMed: %d (listed in pubmed_not_found.txt)",
            length(not_found))
    }

    ## ================= B. materialize into gse ===============================
    say("materializing columns from cache...")
    gs <- dbGetQuery(cc, "SELECT gse, bioproject, sra_study, pubmedids FROM gds_summary")
    pm <- dbGetQuery(cc, "SELECT pmid, title, abstract, mesh FROM pubmed")
    out <- data.frame(gse = g$gse, stringsAsFactors = FALSE)
    k <- match(out$gse, gs$gse)
    out$bioproject <- gs$bioproject[k]
    out$sra_study  <- gs$sra_study[k]

    npm <- lengths(pm_list)
    out$pubmed_title <- out$pubmed_abstract <- out$pubmed_mesh <- NA_character_
    s1 <- which(npm == 1L)                                  # the 99% case
    j <- match(unlist(pm_list[s1]), pm$pmid)
    out$pubmed_title[s1]    <- pm$title[j]
    out$pubmed_abstract[s1] <- pm$abstract[j]
    out$pubmed_mesh[s1]     <- pm$mesh[j]
    for (s in which(npm > 1L)) {                            # several papers
        j <- match(pm_list[[s]], pm$pmid); j <- j[!is.na(j)]
        if (!length(j)) next
        cat2 <- function(v) { v <- v[!is.na(v)]
                              if (length(v)) paste(v, collapse = "\n\n") else NA }
        out$pubmed_title[s]    <- cat2(pm$title[j])
        out$pubmed_abstract[s] <- cat2(pm$abstract[j])
        m <- do.call(rbind, lapply(pm$mesh[j][!is.na(pm$mesh[j])],
                                   jsonlite::fromJSON))
        if (!is.null(m) && nrow(m)) {
            maj <- tapply(m$major, m$ui, any)
            m <- m[!duplicated(m$ui), c("ui", "name")]
            m$major <- as.logical(maj[m$ui])
            out$pubmed_mesh[s] <- as.character(jsonlite::toJSON(m, dataframe = "rows"))
        }
    }
    for (cn in names(.ENRICH_COLS)) out[[cn]] <- .na_if_empty(out[[cn]])

    ## esummary vs gse.pubmed_id disagreements (report only)
    k <- match(g$gse, gs$gse)
    es_pm <- .split_pmids(gs$pubmedids[k])
    dis <- which(!is.na(k) & !mapply(setequal, es_pm, pm_list))
    write.table(data.frame(gse = g$gse[dis],
                           gse_pubmed_id = vapply(pm_list[dis], paste, "", collapse = ";"),
                           esummary_pubmedids = vapply(es_pm[dis], paste, "", collapse = ";")),
                file.path(log_dir, "pubmed_id_discrepancies.tsv"),
                sep = "\t", quote = FALSE, row.names = FALSE)
    say("series whose esummary PubMed IDs differ from gse.pubmed_id: %d", length(dis))

    ## write: add columns if missing, then one UPDATE ... FROM a temp table
    have <- dbListFields(con, "gse")
    n_changed <- 0L
    dbWithTransaction(con, {
        for (cn in setdiff(names(.ENRICH_COLS), have))
            dbExecute(con, sprintf("ALTER TABLE gse ADD COLUMN %s TEXT", cn))
        for (cn in names(.ENRICH_COLS)) {
            dbExecute(con, "DELETE FROM geodb_column_desc WHERE TableName='gse' AND FieldName=?",
                      params = list(cn))
            dbExecute(con, "INSERT INTO geodb_column_desc VALUES ('gse', ?, ?)",
                      params = list(cn, .ENRICH_COLS[[cn]]))
        }
        dbWriteTable(con, "enrich_tmp", out, temporary = TRUE, overwrite = TRUE)
        cols <- names(.ENRICH_COLS)
        n_changed <- dbExecute(con, sprintf(
            "UPDATE gse SET %s FROM enrich_tmp e WHERE gse.gse = e.gse AND (%s)",
            paste(sprintf("%s = e.%s", cols, cols), collapse = ", "),
            paste(sprintf("gse.%s IS NOT e.%s", cols, cols), collapse = " OR ")))
        dbExecute(con, "DROP TABLE enrich_tmp")

        ## ---- counts -> metaInfo ----
        is_seq <- grepl("sequencing", g$type)
        cnt <- c(
            "gse sequencing series"              = sum(is_seq),
            "gse sequencing with bioproject"     = sum(is_seq & !is.na(out$bioproject)),
            "gse sequencing with sra_study"      = sum(is_seq & !is.na(out$sra_study)),
            "gse with bioproject"                = sum(!is.na(out$bioproject)),
            "gse with sra_study"                 = sum(!is.na(out$sra_study)),
            "gse with pubmed_id"                 = sum(npm > 0),
            "distinct pmids"                     = length(all_pmid),
            "pmids not found"                    = length(not_found),
            "gse with pubmed_title"              = sum(!is.na(out$pubmed_title)),
            "gse with pubmed_abstract"           = sum(!is.na(out$pubmed_abstract)),
            "gse with pubmed_mesh"               = sum(!is.na(out$pubmed_mesh)))
        meta <- c(if (sra) c("sra fetch date" = run_date),
                  if (pubmed) c("pubmed fetch date" = run_date),
                  if (refresh_pubmed_id) c("pubmed_id refresh date" = run_date,
                                           "gse pubmed_id refreshed" = as.character(n_refreshed)),
                  setNames(as.character(cnt), names(cnt)))
        for (nm in names(meta)) {
            dbExecute(con, "DELETE FROM metaInfo WHERE name = ?", params = list(nm))
            dbExecute(con, "INSERT INTO metaInfo (name, value) VALUES (?, ?)",
                      params = list(nm, meta[[nm]]))
        }
    })
    say("gse rows changed: %d", n_changed)
    if (verbose) print(cnt)
    if (n_sra_fail || length(failed_pm))
        say("WARNING: %d series / %d PMIDs failed to fetch and stay uncached; rerun to retry",
            n_sra_fail, length(failed_pm))
    invisible(list(counts = cnt, sra_failed = n_sra_fail, pubmed_failed = length(failed_pm),
                   not_found = not_found, changed = n_changed,
                   pubmed_id_refreshed = n_refreshed))
}
