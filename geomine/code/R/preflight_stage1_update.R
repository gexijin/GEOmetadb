#!/usr/bin/env Rscript

# Read-only, fail-fast validation for one variant of a paid incremental Stage-1
# update. The launcher regenerates the work lists first (R/select_stage1_update.R);
# this proves that the list, prompt provenance, snapshot, partition, and production
# model all agree before any call is paid for.
#
# Usage:
#   GEOMINE_GEOMETADB=<updated.sqlite> ANNOT_VARIANT=1a \
#     Rscript R/preflight_stage1_update.R data/stage1_update_1a.txt

suppressPackageStartupMessages({ library(DBI); library(RSQLite); library(digest) })

args <- commandArgs(trailingOnly = TRUE)
variant <- Sys.getenv("ANNOT_VARIANT", "")
if (!variant %in% c("1a", "1b"))
  stop("preflight requires ANNOT_VARIANT=1a or ANNOT_VARIANT=1b", call. = FALSE)
list_path <- if (length(args)) args[[1]] else sprintf("data/stage1_update_%s.txt", variant)

source("R/stage1_update_common.R")
assert_update_geometadb()
source("R/annotate_gse.R")

if (!identical(ANNOT_MODEL, STAGE1_LABEL_MODEL))
  stop(sprintf("Stage 1 update labels new work with ANNOT_MODEL=%s (STAGE1_LABEL_MODEL), got %s",
               STAGE1_LABEL_MODEL, ANNOT_MODEL), call. = FALSE)
assert_label_model_accepted(ANNOT_MODEL)
key_var <- llm_api_key_var(llm_provider(ANNOT_MODEL))
if (!identical(ANNOT_REASONING, "low"))
  stop("production Stage 1 requires ANNOT_REASONING=low", call. = FALSE)
if (!identical(PROMPT_VARIANT, variant) ||
    !identical(VOCAB_VER, VARIANT_VOCAB_VER[[variant]]))
  stop(sprintf("unexpected Stage-%s prompt provenance", variant), call. = FALSE)
if (!identical(GEOMETADB_SNAPSHOT, geometadb_snapshot()))
  stop("GEOmetadb snapshot provenance mismatch", call. = FALSE)

gses <- toupper(trimws(readLines(list_path, warn = FALSE)))
gses <- gses[nzchar(gses)]
if (any(!grepl("^GSE[0-9]+$", gses)) || anyDuplicated(gses))
  stop("Stage-1 update list has invalid or duplicate accessions", call. = FALSE)

geo <- open_geometadb()
on.exit(dbDisconnect(geo), add = TRUE)
idx <- gse_label_index(geo, db_path = GEOMETADB)
expected <- assert_label_partition(idx, GEOMETADB_SNAPSHOT)
variant_gses <- idx$gse[idx$prompt_variant == variant]
stray <- setdiff(gses, variant_gses)
if (length(stray))
  stop(sprintf("%d listed GSE(s) do not route to variant %s in this snapshot: %s%s",
               length(stray), variant, paste(head(stray, 5), collapse = ", "),
               if (length(stray) > 5) ", ..." else ""), call. = FALSE)
excluded <- intersect(gses, read_known_unlabelable())
if (length(excluded))
  stop("list contains known-unlabelable GSE(s): ", paste(excluded, collapse = ", "),
       call. = FALSE)

done_now <- 0L
done_any <- 0L
if (file.exists(STORE_DB) && file.info(STORE_DB)$size > 0) {
  store <- dbConnect(SQLite(), STORE_DB, flags = SQLITE_RO)
  on.exit(dbDisconnect(store), add = TRUE)
  has_attempt <- dbGetQuery(store,
    "SELECT COUNT(*) n FROM sqlite_master WHERE type='table' AND name='annotation_attempt'")$n[[1]] > 0
  if (has_attempt) {
    # Batch attempts stay in_progress for hours after the process that prepared them
    # exits; they are settled by a later ingest, so they are neither live workers nor
    # dead ones. Count them separately.
    # Only attempts tied to a prepared/submitted batch are "in flight"; a batch
    # attempt with no live batch (a prepare killed before its INSERT) is an orphan
    # and goes through the ordinary PID check below, as does a preparer still running.
    in_flight <- if ("transport" %in% dbListFields(store, "annotation_attempt") &&
                     dbExistsTable(store, "annotation_batch"))
      "AND NOT (transport='batch' AND batch_key IN
         (SELECT batch_key FROM annotation_batch WHERE status IN ('prepared','submitted')))"
      else ""
    if (nzchar(in_flight)) {
      n_batch <- dbGetQuery(store, "SELECT COUNT(*) n FROM annotation_attempt
        WHERE status='in_progress' AND transport='batch' AND batch_key IN
          (SELECT batch_key FROM annotation_batch WHERE status IN ('prepared','submitted'))")$n[[1]]
      if (n_batch > 0)
        message(sprintf("note: %d Batch request(s) in flight; the run resumes them", n_batch))
    }
    active <- dbGetQuery(store, paste(
      "SELECT gse,worker_pid,run_id,started_at FROM annotation_attempt
       WHERE status='in_progress'", in_flight))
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
  if (has_annotation && length(gses)) {
    dbExecute(store, "CREATE TEMP TABLE worklist (gse TEXT PRIMARY KEY)")
    dbAppendTable(store, "worklist", data.frame(gse = gses, stringsAsFactors = FALSE))
    base <- "SELECT COUNT(*) n FROM annotation a JOIN worklist w ON w.gse=a.gse
             WHERE a.status='ok' AND a.model=$model AND a.schema_ver=$schema
               AND a.vocab_ver=$vocab AND a.prompt_variant=$pv"
    p <- list(model = ANNOT_MODEL, schema = LABEL_SCHEMA_VER, vocab = VOCAB_VER, pv = variant)
    done_now <- dbGetQuery(store, paste(base, "AND a.snapshot=$snapshot"),
                           params = c(p, list(snapshot = GEOMETADB_SNAPSHOT)))$n[[1]]
    done_any <- dbGetQuery(store, base, params = p)$n[[1]]
  }
}

cat(sprintf("Stage 1 update preflight OK (%s)\n", variant))
cat(sprintf("  snapshot: %s\n", GEOMETADB_SNAPSHOT))
cat(sprintf("  geometadb: %s\n", GEOMETADB))
cat(sprintf("  partition: total=%d 1a=%d 1b=%d\n",
            expected[["total"]], expected[["1a"]], expected[["1b"]]))
cat(sprintf("  prompt: %s / schema %s / vocabulary %s\n",
            PROMPT_VARIANT, LABEL_SCHEMA_VER, VOCAB_VER))
cat(sprintf("  model: %s / reasoning %s / provider %s (key %s %s)\n", ANNOT_MODEL,
            ANNOT_REASONING, llm_provider(ANNOT_MODEL), key_var,
            if (nzchar(Sys.getenv(key_var))) "set" else "NOT SET"))
cat(sprintf("  carried-forward models: %s\n", paste(ACCEPTED_LABEL_MODELS, collapse = ", ")))
cat(sprintf("  work list: %d GSEs (%s)\n", length(gses), list_path))
cat(sprintf("  store: %d terminal under this snapshot, %d under any snapshot, %d to run\n",
            done_now, done_any, length(gses) - done_now))
cat(sprintf("  prompt sha256: %s\n",
            digest(SYSTEM_PROMPT, algo = "sha256", serialize = FALSE)))
