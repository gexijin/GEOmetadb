#!/usr/bin/env Rscript

# annotate_batch.R — Stage-1 labelling through the OpenAI Batch API.
#
# The same label as annotate_gse.R/annotate_parallel.R, delivered asynchronously at
# Batch pricing (50% of standard). One process handles one prompt variant
# (ANNOT_VARIANT), exactly like the parallel runner, and writes the same
# `annotation` rows and `annotation_attempt` ledger entries; only the transport
# differs. Request bodies are built by the SAME functions the synchronous path uses
# (label_messages(), llm_request_body(), annotation_cache_key()), and replies go
# through the SAME parse_label_reply() + store_row(), so a GSE labelled by Batch is
# indistinguishable from one labelled synchronously except for the ledger's
# `transport` column and the usage log's `tier`.
#
# Lifecycle, all state durable in the store so any step can be interrupted and the
# same command re-run:
#
#   prepare   build each GSE's label brief, open an in_progress attempt, write the
#             JSONL request file(s) under data/stage1_batch/, record the batch and
#             one item per GSE. Files are split by size (the API takes at most
#             200 MB / 50,000 requests per file; every line repeats the ~20 KB
#             system prompt, so ~5.7k GSEs is already ~285 MB).
#   submit    upload the file, create the batch. A crash between "create" and
#             recording the batch id is recovered by looking the batch up by its
#             input file id — never by creating a second (paid) batch.
#   poll      retrieve remote status until terminal (completed, expired, failed,
#             cancelled).
#   ingest    download the output and error files, match lines by custom_id, and
#             settle each item exactly once:
#               valid reply                -> annotation ok, attempt ok
#               invalid reply, round 1     -> attempt repair_requested; the GSE is
#                                             queued for a round-2 repair batch with
#                                             the same corrective message the
#                                             synchronous path sends
#               invalid reply, round 2     -> annotation llm_fail, attempt llm_fail
#               HTTP error / expired /
#               batch failed or cancelled  -> attempt request_failed (re-run retries)
#             An item whose attempt is no longer in_progress (another runner
#             superseded it) is never written.
#
# Usage (one variant per process; GEOMINE_RUN_ID groups usage + ledger rows):
#   ANNOT_VARIANT=1a ANNOT_MODEL=gpt-6.2-sol Rscript R/annotate_batch.R run <list.txt> [--wait]
#   ANNOT_VARIANT=1a ... Rscript R/annotate_batch.R status
#
# `run` prepares/submits what is missing and ingests what has finished; with --wait
# it keeps polling (ANNOT_BATCH_POLL_SECONDS, default 60) and runs the repair round
# until nothing is in flight, then writes the retry report (ANNOT_RETRY_REPORT /
# ANNOT_RETRY_LIST, same format as annotate_parallel.R). Re-running the same full
# list is always safe: terminal rows are skipped and in-flight GSEs are not resent.
#
# Sourcing this file is inert.

suppressPackageStartupMessages({
  library(DBI); library(RSQLite); library(jsonlite); library(httr2); library(digest)
})
source("R/annotate_gse.R")       # inert when sourced: constants, prompt, store
source("R/annotate_parallel.R")  # inert when sourced: retry-report writer

BATCH_DIR          <- Sys.getenv("ANNOT_BATCH_DIR", "data/stage1_batch")
BATCH_MAX_BYTES    <- as.numeric(Sys.getenv("ANNOT_BATCH_MAX_BYTES", "150000000"))
BATCH_MAX_REQUESTS <- as.integer(Sys.getenv("ANNOT_BATCH_MAX_REQUESTS", "40000"))
BATCH_POLL_SECONDS <- as.numeric(Sys.getenv("ANNOT_BATCH_POLL_SECONDS", "60"))
BATCH_ENDPOINT     <- "/v1/responses"
BATCH_WINDOW       <- "24h"
BATCH_MAX_ROUND    <- 2L   # round 2 is the single repair turn
BATCH_REMOTE_TERMINAL <- c("completed", "expired", "failed", "cancelled")
if (!is.finite(BATCH_MAX_BYTES) || BATCH_MAX_BYTES < 1e5 || BATCH_MAX_BYTES > 2e8)
  stop("ANNOT_BATCH_MAX_BYTES must be between 1e5 and 2e8", call. = FALSE)
