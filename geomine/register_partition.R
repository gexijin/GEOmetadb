#!/usr/bin/env Rscript
# register_partition.R -- register the Stage-1a/1b partition of the
# GEOmetadb snapshot, if it passes the automatic gates.
#
# GEOmine refuses any snapshot whose metaInfo timestamp is not in
# KNOWN_LABEL_PARTITIONS (R/label_routing.R), and registering one there is a hand
# edit. GEOmetadb rewrites that timestamp on every update, so an unattended job
# needs a registration rule decided IN ADVANCE. This is it: a new snapshot is
# registered (appended to $GEOMINE_LABEL_PARTITIONS, which the image's overlay
# merges into KNOWN_LABEL_PARTITIONS) only when, against the largest snapshot
# already registered:
#
#   - the total did not shrink           (GEOmetadb updates are additive; it may
#                                          stay equal: every enrich/repair run and
#                                          a week with no new series write a new
#                                          timestamp too)
#   - it grew by <= LABEL_MAX_NEW        (default 20000; a month is ~3,000)
#   - neither 1a nor 1b shrank by more than LABEL_MAX_DROP (default 2000;
#     sample repairs legitimately move series 1b -> 1a: 1,390 on 2026-11-25)
#
# A timestamp that is already registered with a DIFFERENT triple is never
# re-registered: that is a file changed in place under the same timestamp, and
# GEOmine's own preflight would refuse it anyway. It needs a human.
#
# Runs from the label working directory (geomine/label.sh) with GEOMINE_GEOMETADB
# set to the GEOmetadb file (read only, under the update lock).
#   Rscript register_partition.R              register if the gates pass
#   Rscript register_partition.R --dry-run    evaluate; write nothing
#   Rscript register_partition.R --force      register despite failed gates
#
# Exit status: 0 registered or already registered (or dry run would pass),
#              3 gates failed / in-place change, 1 error.

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
args  <- commandArgs(trailingOnly = TRUE)
force <- "--force" %in% args
dry   <- "--dry-run" %in% args

source("R/geomine_common.R")   # GEOMETADB (from GEOMINE_GEOMETADB), geometadb_snapshot()
source("R/label_routing.R")    # KNOWN_LABEL_PARTITIONS (+ this job's registry overlay)

say <- function(...) cat(sprintf("[%s] %s\n", format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
                                 sprintf(...)))
num <- function(k, d) { v <- suppressWarnings(as.integer(Sys.getenv(k, ""))); if (is.na(v)) d else v }
max_new  <- num("LABEL_MAX_NEW", 20000L)
max_drop <- num("LABEL_MAX_DROP", 2000L)
reg_path <- Sys.getenv("GEOMINE_LABEL_PARTITIONS", "")
if (!nzchar(reg_path)) stop("GEOMINE_LABEL_PARTITIONS is not set", call. = FALSE)
if (!nzchar(Sys.getenv("GEOMINE_GEOMETADB", "")))
  stop("GEOMINE_GEOMETADB must name the GEOmetadb file", call. = FALSE)

ts  <- geometadb_snapshot(GEOMETADB)
say("snapshot %s (%s)", ts, GEOMETADB)
con <- open_geometadb(GEOMETADB)
idx <- gse_label_index(con, db_path = GEOMETADB)
dbDisconnect(con)
got <- label_partition_counts(idx)
fmt <- function(x) sprintf("total=%d 1a=%d 1b=%d", x[["total"]], x[["1a"]], x[["1b"]])
say("measured partition: %s", fmt(got))

have <- KNOWN_LABEL_PARTITIONS[[ts]]
if (!is.null(have)) {
  if (identical(as.integer(have[c("total", "1a", "1b")]), as.integer(got))) {
    say("already registered: %s", fmt(have))
    quit(save = "no", status = 0)
  }
  say("REFUSED: '%s' is registered as %s but measures %s.", ts, fmt(have), fmt(got))
  say("The file changed in place under the same metaInfo timestamp. This needs a human:")
  say("see 'In-place change' in GEOmetadb/.devcontainer/README.md.")
  quit(save = "no", status = 3)
}

totals <- vapply(KNOWN_LABEL_PARTITIONS, `[[`, integer(1), "total")
prev_ts <- names(totals)[which.max(totals)]
prev <- KNOWN_LABEL_PARTITIONS[[prev_ts]]
say("baseline: '%s' %s", prev_ts, fmt(prev))
added <- got[["total"]] - prev[["total"]]
fail <- character(0)
if (added < 0)
  fail <- c(fail, sprintf("total shrank (%+d series)", added))
if (added > max_new)
  fail <- c(fail, sprintf("%d new series > LABEL_MAX_NEW %d", added, max_new))
for (v in c("1a", "1b")) {
  d <- got[[v]] - prev[[v]]
  if (d < -max_drop)
    fail <- c(fail, sprintf("%s shrank by %d > LABEL_MAX_DROP %d", v, -d, max_drop))
}
say("delta: %+d total, %+d 1a, %+d 1b", added, got[["1a"]] - prev[["1a"]],
    got[["1b"]] - prev[["1b"]])

if (length(fail)) {
  say("GATES FAILED:"); for (f in fail) say("  - %s", f)
  if (!force) {
    say("Not registered. If this is understood, run: run_label.R --force")
    quit(save = "no", status = 3)
  }
  say("--force: registering despite failed gates")
}
if (dry) {
  say("dry run: would register '%s' %s", ts, fmt(got))
  quit(save = "no", status = 0)
}

row <- data.frame(
  timestamp     = ts,
  total         = got[["total"]],
  n_1a          = got[["1a"]],
  n_1b          = got[["1b"]],
  source        = if (length(fail)) "forced" else "auto",
  registered_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
  baseline      = prev_ts,
  geometadb     = basename(GEOMETADB),
  code_revision = Sys.getenv("GEOMINE_CODE_REVISION", ""),
  gate_failures = paste(fail, collapse = "; "),
  stringsAsFactors = FALSE, check.names = FALSE)
reg <- if (file.exists(reg_path) && file.info(reg_path)$size > 0)
  utils::read.delim(reg_path, colClasses = "character", check.names = FALSE) else NULL
if (!is.null(reg) && ts %in% reg$timestamp)
  stop("registry already has '", ts, "' but the overlay did not load it", call. = FALSE)
out <- if (is.null(reg)) row else rbind(reg[, names(row), drop = FALSE],
                                        as.data.frame(lapply(row, as.character)))
dir.create(dirname(reg_path), recursive = TRUE, showWarnings = FALSE)
tmp <- paste0(reg_path, ".tmp")
utils::write.table(out, tmp, sep = "\t", quote = FALSE, row.names = FALSE, na = "")
if (!file.rename(tmp, reg_path)) stop("could not write ", reg_path, call. = FALSE)
say("registered '%s' %s (%s) in %s", ts, fmt(got), row$source, reg_path)
