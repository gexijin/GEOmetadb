#!/usr/bin/env Rscript

# Hermetic checks for the incremental Stage-1 update work-list rule
# (R/stage1_update_common.R). No database, no network, no LLM.

source("R/stage1_update_common.R")

assert <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("ok -", label, "\n")
}
eq <- function(a, b, label) assert(identical(a, b), label)
fails <- function(expr, pattern, label) {
  err <- tryCatch({ force(expr); NULL }, error = function(e) conditionMessage(e))
  assert(!is.null(err) && grepl(pattern, err), label)
}

OLD <- "2026-07-19 18:53:21"
NEW <- "2026-09-14 14:14:50"
VOCAB <- list("1a" = "v1", "1b" = "v2")

# Routing index of the NEW snapshot.
idx <- data.frame(
  gse = c("GSE1", "GSE2", "GSE3", "GSE4", "GSE5", "GSE6", "GSE7", "GSE8", "GSE9", "GSE10"),
  prompt_variant = c("1a", "1a", "1a", "1b", "1a", "1b", "1a", "1a", "1b", "1a"),
  stringsAsFactors = FALSE)

# Store rows from the OLD snapshot (GSE1 has none: it is new in this snapshot).
ann <- data.frame(
  gse            = c("GSE2", "GSE3",  "GSE4", "GSE5", "GSE6", "GSE7", "GSE8", "GSE9",  "GSE10"),
  status         = c("ok",   "llm_fail", "ok", "ok",  "ok",   "ok",   "ok",   "ok",    "ok"),
  model          = c("sol",  "sol",   "sol",  "sol",  "sol",  "luna", "sol",  "sol",   "sol"),
  schema_ver     = c("v7",   "v7",    "v7",   "v7",   "v7",   "v7",   "v6",   "v7",    "v7"),
  vocab_ver      = c("v1",   "v1",    "v2",   "v2",   "v2",   "v1",   "v1",   "v1",    "v1"),
  prompt_variant = c("1a",   "1a",    "1b",   "1b",   "1b",   "1a",   "1a",   "1b",    "1a"),
  n_samples      = c(6L,     4L,      0L,     8L,     3L,     5L,     5L,     10L,     12L),
  snapshot       = rep(OLD, 9),
  stringsAsFactors = FALSE)
#   GSE2  ok, all matching, n_samples 6 == live 6           -> carried forward
#   GSE3  llm_fail                                          -> not_ok
#   GSE4  ok 1b sample-less, live has no row (0)            -> carried forward
#   GSE5  stored 1b, now routes 1a (organisms changed)      -> routing_changed
#   GSE6  ok 1b, but live sample count grew 3 -> 5          -> sample_count_changed
#   GSE7  model differs                                     -> provenance
#   GSE8  schema differs                                    -> provenance
#   GSE9  1b row carrying the 1a vocabulary                 -> provenance
#   GSE10 ok, matching, but listed as known unlabelable     -> excluded

live <- data.frame(gse = c("GSE1", "GSE2", "GSE3", "GSE5", "GSE6", "GSE7", "GSE8", "GSE9", "GSE10"),
                   n   = c(4L,     6L,     4L,     8L,     5L,     5L,     5L,     10L,    12L),
                   stringsAsFactors = FALSE)

res <- stage1_update_worklist(idx, ann, live, models = "sol", schema_ver = "v7",
                              vocab_by_variant = VOCAB, exclude = "gse10 ")
reason <- setNames(res$work$reason, res$work$gse)

eq(unname(reason["GSE1"]), "new", "GSE absent from the store is new work")
eq(unname(reason["GSE3"]), "not_ok", "a failed row is retried")
eq(unname(reason["GSE5"]), "routing_changed", "a GSE whose variant moved is relabelled under the new variant")
eq(unname(reason["GSE6"]), "sample_count_changed", "a changed live sample count forces relabelling")
eq(unname(reason["GSE7"]), "provenance", "a model outside the accepted set is not carried forward")
eq(unname(reason["GSE8"]), "provenance", "a different label schema is not carried forward")
eq(unname(reason["GSE9"]), "provenance", "a vocabulary from the other variant is not carried forward")
assert(!"GSE2" %in% res$work$gse, "an ok row with matching provenance and sample count is carried forward across snapshots")
assert(!"GSE4" %in% res$work$gse, "a sample-less ok row is carried forward when the snapshot still has no samples")
assert(!"GSE10" %in% res$work$gse, "a known-unlabelable GSE is excluded from the work list")
eq(res$work$prompt_variant[res$work$gse == "GSE5"], "1a", "work rows carry the CURRENT routing variant")
eq(nrow(res$work), 7L, "exactly the non-terminal, non-excluded GSEs are work")
assert(all(res$work$reason %in% STAGE1_UPDATE_REASONS), "every reason is a registered reason")

eq(sum(res$carried$n), 2L, "carried-forward count covers GSE2 and GSE4 only")
eq(sort(res$carried$prompt_variant), c("1a", "1b"), "carried-forward rows are aggregated per variant")
eq(unique(res$carried$snapshot), OLD, "carried-forward rows report the snapshot they were labelled under")
eq(res$excluded$gse, "GSE10", "excluded GSEs are reported")
assert(isTRUE(res$excluded$in_index), "excluded GSE is flagged as present in the snapshot")
assert(is.na(res$excluded$would_be), "an excluded GSE that would have been terminal reports no reason")

