#!/usr/bin/env Rscript

if (!exists("mh_normalize", inherits = TRUE)) source("harmonization/core/common.R")

mh_strip_json_fence <- function(x) {
  x <- trimws(as.character(x %||% "")); x <- sub("^```(?:json)?\\s*", "", x, perl = TRUE)
  sub("\\s*```$", "", x, perl = TRUE)
}

mh_scalar <- function(x, name, nullable = FALSE) {
  if (is.null(x) && nullable) return(NULL)
  if (is.null(x) || length(x) != 1L || is.list(x) || is.na(x[[1]]))
    stop(name, " must be ", if (nullable) "a scalar or null" else "a scalar", call. = FALSE)
  as.character(x[[1]])
}

mh_validate_outcome_envelope <- function(parsed, candidate_ids, direct_parents = NULL) {
  outcomes <- c("exact", "target_broader", "target_narrower", "composite", "ambiguous", "none")
  relations <- c("exact", "broader", "narrower", "component")
  outcome <- mh_scalar(parsed$outcome, "outcome")
  if (!outcome %in% outcomes) stop("invalid outcome", call. = FALSE)
  operator <- mh_scalar(parsed$operator, "operator", nullable = TRUE)
  selected <- parsed$selected %||% list(); alternatives <- parsed$alternatives %||% list()
  if (!is.list(selected) || !is.list(alternatives)) stop("selected and alternatives must be arrays", call. = FALSE)
  selected <- lapply(selected, function(z) {
    if (!is.list(z) || !setequal(names(z), c("id", "relation")))
      stop("selected items require exactly id and relation", call. = FALSE)
    id <- mh_scalar(z$id, "selected.id"); relation <- mh_scalar(z$relation, "selected.relation")
    if (!id %in% candidate_ids) stop("selected ID is outside candidates: ", id, call. = FALSE)
    if (!relation %in% relations) stop("invalid selected relation", call. = FALSE)
    list(id = id, relation = relation)
  })
  ids <- vapply(selected, `[[`, character(1), "id")
  if (anyDuplicated(ids)) stop("selected IDs must be unique", call. = FALSE)
  alternatives <- vapply(alternatives, function(x) mh_scalar(x, "alternative"), character(1))
  if (any(!alternatives %in% candidate_ids)) stop("alternative ID is outside candidates", call. = FALSE)
  if (anyDuplicated(alternatives) || length(intersect(alternatives, ids)))
    stop("alternatives must be unique and distinct from selected IDs", call. = FALSE)
  if (outcome == "composite") {
    if (length(ids) < 2L) stop("composite requires at least two selected concepts", call. = FALSE)
    if (is.null(operator) || !operator %in% c("all_of", "any_of", "unspecified"))
      stop("composite requires an operator", call. = FALSE)
    if (!is.null(direct_parents)) for (id in ids)
      if (length(intersect(direct_parents[[id]] %||% character(), ids)))
        stop("composite concepts overlap in the ontology hierarchy", call. = FALSE)
  } else {
    if (!is.null(operator)) stop("operator must be null outside composite", call. = FALSE)
    if (outcome %in% c("exact", "target_broader", "target_narrower") && length(ids) != 1L)
      stop(outcome, " requires exactly one selected concept", call. = FALSE)
    if (outcome %in% c("ambiguous", "none") && length(ids))
      stop(outcome, " cannot select a concept", call. = FALSE)
  }
  wanted <- c(exact = "exact", target_broader = "broader", target_narrower = "narrower")
  if (outcome %in% names(wanted) && selected[[1]]$relation != wanted[[outcome]])
    stop("selected relation conflicts with outcome", call. = FALSE)
  if (outcome == "composite" && any(!vapply(selected, `[[`, character(1), "relation") %in%
      c("exact", "component"))) stop("invalid composite relation", call. = FALSE)
  list(outcome = outcome, operator = operator, selected = selected,
       alternatives = as.list(alternatives))
}

mh_run_selector_task <- function(task, validate_fn, call_fn, expanded_task = NULL) {
  calls <- list()
  # The one-repair budget is PER PHASE, not per task. The expanded phase is a separate call
  # chain against a different candidate set (its own candidate_hash), so spending the standard
  # phase's repair must not leave it with none. A shared flag made failure CERTAIN for any key
  # that both needed a repair and reported missing candidates — silently, as a content verdict.
  run_phase <- function(t, phase) {
    repaired <- FALSE
    invoke <- function(phase, messages) {
      started <- Sys.time(); result <- tryCatch(call_fn(messages), error = function(e) e)
      call <- list(phase = phase, started_at = format(started, "%Y-%m-%d %H:%M:%S"),
        worker_pid = Sys.getpid(), elapsed_s = as.numeric(difftime(Sys.time(), started, units = "secs")))
      if (inherits(result, "error")) {
        call$status <- "request_failed"; call$error <- conditionMessage(result); call$raw <- NA_character_
        calls[[length(calls) + 1L]] <<- call
        return(list(status = "request_failed", error = call$error, candidate_hash = t$candidate_hash))
      }
      call$raw <- as.character(result); call$error <- NA_character_; call$status <- "response_received"
      value <- tryCatch(validate_fn(call$raw, t), error = function(e) e)
      if (inherits(value, "error")) { call$status <- "invalid_schema"; call$error <- conditionMessage(value) }
      else call$status <- "validated"
      calls[[length(calls) + 1L]] <<- call
      if (inherits(value, "error") && !repaired) {
        repaired <<- TRUE
        repair <- c(messages, list(list(role = "assistant", content = call$raw), list(role = "user",
          content = paste0("Validation failed: ", conditionMessage(value),
            ". Return one corrected JSON object using only supplied candidates and evidence."))))
        return(invoke(paste0(phase, "_repair"), repair))
      }
      if (inherits(value, "error")) return(list(status = "validation_failed",
        error = conditionMessage(value), candidate_hash = t$candidate_hash))
      list(status = "ok", value = value, candidate_hash = t$candidate_hash)
    }
    invoke(phase, t$messages)
  }
  standard <- run_phase(task, "initial")
  final <- standard
  # Expansion is an OPTIONAL widening, attempted only because the model named missing
  # candidates. A failure there must not discard an already-validated standard result:
  # the fallback is a good mapping over a narrower candidate set, not a guess.
  if (identical(standard$status, "ok") && length(standard$value$missing_candidate_terms) &&
      !is.null(expanded_task)) {
    expanded <- run_phase(expanded_task, "expanded")
    if (identical(expanded$status, "ok")) final <- expanded
  }
  list(mapping_key = task$mapping_key, calls = calls, final = final)
}
