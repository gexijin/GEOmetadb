#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(parallel))
source("harmonization/common.R")
source("harmonization/ontology.R")
source("harmonization/retrieval.R")
source("harmonization/selector.R")

selector_worker <- function(task_pair)
  run_selector_task(task_pair$standard, task_pair$expanded)

runner_arg_value <- function(args, name, default = NULL) {
  exact <- which(args == name)
  if (length(exact)) {
    i <- exact[[1]]
    if (i == length(args)) stop(name, " requires a value", call. = FALSE)
    return(args[[i + 1L]])
  }
  prefix <- paste0(name, "=")
  inline <- args[startsWith(args, prefix)]
  if (length(inline)) return(sub(prefix, "", inline[[1]], fixed = TRUE))
  default
}

parse_runner_options <- function(args = commandArgs(trailingOnly = TRUE)) {
  smoke_arg <- args[grepl("^--smoke(?:=|$)", args, perl = TRUE)]
  smoke <- length(smoke_arg) > 0L
  smoke_n <- if (smoke && grepl("=", smoke_arg[[1]], fixed = TRUE))
    as.integer(sub(".*=", "", smoke_arg[[1]])) else 50L
  workers <- as.integer(runner_arg_value(
    args, "--workers", Sys.getenv("HARMONIZATION_WORKERS", "8")))
  max_keys_raw <- runner_arg_value(args, "--max-keys", NULL)
  max_keys <- if (is.null(max_keys_raw)) NULL else as.integer(max_keys_raw)
  input <- runner_arg_value(args, "--input", NULL)
  if (smoke && !is.null(input))
    stop("--smoke and --input are mutually exclusive", call. = FALSE)
  if (is.na(workers) || workers < 1L) stop("--workers must be positive", call. = FALSE)
  if (!is.null(max_keys) && (is.na(max_keys) || max_keys < 0L))
    stop("--max-keys must be non-negative", call. = FALSE)
  if (smoke && (is.na(smoke_n) || smoke_n < 1L))
    stop("--smoke must be positive", call. = FALSE)
  list(
    smoke = smoke, smoke_n = smoke_n, workers = workers,
    max_keys = max_keys, input = input,
    retry_csv = runner_arg_value(args, "--retry-csv",
      file.path(HARMONIZATION_RESULTS, "disease_retry.csv")),
    retry_txt = runner_arg_value(args, "--retry-list",
      file.path(HARMONIZATION_RESULTS, "disease_retry.txt")),
    report = runner_arg_value(args, "--report",
      file.path(HARMONIZATION_RESULTS, "runner_report.json")),
    mode = runner_arg_value(args, "--mode", if (smoke)
      paste0("smoke_", smoke_n) else Sys.getenv("HARMONIZATION_RUN_MODE", "full")))
}

full_gate_enabled <- function()
  tolower(Sys.getenv("DISEASE_HARMONIZATION_ENABLE_FULL", "")) %in%
    c("yes", "true", "1")

validate_full_gate <- function(options) {
  if (!isTRUE(options$smoke) && !full_gate_enabled())
    stop("full run is safety-gated; set DISEASE_HARMONIZATION_ENABLE_FULL=yes",
         call. = FALSE)
  invisible(TRUE)
}

selector_population <- function(con) {
  dbGetQuery(con, "SELECT c.mapping_key
    FROM candidate c JOIN ontology_concept o USING(concept_id)
    WHERE c.ontology_bundle_ver=? AND c.retrieval_ver=? AND o.active=1
    GROUP BY c.mapping_key
    HAVING SUM(CASE WHEN c.expanded=0 THEN 1 ELSE 0 END)>0
       AND SUM(CASE WHEN c.expanded=1 THEN 1 ELSE 0 END)>0
    ORDER BY c.mapping_key",
    params = list(MONDO_BUNDLE_VER, RETRIEVAL_VER))$mapping_key
}

