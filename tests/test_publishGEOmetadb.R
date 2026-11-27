#!/usr/bin/env Rscript
# Hermetic test for publishGEOmetadb() (no network, tiny throwaway DB).
#   Rscript tests/test_publishGEOmetadb.R
# Covers: first publish sets the baseline; md5/info/state written; the .gz
# decompresses to the DB byte for byte; previous/ rotation; each gate (shrink,
# completeness growth, missing completeness, integrity) refuses without touching
# the download; force overrides the count/completeness gates but never integrity.

suppressPackageStartupMessages(library(RSQLite))
for (f in c("finalizeGEOmetadb.R", "publishGEOmetadb.R")) source(file.path("R", f))
ok <- function(cond, msg) { cat(if (isTRUE(cond)) "PASS" else "FAIL", msg, "\n"); if (!isTRUE(cond)) quit(status = 1) }

dir <- tempfile("pubtest_"); dir.create(dir); www <- file.path(dir, "www"); dir.create(www)
db  <- file.path(dir, "GEOmetadb_update.sqlite")
con <- dbConnect(SQLite(), db)
for (t in c("gse", "gsm", "gpl", "gse_gsm", "gse_gpl", "geoConvert"))
    dbExecute(con, sprintf("CREATE TABLE %s (x TEXT)", t))
invisible(dbExecute(con, "CREATE TABLE metaInfo (name TEXT, value TEXT)"))
invisible(dbExecute(con, "INSERT INTO metaInfo VALUES ('creation timestamp', '2026-11-27 10:00:00')"))
for (t in c("gse", "gsm", "gpl")) dbExecute(con, sprintf("INSERT INTO %s VALUES ('a'), ('b')", t))
set_gaps <- function(n) {               # completeness rows as finalizeGEOmetadb() writes them
    invisible(dbExecute(con, "DELETE FROM metaInfo WHERE name LIKE 'completeness%'"))
    keys <- c("series without samples geo has samples", "series dangling links geo has samples",
              "series fewer samples than geo", "series more samples than geo",
              "series samples without platform", "series without samples geo empty")
    vals <- c(0, 0, n, 0, 0, 999)       # only the first five count as gaps
    invisible(dbAppendTable(con, "metaInfo", data.frame(name = paste("completeness:", keys), value = vals)))
}
set_gaps(100)
pub <- function(...) suppressMessages(publishGEOmetadb(db, dest_dir = www, integrity = "ok",
                                                       tolerance = 10L, cores = 2L, ...))
gz  <- file.path(www, "GEOmetadb.sqlite.gz")
md5_now <- function() if (file.exists(gz)) unname(tools::md5sum(gz)) else NA

## 1. first publish: 100 gaps > 0 + tolerance, but there is no baseline yet
r <- pub()
ok(r$status == "published", "first publish succeeds and records 100 gaps as the baseline")
state <- jsonlite::fromJSON(file.path(dir, "state", "last_published.json"))
ok(state$completeness_gaps == 100 && state$counts$gse == 2, "state holds counts and gaps")
ok(identical(strsplit(readLines(paste0(gz, ".md5")), "  ")[[1]], c(md5_now(), "GEOmetadb.sqlite.gz")),
   ".md5 matches the published file")
out <- tempfile(); system2("gzip", c("-dc", shQuote(gz)), stdout = out)
ok(identical(unname(tools::md5sum(out)), unname(tools::md5sum(db))), ".gz decompresses to the DB byte for byte")
info <- jsonlite::fromJSON(file.path(www, "GEOmetadb.info.json"))
ok(info$creation_timestamp == "2026-11-27 10:00:00" && is.null(info$warnings),
   "GEOmetadb.info.json has the snapshot timestamp and no warnings")
ok(length(list.files(www, all.files = TRUE, pattern = "\\.tmp$")) == 0, "no temporary files left")

## 2. second publish: within tolerance -> published, old download kept in previous/
set_gaps(105); Sys.setFileTime(gz, as.POSIXct("2026-11-20 02:00:00"))
r <- pub()
ok(r$status == "published", "gaps 105 <= 100 + 10: published")
ok(identical(basename(list.files(file.path(www, "previous"))), "GEOmetadb_20261120.sqlite.gz"),
   "replaced download kept as previous/GEOmetadb_20261120.sqlite.gz")

## 3. gates refuse, download untouched
before <- md5_now()
set_gaps(200)
r <- pub()
ok(r$status == "gates_failed" && grepl("completeness gaps 200", r$failures) && md5_now() == before,
   "completeness growth beyond tolerance refused, download unchanged")
set_gaps(105); invisible(dbExecute(con, "DELETE FROM gse WHERE x = 'b'"))
r <- pub()
ok(r$status == "gates_failed" && grepl("gse count shrank: 2 -> 1", r$failures) && md5_now() == before,
   "shrinking gse refused, download unchanged")

## 4. force overrides count/completeness gates and records it
r <- pub(force = TRUE)
ok(r$status == "published" && md5_now() != before, "force publishes despite the shrink")
ok(grepl("shrank", jsonlite::fromJSON(file.path(www, "GEOmetadb.info.json"))$gates_forced),
   "forced gate is recorded in GEOmetadb.info.json")
ok(length(list.files(file.path(www, "previous"))) == 1, "keep_previous = 1 keeps a single old download")

## 5. never overridable / missing prerequisites
before <- md5_now()
r <- suppressMessages(publishGEOmetadb(db, dest_dir = www, integrity = "*** page 3 corrupt", force = TRUE))
ok(r$status == "gates_failed" && md5_now() == before, "failed integrity refused even with force")
invisible(dbExecute(con, "DELETE FROM metaInfo WHERE name LIKE 'completeness%'"))
r <- pub()
ok(r$status == "gates_failed" && grepl("finalizeGEOmetadb", r$failures),
   "no completeness counts (finalize not run) refused")
r <- suppressMessages(publishGEOmetadb(db, dest_dir = www))          # integrity = NULL -> quick_check
ok(r$status == "gates_failed" && !grepl("integrity", paste(r$failures)),
   "integrity = NULL runs quick_check (ok) and continues to the other gates")

dbDisconnect(con); unlink(dir, recursive = TRUE)
cat("ALL PASS\n")
