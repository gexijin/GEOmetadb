#!/usr/bin/env Rscript

# annotate_parallel.R — throughput wrapper around annotate_gse.R.
#
# Annotation is I/O-bound: each study waits on a reasoning model. Persistent
# PSOCK workers provide concurrency without inheriting the parent's SQLite or
# HTTP/2 state. Work is dynamically scheduled one GSE at a time, so a slow call
# occupies one worker rather than holding an entire static chunk.
#
# The store is resumable and protected by a single-run file lock. Every attempted
# GSE has a durable lifecycle row in annotation_attempt, and every exit (including
# an interrupt when R can unwind normally) refreshes a TSV report plus a directly
# runnable newline retry list.
#
# Usage: Rscript R/annotate_parallel.R [list.txt] [workers]

suppressPackageStartupMessages({ library(parallel) })

# Keep the functions sent to PSOCK workers in the global environment. Defining
# them inside parallel_main() would serialize that function's large environment
# (including the full work list and prompt) into load-balanced task messages.
call_annotation_worker <- function(gse) .annotate_worker_one(gse)
call_warm_worker <- function(gse) .warm_worker_one(gse)

atomic_write_lines <- function(lines, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("annotation-retry-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(lines, tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

atomic_write_table <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("annotation-report-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.table(x, tmp, sep = "\t", quote = FALSE, row.names = FALSE, na = "")
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

build_annotation_retry_report <- function(con, gses, model, reasoning_effort,
                                          schema_ver, vocab_ver, prompt_variant,
                                          snapshot) {
  gses <- unique(gses)
  annotations <- dbGetQuery(con,
    "SELECT gse,status,error,annotated_at FROM annotation
     WHERE model=$model AND schema_ver=$sv AND vocab_ver=$vv AND prompt_variant=$pv
       AND snapshot=$snap",
    params = list(model = model, sv = schema_ver, vv = vocab_ver,
                  pv = prompt_variant, snap = snapshot))
  attempts <- dbGetQuery(con,
    "WITH grouped AS (
       SELECT gse, COUNT(*) AS attempt_count, MAX(attempt_id) AS latest_id
       FROM annotation_attempt
       WHERE model=$model AND reasoning_effort=$effort
         AND schema_ver=$sv AND vocab_ver=$vv AND prompt_variant=$pv
         AND snapshot=$snap
       GROUP BY gse
     )
     SELECT a.gse,g.attempt_count,a.run_id,a.status AS attempt_status,
            a.started_at,a.finished_at,a.elapsed_s,a.error
     FROM grouped g JOIN annotation_attempt a ON a.attempt_id=g.latest_id",
    params = list(model = model, effort = reasoning_effort, sv = schema_ver,
                  vv = vocab_ver, pv = prompt_variant, snap = snapshot))

  report <- data.frame(
    gse = gses,
    status = rep("missing", length(gses)),
    annotation_status = rep(NA_character_, length(gses)),
    latest_attempt_status = rep(NA_character_, length(gses)),
    attempt_count = integer(length(gses)),
    run_id = rep(NA_character_, length(gses)),
    started_at = rep(NA_character_, length(gses)),
    finished_at = rep(NA_character_, length(gses)),
    elapsed_s = rep(NA_real_, length(gses)),
    error = rep(NA_character_, length(gses)),
    stringsAsFactors = FALSE)

  ann_i <- match(gses, annotations$gse)
  has_ann <- !is.na(ann_i)
  report$annotation_status[has_ann] <- annotations$status[ann_i[has_ann]]
  report$status[has_ann] <- annotations$status[ann_i[has_ann]]
  report$error[has_ann] <- annotations$error[ann_i[has_ann]]

  att_i <- match(gses, attempts$gse)
  has_att <- !is.na(att_i)
  report$latest_attempt_status[has_att] <- attempts$attempt_status[att_i[has_att]]
  report$attempt_count[has_att] <- attempts$attempt_count[att_i[has_att]]
  report$run_id[has_att] <- attempts$run_id[att_i[has_att]]
  report$started_at[has_att] <- attempts$started_at[att_i[has_att]]
  report$finished_at[has_att] <- attempts$finished_at[att_i[has_att]]
  report$elapsed_s[has_att] <- attempts$elapsed_s[att_i[has_att]]

  # %in%, not ==: a GSE with an attempt but no annotation row (routing_fail, a
  # killed worker, a Batch request_failed) has NA here, which == propagates into
  # the subscripted assignments below and aborts the report.
  terminal <- report$annotation_status %in% "ok"
  use_attempt <- !terminal & has_att
  report$status[use_attempt] <- report$latest_attempt_status[use_attempt]
  attempt_error <- attempts$error[att_i[has_att]]
  use_attempt_error <- use_attempt
  use_attempt_error[has_att] <- use_attempt_error[has_att] & !is.na(attempt_error)
  report$error[use_attempt_error] <- attempts$error[att_i[use_attempt_error]]

  report[!terminal, , drop = FALSE]
}

write_annotation_retry_report <- function(store_db, gses, report_path, list_path,
                                          model, reasoning_effort, schema_ver,
                                          vocab_ver, prompt_variant, snapshot) {
  con <- dbConnect(SQLite(), store_db)
  on.exit(dbDisconnect(con), add = TRUE)
  retry <- build_annotation_retry_report(
    con, gses, model, reasoning_effort, schema_ver, vocab_ver, prompt_variant,
    snapshot)
  atomic_write_table(retry, report_path)
  atomic_write_lines(retry$gse, list_path)
  list(rows = retry, report_path = report_path, list_path = list_path)
}

parallel_main <- function(args = commandArgs(trailingOnly = TRUE)) {
  lst <- if (length(args) >= 1) args[1] else "data/selected_gses.txt"
  workers <- if (length(args) >= 2) as.integer(args[2]) else 6L
  if (is.na(workers) || workers < 1L)
    stop("workers must be a positive integer", call. = FALSE)

  # All workers inherit one run identifier. Cache traffic scales with the pool,
  # while a caller-provided value still wins for reproducible benchmarks.
  if (!nzchar(Sys.getenv("GEOMINE_RUN_ID", "")))
    Sys.setenv(GEOMINE_RUN_ID = sprintf(
      "annot-%s-pid%d", format(Sys.time(), "%Y%m%dT%H%M%S"), Sys.getpid()))
  if (!nzchar(Sys.getenv("ANNOT_CACHE_SHARDS", "")))
    Sys.setenv(ANNOT_CACHE_SHARDS = max(12L, ceiling(workers * 0.4)))

  source("R/annotate_gse.R", local = environment())
  cache_warm <- tolower(Sys.getenv("ANNOT_CACHE_WARM", "true")) %in%
    c("1", "true", "yes", "on")

  gses <- unique(toupper(trimws(readLines(lst))))
  gses <- gses[grepl("^GSE[0-9]+$", gses)]

  run_lock <- acquire_annotation_lock(STORE_DB)
  on.exit(filelock::unlock(run_lock), add = TRUE)

  sc <- dbConnect(SQLite(), STORE_DB)
  invisible(dbExecute(sc, "PRAGMA journal_mode=WAL"))
  invisible(dbExecute(sc, "PRAGMA busy_timeout=120000"))
  invisible(init_store(sc))
  done <- current_annotation_done(sc)
  dbDisconnect(sc)

  retry_report <- Sys.getenv("ANNOT_RETRY_REPORT", "results/annotation_retry.tsv")
  retry_list <- Sys.getenv("ANNOT_RETRY_LIST", sub("\\.[^.]*$", ".txt", retry_report))
  if (identical(retry_list, retry_report)) retry_list <- paste0(retry_report, ".txt")
  report_written <- FALSE
  write_report <- function() {
    write_annotation_retry_report(
      STORE_DB, gses, retry_report, retry_list, ANNOT_MODEL, ANNOT_REASONING,
      LABEL_SCHEMA_VER, VOCAB_VER, PROMPT_VARIANT, GEOMETADB_SNAPSHOT)
  }
  on.exit({
    if (!report_written) invisible(try(write_report(), silent = TRUE))
  }, add = TRUE)

  todo <- setdiff(gses, done)
  done_in_list <- sum(gses %in% done)
  msg("=== parallel annotate: %d todo, %d already done, %d workers ===",
      length(todo), done_in_list, workers)
  t0 <- Sys.time()

  run_worker_pool <- function(todo) {
    pool <- NULL
    worker_pids <- integer(0)
    clean_exit <- FALSE
    on.exit({
      if (!is.null(pool)) {
        if (clean_exit) {
          invisible(try(clusterEvalQ(pool, {
            dbDisconnect(.annot_geo)
            dbDisconnect(.annot_store)
            NULL
          }), silent = TRUE))
        } else {
          # Kill only this run's recorded children. Requests killed here remain
          # `in_progress`, which makes them explicit in the retry report.
          for (pid in worker_pids)
            invisible(try(tools::pskill(pid), silent = TRUE))
        }
        invisible(try(stopCluster(pool), silent = TRUE))
      }
    }, add = TRUE)

    if (length(todo)) {
      pool_size <- min(workers, length(todo))
      msg("=== starting %d persistent PSOCK workers ===", pool_size)
      pool <- makePSOCKcluster(pool_size)
      invisible(clusterEvalQ(pool, {
        source("R/annotate_gse.R")
        .annot_geo <- open_geometadb()
        .annot_store <- dbConnect(SQLite(), STORE_DB)
        invisible(dbExecute(.annot_store, "PRAGMA busy_timeout=120000"))
        # Per-GSE wall-clock ceiling. The bounded HTTP retry budget (a 30s attempt
        # timeout, at most three tries, an 8s max backoff) caps the request itself,
        # but a hung connection that never delivers, or a pathological brief/parse
        # that spins in R-level code after the response returns, can still pin a
        # worker indefinitely. Because parLapplyLB cannot return until every
        # dispatched GSE completes, one such worker deadlocks the whole pass. The
        # transient elapsed limit raises an error at the next R evaluation step,
        # which the tryCatch converts to a normal "err:" outcome; the GSE's attempt
        # row stays in_progress and is retried (marked stale) by the next run.
        # Default 180s comfortably exceeds the ~100s worst-case legitimate request.
        .annot_unit_timeout <- suppressWarnings(as.numeric(
          Sys.getenv("ANNOT_UNIT_TIMEOUT", "180")))
        .annotate_worker_one <- function(gse) {
          st <- tryCatch({
            if (is.finite(.annot_unit_timeout) && .annot_unit_timeout > 0) {
              setTimeLimit(elapsed = .annot_unit_timeout, transient = TRUE)
              on.exit(setTimeLimit(), add = TRUE)
            }
            annotate_one(.annot_geo, .annot_store, gse)
          }, error = function(e) paste0("err:", conditionMessage(e)))
          paste0(gse, " -> ", st)
        }
        .warm_worker_one <- function(gse) {
          st <- tryCatch({ warm_annotation_cache(gse); "ok" },
                         error = function(e) paste0("err:", conditionMessage(e)))
          paste0(gse, " -> ", st)
        }
        NULL
      }))
      worker_pids <- unlist(clusterCall(pool, Sys.getpid), use.names = FALSE)
    }

    # Warm one request per cache shard. The first representative is a full
    # annotation and doubles as a fail-fast deployment/parameter preflight.
    if (cache_warm && length(todo)) {
      keys <- vapply(todo, annotation_cache_key, character(1))
      warm <- todo[match(unique(keys), keys)]
      msg("=== warming %d prompt-cache shards ===", length(warm))
      preflight <- parLapplyLB(
        pool[1], as.list(warm[1]),
        call_annotation_worker, chunk.size = 1L)[[1]]
      msg("  preflight %s", preflight)
      if (!grepl(" -> ok$", preflight))
        stop("annotation preflight failed; bulk phase not started: ", preflight,
             call. = FALSE)
      preflight_gse <- sub(" -> .*$", "", preflight)
      preflight_key <- annotation_cache_key(preflight_gse)
      rest <- warm[vapply(warm, annotation_cache_key, character(1)) != preflight_key]
      warm_workers <- min(16L, length(pool), length(rest))
      warm_res <- c(list(preflight), if (length(rest))
        parLapplyLB(
          pool[seq_len(warm_workers)], as.list(rest),
          call_warm_worker, chunk.size = 1L) else list())
      warm_lines <- unlist(warm_res, use.names = FALSE)
      for (r in warm_lines[-1]) msg("  warm %s", r)
      warmed <- sum(grepl(" -> ok$", warm_lines))
      if (warmed < ceiling(length(warm) / 2))
        stop(sprintf(
          "only %d/%d cache warm-up calls succeeded; bulk phase not started",
          warmed, length(warm)), call. = FALSE)
      todo <- setdiff(todo, preflight_gse)
    }

    msg("=== dynamic scheduling: %d GSEs across %d persistent workers ===",
        length(todo), if (is.null(pool)) 0L else length(pool))
    res <- if (length(todo))
      parLapplyLB(pool, as.list(todo),
                  call_annotation_worker, chunk.size = 1L) else list()
    for (r in unlist(res, use.names = FALSE)) msg("  %s", r)

    clean_exit <- TRUE
    invisible(res)
  }

  run_worker_pool(todo)

  report <- write_report()
  report_written <- TRUE
  unresolved <- nrow(report$rows)
  terminal <- length(gses) - unresolved
  msg("=== annotation done: %d/%d terminal, %d need retry, %.0f min elapsed ===",
      terminal, length(gses), unresolved,
      as.numeric(difftime(Sys.time(), t0, units = "mins")))
  msg("=== retry report: %s; runnable list: %s ===",
      report$report_path, report$list_path)
  invisible(report)
}

# Sourcing this file is intentionally inert. This guard prevents a validation or
# test session from accidentally launching a paid bulk run.
if (sys.nframe() == 0L) parallel_main()