read_requested_keys <- function(con, options) {
  population <- selector_population(con)
  if (isTRUE(options$smoke)) {
    path <- file.path(HARMONIZATION_RESULTS, "smoke_50_keys.txt")
    if (!file.exists(path)) stop("generate smoke keys first: ", path, call. = FALSE)
    keys <- head(readLines(path, warn = FALSE), options$smoke_n)
  } else if (!is.null(options$input)) {
    if (!file.exists(options$input)) stop("input list does not exist: ", options$input,
                                          call. = FALSE)
    keys <- readLines(options$input, warn = FALSE, encoding = "UTF-8")
  } else {
    keys <- population
  }
  keys <- unique(trimws(keys[nzchar(trimws(keys))]))
  if (!is.null(options$max_keys)) keys <- head(keys, options$max_keys)
  invalid <- setdiff(keys, population)
  if (length(invalid)) stop("input contains inactive or non-candidate mapping keys: ",
    paste(head(invalid, 10L), collapse = ", "), call. = FALSE)
  keys
}

mapping_is_current <- function(row, task, expanded_task = NULL) {
  if (!nrow(row) || !row$status[[1]] %in% terminal_mapping_statuses) return(FALSE)
  same <- function(column, expected)
    !is.na(row[[column]][[1]]) && identical(as.character(row[[column]][[1]]),
                                             as.character(expected))
  candidate_hashes <- c(task$candidate_hash,
    if (!is.null(expanded_task)) expanded_task$candidate_hash else character())
  same("model", SELECTOR_MODEL) && same("reasoning_effort", SELECTOR_EFFORT) &&
    same("term_input_hash", task$term$input_hash) &&
    as.character(row$candidate_hash[[1]]) %in% candidate_hashes &&
    same("disease_schema_ver", DISEASE_SCHEMA_VER) &&
    same("ontology_bundle_ver", MONDO_BUNDLE_VER) &&
    same("retrieval_ver", RETRIEVAL_VER) &&
    same("selector_prompt_ver", SELECTOR_PROMPT_VER)
}

make_task_loader <- function(con, keys) {
  existing <- dbGetQuery(con, "SELECT mapping_key,status,model,reasoning_effort,
    term_input_hash,candidate_hash,disease_schema_ver,ontology_bundle_ver,
    retrieval_ver,selector_prompt_ver FROM disease_mapping")
  by_key <- split(seq_len(nrow(existing)), existing$mapping_key)
  state <- new.env(parent = emptyenv())
  state$i <- 0L
  state$skipped <- 0L
  state$constructed <- 0L
  next_task <- function() {
    repeat {
      state$i <- state$i + 1L
      if (state$i > length(keys)) return(NULL)
      key <- keys[[state$i]]
      standard <- selector_task(con, key, FALSE)
      expanded <- selector_task(con, key, TRUE)
      idx <- by_key[[key]]
      row <- if (is.null(idx)) existing[FALSE, , drop = FALSE] else
        existing[idx[[1]], , drop = FALSE]
      if (mapping_is_current(row, standard, expanded)) {
        state$skipped <- state$skipped + 1L
        next
      }
      state$constructed <- state$constructed + 1L
      return(list(tag = key, payload = list(standard = standard, expanded = expanded)))
    }
  }
  list(next_task = next_task, state = state)
}

start_attempt <- function(con, task, run_id) {
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  dbWithTransaction(con, {
    dbExecute(con, "UPDATE selector_attempt SET status='stale',finished_at=?,
       error=COALESCE(error,'superseded by a later attempt')
       WHERE mapping_key=? AND status='in_progress' AND model=? AND reasoning_effort=?
       AND disease_schema_ver=? AND ontology_bundle_ver=? AND retrieval_ver=?
       AND selector_prompt_ver=?", params = list(now, task$mapping_key, SELECTOR_MODEL,
       SELECTOR_EFFORT, DISEASE_SCHEMA_VER, MONDO_BUNDLE_VER, RETRIEVAL_VER,
       SELECTOR_PROMPT_VER))
    dbExecute(con, "INSERT INTO selector_attempt
      (mapping_key,run_id,phase,model,reasoning_effort,disease_schema_ver,
       ontology_bundle_ver,retrieval_ver,selector_prompt_ver,term_input_hash,
       candidate_hash,started_at,status) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
      params = list(task$mapping_key, run_id, "initial", SELECTOR_MODEL, SELECTOR_EFFORT,
      DISEASE_SCHEMA_VER, MONDO_BUNDLE_VER, RETRIEVAL_VER, SELECTOR_PROMPT_VER,
      task$term$input_hash, task$candidate_hash, now, "in_progress"))
    dbGetQuery(con, "SELECT last_insert_rowid() id")$id[[1]]
  })
}

