#!/usr/bin/env Rscript

# stage1_update_common.R — the work-list rule for an incremental Stage-1 update
# against a newer GEOmetadb snapshot.
#
# The Stage-1 runner keys a terminal row on an EXACT snapshot match
# (annotate_gse.R: current_annotation_done). That is the right rule for a runner:
# it never silently reuses a label produced from different input. It is the wrong
# rule for deciding what an UPDATE should pay for, because a new GEOmetadb snapshot
# changes the snapshot string for every GSE while GEOmetadb updates are mostly
# additive — gse rows are never rewritten, though an existing series' sample set can
# change (the 2026-11-25 repair; the n_samples guard below catches it). Fed the full
# new list, the runner would
# relabel all ~290k finished rows (~$16k) to add ~6k new ones.
#
# So the carry-forward decision lives HERE, in the selector, and the runner keeps
# its strict semantics: it only ever sees the explicit list this rule produces.
#
# A finished row is carried forward (NOT relabelled) only when every one of these
# holds against the CURRENT snapshot:
#   - status is 'ok';
#   - the GSE still routes to the same prompt variant (organisms unchanged);
#   - its model is one of ACCEPTED_LABEL_MODELS (below), and the label schema and
#     that variant's vocabulary match the current run EXACTLY;
#   - its recorded n_samples equals the GSE's live JOINABLE sample count
#     (gse_gsm JOIN gsm, exactly as get_samples() reads the brief; dangling links
#     to GSMs absent from the gsm table never counted). This is the per-row
#     additive-update guard: n_samples is the full count (not the capped brief
#     table), so a series whose sample set changed is relabelled rather than
#     trusted, regardless of what the update process claims.
# Everything else is work, tagged with the reason so the operator can see why.
#
# Known-unlabelable GSEs (briefs that cannot fit the model context) are excluded up
# front and reported, so a permanent failure does not keep the launcher red.

STAGE1_UPDATE_REASONS <- c("new", "not_ok", "routing_changed", "provenance",
                           "sample_count_changed")

# ---------------------------------------------------------------- model policy --
#
# Decided 2026-11-25: the Stage-1 index is deliberately MULTI-MODEL. Models change
# over time; a model change alone never triggers relabelling. Rows labelled by any
# model listed here are carried forward; NEW work is labelled by STAGE1_LABEL_MODEL.
#
# What still forces relabelling is unchanged: the label SCHEMA and the variant's
# VOCABULARY must match exactly, because those define what a field means. A model
# changes how well a field is filled, not what it means.
#
# A model is accepted only by being listed here, deliberately — the same discipline
# as KNOWN_LABEL_PARTITIONS. Adding a model to this list is the decision that its
# labels are fit to sit in the search index beside the others; record the evidence
# (eval-set comparison) next to the entry.
ACCEPTED_LABEL_MODELS <- c(
  "gpt-5.6-sol",   # Azure, reasoning low: every row through the 2026-09-14 snapshot
  "gpt-6.2-sol")   # OpenAI direct, reasoning low: new rows from Nov 2026
                   #   (eval: docs/eval_gpt-6.2-sol.md)

# The model NEW Stage-1 update work is labelled with. Must be accepted, or the rows
# it writes would not be terminal on the next pass.
STAGE1_LABEL_MODEL <- "gpt-6.2-sol"
stopifnot(STAGE1_LABEL_MODEL %in% ACCEPTED_LABEL_MODELS)

assert_label_model_accepted <- function(model, accepted = ACCEPTED_LABEL_MODELS) {
  if (!model %in% accepted)
    stop(sprintf(paste0(
      "label model '%s' is not in ACCEPTED_LABEL_MODELS (%s); its rows would never be ",
      "carried forward. Evaluate it and register it deliberately before paid work"),
      model, paste(accepted, collapse = ", ")), call. = FALSE)
  invisible(model)
}

# Spending guard. An incremental update should pay for series the snapshot ADDED;
# everything else (failures, routing/sample-count changes, provenance) has been a
# few dozen per snapshot. A large non-'new' count means the carry-forward rule did
# not recognise the existing store — a schema/vocabulary bump, an unregistered
# model, or a bug — and the run would be a silent full relabel. Refuse it unless
# the operator raises the bound on purpose.
STAGE1_UPDATE_MAX_RELABEL_DEFAULT <- 2000L
assert_update_relabel_bound <- function(work, max_relabel = as.integer(Sys.getenv(
    "STAGE1_UPDATE_MAX_RELABEL", STAGE1_UPDATE_MAX_RELABEL_DEFAULT))) {
  if (is.na(max_relabel) || max_relabel < 0L)
    stop("STAGE1_UPDATE_MAX_RELABEL must be a non-negative integer", call. = FALSE)
  n <- sum(work$reason != "new")
  if (n > max_relabel) {
    tab <- table(work$reason[work$reason != "new"])
    stop(sprintf(paste0(
      "%d already-labelled GSEs would be relabelled (%s), above the bound of %d. ",
      "This usually means the store was not recognised (schema/vocabulary bump or an ",
      "unaccepted model). Set STAGE1_UPDATE_MAX_RELABEL to proceed deliberately"),
      n, paste(sprintf("%s=%d", names(tab), as.integer(tab)), collapse = ", "),
      max_relabel), call. = FALSE)
  }
  invisible(n)
}

