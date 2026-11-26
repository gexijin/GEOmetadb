#!/usr/bin/env Rscript
# Integration test for repairGSE() / findIncompleteGSE() / the finalize
# completeness counts. Seeds a scratch DB with series that are
#   nolink   -- GSE67263 (7 samples on GEO), GSE112332 (8): no samples at all
#   links only missing -- GSE21357: its 10 gsm rows exist, gse_gsm rows do not
#   short    -- GSE178412: 4 of its 8 samples linked
#   extra    -- GSE74531: its 9 samples + 1 bogus link (must be pruned)
#   guard    -- GSE112333: 8 samples + 1 bogus link, but the cache claims 99
#               samples, so nothing may be pruned
# and checks rows, pruning, that gse rows are untouched, and idempotency.
#
#   OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES Rscript tests/test_repairGSE.R
# Env: SCRATCH_DIR (defaults to tempdir()). Needs network and
# data/GEOmetadb_update.sqlite (schema + rows to seed from).

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R","fetchSoft.R","harvestGSE.R","harvestGPL.R",
            "loadHarvest.R","repairGSE.R"))
    source(file.path("R", f))

real_db <- file.path("data", "GEOmetadb_update.sqlite")
scratch <- Sys.getenv("SCRATCH_DIR", unset = tempdir())
scr_db  <- file.path(scratch, "scratch_repair.sqlite")
cache   <- file.path(scratch, "scratch_repair_cache.sqlite")
unlink(c(scr_db, cache))

dbx <- function(...) invisible(dbExecute(...))
fail <- 0L
ok <- function(cond, msg) { cat(sprintf("  [%s] %s\n", if (isTRUE(cond)) "ok" else "FAIL", msg))
                            if (!isTRUE(cond)) fail <<- fail + 1L }

