#!/usr/bin/env Rscript

# Read-only, fail-fast validation for the paid Stage-1b production sweep.
# The launcher regenerates the list first; this proves that the exact list,
# prompt provenance, database snapshot, and production model all agree.

suppressPackageStartupMessages({ library(DBI); library(RSQLite); library(digest) })

args <- commandArgs(trailingOnly = TRUE)
list_path <- if (length(args)) args[[1]] else "data/non_hmr_gses_all.txt"

if (!identical(Sys.getenv("ANNOT_VARIANT"), "1b"))
  stop("preflight requires ANNOT_VARIANT=1b", call. = FALSE)

source("R/annotate_gse.R")

if (!identical(ANNOT_MODEL, "gpt-5.6-sol"))
  stop("production Stage 1b requires ANNOT_MODEL=gpt-5.6-sol", call. = FALSE)
if (!identical(ANNOT_REASONING, "low"))
  stop("production Stage 1b requires ANNOT_REASONING=low", call. = FALSE)
if (!identical(PROMPT_VARIANT, "1b") || !identical(VOCAB_VER, "v2"))
  stop("unexpected Stage-1b prompt provenance", call. = FALSE)
if (!identical(GEOMETADB_SNAPSHOT, geometadb_snapshot()))
  stop("GEOmetadb snapshot provenance mismatch", call. = FALSE)

gses <- toupper(trimws(readLines(list_path, warn = FALSE)))
if (any(!grepl("^GSE[0-9]+$", gses)) || anyDuplicated(gses))
  stop("Stage-1b list has invalid or duplicate accessions", call. = FALSE)

geo <- open_geometadb()
on.exit(dbDisconnect(geo), add = TRUE)
idx <- gse_label_index(geo, db_path = GEOMETADB)
expected <- idx$gse[idx$prompt_variant == "1b"]
if (!identical(gses, expected))
  stop(sprintf(
    "Stage-1b list is not the exact ordered complement (got %d, expected %d)",
    length(gses), length(expected)), call. = FALSE)
assert_label_partition(idx, GEOMETADB_SNAPSHOT)

done <- 0L
nonterminal <- length(gses)
if (file.exists(STORE_DB) && file.info(STORE_DB)$size > 0) {
  store <- dbConnect(SQLite(), STORE_DB, flags = SQLITE_RO)
  on.exit(dbDisconnect(store), add = TRUE)
  has_attempt <- dbGetQuery(store,
    "SELECT COUNT(*) n FROM sqlite_master WHERE type='table' AND name='annotation_attempt'")$n[[1]] > 0
  if (has_attempt) {
    active <- dbGetQuery(store,
      "SELECT gse,worker_pid,run_id,started_at FROM annotation_attempt
       WHERE status='in_progress'")
    if (nrow(active)) {
      live <- vapply(active$worker_pid, function(pid)
        identical(system2("/bin/kill", c("-0", as.character(pid)),
                          stdout = FALSE, stderr = FALSE), 0L), logical(1))
      if (any(live))
        stop(sprintf(
          "live annotation worker(s) already hold the store: %s",
          paste(sprintf("%s/pid%s", active$gse[live], active$worker_pid[live]),
                collapse = ", ")), call. = FALSE)
      warning(sprintf("%d dead in_progress attempt(s) remain in the ledger; they cannot write",
                      sum(!live)), call. = FALSE)
    }
  }
  has_annotation <- dbGetQuery(store,
    "SELECT COUNT(*) n FROM sqlite_master WHERE type='table' AND name='annotation'")$n[[1]] > 0
  if (has_annotation) {
    done <- dbGetQuery(store,
      "SELECT COUNT(*) n FROM annotation
       WHERE status='ok' AND model=$model AND schema_ver=$schema
         AND vocab_ver=$vocab AND prompt_variant='1b' AND snapshot=$snapshot",
      params = list(model = ANNOT_MODEL, schema = LABEL_SCHEMA_VER,
                    vocab = VOCAB_VER, snapshot = GEOMETADB_SNAPSHOT))$n[[1]]
    nonterminal <- length(gses) - done
  }
}

cat("Stage 1b preflight OK\n")
cat(sprintf("  snapshot: %s\n", GEOMETADB_SNAPSHOT))
cat(sprintf("  prompt: %s / schema %s / vocabulary %s\n",
            PROMPT_VARIANT, LABEL_SCHEMA_VER, VOCAB_VER))
cat(sprintf("  model: %s / reasoning %s\n", ANNOT_MODEL, ANNOT_REASONING))
cat(sprintf("  work list: %d exact Stage-1b GSEs\n", length(gses)))
cat(sprintf("  store: %d terminal, %d to run\n", done, nonterminal))
cat(sprintf("  prompt sha256: %s\n",
            digest(SYSTEM_PROMPT, algo = "sha256", serialize = FALSE)))