if (is.na(BATCH_MAX_REQUESTS) || BATCH_MAX_REQUESTS < 1L || BATCH_MAX_REQUESTS > 50000L)
  stop("ANNOT_BATCH_MAX_REQUESTS must be between 1 and 50000", call. = FALSE)

stage1_now <- function() format(Sys.time(), "%Y-%m-%d %H:%M:%S")

# ------------------------------------------------------------------- store --

init_batch_store <- function(con) {
  init_store(con)
  # Ledger columns appended (ALTER can only append): which transport produced the
  # attempt, and for Batch which local batch. NULL transport = synchronous.
  ensure_column(con, "annotation_attempt", "transport", "TEXT")
  ensure_column(con, "annotation_attempt", "batch_key", "TEXT")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS annotation_batch (
      batch_key TEXT PRIMARY KEY,
      run_id TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
      reasoning_effort TEXT NOT NULL, schema_ver TEXT NOT NULL, vocab_ver TEXT NOT NULL,
      prompt_variant TEXT NOT NULL, snapshot TEXT NOT NULL,
      round INTEGER NOT NULL, part INTEGER NOT NULL, n_requests INTEGER NOT NULL,
      input_path TEXT NOT NULL, input_sha256 TEXT NOT NULL,
      input_file_id TEXT, batch_id TEXT,
      status TEXT NOT NULL,          -- prepared | submitted | ingested
      remote_status TEXT, output_file_id TEXT, error_file_id TEXT,
      request_counts_json TEXT, remote_errors_json TEXT,
      created_at TEXT NOT NULL, submitted_at TEXT, remote_done_at TEXT,
      ingested_at TEXT)")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS annotation_batch_item (
      custom_id TEXT PRIMARY KEY,
      batch_key TEXT NOT NULL, gse TEXT NOT NULL, round INTEGER NOT NULL,
      attempt_id INTEGER NOT NULL,
      brief_hash TEXT, organism TEXT, n_samples INTEGER, series_type TEXT,
      repair_problem TEXT,
      status TEXT NOT NULL,          -- pending | ok | needs_repair | repair_queued |
                                     -- llm_fail | request_failed | superseded
      error TEXT, settled_at TEXT)")
  dbExecute(con, "CREATE INDEX IF NOT EXISTS annotation_batch_item_gse_idx
                  ON annotation_batch_item(gse, status)")
  dbExecute(con, "CREATE INDEX IF NOT EXISTS annotation_batch_item_batch_idx
                  ON annotation_batch_item(batch_key, status)")
  invisible(TRUE)
}

# Batches belonging to the CURRENT provenance. A batch prepared under a different
# model/effort/schema/vocabulary/variant/snapshot is never ingested by this process:
# store_row() stamps the current constants on every row it writes.
current_batches <- function(con, status = NULL) {
  q <- "SELECT * FROM annotation_batch
        WHERE provider=$prov AND model=$model AND reasoning_effort=$eff AND schema_ver=$sv
          AND vocab_ver=$vv AND prompt_variant=$pv AND snapshot=$snap"
  p <- list(prov = llm_provider(ANNOT_MODEL), model = ANNOT_MODEL, eff = ANNOT_REASONING,
            sv = LABEL_SCHEMA_VER, vv = VOCAB_VER, pv = PROMPT_VARIANT,
            snap = GEOMETADB_SNAPSHOT)
  if (!is.null(status)) {
    q <- paste0(q, " AND status IN (", paste0("'", status, "'", collapse = ","), ")")
  }
  dbGetQuery(con, paste(q, "ORDER BY created_at, batch_key"), params = p)
}

# GSEs with a request still out (item pending in a batch not yet ingested).
inflight_gses <- function(con) {
  b <- current_batches(con, c("prepared", "submitted"))
  if (!nrow(b)) return(character())
  unique(dbGetQuery(con, sprintf(
    "SELECT gse FROM annotation_batch_item WHERE status='pending' AND batch_key IN (%s)",
    paste0("'", gsub("'", "''", b$batch_key), "'", collapse = ",")))$gse)
}

# Settle the needs_repair item(s) of `gse` without sending a repair.
settle_repair_items <- function(con, gse, status, error = NA_character_) {
  b <- current_batches(con)
  if (!nrow(b)) return(invisible(0L))
  dbExecute(con, sprintf(
    "UPDATE annotation_batch_item SET status=?, error=?, settled_at=?
     WHERE status='needs_repair' AND gse=? AND batch_key IN (%s)",
    paste0("'", gsub("'", "''", b$batch_key), "'", collapse = ",")),
    params = list(status, if (is.na(error)) NA_character_ else substr(error, 1, 500),
                  stage1_now(), gse))
}

# Is `gse` already labelled ok under the current provenance (by any transport)?
gse_done <- function(con, gse) gse %in% current_annotation_done(con)

# Items whose round-1 reply failed validation and that have no repair queued yet.
repair_candidates <- function(con) {
  b <- current_batches(con)
  if (!nrow(b)) return(data.frame())
  dbGetQuery(con, sprintf(
    "SELECT * FROM annotation_batch_item WHERE status='needs_repair' AND batch_key IN (%s)
     ORDER BY gse", paste0("'", gsub("'", "''", b$batch_key), "'", collapse = ",")))
}

attempt_status <- function(con, attempt_id)
  dbGetQuery(con, "SELECT status FROM annotation_attempt WHERE attempt_id=?",
             params = list(attempt_id))$status[1]

# -------------------------------------------------------------------- prepare --

# One JSONL line. The body is exactly what chat_azure() would POST for this GSE.
batch_request_line <- function(custom_id, gse, brief, repair = NULL) {
  body <- llm_request_body(label_messages(brief, repair), ANNOT_MODEL,
                           ANNOT_MAX_OUTPUT_TOKENS, ANNOT_REASONING,
                           provider = llm_provider(ANNOT_MODEL),
                           prompt_cache_key = annotation_cache_key(gse))
  as.character(toJSON(list(custom_id = custom_id, method = "POST", url = BATCH_ENDPOINT,
                           body = body), auto_unbox = TRUE, null = "null", digits = NA))
}

# Greedy split into parts under both limits, preserving order.
split_parts <- function(sizes, max_bytes = BATCH_MAX_BYTES, max_n = BATCH_MAX_REQUESTS) {
  part <- integer(length(sizes)); p <- 1L; bytes <- 0; n <- 0L
  for (i in seq_along(sizes)) {
    if (sizes[i] + 1 > max_bytes)
      stop("a single batch request exceeds ANNOT_BATCH_MAX_BYTES", call. = FALSE)
    if (n > 0L && (bytes + sizes[i] + 1 > max_bytes || n + 1L > max_n)) {
      p <- p + 1L; bytes <- 0; n <- 0L
    }
    part[i] <- p; bytes <- bytes + sizes[i] + 1; n <- n + 1L
  }
  part
}

atomic_write_jsonl <- function(lines, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- paste0(path, ".tmp-", Sys.getpid())
  con <- file(tmp, open = "wb")
  writeLines(enc2utf8(lines), con, sep = "\n", useBytes = TRUE)
  close(con)
  if (!file.rename(tmp, path)) stop("could not write ", path, call. = FALSE)
  invisible(path)
}

# Prepare one round for `gses`. For round 2, `repairs` is the needs_repair item frame
# (one row per GSE) carrying the validation problem to send back.
prepare_batches <- function(con, geo, gses, round = 1L, repairs = NULL) {
  if (!length(gses)) return(character())
  # Unique per prepare call even when two run in the same second: the hash covers
  # the GSE set and a sub-second clock.
  stamp <- format(Sys.time(), "%Y%m%dT%H%M%S")
  nonce <- substr(digest(list(gses, round, as.numeric(Sys.time()), Sys.getpid(),
                              runif(1)), algo = "xxhash64"), 1, 8)
  key_of <- function(part) sprintf("%s__%s__r%d__%s-%s__p%02d", ANNOT_RUN_ID,
                                   PROMPT_VARIANT, round, stamp, nonce, part)
  briefs <- character(); items <- list()
  for (gse in gses) {
    attempt_id <- start_annotation_attempt(con, gse)
    dbExecute(con, "UPDATE annotation_attempt SET transport='batch' WHERE attempt_id=?",
              params = list(attempt_id))
    li <- label_input(geo, gse)
    if (li$status != "ok") {
      if (li$status == "brief_fail")
        store_row(con, gse, NA, 0, list(), NA, NA, "brief_fail", li$error)
      finish_annotation_attempt(con, attempt_id, li$status, 0, li$error)
      # A repair that cannot be built still settles its needs_repair item; left
      # unsettled it would be re-queued forever and --wait would never finish.
      if (round > 1L) settle_repair_items(con, gse, li$status, li$error)
      next
    }
    repair <- NULL
    if (round > 1L) {
      r <- repairs[repairs$gse == gse, , drop = FALSE]
      repair <- r$repair_problem[[1]]
    }
    items[[length(items) + 1L]] <- data.frame(
      gse = gse, round = round, attempt_id = attempt_id, brief_hash = li$brief_hash,
      organism = li$organism, n_samples = li$n_samples, series_type = li$series_type,
      repair_problem = repair %||% NA_character_, stringsAsFactors = FALSE)
    briefs[length(items)] <- li$brief
  }
  if (!length(items)) return(character())
  items <- do.call(rbind, items)

  # Size the lines with a provisional key of the final length, then build for real.
  provisional <- mapply(function(g, b, rp)
    batch_request_line(paste(key_of(99L), g, sep = "|"), g, b,
                       if (is.na(rp)) NULL else rp),
    items$gse, briefs, items$repair_problem, USE.NAMES = FALSE)
  part <- split_parts(nchar(provisional, type = "bytes"))
  items$batch_key <- key_of(part)
  items$custom_id <- paste(items$batch_key, items$gse, sep = "|")
  final <- mapply(function(cid, g, b, rp)
    batch_request_line(cid, g, b, if (is.na(rp)) NULL else rp),
    items$custom_id, items$gse, briefs, items$repair_problem, USE.NAMES = FALSE)

  keys <- unique(items$batch_key)
  for (k in keys) {
    sel <- items$batch_key == k
    path <- file.path(BATCH_DIR, paste0(gsub("[^A-Za-z0-9_.-]", "_", k), ".input.jsonl"))
    atomic_write_jsonl(final[sel], path)
    dbWithTransaction(con, {
      dbExecute(con, "INSERT INTO annotation_batch
        (batch_key,run_id,provider,model,reasoning_effort,schema_ver,vocab_ver,prompt_variant,
         snapshot,round,part,n_requests,input_path,input_sha256,status,created_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,'prepared',?)",
        params = list(k, ANNOT_RUN_ID, llm_provider(ANNOT_MODEL), ANNOT_MODEL,
                      ANNOT_REASONING, LABEL_SCHEMA_VER, VOCAB_VER, PROMPT_VARIANT,
                      GEOMETADB_SNAPSHOT, round, part[sel][1], sum(sel), path,
                      digest(file = path, algo = "sha256"), stage1_now()))
      it <- items[sel, c("custom_id", "batch_key", "gse", "round", "attempt_id",
                         "brief_hash", "organism", "n_samples", "series_type",
                         "repair_problem")]
      it$status <- "pending"
      dbAppendTable(con, "annotation_batch_item", it)
      dbExecute(con, sprintf(
        "UPDATE annotation_attempt SET batch_key=? WHERE attempt_id IN (%s)",
        paste(it$attempt_id, collapse = ",")), params = list(k))
      if (round > 1L)
        dbExecute(con, sprintf(
          "UPDATE annotation_batch_item SET status='repair_queued', settled_at=?
           WHERE status='needs_repair' AND gse IN (%s) AND batch_key IN (%s)",
          paste0("'", it$gse, "'", collapse = ","),
          paste0("'", gsub("'", "''", current_batches(con)$batch_key), "'", collapse = ",")),
          params = list(stage1_now()))
    })
    msg("  prepared %s: %d requests, %.1f MB", k, sum(sel), file.size(path) / 1e6)
  }
  keys
}

# ------------------------------------------------------------- remote (OpenAI) --

# Transport for the Batch endpoints. Tests substitute a fake with the same five
# functions. The key is read from the environment and only ever sent as a header.
openai_batch_api <- function(api_key = Sys.getenv("OPENAI_API_KEY"),
                             base = OPENAI_BASE_URL) {
  if (!nzchar(api_key)) stop("OPENAI_API_KEY is not set", call. = FALSE)
  # Reads and the upload retry on transient failures (a duplicate upload is an unused,
  # unbilled file). Batch CREATION never retries: a POST the server accepted but whose
  # response was lost would create a second, billed batch for the same input.
  # submit_batch() recovers from a failed create by looking the batch up instead.
  req <- function(..., retry = TRUE) {
    r <- request(base) |> req_url_path_append(...) |>
      req_headers(Authorization = paste("Bearer", api_key)) |>
      req_timeout(600) |>
      req_error(body = function(r) tryCatch(resp_body_json(r)$error$message,
                                            error = function(e) resp_body_string(r)))
    if (retry) r <- r |> req_retry(
      max_tries = 5, retry_on_failure = TRUE,
      is_transient = function(r) resp_status(r) %in% c(429L, 500L, 502L, 503L, 504L),
      backoff = function(i) min(60, 2^i))
    r
  }
  list(
    upload = function(path) {
      r <- req("files") |>
        req_body_multipart(purpose = "batch",
                           file = curl::form_file(path, type = "application/jsonl")) |>
        req_perform()
      resp_body_json(r)$id
    },
    create = function(file_id, batch_key) {
      r <- req("batches", retry = FALSE) |>
        req_body_json(list(input_file_id = file_id, endpoint = BATCH_ENDPOINT,
                           completion_window = BATCH_WINDOW,
                           metadata = list(geomine_batch_key = batch_key)),
                      auto_unbox = TRUE) |>
        req_perform()
      resp_body_json(r)
    },
    retrieve = function(batch_id) resp_body_json(req_perform(req("batches", batch_id))),
    # Newest first. Page until a match, the end of the list, or batches created
    # before `since` (epoch seconds; a batch for this file cannot predate its upload).
    find_by_input_file = function(file_id, since = -Inf) {
      after <- NULL
      repeat {
        q <- req("batches") |> req_url_query(limit = 100)
        if (!is.null(after)) q <- q |> req_url_query(after = after)
        r <- resp_body_json(req_perform(q))
        data <- r$data %||% list()
        for (b in data) {
          if (identical(b$input_file_id, file_id)) return(b)
          if (is.numeric(b$created_at) && b$created_at < since) return(NULL)
        }
        if (!isTRUE(r$has_more) || !length(data)) return(NULL)
        after <- data[[length(data)]]$id
      }
    },
    download = function(file_id, dest) {
      r <- req_perform(req("files", file_id, "content"))
      tmp <- paste0(dest, ".tmp-", Sys.getpid())
      writeBin(resp_body_raw(r), tmp)
      if (!file.rename(tmp, dest)) stop("could not write ", dest, call. = FALSE)
      dest
    })
}

# ---------------------------------------------------------- submit / poll --

submit_batch <- function(con, api, b) {
  if (!identical(digest(file = b$input_path, algo = "sha256"), b$input_sha256))
    stop("batch input changed on disk since prepare: ", b$input_path, call. = FALSE)
  fid <- b$input_file_id
  if (is.na(fid)) {
    fid <- api$upload(b$input_path)
    dbExecute(con, "UPDATE annotation_batch SET input_file_id=? WHERE batch_key=?",
              params = list(fid, b$batch_key))
  }
  # Never create a second paid batch for one input: a crash after create() but
  # before the id was recorded leaves a live batch we must adopt, not duplicate.
  since <- as.numeric(as.POSIXct(b$created_at, tz = "")) - 3600
  remote <- api$find_by_input_file(fid, since)
  if (is.null(remote)) remote <- tryCatch(api$create(fid, b$batch_key), error = function(e) {
    # The create may have succeeded server-side with its response lost. Adopt it if
    # it exists; otherwise fail this pass (re-running submits again, safely).
    found <- api$find_by_input_file(fid, since)
    if (is.null(found)) stop("batch create failed for ", b$batch_key, ": ",
                             conditionMessage(e), call. = FALSE)
    found
  })
  dbExecute(con, "UPDATE annotation_batch SET batch_id=?, status='submitted',
                  remote_status=?, submitted_at=? WHERE batch_key=?",
            params = list(remote$id, remote$status %||% NA_character_, stage1_now(),
                          b$batch_key))
  msg("  submitted %s -> %s (%s)", b$batch_key, remote$id, remote$status %||% "?")
  invisible(remote$id)
}

poll_batch <- function(con, api, b) {
  r <- api$retrieve(b$batch_id)
  counts <- if (is.null(r$request_counts)) NA_character_ else
    as.character(toJSON(r$request_counts, auto_unbox = TRUE))
  errs <- if (is.null(r$errors)) NA_character_ else
    as.character(toJSON(r$errors, auto_unbox = TRUE, null = "null"))
  done <- r$status %in% BATCH_REMOTE_TERMINAL
  dbExecute(con, "UPDATE annotation_batch SET remote_status=?, output_file_id=?,
                  error_file_id=?, request_counts_json=?, remote_errors_json=?,
                  remote_done_at=COALESCE(remote_done_at, ?) WHERE batch_key=?",
            params = list(r$status, r$output_file_id %||% NA_character_,
                          r$error_file_id %||% NA_character_, counts, errs,
                          if (done) stage1_now() else NA_character_, b$batch_key))
  r
}

# ------------------------------------------------------------------- ingest --

read_jsonl <- function(path) {
  if (is.na(path) || !file.exists(path)) return(list())
  x <- readLines(path, warn = FALSE, encoding = "UTF-8")
  lapply(x[nzchar(x)], fromJSON, simplifyVector = FALSE)
}

line_error <- function(l) {
  e <- l$error %||% l$response$body$error
  if (is.null(e)) return(sprintf("HTTP %s", l$response$status_code %||% "?"))
  paste0(e$code %||% "error", ": ", e$message %||% "")
}

batch_usage <- function(body, status, run_id) {
  if (is.null(body$usage)) return(invisible(NULL))
  el <- suppressWarnings(as.numeric(body$completed_at %||% NA) -
                           as.numeric(body$created_at %||% NA))
  old <- Sys.getenv("GEOMINE_RUN_ID", unset = NA)
  Sys.setenv(GEOMINE_RUN_ID = run_id)
  on.exit(if (is.na(old)) Sys.unsetenv("GEOMINE_RUN_ID") else Sys.setenv(GEOMINE_RUN_ID = old))
  log_usage(body, model = ANNOT_MODEL, effort = ANNOT_REASONING, status = status,
            elapsed = if (is.finite(el)) el else 0, provider = llm_provider(ANNOT_MODEL),
            tier = "batch")
}

settle_item <- function(con, it, status, error = NA_character_) {
  dbExecute(con, "UPDATE annotation_batch_item SET status=?, error=?, settled_at=?,
                  repair_problem=COALESCE(?, repair_problem) WHERE custom_id=?",
            params = list(status, if (is.na(error)) NA_character_ else substr(error, 1, 500),
                          stage1_now(), if (status == "needs_repair") error else NA_character_,
                          it$custom_id))
}

ingest_batch <- function(con, api, b) {
  base <- file.path(BATCH_DIR, gsub("[^A-Za-z0-9_.-]", "_", b$batch_key))
  out_path <- if (!is.na(b$output_file_id))
    api$download(b$output_file_id, paste0(base, ".output.jsonl")) else NA_character_
  err_path <- if (!is.na(b$error_file_id))
    api$download(b$error_file_id, paste0(base, ".error.jsonl")) else NA_character_
  res <- c(read_jsonl(out_path), read_jsonl(err_path))
  by_id <- setNames(res, vapply(res, function(l) l$custom_id %||% "", character(1)))

  items <- dbGetQuery(con, "SELECT * FROM annotation_batch_item
                            WHERE batch_key=? AND status='pending'", params = list(b$batch_key))
  batch_err <- if (!is.na(b$remote_errors_json)) b$remote_errors_json else
    sprintf("batch %s with no result for this request", b$remote_status)
  tally <- list()
  for (i in seq_len(nrow(items))) {
    it <- items[i, ]
    l <- by_id[[it$custom_id]]
    body <- l$response$body
    code <- as.integer(l$response$status_code %||% NA)

    dbWithTransaction(con, {
      if (!identical(attempt_status(con, it$attempt_id), "in_progress")) {
        settle_item(con, it, "superseded", "attempt no longer in_progress at ingest")
        outcome <- "superseded"
      } else if (is.null(l)) {
        finish_annotation_attempt(con, it$attempt_id, "request_failed", 0, batch_err)
        settle_item(con, it, "request_failed", batch_err)
        outcome <- "request_failed"
      } else if (!isTRUE(code == 200L) || is.null(body)) {
        e <- line_error(l)
        finish_annotation_attempt(con, it$attempt_id, "request_failed", 0, e)
        settle_item(con, it, "request_failed", e)
        outcome <- "request_failed"
      } else {
        pr <- parse_label_reply(suppressWarnings(extract_reply(body)))
        if (!is.null(pr$parsed)) {
          raw <- toJSON(pr$parsed, auto_unbox = TRUE, null = "null")
          store_row(con, it$gse, it$organism, it$n_samples, pr$parsed, raw, it$brief_hash,
                    series_type = it$series_type)
          finish_annotation_attempt(con, it$attempt_id, "ok", 0)
          settle_item(con, it, "ok")
          outcome <- "ok"
        } else if (it$round < BATCH_MAX_ROUND) {
          finish_annotation_attempt(con, it$attempt_id, "repair_requested", 0, pr$problem)
          settle_item(con, it, "needs_repair", pr$problem)
          outcome <- "needs_repair"
        } else if (gse_done(con, it$gse)) {
          # Never replace an ok label with a failure.
          finish_annotation_attempt(con, it$attempt_id, "llm_fail", 0, pr$problem)
          settle_item(con, it, "superseded", "repair failed but an ok label already exists")
          outcome <- "superseded"
        } else {
          store_row(con, it$gse, it$organism, it$n_samples, list(), NA, it$brief_hash,
                    "llm_fail", pr$problem, series_type = it$series_type)
          finish_annotation_attempt(con, it$attempt_id, "llm_fail", 0, pr$problem)
          settle_item(con, it, "llm_fail", pr$problem)
          outcome <- "llm_fail"
        }
      }
      tally[[outcome]] <- (tally[[outcome]] %||% 0L) + 1L
    })
    # Usage is logged only after the item settled, so a re-ingest (which sees only
    # still-pending items) can never log one request twice.
    if (!is.null(body)) batch_usage(body, if (isTRUE(code == 200L)) "ok" else
      paste0("http_", code), b$run_id)
  }
  dbExecute(con, "UPDATE annotation_batch SET status='ingested', ingested_at=? WHERE batch_key=?",
            params = list(stage1_now(), b$batch_key))
  msg("  ingested %s (%s): %s", b$batch_key, b$remote_status,
      if (length(tally)) paste(sprintf("%s %d", names(tally), unlist(tally)), collapse = ", ")
      else "no pending items")
  invisible(tally)
}

# ---------------------------------------------------------------- orchestration --

# One pass: ingest finished batches, queue repairs, prepare fresh work (once per
# invocation), submit anything prepared. Returns the number of batches in flight.
batch_step <- function(con, geo, api, gses, state) {
  for (k in current_batches(con, "submitted")$batch_key) {
    b <- current_batches(con, "submitted"); b <- b[b$batch_key == k, ]
    r <- poll_batch(con, api, b)
    if (r$status %in% BATCH_REMOTE_TERMINAL) {
      b <- current_batches(con, "submitted"); b <- b[b$batch_key == k, ]
      ingest_batch(con, api, b)
    } else if (!identical(state$last_status[[k]], r$status) || state$verbose_poll) {
      rc <- r$request_counts
      msg("  %s: %s (%s/%s done, %s failed)", k, r$status, rc$completed %||% "?",
          rc$total %||% "?", rc$failed %||% "?")
      state$last_status[[k]] <- r$status
    }
  }

  rep <- repair_candidates(con)
  rep <- rep[rep$gse %in% gses, , drop = FALSE]
  # A GSE labelled ok since its first reply failed (e.g. by a synchronous run) needs
  # no repair; repairing it could only overwrite a good row with llm_fail.
  already <- rep$gse[rep$gse %in% current_annotation_done(con)]
  for (g in already) settle_repair_items(con, g, "superseded", "labelled ok before repair")
  rep <- rep[!rep$gse %in% already, , drop = FALSE]
  if (nrow(rep)) {
    msg("=== preparing repair round for %d GSE(s) ===", nrow(rep))
    prepare_batches(con, geo, rep$gse, round = 2L, repairs = rep)
  }

  if (!state$fresh_prepared) {
    done <- current_annotation_done(con)
    todo <- setdiff(gses, c(done, inflight_gses(con), repair_candidates(con)$gse))
    msg("=== batch annotate (%s): %d in list, %d terminal, %d in flight, %d to send ===",
        PROMPT_VARIANT, length(gses), sum(gses %in% done),
        sum(gses %in% inflight_gses(con)), length(todo))
    if (length(todo)) {
      t0 <- Sys.time()
      prepare_batches(con, geo, todo, round = 1L)
      msg("  briefs built in %.0fs", as.numeric(difftime(Sys.time(), t0, units = "secs")))
    }
    state$fresh_prepared <- TRUE
  }

  for (k in current_batches(con, "prepared")$batch_key) {
    b <- current_batches(con, "prepared"); b <- b[b$batch_key == k, ]
    submit_batch(con, api, b)
  }
  nrow(current_batches(con, c("prepared", "submitted")))
}

batch_run <- function(gses, wait = FALSE, api = NULL, geo = NULL,
                      poll_seconds = BATCH_POLL_SECONDS, sleep = Sys.sleep,
                      report = NULL) {
  if (llm_provider(ANNOT_MODEL) != "openai")
    stop("Batch transport is implemented for OpenAI-direct models only; ", ANNOT_MODEL,
         " routes to ", llm_provider(ANNOT_MODEL), call. = FALSE)
  run_lock <- acquire_annotation_lock(STORE_DB)
  on.exit(filelock::unlock(run_lock), add = TRUE)
  # The retry report is owned by whoever holds the lock: registered only now, so a
  # process refused the lock never overwrites the active runner's report.
  if (!is.null(report)) on.exit(invisible(try({
    r <- write_annotation_retry_report(
      STORE_DB, gses, report$tsv, report$txt, ANNOT_MODEL, ANNOT_REASONING,
      LABEL_SCHEMA_VER, VOCAB_VER, PROMPT_VARIANT, GEOMETADB_SNAPSHOT)
    msg("=== retry report: %d unresolved -> %s ===", nrow(r$rows), r$list_path)
  }, silent = TRUE)), add = TRUE, after = FALSE)
  if (is.null(api)) api <- openai_batch_api()
  if (is.null(geo)) { geo <- open_geometadb(); on.exit(dbDisconnect(geo), add = TRUE) }
  con <- dbConnect(SQLite(), STORE_DB)
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "PRAGMA journal_mode=WAL"); dbExecute(con, "PRAGMA busy_timeout=120000")
  init_batch_store(con)

  state <- new.env(); state$fresh_prepared <- FALSE; state$last_status <- list()
  state$verbose_poll <- FALSE
  repeat {
    n <- batch_step(con, geo, api, gses, state)
    pending_repair <- nrow(repair_candidates(con)[repair_candidates(con)$gse %in% gses, , drop = FALSE])
    if (n == 0L && pending_repair == 0L) break
    if (!wait) { msg("=== %d batch(es) in flight; re-run to continue ===", n); break }
    sleep(poll_seconds)
  }
  invisible(n)
}

batch_status <- function() {
  con <- dbConnect(SQLite(), STORE_DB, flags = SQLITE_RO); on.exit(dbDisconnect(con))
  if (!dbExistsTable(con, "annotation_batch")) { cat("no batches\n"); return(invisible()) }
  b <- current_batches(con)
  if (!nrow(b)) { cat("no batches for the current provenance\n"); return(invisible()) }
  it <- dbGetQuery(con, "SELECT batch_key, status, COUNT(*) n FROM annotation_batch_item
                         GROUP BY 1,2")
  for (i in seq_len(nrow(b))) {
    s <- it[it$batch_key == b$batch_key[i], ]
    cat(sprintf("%s  r%d p%02d  %-9s remote=%-11s n=%d  items: %s\n", b$batch_key[i],
                b$round[i], b$part[i], b$status[i],
                if (is.na(b$remote_status[i])) "-" else b$remote_status[i],
                b$n_requests[i], paste(sprintf("%s %d", s$status, s$n), collapse = ", ")))
  }
}

batch_main <- function(args = commandArgs(trailingOnly = TRUE)) {
  cmd <- if (length(args)) args[[1]] else ""
  if (cmd == "status") return(batch_status())
  if (cmd != "run" || length(args) < 2)
    stop("usage: annotate_batch.R run <list.txt> [--wait] | status", call. = FALSE)
  gses <- unique(toupper(trimws(readLines(args[[2]], warn = FALSE))))
  gses <- gses[grepl("^GSE[0-9]+$", gses)]
  wait <- "--wait" %in% args
  retry_report <- Sys.getenv("ANNOT_RETRY_REPORT", "results/annotation_retry.tsv")
  retry_list <- Sys.getenv("ANNOT_RETRY_LIST", sub("\\.[^.]*$", ".txt", retry_report))
  batch_run(gses, wait = wait, report = list(tsv = retry_report, txt = retry_list))
}

if (sys.nframe() == 0L && !interactive()) batch_main()
