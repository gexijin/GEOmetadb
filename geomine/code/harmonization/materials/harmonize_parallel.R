#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/core/parallel_runner.R")
source("harmonization/core/selector_runtime.R")
source("harmonization/materials/selector.R")
source("harmonization/materials/prepare_population.R")

parse_material_runner_options <- function(args = commandArgs(trailingOnly = TRUE)) {
  out <- list(profile = "material_uberon", type = "biofluid", smoke = NULL,
    workers = as.integer(Sys.getenv("MATERIAL_HARMONIZATION_WORKERS", "8")),
    input = NULL, full = FALSE)
  for (a in args) {
    if (grepl("^--profile=", a)) out$profile <- sub("^--profile=", "", a)
    else if (grepl("^--type=", a)) out$type <- sub("^--type=", "", a)
    else if (grepl("^--smoke=", a)) out$smoke <- as.integer(sub("^--smoke=", "", a))
    else if (grepl("^--workers=", a)) out$workers <- as.integer(sub("^--workers=", "", a))
    else if (grepl("^--input=", a)) out$input <- sub("^--input=", "", a)
    else if (a == "--full") out$full <- TRUE
    else stop("unknown option: ", a, call. = FALSE)
  }
  out
}

validate_material_paid_gate <- function(options) {
  if (!identical(Sys.getenv("MATERIAL_HARMONIZATION_ENABLE_PAID"), "yes"))
    stop("material selector is safety-gated; set MATERIAL_HARMONIZATION_ENABLE_PAID=yes", call. = FALSE)
  if (!is.null(options$smoke) && !is.null(options$input))
    stop("--smoke cannot be combined with --input; smoke uses only the frozen smoke-key file",
         call. = FALSE)
  if (!is.null(options$smoke) && isTRUE(options$full))
    stop("--smoke cannot be combined with --full", call. = FALSE)
  if (!is.null(options$smoke) && (is.na(options$smoke) || options$smoke < 1L ||
                                 options$smoke > 50L))
    stop("--smoke must be an integer from 1 through 50", call. = FALSE)
  if (is.null(options$smoke) && !identical(Sys.getenv("MATERIAL_HARMONIZATION_ENABLE_FULL"), "yes"))
    stop("full material sweep is safety-gated; set MATERIAL_HARMONIZATION_ENABLE_FULL=yes", call. = FALSE)
  TRUE
}

material_mapping_is_current <- function(row, task) {
  if (!nrow(row) || !row$status[[1]] %in% MATERIAL_TERMINAL_STATUSES) return(FALSE)
  manifest <- material_bundle_manifest(task$term$resolver_profile)
  current <- identical(row$material_schema_ver[[1]], MATERIAL_SCHEMA_VER) &&
    identical(row$normalization_ver[[1]], MATERIAL_NORMALIZATION_VER) &&
    identical(row$routing_ver[[1]], MATERIAL_ROUTING_VER) &&
    identical(row$bundle_manifest_hash[[1]], manifest$hash) &&
    identical(row$retrieval_ver[[1]], MATERIAL_RETRIEVAL_VER) &&
    identical(row$selector_prompt_ver[[1]], MATERIAL_SELECTOR_PROMPT_VER) &&
    identical(row$term_input_hash[[1]], task$term$input_hash) &&
    identical(row$candidate_hash[[1]], task$candidate_hash)
  if (!current) return(FALSE)
  if (row$status[[1]] %in% c("proposed", "rejected_narrower", "ambiguous", "none"))
    identical(row$model[[1]], MATERIAL_SELECTOR_MODEL) &&
      identical(row$reasoning_effort[[1]], MATERIAL_SELECTOR_EFFORT)
  else TRUE
}