record_worker_error <- function(con, task_pair, run_id, attempt_id, error) {
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  dbExecute(con, "UPDATE selector_attempt SET finished_at=?,status='worker_error',error=?
    WHERE attempt_id=?", params = list(now, as.character(error), attempt_id))
  tr <- task_pair$standard$term
  store_mapping(con, tr, "worker_error", NA, error = as.character(error),
    indexable = FALSE, candidate_hash_value = task_pair$standard$candidate_hash,
    model = SELECTOR_MODEL, effort = SELECTOR_EFFORT, run_id = run_id)
  invisible("worker_error")
}

record_result <- function(con, result, task_pair, run_id, initial_attempt_id) {
  if (!is.list(result) || is.null(result$final) || is.null(result$calls))
    return(record_worker_error(con, task_pair, run_id, initial_attempt_id,
                               "worker returned a malformed result"))
  calls <- result$calls
  if (length(calls)) {
    first <- calls[[1]]
    dbExecute(con, "UPDATE selector_attempt SET worker_pid=?,finished_at=?,elapsed_s=?,
      status=?,error=?,raw_response=? WHERE attempt_id=?", params = list(first$worker_pid,
      format(Sys.time(), "%Y-%m-%d %H:%M:%S"), first$elapsed_s, first$status,
      first$error, first$raw, initial_attempt_id))
    if (length(calls) > 1L) for (call in calls[-1])
      dbExecute(con, "INSERT INTO selector_attempt
      (mapping_key,run_id,phase,model,reasoning_effort,disease_schema_ver,
       ontology_bundle_ver,retrieval_ver,selector_prompt_ver,term_input_hash,
       candidate_hash,worker_pid,started_at,finished_at,elapsed_s,status,error,raw_response)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", params = list(result$mapping_key,
      run_id, call$phase, SELECTOR_MODEL, SELECTOR_EFFORT, DISEASE_SCHEMA_VER,
      MONDO_BUNDLE_VER, RETRIEVAL_VER, SELECTOR_PROMPT_VER,
      task_pair$standard$term$input_hash,
      if (grepl("^expanded", call$phase)) task_pair$expanded$candidate_hash else
        task_pair$standard$candidate_hash,
      call$worker_pid, call$started_at, format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
      call$elapsed_s, call$status, call$error, call$raw))
  } else {
    return(record_worker_error(con, task_pair, run_id, initial_attempt_id,
                               "worker returned no call records"))
  }
  final <- result$final
  tr <- task_pair$standard$term
  if (!identical(final$status, "ok")) {
    store_mapping(con, tr, final$status, NA, error = final$error, indexable = FALSE,
      candidate_hash_value = final$candidate_hash %||% task_pair$standard$candidate_hash,
      model = SELECTOR_MODEL, effort = SELECTOR_EFFORT, run_id = run_id)
    return(invisible(final$status))
  }
  value <- final$value
  status <- mapping_status_for_result(value)
  store_mapping(con, tr, status, value$outcome, value$selected, value$operator,
    value$confidence, value$alternatives, value$missing_candidate_terms,
    indexable = FALSE, candidate_hash_value = final$candidate_hash,
    model = SELECTOR_MODEL, effort = SELECTOR_EFFORT, run_id = run_id,
    assertion_role = value$assertion_role,
    qualifier_coverage = value$qualifier_coverage,
    exactness_check = value$exactness_check,
    relation_summary = value$relation_summary)
  invisible(status)
}

write_retry_files <- function(con, requested,
                              retry_csv = file.path(HARMONIZATION_RESULTS,
                                                    "disease_retry.csv"),
                              retry_txt = file.path(HARMONIZATION_RESULTS,
                                                    "disease_retry.txt")) {
  mappings <- dbGetQuery(con, "SELECT mapping_key,status,error FROM disease_mapping")
  rows <- data.frame(mapping_key = requested, stringsAsFactors = FALSE)
  idx <- match(rows$mapping_key, mappings$mapping_key)
  rows$status <- mappings$status[idx]
  rows$error <- mappings$error[idx]
  rows$status[is.na(rows$status)] <- "missing"
  retry <- rows[!rows$status %in% terminal_mapping_statuses, , drop = FALSE]
  atomic_write_csv(retry, retry_csv)
  atomic_write_lines(retry$mapping_key, retry_txt)
  retry
}

