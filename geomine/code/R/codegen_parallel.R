#!/usr/bin/env Rscript

# Production parallel Stage-2 codegen. Persistent PSOCK workers each own one
# GEOmetadb connection, one SQLite connection, and worker-local Azure quota state.
# Units are load-balanced one at a time so a slow model call occupies one worker
# rather than pinning a static chunk.

suppressPackageStartupMessages(library(parallel))

# Keep task wrappers in the global environment. A closure defined inside main()
# would serialize the full units table into every load-balanced task message.
call_codegen_worker <- function(unit) .codegen_worker_one(unit)
call_codegen_warm_worker <- function(analysis_id) .codegen_warm_one(analysis_id)

atomic_write_codegen_lines <- function(lines, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("codegen-retry-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(lines, tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

atomic_write_codegen_table <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("codegen-report-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.table(x, tmp, sep = "\t", quote = FALSE, row.names = FALSE, na = "")
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

build_codegen_retry_report <- function(con, units, outcomes = NULL) {
  units <- units[!duplicated(units$analysis_id), , drop = FALSE]
  scripts <- dbGetQuery(con, "
    SELECT s.analysis_id,s.status AS script_status,s.error AS script_error,
           s.run_at,r.run_id,r.model,r.effort,r.design_src,r.prompt_hash,r.snapshot
    FROM de_script s JOIN de_codegen_run r ON r.run_id=s.run_id")
  scripts <- scripts[
    scripts$model == STAGE2_MODEL & scripts$effort == STAGE2_EFFORT &
    scripts$design_src == DESIGN_SRC & scripts$prompt_hash == STAGE2_PROMPT_HASH &
    scripts$snapshot == GEOMETADB_SNAPSHOT, , drop = FALSE]
  attempts_all <- dbGetQuery(con, "
    SELECT a.rowid AS attempt_rowid,a.attempt_id,a.analysis_id,a.run_id,
           a.status AS attempt_status,
           a.started_at,a.finished_at,a.elapsed_s,a.error AS attempt_error
    FROM de_codegen_attempt a JOIN de_codegen_run r ON r.run_id=a.run_id
    WHERE r.model=? AND r.effort=? AND r.design_src=? AND r.prompt_hash=?
      AND r.snapshot=?
    ORDER BY a.analysis_id,a.rowid",
    params = list(STAGE2_MODEL, STAGE2_EFFORT, DESIGN_SRC, STAGE2_PROMPT_HASH,
                  GEOMETADB_SNAPSHOT))
  if (nrow(attempts_all)) {
    attempt_counts <- table(attempts_all$analysis_id)
    attempts <- attempts_all[!duplicated(attempts_all$analysis_id, fromLast = TRUE),
                             , drop = FALSE]
    attempts$attempt_count <- as.integer(attempt_counts[attempts$analysis_id])
  } else {
    attempts <- data.frame(
      analysis_id = character(), run_id = character(),
      attempt_status = character(), started_at = character(),
      finished_at = character(), elapsed_s = numeric(),
      attempt_error = character(), attempt_count = integer(),
      stringsAsFactors = FALSE)
  }

  report <- data.frame(
    analysis_id = units$analysis_id,
    gse = units$gse,
    platform = units$platform,
    organism = units$organism,
    status = rep("missing", nrow(units)),
    script_status = rep(NA_character_, nrow(units)),
    latest_attempt_status = rep(NA_character_, nrow(units)),
    attempt_count = integer(nrow(units)),
    run_id = rep(NA_character_, nrow(units)),
    started_at = rep(NA_character_, nrow(units)),
    finished_at = rep(NA_character_, nrow(units)),
    elapsed_s = rep(NA_real_, nrow(units)),
    error = rep(NA_character_, nrow(units)),
    stringsAsFactors = FALSE)

  si <- match(report$analysis_id, scripts$analysis_id)
  has_script <- !is.na(si)
  report$script_status[has_script] <- scripts$script_status[si[has_script]]
  report$status[has_script] <- report$script_status[has_script]
  report$error[has_script] <- scripts$script_error[si[has_script]]
  report$run_id[has_script] <- scripts$run_id[si[has_script]]

  ai <- match(report$analysis_id, attempts$analysis_id)
  has_attempt <- !is.na(ai)
  report$latest_attempt_status[has_attempt] <- attempts$attempt_status[ai[has_attempt]]
  report$attempt_count[has_attempt] <- attempts$attempt_count[ai[has_attempt]]
  report$started_at[has_attempt] <- attempts$started_at[ai[has_attempt]]
  report$finished_at[has_attempt] <- attempts$finished_at[ai[has_attempt]]
  report$elapsed_s[has_attempt] <- attempts$elapsed_s[ai[has_attempt]]
  nonterminal <- !report$status %in% CODEGEN_TERMINAL
  use_attempt <- nonterminal & has_attempt
  report$status[use_attempt] <- report$latest_attempt_status[use_attempt]
  report$error[use_attempt] <- attempts$attempt_error[ai[use_attempt]]
  report$run_id[use_attempt] <- attempts$run_id[ai[use_attempt]]

  # Normal completion has an exact outcome for every dispatched unit, including
  # `reused` rows whose brief and matrix fingerprint were rechecked in this pass.
  # On abnormal exit this is NULL and the durable DB state provides a conservative
  # best-effort report; rerunning the original list remains the authoritative path.
  if (!is.null(outcomes) && nrow(outcomes)) {
    oi <- match(report$analysis_id, outcomes$analysis_id)
    has_outcome <- !is.na(oi)
    report$status[has_outcome] <- outcomes$status[oi[has_outcome]]
    outcome_error <- outcomes$error[oi[has_outcome]]
    use_error <- has_outcome
    use_error[has_outcome] <- !is.na(outcome_error) & nzchar(outcome_error)
    report$error[use_error] <- outcomes$error[oi[use_error]]
  }

  successful <- c(CODEGEN_TERMINAL, "reused")
  report[!report$status %in% successful, , drop = FALSE]
}

write_codegen_retry_report <- function(store_db, units, report_path, list_path,
                                       outcomes = NULL) {
  con <- dbConnect(SQLite(), store_db)
  on.exit(dbDisconnect(con), add = TRUE)
  retry <- build_codegen_retry_report(con, units, outcomes)
  atomic_write_codegen_table(retry, report_path)
  atomic_write_codegen_lines(unique(retry$gse), list_path)
  list(rows = retry, report_path = report_path, list_path = list_path)
}

codegen_parallel_main <- function(args = commandArgs(trailingOnly = TRUE)) {
  workers <- if (length(args) && grepl("^[0-9]+$", args[[1]]))
    as.integer(args[[1]]) else 5L
  if (is.na(workers) || workers < 1L)
    stop("workers must be a positive integer", call. = FALSE)
  limit <- if ("--limit" %in% args)
    as.integer(args[match("--limit", args) + 1L]) else Inf
  if (!is.finite(limit) && !identical(limit, Inf) || is.na(limit) || limit < 1L)
    stop("--limit must be a positive integer", call. = FALSE)
  force <- "--force" %in% args
  gses <- if ("--file" %in% args) {
    x <- unique(toupper(trimws(readLines(args[match("--file", args) + 1L]))))
    x[grepl("^GSE[0-9]+$", x)]
  } else NULL

  if (!nzchar(Sys.getenv("GEOMINE_RUN_ID", "")))
    Sys.setenv(GEOMINE_RUN_ID = sprintf(
      "codegen-%s-pid%d", format(Sys.time(), "%Y%m%dT%H%M%S"), Sys.getpid()))
  if (!nzchar(Sys.getenv("STAGE2_CACHE_SHARDS", "")))
    Sys.setenv(STAGE2_CACHE_SHARDS = max(12L, ceiling(workers * 0.4)))

  # Load after setting worker-scaled environment defaults. Use the global
  # environment because the report helpers in this file are global functions and
  # therefore must resolve the same Stage-2 constants lexically.
  source("R/codegen_deseq2.R", local = .GlobalEnv)
  cache_warm <- tolower(Sys.getenv("STAGE2_CACHE_WARM", "true")) %in%
    c("1", "true", "yes", "on")
  retry_report <- Sys.getenv("CODEGEN_RETRY_REPORT", "results/codegen_retry.tsv")
  retry_list <- Sys.getenv(
    "CODEGEN_RETRY_LIST", sub("\\.[^.]*$", ".txt", retry_report))
  if (identical(retry_list, retry_report)) retry_list <- paste0(retry_report, ".txt")

  if (!dir.exists(dirname(STAGE2_DB)))
    dir.create(dirname(STAGE2_DB), recursive = TRUE)
  run_lock <- acquire_codegen_lock(STAGE2_DB)
  on.exit(filelock::unlock(run_lock), add = TRUE)

  geo <- open_geometadb()
  con <- dbConnect(SQLite(), STAGE2_DB)
  invisible(dbExecute(con, "PRAGMA journal_mode=WAL"))
  invisible(dbExecute(con, "PRAGMA busy_timeout=180000"))
  init_codegen_store(con)
  record_codegen_run(con, STAGE2_PROMPT_HASH, STAGE2_SYSTEM_PROMPT)
  units <- enumerate_analysis_units(geo, gses)
  dbDisconnect(geo)
  dbDisconnect(con)
  if (nrow(units) > limit) units <- units[seq_len(limit), , drop = FALSE]

  report_written <- FALSE
  outcomes <- NULL
  write_report <- function(x = outcomes) write_codegen_retry_report(
    STAGE2_DB, units, retry_report, retry_list, x)
  on.exit({
    if (!report_written) invisible(try(write_report(NULL), silent = TRUE))
  }, add = TRUE)

  msg("=== parallel Stage-2 codegen: %d units, %d workers ===", nrow(units), workers)
  t0 <- Sys.time()
  pool <- NULL
  worker_pids <- integer(0)
  clean_exit <- FALSE
  on.exit({
    if (!is.null(pool)) {
      if (clean_exit) {
        invisible(try(clusterEvalQ(pool, {
          dbDisconnect(.codegen_geo)
          dbDisconnect(.codegen_store)
          NULL
        }), silent = TRUE))
      } else {
        # Kill only this runner's children. Any interrupted paid call remains
        # `in_progress` in the durable ledger and is visible to the retry report.
        for (pid in worker_pids)
          invisible(try(tools::pskill(pid), silent = TRUE))
      }
      invisible(try(stopCluster(pool), silent = TRUE))
    }
  }, add = TRUE)

  if (nrow(units)) {
    pool_size <- min(workers, nrow(units))
    msg("=== starting %d persistent PSOCK workers ===", pool_size)
    pool <- makePSOCKcluster(pool_size)
    invisible(clusterEvalQ(pool, {
      source("R/codegen_deseq2.R")
      .codegen_geo <- open_geometadb()
      .codegen_store <- dbConnect(SQLite(), STAGE2_DB)
      invisible(dbExecute(.codegen_store, "PRAGMA busy_timeout=180000"))
      .codegen_force <- FALSE
      # Per-unit wall-clock ceiling. A pathological generated design can drive the
      # R-level validation/materialization into a combinatorial or non-terminating
      # loop (observed: 8-sample units spinning a full core for hours after the LLM
      # response returned). Without a bound one such unit pins a worker forever and,
      # because parLapplyLB cannot return until every dispatched task completes,
      # deadlocks the whole pass before it can roll to the next sweep. The transient
      # elapsed limit raises an error at the next R evaluation step, which the
      # tryCatch below converts to a retryable worker_error; the unit's attempt row
      # stays in_progress and is picked up (marked stale, retried) by the next pass.
      .codegen_unit_timeout <- suppressWarnings(as.numeric(
        Sys.getenv("STAGE2_UNIT_TIMEOUT", "480")))
      .codegen_worker_one <- function(unit) {
        analysis_id <- as.character(unit$analysis_id[[1]])
        tryCatch({
          if (is.finite(.codegen_unit_timeout) && .codegen_unit_timeout > 0) {
            setTimeLimit(elapsed = .codegen_unit_timeout, transient = TRUE)
            on.exit(setTimeLimit(), add = TRUE)
          }
          x <- codegen_one(.codegen_store, .codegen_geo, unit,
                           force = .codegen_force)
          list(analysis_id = analysis_id, status = x$status,
               error = as.character(x$error %||% x$reason %||% NA_character_))
        }, error = function(e) list(
          analysis_id = analysis_id, status = "worker_error",
          error = conditionMessage(e)))
      }
      .codegen_warm_one <- function(analysis_id) {
        st <- tryCatch({ warm_stage2_cache(analysis_id); "ok" },
                       error = function(e) paste0("err:", conditionMessage(e)))
        paste0(analysis_id, " -> ", st)
      }
      NULL
    }))
    clusterCall(pool, function(x) { .codegen_force <<- x; NULL }, force)
    worker_pids <- unlist(clusterCall(pool, Sys.getpid), use.names = FALSE)
  }

  dispatched <- rep(FALSE, nrow(units))
  result_list <- vector("list", nrow(units))

  # A real codegen request validates deployment parameters before bulk dispatch.
  # Coarsely current rows and deterministic SuperSeries skips are bypassed until a
  # request-making unit is found. At most 100 candidates are tried; on a nearly
  # complete resume it is better to skip warming than serialize a large prefix.
  if (cache_warm && nrow(units)) {
    preflight_done <- FALSE
    # The preflight fails fast on a genuinely broken deployment (bad key/model/
    # params -> EVERY request fails). But this Azure endpoint throttles by
    # HANGING a single request to the per-attempt timeout, not by erroring, so a
    # zero-tolerance abort turns one transient hang into a lost 180-worker pass.
    # Distinguish the two by tolerance: keep trying units and only abort once
    # STAGE2_PREFLIGHT_MAX_FAILS request-making attempts have failed. A hung
    # endpoint yields an intermittent success within a few tries; a broken one
    # never does. See azure-endpoint-concurrency-limits.
    preflight_max_fails <- max(1L, as.integer(Sys.getenv("STAGE2_PREFLIGHT_MAX_FAILS", "6")))
    preflight_fails <- 0L
    for (i in head(seq_len(nrow(units)), 100L)) {
      one <- parLapplyLB(pool[1], list(units[i, , drop = FALSE]),
                         call_codegen_worker, chunk.size = 1L)[[1]]
      dispatched[[i]] <- TRUE
      result_list[[i]] <- one
      if (one$status == "worker_error" || one$status == "request_failed") {
        preflight_fails <- preflight_fails + 1L
        msg("  preflight %s -> %s (transient failure %d/%d)",
            one$analysis_id, one$status, preflight_fails, preflight_max_fails)
        if (preflight_fails >= preflight_max_fails)
          stop("Stage-2 codegen preflight failed after ", preflight_fails,
               " request failure(s); bulk phase not started: ",
               one$analysis_id, " -> ", one$error, call. = FALSE)
        next
      }
      if (!one$status %in% c("reused", "superseries_skipped")) {
        preflight_done <- TRUE
        msg("  preflight %s -> %s", one$analysis_id, one$status)
        break
      }
    }

    if (preflight_done) {
      keys <- vapply(units$analysis_id, stage2_cache_key, character(1))
      representatives <- units$analysis_id[match(unique(keys), keys)]
      preflight_key <- stage2_cache_key(result_list[[which(dispatched)[length(which(dispatched))]]]$analysis_id)
      rest <- representatives[vapply(representatives, stage2_cache_key, character(1)) !=
                                preflight_key]
      warm_workers <- min(16L, length(pool), length(rest))
      msg("=== warming %d remaining Stage-2 prompt-cache shards ===", length(rest))
      warm_res <- if (length(rest)) parLapplyLB(
        pool[seq_len(warm_workers)], as.list(rest), call_codegen_warm_worker,
        chunk.size = 1L) else list()
      warm_lines <- unlist(warm_res, use.names = FALSE)
      for (r in warm_lines) msg("  warm %s", r)
      warmed <- 1L + sum(grepl(" -> ok$", warm_lines))
      total_shards <- 1L + length(rest)
      if (warmed < ceiling(total_shards / 2))
        stop(sprintf("only %d/%d Stage-2 cache warm-up calls succeeded; bulk phase not started",
                     warmed, total_shards), call. = FALSE)
    } else {
      msg("=== no request-making preflight unit found; cache warm-up skipped ===")
    }
  }

  remaining <- which(!dispatched)
  msg("=== dynamic scheduling: %d units across %d persistent workers ===",
      length(remaining), if (is.null(pool)) 0L else length(pool))
  if (length(remaining)) {
    bulk <- parLapplyLB(pool, lapply(remaining, function(i) units[i, , drop = FALSE]),
                        call_codegen_worker, chunk.size = 1L)
    result_list[remaining] <- bulk
  }
  clean_exit <- TRUE

  outcomes <- if (length(result_list)) do.call(rbind, lapply(result_list, function(x)
    data.frame(analysis_id = x$analysis_id, status = x$status, error = x$error,
               stringsAsFactors = FALSE))) else data.frame(
      analysis_id = character(), status = character(), error = character())
  counts <- sort(table(outcomes$status), decreasing = TRUE)
  for (nm in names(counts)) msg("  %-24s %d", nm, counts[[nm]])

  con <- dbConnect(SQLite(), STAGE2_DB)
  finish_codegen_run(con)
  dbDisconnect(con)
  report <- write_report(outcomes)
  report_written <- TRUE
  unresolved <- nrow(report$rows)
  msg("=== codegen finished in %.1f min; %d/%d terminal, %d need retry ===",
      as.numeric(difftime(Sys.time(), t0, units = "mins")),
      nrow(units) - unresolved, nrow(units), unresolved)
  msg("=== retry report: %s; runnable GSE list: %s ===",
      report$report_path, report$list_path)
  if (unresolved)
    stop(sprintf("Stage-2 codegen left %d nonterminal analysis unit(s)", unresolved),
         call. = FALSE)
  invisible(report)
}

# Sourcing is inert so tests and reports cannot accidentally launch paid work.
if (sys.nframe() == 0L) codegen_parallel_main()