material_deterministic_mapping_is_current <- function(row, term) {
  if (!nrow(row) || !row$status[[1]] %in% c("accepted_exact", "no_candidate")) return(FALSE)
  manifest <- material_bundle_manifest(term$resolver_profile)
  provenance_current <- identical(row$material_schema_ver[[1]], MATERIAL_SCHEMA_VER) &&
    identical(row$normalization_ver[[1]], MATERIAL_NORMALIZATION_VER) &&
    identical(row$routing_ver[[1]], MATERIAL_ROUTING_VER) &&
    identical(row$bundle_manifest_hash[[1]], manifest$hash) &&
    identical(row$retrieval_ver[[1]], MATERIAL_RETRIEVAL_VER) &&
    identical(row$term_input_hash[[1]], term$input_hash)
  if (!provenance_current) return(FALSE)
  if (identical(row$status[[1]], "accepted_exact"))
    startsWith(row$candidate_hash[[1]], "exact:")
  else identical(row$candidate_hash[[1]], "no_candidate")
}

start_material_attempt <- function(con, task, run_id) {
  now <- mh_now(); manifest <- material_bundle_manifest(task$term$resolver_profile)
  dbWithTransaction(con, {
    dbExecute(con, "UPDATE selector_attempt SET status='stale',finished_at=?,
      error=COALESCE(error,'superseded by a later attempt')
      WHERE mapping_key=? AND status='in_progress' AND model=? AND reasoning_effort=?
        AND material_schema_ver=? AND normalization_ver=? AND routing_ver=?
        AND bundle_manifest_hash=? AND retrieval_ver=? AND selector_prompt_ver=?
        AND term_input_hash=? AND candidate_hash=?", params = list(now, task$mapping_key,
      MATERIAL_SELECTOR_MODEL, MATERIAL_SELECTOR_EFFORT, MATERIAL_SCHEMA_VER,
      MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, manifest$hash,
      MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER, task$term$input_hash,
      task$candidate_hash))
    dbExecute(con, "INSERT INTO selector_attempt
      (mapping_key,query_key,run_id,phase,model,reasoning_effort,material_schema_ver,
       normalization_ver,routing_ver,bundle_manifest_hash,retrieval_ver,
       selector_prompt_ver,term_input_hash,candidate_hash,started_at,status)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'in_progress')", params = list(task$mapping_key,
      task$query_key, run_id, "initial", MATERIAL_SELECTOR_MODEL, MATERIAL_SELECTOR_EFFORT,
      MATERIAL_SCHEMA_VER, MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, manifest$hash,
      MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER, task$term$input_hash,
      task$candidate_hash, now))
    dbGetQuery(con, "SELECT last_insert_rowid() id")$id[[1]]
  })
}

store_material_selector_mapping <- function(con, task, result, run_id) {
  value <- result$value; status <- switch(value$outcome, exact = "proposed",
    target_broader = "proposed", target_narrower = "rejected_narrower",
    composite = "proposed", ambiguous = "ambiguous", none = "none")
  manifest <- material_bundle_manifest(task$term$resolver_profile)
  dbWithTransaction(con, {
    dbExecute(con, "INSERT INTO material_mapping
      (mapping_key,status,outcome,operator,confidence,represented_role,selected_json,
       alternatives_json,missing_candidate_terms_json,qualifier_coverage_json,
       exactness_check,relation_summary,indexable,error,model,reasoning_effort,
       material_schema_ver,normalization_ver,routing_ver,bundle_manifest_hash,retrieval_ver,
       selector_prompt_ver,term_input_hash,candidate_hash,run_id,mapped_at)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0,NULL,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(mapping_key) DO UPDATE SET status=excluded.status,outcome=excluded.outcome,
       operator=excluded.operator,confidence=excluded.confidence,
       represented_role=excluded.represented_role,selected_json=excluded.selected_json,
       alternatives_json=excluded.alternatives_json,
       missing_candidate_terms_json=excluded.missing_candidate_terms_json,
       qualifier_coverage_json=excluded.qualifier_coverage_json,
       exactness_check=excluded.exactness_check,relation_summary=excluded.relation_summary,
       indexable=0,error=NULL,model=excluded.model,reasoning_effort=excluded.reasoning_effort,
       material_schema_ver=excluded.material_schema_ver,
       normalization_ver=excluded.normalization_ver,routing_ver=excluded.routing_ver,
       bundle_manifest_hash=excluded.bundle_manifest_hash,
       retrieval_ver=excluded.retrieval_ver,selector_prompt_ver=excluded.selector_prompt_ver,
       term_input_hash=excluded.term_input_hash,candidate_hash=excluded.candidate_hash,
       run_id=excluded.run_id,mapped_at=excluded.mapped_at",
      params = list(task$mapping_key, status, value$outcome, value$operator %||% NA_character_,
        value$confidence, value$represented_role, mh_canonical_json(value$selected),
        mh_canonical_json(value$alternatives), mh_canonical_json(value$missing_candidate_terms),
        mh_canonical_json(value$qualifier_coverage), value$exactness_check, value$relation_summary,
        MATERIAL_SELECTOR_MODEL, MATERIAL_SELECTOR_EFFORT, MATERIAL_SCHEMA_VER,
        MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, manifest$hash,
        MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER, task$term$input_hash,
        result$candidate_hash, run_id, mh_now()))
    dbExecute(con, "DELETE FROM mapping_component WHERE mapping_key=?", params = list(task$mapping_key))
    bundle <- dbGetQuery(con, "SELECT bundle_ver FROM retrieval_query WHERE query_key=?",
      params = list(task$query_key))$bundle_ver[[1]]
    if (length(value$selected)) for (i in seq_along(value$selected)) dbExecute(con,
      "INSERT INTO mapping_component VALUES (?,?,?,?,?,0)", params = list(task$mapping_key,
        i, bundle, value$selected[[i]]$id, value$selected[[i]]$relation))
  })
  status
}

