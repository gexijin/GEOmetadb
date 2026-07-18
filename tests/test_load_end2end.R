#!/usr/bin/env Rscript
# End-to-end test: harvest a few real (new) series, load them into a scratch DB
# built from the real schema, and verify rows, links, geoConvert edges, ID
# continuation, idempotency, and the geoConvert() lookup function.
#
#   Rscript tests/test_load_end2end.R
# Env: SCRATCH_DIR (defaults to tempdir()); needs data/GEOmetadb.sqlite for
# schema + to simulate pre-existing platforms.

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R","fetchSoft.R","harvestGSE.R","harvestGPL.R","loadHarvest.R","geoConvert.R"))
    source(file.path("R", f))

real_db  <- file.path("data", "GEOmetadb.sqlite")
scratch  <- Sys.getenv("SCRATCH_DIR", unset = tempdir())
scr_db   <- file.path(scratch, "scratch_geometadb.sqlite")
if (file.exists(scr_db)) unlink(scr_db)
accs <- c("GSE250000", "GSE339076", "GSE339073", "GSE339038", "GSE8345", "GSE13536")

fail <- 0L
ok <- function(cond, msg) { cat(sprintf("  [%s] %s\n", if (cond) "ok" else "FAIL", msg))
                            if (!cond) fail <<- fail + 1L }

## ---- build scratch DB from the real schema --------------------------------
rc <- dbConnect(SQLite(), real_db)
ddl <- dbGetQuery(rc, "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND
                       tbl_name IN ('gse','gsm','gpl','gse_gsm','gse_gpl','geoConvert','metaInfo')")$sql
sc <- dbConnect(SQLite(), scr_db)
for (s in ddl) dbExecute(sc, s)
cat(sprintf("scratch DB: %s\n", scr_db))

## ---- harvest (FTP: one family.soft per series, platforms included) ---------
cat("harvesting series via FTP...\n")
th <- system.time(recs <- harvestGSE(accs, source = "ftp", verbose = FALSE))
cat(sprintf("  %d/%d series harvested in %.0fs\n", length(recs), length(accs), th["elapsed"]))

## platform rows arrive inline; dedup by accession. Pre-seed those that already
## exist in the real DB to exercise the reuse path (loadHarvest skips existing).
gpl_rows <- unlist(lapply(recs, `[[`, "gpl"), recursive = FALSE)
gpl_rows <- gpl_rows[!duplicated(vapply(gpl_rows, function(x) x$gpl, character(1)))]
ref_gpl  <- vapply(gpl_rows, function(x) x$gpl, character(1))
have_gpl <- dbGetQuery(rc, sprintf("SELECT * FROM gpl WHERE gpl IN (%s)",
                                   paste(sprintf("'%s'", ref_gpl), collapse = ",")))
if (nrow(have_gpl)) dbAppendTable(sc, "gpl", have_gpl)     # simulate pre-existing
dbDisconnect(rc)
cat(sprintf("  platforms: %d referenced, %d pre-existing, %d new\n",
            length(ref_gpl), nrow(have_gpl), length(ref_gpl) - nrow(have_gpl)))

## ---- load ------------------------------------------------------------------
n <- loadHarvest(sc, recs, gpl_rows, verbose = TRUE)

## ---- verify counts ---------------------------------------------------------
exp_gsm <- length(unique(unlist(lapply(recs, function(r)
    vapply(r$gsm, function(x) x$gsm, character(1))))))
cat("\nverifying...\n")
ok(dbGetQuery(sc,"SELECT COUNT(*) n FROM gse")$n == length(recs), "gse row count == #series")
ok(dbGetQuery(sc,"SELECT COUNT(*) n FROM gsm")$n == exp_gsm, "gsm row count == #unique samples")
ok(dbGetQuery(sc,"SELECT COUNT(*) n FROM gse WHERE ID IS NULL")$n == 0, "all gse rows got an ID")
ok(!anyDuplicated(dbGetQuery(sc,"SELECT ID FROM gse")$ID), "gse IDs unique")

## ---- verify all six geoConvert edge types for one loaded series ------------
t <- "GSE250000"
gpl_t <- recs[[which(accs=="GSE250000")]]$gse_gpl[1]
gsm_t <- recs[[which(accs=="GSE250000")]]$gsm[[1]]$gsm
## fetch edges touching the series AND its sample/platform (GSM<->GPL edges touch
## neither GSE endpoint, so scoping to the series alone would miss them)
edges <- dbGetQuery(sc, sprintf(
    "SELECT from_acc,to_acc,to_type FROM geoConvert WHERE from_acc IN ('%s','%s','%s') OR to_acc IN ('%s','%s','%s')",
    t, gsm_t, gpl_t, t, gsm_t, gpl_t))
ok(any(edges$from_acc==t & edges$to_type=="gsm"), "GSE->GSM edge")
ok(any(edges$to_acc==t   & edges$to_type=="gse" & startsWith(edges$from_acc,"GSM")), "GSM->GSE edge")
ok(any(edges$from_acc==t & edges$to_type=="gpl"), "GSE->GPL edge")
ok(any(edges$to_acc==t   & edges$to_type=="gse" & startsWith(edges$from_acc,"GPL")), "GPL->GSE edge")
ok(any(edges$from_acc==gsm_t & edges$to_acc==gpl_t & edges$to_type=="gpl"), "GSM->GPL edge")
ok(any(edges$from_acc==gpl_t & edges$to_acc==gsm_t & edges$to_type=="gsm"), "GPL->GSM edge")

## ---- geoConvert() lookup function works on the scratch DB ------------------
conv <- geoConvert("GSE250000", "gsm", sqlite_db_name = scr_db)
ok(nrow(conv$gsm) == length(recs[[which(accs=="GSE250000")]]$gsm), "geoConvert() GSE->gsm count")

## ---- idempotency: re-load is a no-op ---------------------------------------
before <- dbGetQuery(sc,"SELECT COUNT(*) n FROM gse")$n
n2 <- loadHarvest(sc, recs, gpl_rows, verbose = FALSE)
after <- dbGetQuery(sc,"SELECT COUNT(*) n FROM gse")$n
ok(n2 == 0 && before == after, "re-load skips everything (idempotent)")

dbDisconnect(sc)
cat(sprintf("\n%s: %d check(s) failed\n", if (fail==0) "PASS" else "FAIL", fail))
quit(status = if (fail==0) 0 else 1)