# A low-level PSOCK queue is used instead of parLapplyLB so only dispatched work
# has an in-progress row and each result is handled as soon as a worker returns.
run_dynamic_psock_queue <- function(next_item, worker_fun, on_dispatch, on_result,
                                    on_worker_error, workers, worker_init = NULL,
                                    after_result = NULL, first_item = NULL) {
  workers <- as.integer(workers)
  pool <- makePSOCKcluster(workers)
  on.exit(try(stopCluster(pool), silent = TRUE), add = TRUE)
  if (!is.null(worker_init)) clusterCall(pool, worker_init)
  active <- list()
  completed <- 0L
  buffer <- first_item
  get_next <- function() {
    if (!is.null(buffer)) {
      z <- buffer
      buffer <<- NULL
      z
    } else next_item()
  }
  dispatch <- function(node) {
    item <- get_next()
    if (is.null(item)) return(FALSE)
    token <- on_dispatch(item)
    parallel:::sendCall(pool[[node]], worker_fun, list(item$payload), tag = item$tag)
    active[[as.character(item$tag)]] <<- list(item = item, token = token, node = node)
    TRUE
  }
  for (node in seq_len(workers)) dispatch(node)
  while (length(active)) {
    answer <- parallel:::recvOneResult(pool)
    tag <- as.character(answer$tag)
    entry <- active[[tag]]
    if (is.null(entry)) stop("received an unknown PSOCK task tag: ", tag,
                             call. = FALSE)
    active[[tag]] <- NULL
    if (inherits(answer$value, "try-error") ||
        inherits(answer$value, "snow-try-error"))
      on_worker_error(answer$value, entry$item, entry$token)
    else
      on_result(answer$value, entry$item, entry$token)
    completed <- completed + 1L
    if (!is.null(after_result)) after_result(completed, length(active))
    dispatch(answer$node)
  }
  stopCluster(pool)
  pool <- NULL
  list(completed = completed)
}

