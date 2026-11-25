#!/usr/bin/env Rscript
# Integration test for repairGSE(): series present in `gse` without their
# samples get their missing gsm / gpl / gse_gsm / gse_gpl / geoConvert rows,
# the gse row is untouched, and a second run inserts nothing.
#
#   OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES Rscript tests/test_repairGSE.R
# Env: SCRATCH_DIR (defaults to tempdir()). Needs network and
# data/GEOmetadb.sqlite (schema + gse rows to seed from).

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R","fetchSoft.R","harvestGSE.R","harvestGPL.R",
            "loadHarvest.R","repairGSE.R"))
    source(file.path("R", f))

real_db <- file.path("data", "GEOmetadb.sqlite")
scratch <- Sys.getenv("SCRATCH_DIR", unset = tempdir())
scr_db  <- file.path(scratch, "scratch_repair.sqlite")
if (file.exists(scr_db)) unlink(scr_db)

fail <- 0L
ok <- function(cond, msg) { cat(sprintf("  [%s] %s\n", if (cond) "ok" else "FAIL", msg))
                            if (!cond) fail <<- fail + 1L }

rc <- dbConnect(SQLite(), real_db)
ddl <- dbGetQuery(rc, "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND
                       tbl_name IN ('gse','gsm','gpl','gse_gsm','gse_gpl','geoConvert')")$sql
sc <- dbConnect(SQLite(), scr_db)
for (s in ddl) dbExecute(sc, s)
## GSE67263 (7 samples) and GSE112332 (8): in the 2024 snapshot with no samples.
## GSE21357: its 10 gsm rows exist, only the link rows are missing.
seed <- c("GSE67263", "GSE112332", "GSE21357")
dbWriteTable(sc, "gse", dbGetQuery(rc, sprintf("SELECT * FROM gse WHERE gse IN (%s)",
             paste0("'", seed, "'", collapse = ","))), append = TRUE)
dbWriteTable(sc, "gsm", dbGetQuery(rc,
             "SELECT * FROM gsm WHERE ','||series_id||',' LIKE '%,GSE21357,%'"), append = TRUE)
dbDisconnect(rc)
gse_before <- dbGetQuery(sc, "SELECT * FROM gse ORDER BY gse")
n_gsm0 <- dbGetQuery(sc, "SELECT COUNT(*) n FROM gsm")$n
inc <- findIncompleteGSE(sc)
ok(setequal(inc$nolink, seed), "findIncompleteGSE finds all seeded series")
dbDisconnect(sc)

cores <- if (Sys.getenv("OBJC_DISABLE_INITIALIZE_FORK_SAFETY") == "YES") 3L else 1L
r1 <- repairGSE(scr_db, cores = cores, verbose = FALSE)
sc <- dbConnect(SQLite(), scr_db)
n <- setNames(dbGetQuery(sc, "SELECT gse, COUNT(*) n FROM gse_gsm GROUP BY gse")$n,
              dbGetQuery(sc, "SELECT gse FROM gse_gsm GROUP BY gse")$gse)
ok(identical(unname(n[c("GSE67263", "GSE112332", "GSE21357")]), c(7L, 8L, 10L)),
   "sample links: GSE67263=7, GSE112332=8, GSE21357=10")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM gsm")$n == n_gsm0 + 15,
   "15 new gsm rows; GSE21357's existing 10 reused")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM gse_gsm WHERE gsm NOT IN (SELECT gsm FROM gsm)")$n == 0,
   "no dangling gse_gsm")
ok(dbGetQuery(sc, "SELECT COUNT(DISTINCT gse) n FROM gse_gpl")$n == 3, "gse_gpl for all 3")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM gpl WHERE gpl IN (SELECT gpl FROM gse_gpl)")$n ==
   dbGetQuery(sc, "SELECT COUNT(DISTINCT gpl) n FROM gse_gpl")$n, "platform rows present")
ok(dbGetQuery(sc, "SELECT COUNT(*) n FROM geoConvert WHERE from_acc='GSE67263' AND to_type='gsm'")$n == 7,
   "geoConvert GSE67263 -> 7 gsm")
ok(identical(dbGetQuery(sc, "SELECT * FROM gse ORDER BY gse"), gse_before), "gse rows untouched")
ok(!length(unlist(findIncompleteGSE(sc))), "nothing incomplete after repair")
counts <- function() sapply(c("gsm","gpl","gse_gsm","gse_gpl","geoConvert"), function(t)
    dbGetQuery(sc, sprintf("SELECT COUNT(*) n FROM %s", t))$n)
c1 <- counts(); dbDisconnect(sc)

r2 <- repairGSE(scr_db, accessions = seed, cores = cores, verbose = FALSE)
sc <- dbConnect(SQLite(), scr_db)
ok(identical(counts(), c1) && sum(r2$inserted[-1]) == 0, "idempotent: second run inserts nothing")
dbDisconnect(sc)

cat(if (fail) sprintf("FAILED (%d)\n", fail) else "PASS\n")
quit(status = as.integer(fail > 0))