material_selector_call <- function(messages) {
  if (!exists("chat_azure", mode = "function")) source("R/chat_azure.R")
  Sys.setenv(GEOMINE_STAGE = "material_harmonization")
  chat_azure(messages, model = MATERIAL_SELECTOR_MODEL, reasoning_effort = MATERIAL_SELECTOR_EFFORT,
    max_tokens = 1800L, timeout = 60, max_tries = 3L, max_backoff = 8)
}

record_material_result <- function(con, result, pair, run_id, attempt_id) {
  calls <- result$calls %||% list()
  if (!length(calls)) {
    dbExecute(con, "UPDATE selector_attempt SET status='worker_error',finished_at=?,error=?
      WHERE attempt_id=?", params = list(mh_now(), "worker returned no calls", attempt_id))
    store_material_terminal(con, pair$standard$term, "worker_error", "worker returned no calls",
      candidate_hash = pair$standard$candidate_hash)
    return("worker_error")
  }
  first <- calls[[1]]
  dbExecute(con, "UPDATE selector_attempt SET worker_pid=?,finished_at=?,elapsed_s=?,
    status=?,error=?,raw_response=? WHERE attempt_id=?", params = list(first$worker_pid,
    mh_now(), first$elapsed_s, first$status, first$error, first$raw, attempt_id))
  manifest <- material_bundle_manifest(pair$standard$term$resolver_profile)
  if (length(calls) > 1L) for (call in calls[-1L]) dbExecute(con,
    "INSERT INTO selector_attempt
     (mapping_key,query_key,run_id,phase,model,reasoning_effort,material_schema_ver,
      normalization_ver,routing_ver,bundle_manifest_hash,retrieval_ver,selector_prompt_ver,
      term_input_hash,candidate_hash,worker_pid,started_at,finished_at,elapsed_s,status,error,raw_response)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", params = list(
      pair$standard$mapping_key, pair$standard$query_key, run_id, call$phase,
      MATERIAL_SELECTOR_MODEL, MATERIAL_SELECTOR_EFFORT, MATERIAL_SCHEMA_VER,
      MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, manifest$hash,
      MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER, pair$standard$term$input_hash,
      if (grepl("^expanded", call$phase) && !is.null(pair$expanded)) pair$expanded$candidate_hash
      else pair$standard$candidate_hash, call$worker_pid, call$started_at, mh_now(),
      call$elapsed_s, call$status, call$error, call$raw))
  if (!identical(result$final$status, "ok")) {
    # A validation_failed final is a schema-valid response the rule guards refused even
    # after its per-phase repair — a conservative refusal (invariant 1), not a transient
    # fault. Terminalize it as `unresolvable`: retrying spends two more calls to reach the
    # identical verdict, and because validation_failed is not terminal it otherwise blocks
    # the canary and promotion forever. It stays provenance-keyed and non-indexable, so a
    # selector-prompt/retrieval/ontology bump re-attempts it. request_failed / worker_error
    # are transport faults and remain retriable.
    status <- if (identical(result$final$status, "validation_failed")) "unresolvable"
      else result$final$status
    store_material_terminal(con, pair$standard$term, status,
      result$final$error, candidate_hash = result$final$candidate_hash %||% pair$standard$candidate_hash)
    return(status)
  }
  final_task <- if (!is.null(pair$expanded) &&
    identical(result$final$candidate_hash, pair$expanded$candidate_hash)) pair$expanded else pair$standard
  store_material_selector_mapping(con, final_task, result$final, run_id)
}

