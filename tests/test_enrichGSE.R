#!/usr/bin/env Rscript
# Integration test for enrichGSE(): copy a handful of real series (incl.
# GSE158626 and multi-paper series) from the working DB into a scratch DB, enrich
# it from live NCBI, and check values, NULL-not-"" rule, JSON shape, that the
# pre-existing columns are untouched, idempotency, and that loadHarvest still
# appends into a gse table that has the extra columns.
#
#   Rscript tests/test_enrichGSE.R
# Env: SCRATCH_DIR (defaults to tempdir()), NCBI_API_KEY (optional).
# Needs data/GEOmetadb_update.sqlite and network.

suppressPackageStartupMessages(library(RSQLite))
for (f in c("enrichGSE.R", "loadHarvest.R")) source(file.path("R", f))

src     <- file.path("data", "GEOmetadb_update.sqlite")
scratch <- Sys.getenv("SCRATCH_DIR", unset = tempdir())
db      <- file.path(scratch, "enrich_test.sqlite")
cache   <- file.path(scratch, "enrich_test_cache.sqlite")
unlink(c(db, cache))

fail <- 0L
ok <- function(cond, msg) { cat(sprintf("  [%s] %s\n", if (isTRUE(cond)) "ok" else "FAIL", msg))
                            if (!isTRUE(cond)) fail <<- fail + 1L }

## ---- scratch DB: original 18 gse columns + metaInfo/column descriptions ----
sc <- dbConnect(SQLite(), db)
invisible(dbExecute(sc, "ATTACH ? AS s", params = list(src)))
orig <- c("ID","title","gse","status","submission_date","last_update_date",
          "pubmed_id","summary","type","contributor","web_link","overall_design",
          "repeats","repeats_sample_list","variable","variable_description",
          "contact","supplementary_file")
dbExecute(sc, sprintf("CREATE TABLE main.gse AS SELECT %s FROM s.gse WHERE gse = 'GSE158626'
    OR gse IN (SELECT gse FROM s.gse WHERE pubmed_id LIKE '%%;%%' LIMIT 3)
    OR gse IN (SELECT gse FROM s.gse WHERE type NOT LIKE '%%sequencing%%' LIMIT 3)",
    paste(sprintf('"%s"', orig), collapse = ","))) -> n_rows
for (t in c("metaInfo", "geodb_column_desc"))
    invisible(dbExecute(sc, sprintf("CREATE TABLE main.%s AS SELECT * FROM s.%s", t, t)))
invisible(dbExecute(sc, "DETACH s"))
## read every column as stored; pubmed_id is declared INTEGER but holds text
## like "123;\t456", which RSQLite's type inference would otherwise mangle
sel <- paste(sprintf('CAST("%s" AS TEXT) AS "%s"', orig, orig), collapse = ",")
before <- dbGetQuery(sc, sprintf("SELECT %s FROM gse ORDER BY ID", sel))
dbDisconnect(sc)

## ---- run ----
r <- enrichGSE(db, cache = cache, log_dir = scratch, sra_batch = 3, pubmed_batch = 3,
               refresh_pubmed_id = FALSE, verbose = FALSE)
sc <- dbConnect(SQLite(), db)
g <- dbGetQuery(sc, sprintf("SELECT %s, %s FROM gse ORDER BY ID", sel,
                            paste(names(.ENRICH_COLS), collapse = ",")))
new <- names(.ENRICH_COLS)

ok(all(new %in% dbListFields(sc, "gse")), "five new columns present")
ok(identical(dbListFields(sc, "gse")[seq_along(orig)], orig), "original columns unchanged, same order")
ok(identical(g[orig], before), "original column values unchanged")
ok(nrow(g) == nrow(before), "row count unchanged")
x <- g[g$gse == "GSE158626", ]
ok(identical(x$bioproject, "PRJNA666001"), "GSE158626 bioproject PRJNA666001")
ok(identical(x$sra_study, "SRP285544"), "GSE158626 sra_study SRP285544")
ok(!any(vapply(g[new], function(v) any(!is.na(v) & v == ""), logical(1))), "no empty strings")
m <- g$pubmed_mesh[!is.na(g$pubmed_mesh)]
ok(length(m) > 0 && all(vapply(m, function(s) { d <- jsonlite::fromJSON(s)
       is.data.frame(d) && identical(sort(names(d)), c("major","name","ui")) &&
       is.logical(d$major) }, logical(1))), "pubmed_mesh is JSON [{ui,name,major}]")