runner_report <- function(con, run_id, requested, options, retry, status, error = NULL) {
  mappings <- dbGetQuery(con, "SELECT mapping_key,status FROM disease_mapping")
  selected <- mappings[match(requested, mappings$mapping_key), , drop = FALSE]
  selected$status[is.na(selected$status)] <- "missing"
  attempts <- dbGetQuery(con, "SELECT phase,status,elapsed_s FROM selector_attempt
    WHERE run_id=? ORDER BY attempt_id", params = list(run_id))
  lat <- attempts$elapsed_s[is.finite(attempts$elapsed_s)]
  list(
    run_id = run_id, mode = options$mode, status = status,
    error = error, workers = options$workers,
    cache_shards = as.integer(Sys.getenv("HARMONIZATION_CACHE_SHARDS")),
    input = options$input, max_keys = options$max_keys,
    requested_keys = length(requested),
    requested_keys_sha256 = sha256_text(paste0(requested, "\n")),
    durable_outcomes = sum(selected$status != "missing"),
    outcome_counts = as.list(table(selected$status)),
    selector_calls = nrow(attempts),
    attempt_status_counts = as.list(table(attempts$status)),
    repairs = sum(grepl("_repair$", attempts$phase)),
    expanded_calls = sum(grepl("^expanded", attempts$phase)),
    unfinished_attempts = sum(attempts$status == "in_progress"),
    retry_keys = nrow(retry), retry_csv = options$retry_csv,
    retry_list = options$retry_txt,
    latency_seconds = if (length(lat)) list(median = unname(median(lat)),
      p95 = unname(quantile(lat, .95)), max = max(lat)) else list())
}

main <- function(args = commandArgs(trailingOnly = TRUE)) {
  options <- parse_runner_options(args)
  validate_full_gate(options)
  run_id <- Sys.getenv("GEOMINE_RUN_ID", sprintf("disease-%s-pid%d",
    format(Sys.time(), "%Y%m%dT%H%M%S"), Sys.getpid()))
  shards <- max(12L, as.integer(ceiling(options$workers * 0.4)))
  Sys.setenv(GEOMINE_RUN_ID = run_id, GEOMINE_STAGE = "disease_harmonization",
             HARMONIZATION_CACHE_SHARDS = as.character(shards))
  lock <- acquire_harmonization_lock()
  on.exit(filelock::unlock(lock), add = TRUE)
  con <- open_harmonization_store()
  on.exit(dbDisconnect(con), add = TRUE)
  init_harmonization_store(con)
  requested <- read_requested_keys(con, options)
  dbExecute(con, "INSERT OR REPLACE INTO harmonization_run
    (run_id,started_at,mode,model,reasoning_effort,disease_schema_ver,ontology_bundle_ver,
     retrieval_ver,selector_prompt_ver,term_export_hash,status,error)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,NULL)", params = list(run_id,
    format(Sys.time(), "%Y-%m-%d %H:%M:%S"), options$mode, SELECTOR_MODEL,
    SELECTOR_EFFORT, DISEASE_SCHEMA_VER, MONDO_BUNDLE_VER, RETRIEVAL_VER,
    SELECTOR_PROMPT_VER, if (file.exists(DISEASE_TERMS_JSONL))
      sha256_file(DISEASE_TERMS_JSONL) else NA_character_, "running"))

  loader <- make_task_loader(con, requested)
  run_status <- "running"
  run_error <- NULL
  caught <- NULL
  retry <- data.frame()
  tryCatch({
    first_item <- loader$next_task()
    if (!is.null(first_item)) {
      message("selector preflight: ", first_item$tag)
      first_attempt <- start_attempt(con, first_item$payload$standard, run_id)
      first_result <- tryCatch(selector_worker(first_item$payload), error = function(e) e)
      if (inherits(first_result, "error")) {
        record_worker_error(con, first_item$payload, run_id, first_attempt,
                            conditionMessage(first_result))
        stop("selector preflight worker failed: ", conditionMessage(first_result),
             call. = FALSE)
      }
      record_result(con, first_result, first_item$payload, run_id, first_attempt)
      if (identical(first_result$final$status, "request_failed"))
        stop("selector preflight request failed; bulk phase not started: ",
             first_result$final$error, call. = FALSE)

      second_item <- loader$next_task()
      if (!is.null(second_item)) {
        worker_init <- function() {
          source("R/chat_azure.R")
          source("harmonization/common.R")
          source("harmonization/retrieval.R")
          source("harmonization/selector.R")
          NULL
        }
        run_dynamic_psock_queue(
          loader$next_task, selector_worker,
          on_dispatch = function(item)
            start_attempt(con, item$payload$standard, run_id),
          on_result = function(value, item, token)
            record_result(con, value, item$payload, run_id, token),
          on_worker_error = function(value, item, token)
            record_worker_error(con, item$payload, run_id, token, as.character(value)),
          workers = min(options$workers, length(requested)),
          worker_init = worker_init, first_item = second_item,
          after_result = function(completed, active) {
            if (completed %% 100L == 0L) {
              write_retry_files(con, requested, options$retry_csv, options$retry_txt)
              message("selector completions: ", completed + 1L,
                      "; active: ", active)
            }
          })
      }
    }
    retry <- write_retry_files(con, requested, options$retry_csv, options$retry_txt)
    run_status <- if (nrow(retry)) "completed_with_retry" else "completed"
  }, interrupt = function(e) {
    caught <<- e
    run_status <<- "interrupted"
    run_error <<- "interrupted"
  }, error = function(e) {
    caught <<- e
    run_status <<- "failed"
    run_error <<- conditionMessage(e)
  })
  if (!run_status %in% c("completed", "completed_with_retry"))
    retry <- tryCatch(write_retry_files(con, requested, options$retry_csv,
                                        options$retry_txt), error = function(e) data.frame())
  dbExecute(con, "UPDATE harmonization_run SET finished_at=?,status=?,error=? WHERE run_id=?",
    params = list(format(Sys.time(), "%Y-%m-%d %H:%M:%S"), run_status,
                  run_error %||% NA_character_, run_id))
  report <- runner_report(con, run_id, requested, options, retry, run_status, run_error)
  atomic_write_lines(canonical_json(report), options$report)
  if (!is.null(caught)) stop(run_error %||% "harmonization run failed", call. = FALSE)
  message("selector outcomes: ", paste(names(report$outcome_counts),
    unlist(report$outcome_counts), sep = "=", collapse = ", "))
  invisible(report)
}

if (sys.nframe() == 0L && !interactive()) main()