write_material_retry_files <- function(con, requested,
  csv_path = file.path(MATERIAL_HARMONIZATION_RESULTS, "material_retry.csv"),
  txt_path = file.path(MATERIAL_HARMONIZATION_RESULTS, "material_retry.txt")) {
  mappings <- dbGetQuery(con, "SELECT mapping_key,status,error FROM material_mapping")
  out <- data.frame(mapping_key = requested, stringsAsFactors = FALSE)
  idx <- match(out$mapping_key, mappings$mapping_key)
  out$status <- mappings$status[idx]; out$error <- mappings$error[idx]
  out$status[is.na(out$status)] <- "missing"
  retry <- out[!out$status %in% MATERIAL_TERMINAL_STATUSES, , drop = FALSE]
  mh_atomic_write_csv(retry, csv_path); mh_atomic_write_lines(retry$mapping_key, txt_path)
  retry
}

material_run_completion_status <- function(retry_count) {
  retry_count <- as.integer(retry_count)
  if (length(retry_count) != 1L || is.na(retry_count) || retry_count < 0L)
    stop("retry_count must be one nonnegative integer", call. = FALSE)
  if (retry_count) "completed_with_retries" else "completed"
}

run_material_selector <- function(options = parse_material_runner_options()) {
  validate_material_paid_gate(options)
  if (is.na(options$workers) || options$workers < 1L)
    stop("--workers must be a positive integer", call. = FALSE)
  lock <- acquire_material_lock(); on.exit(filelock::unlock(lock), add = TRUE)
  con <- open_material_store(); on.exit(dbDisconnect(con), add = TRUE); init_material_store(con)
  run_id <- Sys.getenv("GEOMINE_RUN_ID", unset = "")
  if (!nzchar(run_id)) stop("GEOMINE_RUN_ID is required", call. = FALSE)
  terms <- dbGetQuery(con, "SELECT mapping_key FROM material_term
    WHERE active=1 AND resolver_profile=? AND material_type=? ORDER BY mapping_key",
    params = list(options$profile, options$type))$mapping_key
  if (!is.null(options$input)) {
    if (!file.exists(options$input)) stop("missing material input list: ", options$input, call. = FALSE)
    terms <- intersect(readLines(options$input, warn = FALSE), terms)
  } else if (!is.null(options$smoke)) {
    smoke_path <- file.path(MATERIAL_HARMONIZATION_RESULTS, "smoke_50_keys.txt")
    if (!file.exists(smoke_path)) stop("missing generated smoke list: ", smoke_path, call. = FALSE)
    terms <- intersect(readLines(smoke_path, warn = FALSE), terms)
  }
  if (!is.null(options$smoke)) terms <- head(terms, options$smoke)
  requested <- terms
  tasks <- list()
  for (key in terms) {
    term <- as.list(dbGetQuery(con, "SELECT * FROM material_term WHERE mapping_key=? AND active=1",
      params = list(key))[1, , drop = FALSE])
    mapping <- dbGetQuery(con, "SELECT * FROM material_mapping WHERE mapping_key=?",
      params = list(key))
    if (material_deterministic_mapping_is_current(mapping, term)) next
    pair <- list(standard = material_selector_task(con, key, FALSE),
      expanded = tryCatch(material_selector_task(con, key, TRUE), error = function(e) NULL))
    if (material_mapping_is_current(mapping, pair$standard) ||
        (!is.null(pair$expanded) && material_mapping_is_current(mapping, pair$expanded))) next
    tasks[[length(tasks) + 1L]] <- pair
  }
  if (!length(tasks)) return(invisible(list(completed = 0L)))
  # Fail fast before dispatch. This is deliberately a full real request.
  first <- tasks[[1]]
  if (dbGetQuery(con, "SELECT COUNT(*) n FROM harmonization_run WHERE run_id=?",
                 params = list(run_id))$n[[1]] > 0L)
    stop("material run ID already exists: ", run_id, call. = FALSE)
  input_hash <- mh_sha256_text(paste0(vapply(tasks, function(x)
    x$standard$mapping_key, character(1)), "\n"))
  dbExecute(con, "INSERT INTO harmonization_run
    (run_id,profile,mode,started_at,model,reasoning_effort,material_schema_ver,
     normalization_ver,routing_ver,retrieval_ver,selector_prompt_ver,bundle_manifest_hash,
     input_hash,status)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)", params = list(run_id, options$profile,
      if (is.null(options$smoke)) "full" else "smoke", mh_now(), MATERIAL_SELECTOR_MODEL,
      MATERIAL_SELECTOR_EFFORT, MATERIAL_SCHEMA_VER, MATERIAL_NORMALIZATION_VER,
      MATERIAL_ROUTING_VER, MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER,
      material_bundle_manifest(options$profile)$hash, input_hash, "in_progress"))
  first_attempt <- start_material_attempt(con, first$standard, run_id)
  first_result <- mh_run_selector_task(first$standard, validate_material_selector_result,
    material_selector_call, first$expanded)
  record_material_result(con, first_result, first, run_id, first_attempt)
  if (!identical(first_result$final$status, "ok")) {
    dbExecute(con, "UPDATE harmonization_run SET finished_at=?,status='failed',error=? WHERE run_id=?",
      params = list(mh_now(), "fail-fast selector request failed", run_id))
    write_material_retry_files(con, requested)
    stop("fail-fast selector request failed", call. = FALSE)
  }
  remaining <- tasks[-1L]; cursor <- 0L
  next_item <- function() {
    cursor <<- cursor + 1L
    if (cursor > length(remaining)) return(NULL)
    list(tag = remaining[[cursor]]$standard$mapping_key, payload = remaining[[cursor]])
  }
  worker_init <- function() {
    source("harmonization/core/common.R")
    source("harmonization/materials/config.R")
    source("harmonization/core/selector_runtime.R")
    source("harmonization/materials/selector.R")
    source("harmonization/materials/harmonize_parallel.R")
    NULL
  }
  worker_fun <- function(pair) mh_run_selector_task(pair$standard,
    validate_material_selector_result, material_selector_call, pair$expanded)
  result <- if (length(remaining)) run_dynamic_psock_queue(next_item, worker_fun,
    on_dispatch = function(item) start_material_attempt(con, item$payload$standard, run_id),
    on_result = function(value, item, token)
      record_material_result(con, value, item$payload, run_id, token),
    on_worker_error = function(value, item, token) {
      dbExecute(con, "UPDATE selector_attempt SET status='worker_error',finished_at=?,error=?
        WHERE attempt_id=?", params = list(mh_now(), as.character(value), token))
      store_material_terminal(con, item$payload$standard$term, "worker_error", as.character(value),
        candidate_hash = item$payload$standard$candidate_hash)
    }, workers = min(options$workers, length(remaining)), worker_init = worker_init) else
      list(completed = 0L)
  retry <- write_material_retry_files(con, requested)
  run_status <- material_run_completion_status(nrow(retry))
  dbExecute(con, "UPDATE harmonization_run SET finished_at=?,status=? WHERE run_id=?",
    params = list(mh_now(), run_status, run_id))
  invisible(list(completed = result$completed + 1L, retries = nrow(retry)))
}

if (sys.nframe() == 0L) run_material_selector()