# Multi-model policy (2026-11-25): any ACCEPTED model carries forward; schema and
# vocabulary still must match exactly.
resm <- stage1_update_worklist(idx, ann, live, models = c("sol", "luna"), schema_ver = "v7",
                               vocab_by_variant = VOCAB, exclude = "GSE10")
assert(!"GSE7" %in% resm$work$gse, "a row from an older ACCEPTED model is carried forward")
eq(resm$work$reason[resm$work$gse == "GSE8"], "provenance",
   "an accepted model does not excuse a schema mismatch")
eq(resm$work$reason[resm$work$gse == "GSE9"], "provenance",
   "an accepted model does not excuse a vocabulary mismatch")
eq(sum(resm$carried$n[resm$carried$model == "luna"]), 1L,
   "carried-forward rows are reported per model")

# Registry: the production label model must be accepted; unknown models are refused.
assert(STAGE1_LABEL_MODEL %in% ACCEPTED_LABEL_MODELS, "STAGE1_LABEL_MODEL is an accepted model")
assert("gpt-5.6-sol" %in% ACCEPTED_LABEL_MODELS,
       "the model of every pre-Nov-2026 row stays accepted (else a full relabel)")
fails(assert_label_model_accepted("gpt-9-unknown"), "not in ACCEPTED_LABEL_MODELS",
      "an unregistered label model is refused")
eq(assert_label_model_accepted("gpt-5.6-sol"), "gpt-5.6-sol", "a registered label model passes")

# Spending guard: 'new' work is unbounded; relabelling existing rows is bounded.
wk <- data.frame(gse = paste0("GSE", 1:6),
                 reason = c("new", "new", "new", "not_ok", "provenance", "provenance"),
                 stringsAsFactors = FALSE)
eq(assert_update_relabel_bound(wk, max_relabel = 3L), 3L, "relabel count at the bound passes")
fails(assert_update_relabel_bound(wk, max_relabel = 2L), "provenance=2",
      "relabelling above the bound is refused with a per-reason breakdown")
eq(assert_update_relabel_bound(wk[wk$reason == "new", ], max_relabel = 0L), 0L,
   "only-new work passes a zero bound")
fails(assert_update_relabel_bound(wk, max_relabel = NA_integer_), "non-negative",
      "an invalid bound is refused")

# Empty store: everything is new.
res0 <- stage1_update_worklist(idx, NULL, live, "sol", "v7", VOCAB)
eq(nrow(res0$work), nrow(idx), "with no store every GSE is work")
assert(all(res0$work$reason == "new"), "with no store every reason is 'new'")
eq(nrow(res0$carried), 0L, "with no store nothing is carried forward")

# Idempotence: after a successful update, the same store under the new snapshot
# yields no work for the relabelled GSEs.
ann2 <- rbind(ann[ann$gse == "GSE2", ],
              data.frame(gse = "GSE1", status = "ok", model = "sol", schema_ver = "v7",
                         vocab_ver = "v1", prompt_variant = "1a", n_samples = 4L,
                         snapshot = NEW, stringsAsFactors = FALSE))
res2 <- stage1_update_worklist(idx[idx$gse %in% c("GSE1", "GSE2"), ], ann2, live,
                               "sol", "v7", VOCAB)
eq(nrow(res2$work), 0L, "relabelled rows under the new snapshot are terminal on the next pass")
eq(sort(res2$carried$snapshot), sort(c(OLD, NEW)), "carried-forward rows are counted per snapshot")

fails(stage1_update_worklist(idx, rbind(ann, ann[1, ]), live, "sol", "v7", VOCAB),
      "duplicate GSE", "duplicate store rows are refused")
fails(stage1_update_worklist(idx, ann, live, "sol", "v7", list("1a" = "v1")),
      "vocab_by_variant", "a routed variant without a vocabulary is refused")

# Known-unlabelable file parsing.
tmp <- tempfile(fileext = ".txt")
writeLines(c("# comment", "gse97474   # huge", "", "GSE97476"), tmp)
eq(read_known_unlabelable(tmp), c("GSE97474", "GSE97476"),
   "known-unlabelable file ignores comments/blanks and upper-cases accessions")
writeLines(c("GSE1", "GSM2"), tmp)
fails(read_known_unlabelable(tmp), "invalid accession", "non-GSE lines in the exclusion file are refused")
eq(read_known_unlabelable(tempfile()), character(), "a missing exclusion file means no exclusions")

eq(order_gses(c("GSE10", "GSE9", "GSE100")), c("GSE9", "GSE10", "GSE100"),
   "work lists are ordered numerically by accession")

# The update must be pointed at a non-default, existing snapshot.
fails(assert_update_geometadb(""), "must point", "unset GEOMINE_GEOMETADB is refused")
fails(assert_update_geometadb(tempfile()), "does not exist", "missing GEOMINE_GEOMETADB is refused")
local({
  d <- tempfile(); dir.create(d)
  def <- file.path(d, "GEOmetadb.sqlite"); writeLines("x", def)
  fails(assert_update_geometadb(def, default_path = def), "default snapshot",
        "GEOMINE_GEOMETADB equal to the default file is refused")
  upd <- file.path(d, "GEOmetadb_update.sqlite"); writeLines("x", upd)
  eq(assert_update_geometadb(upd, default_path = def), upd,
     "a distinct existing update file is accepted")
})

cat("all stage1-update tests passed\n")