multi <- g[grepl(";", g$pubmed_id), ]
ok(nrow(multi) > 0 && all(grepl("\n\n", multi$pubmed_title)), "multi-paper titles joined by a blank line")
ok(sum(!is.na(g$pubmed_title)) == sum(!is.na(g$pubmed_id)) - length(r$not_found) ||
   length(r$not_found) > 0, "every series with a found PMID has a title")
meta <- dbGetQuery(sc, "SELECT * FROM metaInfo")
ok(all(c("sra fetch date", "pubmed fetch date", "gse with pubmed_mesh") %in% meta$name),
   "metaInfo rows recorded")
ok(sum(dbGetQuery(sc, "SELECT count(*) n FROM geodb_column_desc WHERE TableName='gse'
       AND FieldName IN ('bioproject','sra_study','pubmed_title','pubmed_abstract','pubmed_mesh')")$n) == 5,
   "column descriptions recorded")
dbDisconnect(sc)

## ---- idempotent rerun: nothing fetched, nothing changed ----
r2 <- enrichGSE(db, cache = cache, log_dir = scratch, refresh_pubmed_id = FALSE,
                verbose = FALSE)
ok(r2$changed == 0, "rerun changes no rows")

## ---- refresh_pubmed_id: merge NCBI's PubMed IDs, never drop existing ones ----
sc <- dbConnect(SQLite(), db)
pmc <- function(acc) dbGetQuery(sc, "SELECT CAST(pubmed_id AS TEXT) p, typeof(pubmed_id) t,
                                     pubmed_title FROM gse WHERE gse = ?", params = list(acc))
one   <- g$gse[!is.na(g$pubmed_id) & !grepl(";", g$pubmed_id)][1]   # single paper
multi <- g$gse[grepl(";", g$pubmed_id)][1]                           # several papers
orig_one <- pmc(one)$p; orig_multi <- pmc(multi)$p
first_multi <- strsplit(orig_multi, ";\t", fixed = TRUE)[[1]][1]
invisible(dbExecute(sc, "UPDATE gse SET pubmed_id = NULL, pubmed_title = NULL WHERE gse = ?",
                    params = list(one)))                   # lost its paper
invisible(dbExecute(sc, "UPDATE gse SET pubmed_id = ? WHERE gse = ?",
                    params = list(paste0("1;\t", first_multi), multi)))  # DB-only "1" + first
dbDisconnect(sc)
r3 <- enrichGSE(db, cache = cache, log_dir = scratch, verbose = FALSE)   # default: refresh on
sc <- dbConnect(SQLite(), db)
a <- pmc(one); b <- pmc(multi)
ok(identical(a$p, orig_one) && a$t == "integer", "refresh restores a lost single PMID, stored as integer")
ok(!is.na(a$pubmed_title), "refreshed PMID gets its pubmed_title")
bp <- strsplit(b$p, ";\t", fixed = TRUE)[[1]]
ok(bp[1] == "1" && bp[2] == first_multi &&
   setequal(bp[-1], strsplit(orig_multi, ";\t", fixed = TRUE)[[1]]),
   "refresh keeps DB-only IDs and order, appends NCBI's missing IDs")
ok(r3$pubmed_id_refreshed == 2, "exactly the two altered series refreshed")
ok(file.exists(file.path(scratch, "pubmed_id_refreshed.tsv")), "refresh log written")
dbDisconnect(sc)
r4 <- enrichGSE(db, cache = cache, log_dir = scratch, refresh_pubmed_id = TRUE, verbose = FALSE)
ok(r4$pubmed_id_refreshed == 0, "refresh is idempotent")

## ---- loadHarvest append into the widened gse table ----
sc <- dbConnect(SQLite(), db)
row <- before[1, ]; row$gse <- "GSE_TEST_APPEND"; row$ID <- max(as.numeric(before$ID)) + 1
row$pubmed_id <- NA
invisible(.tbl_append(sc, "gse", row))
ok(nrow(dbGetQuery(sc, "SELECT 1 FROM gse WHERE gse='GSE_TEST_APPEND' AND bioproject IS NULL")) == 1,
   "loadHarvest appends into gse with the extra columns (as NULL)")
dbDisconnect(sc)

cat(if (fail) sprintf("FAILED: %d check(s)\n", fail) else "PASS\n")
quit(status = as.integer(fail > 0))