stage1_update_worklist <- function(idx, annotation, live_n_samples, models,
                                   schema_ver, vocab_by_variant,
                                   exclude = character()) {
  stopifnot(is.data.frame(idx), all(c("gse", "prompt_variant") %in% names(idx)))
  need <- c("gse", "status", "model", "schema_ver", "vocab_ver", "prompt_variant",
            "n_samples", "snapshot")
  if (is.null(annotation) || !nrow(annotation)) {
    annotation <- as.data.frame(setNames(replicate(length(need), character(), simplify = FALSE),
                                         need), stringsAsFactors = FALSE)
    annotation$n_samples <- integer()
  }
  if (!all(need %in% names(annotation)))
    stop("annotation frame is missing: ",
         paste(setdiff(need, names(annotation)), collapse = ", "), call. = FALSE)
  if (anyDuplicated(annotation$gse))
    stop("annotation frame has duplicate GSE rows", call. = FALSE)
  if (anyDuplicated(idx$gse))
    stop("routing index has duplicate GSE rows", call. = FALSE)

  exclude <- toupper(trimws(exclude))
  exclude <- exclude[nzchar(exclude)]

  live <- setNames(as.integer(live_n_samples$n), live_n_samples$gse)
  live_of <- function(g) { v <- live[g]; v[is.na(v)] <- 0L; unname(v) }

  a <- annotation[match(idx$gse, annotation$gse), , drop = FALSE]
  has_row <- !is.na(a$gse)
  vocab_expected <- unname(unlist(vocab_by_variant[idx$prompt_variant]))
  if (length(vocab_expected) != nrow(idx))
    stop("vocab_by_variant lacks an entry for a routed variant", call. = FALSE)

  reason <- rep(NA_character_, nrow(idx))
  reason[!has_row] <- "new"
  sel <- has_row & is.na(reason) & !(a$status %in% "ok")
  reason[sel] <- "not_ok"
  sel <- has_row & is.na(reason) & !(a$prompt_variant %in% idx$prompt_variant &
                                       a$prompt_variant == idx$prompt_variant)
  reason[sel] <- "routing_changed"
  sel <- has_row & is.na(reason) &
    !(a$model %in% models & a$schema_ver %in% schema_ver &
        !is.na(a$vocab_ver) & a$vocab_ver == vocab_expected)
  reason[sel] <- "provenance"
  sel <- has_row & is.na(reason) &
    (is.na(a$n_samples) | as.integer(a$n_samples) != live_of(idx$gse))
  reason[sel] <- "sample_count_changed"

  is_excluded <- idx$gse %in% exclude
  work <- data.frame(gse = idx$gse, prompt_variant = idx$prompt_variant,
                     reason = reason, stringsAsFactors = FALSE)
  work <- work[!is.na(work$reason) & !is_excluded, , drop = FALSE]
  rownames(work) <- NULL

  carried_idx <- is.na(reason) & !is_excluded
  carried <- if (any(carried_idx)) {
    cf <- data.frame(snapshot = a$snapshot[carried_idx],
                     prompt_variant = idx$prompt_variant[carried_idx],
                     model = a$model[carried_idx],
                     stringsAsFactors = FALSE)
    agg <- aggregate(list(n = seq_len(nrow(cf))),
                     cf[c("snapshot", "prompt_variant", "model")], FUN = length)
    agg[order(agg$snapshot, agg$prompt_variant, agg$model), , drop = FALSE]
  } else {
    data.frame(snapshot = character(), prompt_variant = character(), model = character(),
               n = integer(), stringsAsFactors = FALSE)
  }
  rownames(carried) <- NULL

  excluded <- data.frame(
    gse = exclude,
    prompt_variant = idx$prompt_variant[match(exclude, idx$gse)],
    in_index = exclude %in% idx$gse,
    would_be = reason[match(exclude, idx$gse)],
    stringsAsFactors = FALSE)

  list(work = work, carried = carried, excluded = excluded)
}

# Read config/stage1_known_unlabelable.txt: one GSE per line, '#' comments allowed.
read_known_unlabelable <- function(path = "config/stage1_known_unlabelable.txt") {
  if (!file.exists(path)) return(character())
  x <- readLines(path, warn = FALSE)
  x <- trimws(sub("#.*$", "", x))
  x <- toupper(x[nzchar(x)])
  bad <- x[!grepl("^GSE[0-9]+$", x)]
  if (length(bad))
    stop("invalid accession(s) in ", path, ": ", paste(bad, collapse = ", "), call. = FALSE)
  unique(x)
}

# An update must be pointed at a NEWER snapshot explicitly. The default path is the
# snapshot Stage 2 stays pinned to (every Stage-2 provenance check keys on its
# timestamp), so an "update" against it is either a no-op or a mistake; refuse it.
assert_update_geometadb <- function(path = Sys.getenv("GEOMINE_GEOMETADB", ""),
                                    default_path = "data/GEOmetadb/GEOmetadb.sqlite") {
  if (!nzchar(path))
    stop("GEOMINE_GEOMETADB must point at the updated GEOmetadb snapshot", call. = FALSE)
  if (!file.exists(path) || file.info(path)$size == 0)
    stop("GEOMINE_GEOMETADB does not exist or is empty: ", path, call. = FALSE)
  same <- file.exists(default_path) &&
    identical(normalizePath(path), normalizePath(default_path))
  if (same)
    stop(paste0("GEOMINE_GEOMETADB resolves to the default snapshot (", default_path,
                "); an incremental update must name the newer file"), call. = FALSE)
  invisible(path)
}

# Work lists are written in numeric accession order, like the production lists.
order_gses <- function(gses) gses[order(as.numeric(sub("^GSE", "", gses)))]

stage1_update_list_path <- function(variant) sprintf("data/stage1_update_%s.txt", variant)