sc <- dbConnect(SQLite(), scr_db)
rc <- dbConnect(SQLite(), real_db)
ddl <- dbGetQuery(rc, "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND
                       tbl_name IN ('gse','gsm','gpl','gse_gsm','gse_gpl','geoConvert')")$sql
for (s in ddl) dbx(sc, s)
dbDisconnect(rc)
dbx(sc, sprintf("ATTACH DATABASE '%s' AS r", real_db))
in_ <- function(x) paste0("'", x, "'", collapse = ",")
seed <- c("GSE67263", "GSE112332", "GSE21357", "GSE178412", "GSE74531", "GSE112333")
dbx(sc, sprintf("INSERT INTO gse SELECT * FROM r.gse WHERE gse IN (%s)", in_(seed)))
dbx(sc, "INSERT INTO gsm SELECT * FROM r.gsm WHERE ','||series_id||',' LIKE '%,GSE21357,%'")
## GSE178412: link + gsm rows for only 4 of its samples
four <- dbGetQuery(sc, "SELECT gsm FROM r.gse_gsm WHERE gse='GSE178412' ORDER BY gsm LIMIT 4")$gsm
dbx(sc, sprintf("INSERT INTO gse_gsm SELECT * FROM r.gse_gsm WHERE gse='GSE178412' AND gsm IN (%s)", in_(four)))
dbx(sc, sprintf("INSERT INTO gsm SELECT * FROM r.gsm WHERE gsm IN (%s)", in_(four)))
## GSE74531 / GSE112333: all real links + rows, plus one bogus link each
for (g in c("GSE74531", "GSE112333")) {
    dbx(sc, sprintf("INSERT INTO gse_gsm SELECT * FROM r.gse_gsm WHERE gse='%s'", g))
    dbx(sc, sprintf("INSERT INTO gsm SELECT * FROM r.gsm WHERE gsm IN
                           (SELECT gsm FROM r.gse_gsm WHERE gse='%s')", g))
    dbx(sc, sprintf("INSERT INTO geoConvert SELECT * FROM r.geoConvert WHERE from_acc='%s'", g))
}
bogus <- "GSM1643244"                                  # a real sample of GSE67263
dbx(sc, "INSERT INTO gse_gsm VALUES ('GSE74531', ?), ('GSE112333', ?)", params = list(bogus, bogus))
dbx(sc, "INSERT INTO geoConvert VALUES ('GSE74531', ?, 'gsm'), (?, 'GSE74531', 'gse')",
          params = list(bogus, bogus))
dbx(sc, "DETACH DATABASE r")

## fake enrich cache: GEO's sample counts (GSE112333 deliberately wrong)
cc <- dbConnect(SQLite(), cache)
dbx(cc, "CREATE TABLE gds_summary (gse TEXT PRIMARY KEY, bioproject TEXT,
               sra_study TEXT, pubmedids TEXT, fetched TEXT, n_samples INTEGER)")
dbWriteTable(cc, "gds_summary", data.frame(gse = seed, n_samples = c(7L, 8L, 10L, 8L, 9L, 99L)),
             append = TRUE)
dbDisconnect(cc)

gse_before <- dbGetQuery(sc, "SELECT * FROM gse ORDER BY gse")
inc <- findIncompleteGSE(sc, cache)
ok(setequal(inc$nolink, c("GSE67263", "GSE112332", "GSE21357")), "nolink found")
ok(identical(inc$short, c("GSE112333", "GSE178412")), "short found (incl. guard series; nolink excluded)")
ok(identical(inc$extra, "GSE74531"), "extra found")
ok(length(inc$geo_empty) == 0, "no geo_empty")
ok(identical(names(findIncompleteGSE(sc)), c("nolink", "dangling")), "no cache -> 2 kinds only")
dbDisconnect(sc)

cores <- if (Sys.getenv("OBJC_DISABLE_INITIALIZE_FORK_SAFETY") == "YES") 3L else 1L
r1 <- repairGSE(scr_db, cache = cache, cores = cores, verbose = FALSE)
sc <- dbConnect(SQLite(), scr_db)
links <- function(g) dbGetQuery(sc, "SELECT COUNT(*) n FROM gse_gsm WHERE gse = ?", params = list(g))$n
ok(links("GSE67263") == 7 && links("GSE112332") == 8, "nolink: GSE67263=7, GSE112332=8")
ok(links("GSE21357") == 10, "GSE21357 linked to its existing 10 samples")
ok(links("GSE178412") == 8, "short: GSE178412 4 -> 8")
ok(links("GSE74531") == 9, "extra: bogus link pruned, GSE74531 = 9")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM geoConvert WHERE (from_acc='GSE74531' AND to_acc=?)
                   OR (from_acc=? AND to_acc='GSE74531')", params = list(bogus, bogus))$n == 0,
   "pruned link's geoConvert edges removed")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM gsm WHERE gsm = ?", params = list(bogus))$n == 1,
   "pruned sample's gsm row kept")
ok(links("GSE112333") == 9, "guard: count mismatch with cache -> nothing pruned")
ok(r1$inserted[["pruned"]] == 1, "exactly one link pruned")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM gse_gsm WHERE gsm NOT IN (SELECT gsm FROM gsm)")$n == 0,
   "no dangling gse_gsm")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM geoConvert WHERE from_acc='GSE178412' AND to_type='gsm'")$n == 8,
   "geoConvert GSE178412 -> 8 gsm")
ok(identical(dbGetQuery(sc, "SELECT * FROM gse ORDER BY gse"), gse_before), "gse rows untouched")
cnt <- .completeness_counts(sc, cache)
ok(cnt[["series_without_samples_geo_has_samples"]] == 0 &&
   cnt[["series_fewer_samples_than_geo"]] == 1 &&           # the guard series
   cnt[["series_more_samples_than_geo"]] == 0, "completeness counts")
counts <- function() sapply(c("gsm","gpl","gse_gsm","gse_gpl","geoConvert"), function(t)
    dbGetQuery(sc, sprintf("SELECT COUNT(*) n FROM %s", t))$n)
c1 <- counts(); dbDisconnect(sc)

r2 <- repairGSE(scr_db, cache = cache, cores = cores, verbose = FALSE)
sc <- dbConnect(SQLite(), scr_db)
ok(identical(counts(), c1) && sum(r2$inserted[-1]) == 0, "idempotent: second run changes nothing")
dbDisconnect(sc)

cat(if (fail) sprintf("FAILED (%d)\n", fail) else "PASS\n")
quit(status = as.integer(fail > 0))
