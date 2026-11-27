#!/usr/bin/env Rscript

if (!exists("mh_now", inherits = TRUE)) source("harmonization/core/common.R")

run_dynamic_psock_queue <- function(next_item, worker_fun, on_dispatch, on_result,
                                    on_worker_error, workers, worker_init = NULL,
                                    after_result = NULL, first_item = NULL) {
  workers <- as.integer(workers)
  pool <- parallel::makePSOCKcluster(workers)
  on.exit(try(parallel::stopCluster(pool), silent = TRUE), add = TRUE)
  if (!is.null(worker_init)) parallel::clusterCall(pool, worker_init)
  active <- list(); completed <- 0L; buffer <- first_item
  get_next <- function() if (!is.null(buffer)) { z <- buffer; buffer <<- NULL; z } else next_item()
  dispatch <- function(node) {
    item <- get_next(); if (is.null(item)) return(FALSE)
    token <- on_dispatch(item)
    parallel:::sendCall(pool[[node]], worker_fun, list(item$payload), tag = item$tag)
    active[[as.character(item$tag)]] <<- list(item = item, token = token, node = node)
    TRUE
  }
  for (node in seq_len(workers)) dispatch(node)
  while (length(active)) {
    answer <- parallel:::recvOneResult(pool); tag <- as.character(answer$tag)
    entry <- active[[tag]]
    if (is.null(entry)) stop("received an unknown PSOCK task tag: ", tag, call. = FALSE)
    active[[tag]] <- NULL
    if (inherits(answer$value, "try-error") || inherits(answer$value, "snow-try-error"))
      on_worker_error(answer$value, entry$item, entry$token)
    else on_result(answer$value, entry$item, entry$token)
    completed <- completed + 1L
    if (!is.null(after_result)) after_result(completed, length(active))
    dispatch(answer$node)
  }
  parallel::stopCluster(pool); pool <- NULL
  list(completed = completed)
}

