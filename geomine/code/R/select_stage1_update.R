#!/usr/bin/env Rscript

# Build the Stage-1 incremental update work lists for a NEWER GEOmetadb snapshot:
# every GSE in the snapshot that has no terminal label carried forward, split by
# prompt variant. The carry-forward rule is stage1_update_worklist() in
# R/stage1_update_common.R; read its header before changing anything here.
#
# Usage (GEOMINE_GEOMETADB must name the updated snapshot, never the default file):
#   GEOMINE_GEOMETADB=/path/to/GEOmetadb_update.sqlite Rscript R/select_stage1_update.R
#   ... --rebuild        force the routing index rebuild
#
# Writes data/stage1_update_1a.txt and data/stage1_update_1b.txt. Makes no LLM call.

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/stage1_update_common.R")
assert_update_geometadb()
source("R/annotate_gse.R")   # inert when sourced: constants + provenance only
assert_label_model_accepted(ANNOT_MODEL)

args <- commandArgs(trailingOnly = TRUE)
REBUILD <- "--rebuild" %in% args

msg("update snapshot: %s (%s)", GEOMETADB_SNAPSHOT, GEOMETADB)
geo <- open_geometadb()
msg("building/loading the exact Stage-1a/1b routing index ...")
idx <- gse_label_index(geo, db_path = GEOMETADB, rebuild = REBUILD)
expected <- assert_label_partition(idx, GEOMETADB_SNAPSHOT)
msg("  partition: total=%d 1a=%d 1b=%d (registered)",
    expected[["total"]], expected[["1a"]], expected[["1b"]])

# Must match the definition n_samples was stored under: get_samples() reads
# gse_gsm JOIN gsm, so links to GSMs absent from the gsm table do not count.
# A plain COUNT over gse_gsm flags ~800 series with dangling links as changed.
msg("counting live joinable samples per series ...")
live <- dbGetQuery(geo, "SELECT m.gse, COUNT(*) AS n
                         FROM gse_gsm m JOIN gsm s ON s.gsm = m.gsm
                         GROUP BY m.gse")
dbDisconnect(geo)

annotation <- NULL
if (file.exists(STORE_DB) && file.info(STORE_DB)$size > 0) {
  store <- dbConnect(SQLite(), STORE_DB, flags = SQLITE_RO)
  has_annotation <- dbGetQuery(store,
    "SELECT COUNT(*) n FROM sqlite_master WHERE type='table' AND name='annotation'")$n[[1]] > 0
  if (has_annotation)
    annotation <- dbGetQuery(store,
      "SELECT gse,status,model,schema_ver,vocab_ver,prompt_variant,n_samples,snapshot
       FROM annotation")
  dbDisconnect(store)
}
msg("  store rows: %d", if (is.null(annotation)) 0L else nrow(annotation))

exclude <- read_known_unlabelable()
res <- stage1_update_worklist(idx, annotation, live, models = ACCEPTED_LABEL_MODELS,
                              schema_ver = LABEL_SCHEMA_VER,
                              vocab_by_variant = VARIANT_VOCAB_VER,
                              exclude = exclude)

# Refuse BEFORE writing the lists, so a stale list from a refused run cannot be
# picked up by the launcher.
for (v in LABEL_PROMPT_VARIANTS) unlink(stage1_update_list_path(v))
n_relabel <- assert_update_relabel_bound(res$work)
msg("new work labelled by %s; %d already-labelled GSE(s) relabelled", STAGE1_LABEL_MODEL, n_relabel)

for (v in LABEL_PROMPT_VARIANTS) {
  w <- res$work[res$work$prompt_variant == v, , drop = FALSE]
  out <- stage1_update_list_path(v)
  writeLines(order_gses(w$gse), out)
  msg("variant %s: %d to label -> %s", v, nrow(w), out)
  if (nrow(w)) {
    tab <- table(factor(w$reason, levels = STAGE1_UPDATE_REASONS))
    for (r in names(tab)) if (tab[[r]] > 0) msg("    %-22s %d", r, tab[[r]])
  }
}
if (nrow(res$carried)) {
  msg("carried forward as terminal (schema %s; accepted models %s):", LABEL_SCHEMA_VER,
      paste(ACCEPTED_LABEL_MODELS, collapse = ", "))
  for (i in seq_len(nrow(res$carried)))
    msg("    snapshot %s  variant %s  %-12s %d", res$carried$snapshot[i],
        res$carried$prompt_variant[i], res$carried$model[i], res$carried$n[i])
}
if (nrow(res$excluded)) {
  msg("excluded as known unlabelable (config/stage1_known_unlabelable.txt):")
  for (i in seq_len(nrow(res$excluded)))
    msg("    %s  variant %s  %s", res$excluded$gse[i],
        res$excluded$prompt_variant[i] %||% "-",
        if (isTRUE(res$excluded$in_index[i]))
          sprintf("would be '%s'", res$excluded$would_be[i] %||% "terminal")
        else "NOT IN SNAPSHOT")
}
