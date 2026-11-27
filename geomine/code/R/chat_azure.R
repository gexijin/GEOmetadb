#!/usr/bin/env Rscript

# chat_azure.R — call an OpenAI-family model (Azure-hosted or OpenAI direct) and
# return the text.
#
# One function, chat_azure(), wraps a POST to a Responses API endpoint. The name is
# historical: every pipeline call site goes through it, so it now routes by
# PROVIDER rather than being Azure-only. The provider is resolved from the model
# name (llm_provider()): models listed in OPENAI_DIRECT_MODELS go to
# api.openai.com with OPENAI_API_KEY; everything else goes to the Azure resource
# with AZURE_API_KEY. The request BODY is identical across providers — same input,
# max_output_tokens, reasoning, prompt_cache_key — so a prompt behaves the same
# wherever it is sent. Keys are read from the environment and sent as bearer
# tokens; nothing about a key is ever printed or returned.
#
# Usage (interactive):
#   source("R/chat_azure.R")
#   chat_azure("I am going to Paris, what should I see?")
#
#   # multi-turn: pass a list of role/content messages instead of a string
#   chat_azure(list(
#     list(role = "system", content = "You are a terse travel guide."),
#     list(role = "user",   content = "Three things to see in Paris?")
#   ))
#
#   # get the parsed response object instead of just the text
#   chat_azure("Hello", raw = TRUE)

suppressPackageStartupMessages({
  library(httr2)
  library(jsonlite)
  library(filelock)
})

# ------------------------------------------------------------------ config --

# The resource endpoint. Override per call with the `endpoint` argument, or
# globally by setting the AZURE_OPENAI_ENDPOINT environment variable.
AZURE_ENDPOINT <- Sys.getenv(
  "AZURE_OPENAI_ENDPOINT",
  "https://gexij-m7zjh4bo-eastus2.cognitiveservices.azure.com"
)

AZURE_API_VERSION <- "2025-04-01-preview"
AZURE_DEFAULT_MODEL <- "gpt-5.6-luna"

# OpenAI direct. Models are routed here BY NAME, and only by deliberate listing: a
# model that exists on both providers must not silently change billing account,
# quota, or data terms because someone typed its name. GEOMINE_LLM_PROVIDER forces
# a provider for every call in the process (an experiment, not a production path).
OPENAI_BASE_URL <- Sys.getenv("OPENAI_BASE_URL", "https://api.openai.com/v1")
OPENAI_DIRECT_MODELS <- c("gpt-6.2-sol")
LLM_PROVIDERS <- c("azure", "openai")

llm_provider <- function(model, forced = Sys.getenv("GEOMINE_LLM_PROVIDER", "")) {
  if (nzchar(forced)) {
    if (!forced %in% LLM_PROVIDERS)
      stop("GEOMINE_LLM_PROVIDER must be one of: ", paste(LLM_PROVIDERS, collapse = ", "),
           call. = FALSE)
    return(forced)
  }
  if (model %in% OPENAI_DIRECT_MODELS) "openai" else "azure"
}

llm_api_key_var <- function(provider)
  switch(provider, azure = "AZURE_API_KEY", openai = "OPENAI_API_KEY",
         stop("unknown LLM provider: ", provider, call. = FALSE))

# Retry bounds. Env-overridable so a throughput experiment needs no source edit —
# editing the file to tune a run changes the code mid-experiment, which is how the
# reasoning-tier comparison got confounded once already (annotate_gse.R:70-91).
#
# AZURE_TIMEOUT is read per call (see the `timeout` default) rather than here, so
# it can vary by stage; these two bound what happens AFTER a timeout fires.
AZURE_MAX_TRIES   <- as.integer(Sys.getenv("AZURE_MAX_TRIES", "3"))
AZURE_MAX_BACKOFF <- as.numeric(Sys.getenv("AZURE_MAX_BACKOFF", "8"))
AZURE_MAX_RETRY_AFTER <- as.numeric(Sys.getenv(
  "AZURE_MAX_RETRY_AFTER", as.character(AZURE_MAX_BACKOFF)))
if (is.na(AZURE_MAX_TRIES) || AZURE_MAX_TRIES < 1L)
  stop("AZURE_MAX_TRIES must be a positive integer", call. = FALSE)
if (!is.finite(AZURE_MAX_BACKOFF) || AZURE_MAX_BACKOFF < 0)
  stop("AZURE_MAX_BACKOFF must be non-negative", call. = FALSE)
if (!is.finite(AZURE_MAX_RETRY_AFTER) || AZURE_MAX_RETRY_AFTER < 0)
  stop("AZURE_MAX_RETRY_AFTER must be non-negative", call. = FALSE)

# Worker-local admission control. Each persistent annotation worker remembers the
# most recent Azure quota headers it saw. When either remaining bucket drops below
# the target reserve, its next request waits for a proportional part of the reset
# window. This deliberately complements, rather than replaces, server-side 429
# handling: workers do not share memory, but the same global headers make them all
# back off as the deployment approaches its limit.
AZURE_RATE_TARGET   <- as.numeric(Sys.getenv("AZURE_RATE_TARGET", "0.85"))
AZURE_RATE_MAX_WAIT <- as.numeric(Sys.getenv("AZURE_RATE_MAX_WAIT", "30"))
if (!is.finite(AZURE_RATE_TARGET) || AZURE_RATE_TARGET <= 0 || AZURE_RATE_TARGET >= 1)
  stop("AZURE_RATE_TARGET must be between 0 and 1", call. = FALSE)
if (!is.finite(AZURE_RATE_MAX_WAIT) || AZURE_RATE_MAX_WAIT < 0)
  stop("AZURE_RATE_MAX_WAIT must be non-negative", call. = FALSE)

# ------------------------------------------------------------ usage logging --
#
# Every LLM call in the pipeline goes through chat_azure(), so logging token
# usage here — rather than at each call site — captures all of it with no
# per-stage bookkeeping. One append-only TSV row per API call.
#
# A forked worker cannot hand an in-memory counter back to the parent, so each
# process appends its own row. File locks below keep those concurrent writes
# intact even when many fast failures finish at the same instant.
#
# GEOMINE_RUN_ID groups the rows of one pipeline invocation (run_all.sh sets it);
# GEOMINE_STAGE labels which program made the call. Summarise with R/llm_cost.R.
USAGE_LOG <- Sys.getenv("GEOMINE_USAGE_LOG", "results/llm_usage.tsv")
# The last five columns were appended in Nov 2026 when OpenAI-direct and Batch
# pricing arrived: the same model name is priced differently per provider and per
# tier, and OpenAI bills prompt-cache WRITES separately. Rows written before then
# have 12 fields; readers must use fill=TRUE and treat a blank provider as "azure"
# and a blank tier as "standard" (that is what every pre-Nov-2026 call was).
USAGE_COLS <- c("run_id", "ts", "stage", "model", "effort", "input_tokens",
                "cached_tokens", "output_tokens", "reasoning_tokens",
                "total_tokens", "elapsed_s", "status",
                "provider", "tier", "cache_write_tokens",
                "cache_write_30m_tokens", "cache_write_12h_tokens")

# Rewrite an older, shorter header in place (rows untouched) so new rows and the
# header agree. Called under the log lock; atomic via a temp file + rename.
ensure_usage_header <- function(path) {
  if (!file.exists(path)) {
    cat(paste(USAGE_COLS, collapse = "\t"), "\n", sep = "", file = path)
    return(invisible(TRUE))
  }
  con <- file(path, "r"); first <- readLines(con, n = 1L, warn = FALSE); close(con)
  have <- strsplit(first %||% "", "\t", fixed = TRUE)[[1]]
  if (identical(have, USAGE_COLS)) return(invisible(FALSE))
  if (!identical(have, USAGE_COLS[seq_along(have)]))
    stop("usage log header is not a prefix of USAGE_COLS: ", path, call. = FALSE)
  lines <- readLines(path, warn = FALSE)
  lines[[1]] <- paste(USAGE_COLS, collapse = "\t")
  tmp <- paste0(path, ".tmp-", Sys.getpid())
  writeLines(lines, tmp)
  if (!file.rename(tmp, path)) stop("could not migrate usage log header", call. = FALSE)
  invisible(TRUE)
}

# Stable within one Rscript invocation, so an unset GEOMINE_RUN_ID still groups
# that program's calls instead of scattering them across one run_id per call.
.fallback_run_id <- format(Sys.time(), "%Y%m%d-%H%M%S")

# cat(..., append=TRUE) is not a single atomic write: under a burst of immediate
# HTTP errors, two forked workers can concatenate rows. Serialize the two tiny log
# appends with an OS file lock. Accounting remains best-effort and can never break
# the pipeline if locking itself fails.
with_log_lock <- function(path, code) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  lk <- lock(paste0(path, ".lock"), timeout = 120000)
  if (is.null(lk)) stop("timed out locking ", path, call. = FALSE)
  on.exit(unlock(lk))
  force(code)
}

# Quota telemetry is separate from the stable token-usage TSV schema. Keeping it
# separate avoids changing every historical usage row while still making scaling
# experiments explainable after the fact.
RATE_LOG <- Sys.getenv("GEOMINE_RATE_LOG", "results/llm_rate.tsv")
RATE_COLS <- c("run_id", "ts", "pid", "status",
               "limit_requests", "remaining_requests", "reset_requests_s",
               "limit_tokens", "remaining_tokens", "reset_tokens_s")
RETRY_LOG <- Sys.getenv("GEOMINE_RETRY_LOG", "results/llm_retry.tsv")
RETRY_COLS <- c("run_id", "ts", "stage", "pid", "model", "effort",
                "event", "try", "delay_s")
.azure_rate_state <- new.env(parent = emptyenv())
.azure_rate_state$not_before <- as.POSIXct(NA)

.header_num <- function(resp, name) {
  x <- resp_header(resp, name)
  if (is.null(x) || !length(x)) return(NA_real_)
  suppressWarnings(as.numeric(x[[1]]))
}

# Azure reset headers have appeared as bare seconds and as compact durations such
# as "1s", "250ms" and "1m30s". Parse all of them into seconds.
.header_seconds <- function(resp, name) {
  x <- resp_header(resp, name)
  if (is.null(x) || !length(x)) return(NA_real_)
  x <- tolower(trimws(x[[1]]))
  bare <- suppressWarnings(as.numeric(x))
  if (!is.na(bare)) return(bare)
  parts <- regmatches(x, gregexpr("[0-9.]+(?:ms|s|m|h)", x, perl = TRUE))[[1]]
  if (!length(parts) || identical(parts, "")) return(NA_real_)
  sum(vapply(parts, function(p) {
    unit <- sub("^[0-9.]+", "", p)
    val  <- suppressWarnings(as.numeric(sub("(ms|s|m|h)$", "", p)))
    val * switch(unit, ms = 0.001, s = 1, m = 60, h = 3600, NA_real_)
  }, numeric(1)))
}

.rate_values <- function(resp) list(
  limit_requests     = .header_num(resp, "x-ratelimit-limit-requests"),
  remaining_requests = .header_num(resp, "x-ratelimit-remaining-requests"),
  reset_requests_s   = .header_seconds(resp, "x-ratelimit-reset-requests"),
  limit_tokens       = .header_num(resp, "x-ratelimit-limit-tokens"),
  remaining_tokens   = .header_num(resp, "x-ratelimit-remaining-tokens"),
  reset_tokens_s     = .header_seconds(resp, "x-ratelimit-reset-tokens"))

log_rate <- function(resp, path = RATE_LOG) {
  if (!nzchar(path)) return(invisible(NULL))
  v <- .rate_values(resp)
  if (all(vapply(v, is.na, logical(1)))) return(invisible(NULL))
  val <- function(x) if (is.na(x)) "" else format(x, scientific = FALSE, trim = TRUE)
  row <- c(Sys.getenv("GEOMINE_RUN_ID", .fallback_run_id),
           format(Sys.time(), "%Y-%m-%d %H:%M:%S"), Sys.getpid(), resp_status(resp),
           vapply(v, val, character(1)))
  tryCatch({
    with_log_lock(path, {
      if (!file.exists(path))
        cat(paste(RATE_COLS, collapse = "\t"), "\n", sep = "", file = path, append = TRUE)
      cat(paste(row, collapse = "\t"), "\n", sep = "", file = path, append = TRUE)
    })
  }, error = function(e) NULL)
  invisible(NULL)
}

update_rate_state <- function(resp) {
  v <- .rate_values(resp)
  reserve <- 1 - AZURE_RATE_TARGET
  waits <- numeric(0)
  for (kind in c("requests", "tokens")) {
    lim <- v[[paste0("limit_", kind)]]
    rem <- v[[paste0("remaining_", kind)]]
    reset <- v[[paste0("reset_", kind, "_s")]]
    if (!is.finite(lim) || lim <= 0 || !is.finite(rem) || !is.finite(reset)) next
    fraction <- rem / lim
    if (fraction < reserve) {
      pressure <- (reserve - fraction) / reserve
      waits <- c(waits, reset * pressure)
    }
  }
  if (length(waits)) {
    delay <- min(max(waits), AZURE_RATE_MAX_WAIT)
    .azure_rate_state$not_before <- Sys.time() + delay
  } else {
    .azure_rate_state$not_before <- as.POSIXct(NA)
  }
  invisible(NULL)
}

wait_for_rate_capacity <- function() {
  at <- .azure_rate_state$not_before
  if (length(at) && !is.na(at)) {
    delay <- as.numeric(difftime(at, Sys.time(), units = "secs"))
    if (is.finite(delay) && delay > 0) Sys.sleep(min(delay, AZURE_RATE_MAX_WAIT))
  }
  invisible(NULL)
}

# httr2 understands Retry-After but Azure commonly returns retry-after-ms.
# Return the requested delay here; chat_azure() refuses a delay above the
# configured ceiling instead of parking a paid-work worker for minutes. The
# unit's durable attempt then becomes request_failed and the bulk retry list can
# schedule it later, after the deployment has recovered.
azure_retry_after <- function(resp) {
  ms <- .header_num(resp, "retry-after-ms")
  if (is.finite(ms)) return(ms / 1000)
  sec <- .header_num(resp, "Retry-After")
  if (is.finite(sec)) sec else NA_real_
}

log_retry <- function(model, effort, event, try, delay,
                      path = RETRY_LOG) {
  if (!nzchar(path)) return(invisible(NULL))
  val <- function(x) if (length(x) != 1L || is.na(x)) "" else as.character(x)
  row <- c(
    Sys.getenv("GEOMINE_RUN_ID", .fallback_run_id),
    format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
    Sys.getenv("GEOMINE_STAGE", "adhoc"), Sys.getpid(), model,
    effort %||% "default", event, val(as.integer(try)),
    if (length(delay) != 1L || is.na(delay)) "" else sprintf("%.3f", delay))
  tryCatch({
    with_log_lock(path, {
      if (!file.exists(path))
        cat(paste(RETRY_COLS, collapse = "\t"), "\n", sep = "", file = path,
            append = TRUE)
      cat(paste(row, collapse = "\t"), "\n", sep = "", file = path, append = TRUE)
    })
  }, error = function(e) NULL)
  invisible(NULL)
}

usage_row <- function(parsed, model, effort, status, elapsed,
                      provider = "azure", tier = "standard") {
  u <- tryCatch(parsed$usage, error = function(e) NULL)
  num <- function(x) if (is.null(x) || !length(x)) 0L else as.integer(x[[1]])
  d <- u$input_tokens_details
  c(
    Sys.getenv("GEOMINE_RUN_ID", .fallback_run_id),
    format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
    Sys.getenv("GEOMINE_STAGE", "adhoc"),
    model,
    effort %||% "default",
    num(u$input_tokens),
    num(d$cached_tokens),
    num(u$output_tokens),
    num(u$output_tokens_details$reasoning_tokens),
    num(u$total_tokens),
    sprintf("%.1f", elapsed),
    status,
    provider,
    tier,
    num(d$cache_write_tokens),
    num(d$cache_write_tokens_details$ttl_30m_tokens),
    num(d$cache_write_tokens_details$ttl_12h_tokens))
}

log_usage <- function(parsed, model, effort, status, elapsed,
                      provider = "azure", tier = "standard",
                      path = USAGE_LOG) {
  if (!nzchar(path)) return(invisible(NULL))
  row <- usage_row(parsed, model, effort, status, elapsed, provider, tier)
  tryCatch({
    with_log_lock(path, {
      ensure_usage_header(path)
      cat(paste(row, collapse = "\t"), "\n", sep = "", file = path, append = TRUE)
    })
  }, error = function(e) NULL)   # accounting must never break a pipeline run
  invisible(NULL)
}

# --------------------------------------------------------------- function ---

#' Send a chat request to an Azure OpenAI model
#'
#' @param input       A single character string (treated as one user message),
#'                    or a list of message objects each with `role` and
#'                    `content`.
#' @param model       Deployment / model name (default: gpt-5.6-luna).
#' @param max_tokens  Cap on completion tokens.
#' @param endpoint    Base URL; NULL uses the provider default (AZURE_ENDPOINT or
#'                    OPENAI_BASE_URL).
#' @param api_version API version query parameter (Azure only).
#' @param api_key     Bearer token; NULL reads AZURE_API_KEY or OPENAI_API_KEY
#'                    according to the provider.
#' @param provider    "azure" or "openai"; defaults to llm_provider(model).
#' @param raw         If TRUE, return the parsed JSON response list rather than
#'                    just the extracted assistant text.
#' @param reasoning_effort  For GPT-5-family reasoning models: how hard to think
#'                    — one of "none", "minimal", "low", "medium", "high" (model-
#'                    dependent). Lower is faster and cheaper. The Responses API
#'                    takes this as a nested `reasoning: {effort: ...}` object
#'                    (Chat Completions uses a flat `reasoning_effort`). NULL
#'                    omits it, leaving the model default.
#' @param ...         Extra fields merged into the JSON request body
#'                    (e.g. temperature = 0.2).
#' @param max_tries   Maximum HTTP attempts, including the first request.
#' @param max_backoff Maximum jittered retry delay in seconds.
#' @param max_retry_after Maximum accepted server Retry-After delay. A larger
#'                    delay fails fast so the durable work queue can retry later.
#' @param max_retry_seconds Total httr2 retry-loop deadline. NULL derives a
#'                    bound from attempts, the per-attempt timeout, and backoff.
#' @return The assistant's reply as a character string, or the full parsed
#'         response list when `raw = TRUE`.
# The Responses API body, identical for every provider. Exposed separately so the
# Batch path can write the exact same body into a JSONL line, and so tests can
# check provider parity without a network call.
#
# OpenAI direct defaults `store` to TRUE (responses retained server-side for 30
# days); nothing here reads them back, so OpenAI requests send store=false unless
# the caller overrides it. Azure is left untouched.
llm_request_body <- function(messages, model, max_tokens, reasoning_effort = NULL,
                             provider = llm_provider(model), ...) {
  extra <- list(...)
  if (identical(provider, "openai") && is.null(extra$store)) extra$store <- FALSE
  c(
    list(
      model = model,
      input = messages,
      max_output_tokens = as.integer(max_tokens)
    ),
    if (!is.null(reasoning_effort)) list(reasoning = list(effort = reasoning_effort)),
    extra
  )
}

# The un-retried, un-performed request for one provider.
llm_base_request <- function(provider, api_key, endpoint = NULL, api_version = NULL) {
  req <- switch(provider,
    azure = request(endpoint %||% AZURE_ENDPOINT) |>
      req_url_path_append("openai", "responses") |>
      req_url_query(`api-version` = api_version %||% AZURE_API_VERSION),
    openai = request(endpoint %||% OPENAI_BASE_URL) |>
      req_url_path_append("responses"),
    stop("unknown LLM provider: ", provider, call. = FALSE))
  req |> req_headers("Content-Type" = "application/json",
                     Authorization = paste("Bearer", api_key))
}

chat_azure <- function(input,
                       model = AZURE_DEFAULT_MODEL,
                       max_tokens = 16384L,
                       endpoint = NULL,
                       api_version = AZURE_API_VERSION,
                       api_key = NULL,
                       raw = FALSE,
                       reasoning_effort = NULL,
                       timeout = as.numeric(Sys.getenv("AZURE_TIMEOUT", "300")),
                       max_tries = AZURE_MAX_TRIES,
                       max_backoff = AZURE_MAX_BACKOFF,
                       max_retry_after = AZURE_MAX_RETRY_AFTER,
                       max_retry_seconds = NULL,
                       provider = llm_provider(model),
                       ...) {

  key_var <- llm_api_key_var(provider)
  if (is.null(api_key)) api_key <- Sys.getenv(key_var)
  if (!nzchar(api_key)) {
    stop(key_var, " is not set. Export it before calling chat_azure() with model ",
         model, " (provider ", provider, ").", call. = FALSE)
  }
  if (is.na(max_tries) || max_tries < 1L)
    stop("max_tries must be a positive integer", call. = FALSE)
  if (!is.finite(timeout) || timeout <= 0 ||
      !is.finite(max_backoff) || max_backoff < 0 ||
      !is.finite(max_retry_after) || max_retry_after < 0)
    stop("timeout and retry bounds must be finite and non-negative", call. = FALSE)
  if (is.null(max_retry_seconds))
    max_retry_seconds <- ceiling(max_tries * timeout +
      max(0L, max_tries - 1L) * max(max_backoff, max_retry_after))
  if (!is.finite(max_retry_seconds) || max_retry_seconds < 1)
    stop("max_retry_seconds must be at least one second", call. = FALSE)

  # Accept either a bare prompt string or a full messages list.
  messages <- if (is.character(input) && length(input) == 1L) {
    list(list(role = "user", content = input))
  } else if (is.list(input)) {
    input
  } else {
    stop("`input` must be a length-1 character string or a list of messages.",
         call. = FALSE)
  }

  # The /responses endpoint takes `input` (a string or a messages array) and
  # `max_output_tokens` — not the chat-completions `messages` / `max_tokens`.
  # Reasoning effort is a nested object here, not a flat `reasoning_effort`.
  body <- llm_request_body(messages, model, max_tokens, reasoning_effort,
                           provider = provider, ...)

  wait_for_rate_capacity()
  .t0 <- Sys.time()
  req <- llm_base_request(provider, api_key, endpoint, api_version) |>
    # auto_unbox so scalars serialize as JSON values, not length-1 arrays.
    req_body_json(body, auto_unbox = TRUE) |>
    # Let non-2xx responses through so we can surface the API's error message.
    req_error(is_error = function(resp) FALSE) |>
    # Bound the total time per attempt: the endpoint occasionally accepts the
    # connection but never responds, which — with no timeout — hangs a whole
    # parallel worker indefinitely. A timeout turns that into a transport failure
    # that req_retry() then retries on a fresh connection.
    req_timeout(timeout) |>
    # Bound the RETRY cost, not just the per-attempt cost. Measured on the 500-GSE
    # 1a run (hmr500, 370 calls): median 10.2s, p90 19.6s — but 17 calls (4.6%)
    # consumed 60% of all wall-clock time, clustering at ~102s, ~615s and ~1030s.
    # Those are timeout x retry multiples: with httr2's default backoff a single
    # hung call could burn ~17 minutes of a worker, and the endpoint throttles by
    # hanging rather than by returning 429, so this is the normal failure mode
    # under concurrency, not an outlier.
    #
    # Capping backoff turns the worst case into max_tries * timeout + slack
    # instead of something unbounded. The retry itself is still worth keeping: a
    # fresh connection usually succeeds immediately, which is why the ~102s
    # cluster exists at all.
    req_retry(max_tries = max_tries, max_seconds = ceiling(max_retry_seconds),
              retry_on_failure = TRUE,
              backoff = function(i) runif(1, 0, min(2^i, max_backoff)),
              after = function(resp) {
                delay <- azure_retry_after(resp)
                if (is.finite(delay) && delay > max_retry_after) {
                  log_retry(model, reasoning_effort, "deferred_retry_after",
                            NA_integer_, delay)
                  stop(sprintf(paste0(
                    "%s requested Retry-After %.3fs, above the %.3fs worker ",
                    "ceiling; deferring this unit"), provider, delay, max_retry_after),
                    call. = FALSE)
                }
                delay
              })
  resp <- withCallingHandlers(
    req_perform(req),
    httr2_retry = function(cnd) log_retry(
      model, reasoning_effort, "retry", cnd$tries, cnd$delay))

  log_rate(resp)
  update_rate_state(resp)
  parsed <- resp_body_json(resp)

  # Log before the error check so a failed call still records what it burned:
  # a 4xx/5xx after the model has already generated tokens is still billable.
  log_usage(parsed, model = model, effort = reasoning_effort,
            status = if (resp_status(resp) >= 300L)
              paste0("http_", resp_status(resp)) else "ok",
            elapsed = as.numeric(difftime(Sys.time(), .t0, units = "secs")),
            provider = provider, tier = "standard")

  if (resp_status(resp) >= 300L) {
    msg <- tryCatch(parsed$error$message, error = function(e) NULL)
    stop(sprintf("%s request failed [HTTP %d]: %s",
                 switch(provider, azure = "Azure OpenAI", openai = "OpenAI", provider),
                 resp_status(resp),
                 if (is.null(msg)) resp_body_string(resp) else msg),
         call. = FALSE)
  }

  if (isTRUE(raw)) return(parsed)

  extract_reply(parsed)
}

# Pull the assistant's text out of the response. The Azure endpoint can answer
# in either the chat-completions shape (`choices[[1]]$message$content`) or the
# newer responses shape (`output[[]]$content[[]]$text`), so try both.
extract_reply <- function(parsed) {
  # chat-completions shape
  choice <- tryCatch(parsed$choices[[1]]$message$content,
                     error = function(e) NULL)
  if (!is.null(choice) && nzchar(choice)) return(choice)

  # responses shape: convenience field first, then walk the output blocks
  if (!is.null(parsed$output_text) && nzchar(parsed$output_text)) {
    return(parsed$output_text)
  }
  texts <- character(0)
  for (item in parsed$output %||% list()) {
    for (part in item$content %||% list()) {
      if (!is.null(part$text)) texts <- c(texts, part$text)
    }
  }
  if (length(texts)) return(paste(texts, collapse = "\n"))

  warning("Could not locate assistant text in the response; returning NA. ",
          "Call with raw = TRUE to inspect the full object.", call. = FALSE)
  NA_character_
}

# Null-coalescing helper (httr2 exports one, but define locally so this file
# stands alone if sourced without attaching httr2's internals).
`%||%` <- function(x, y) if (is.null(x)) y else x

# ------------------------------------------------------------- entrypoint ---

# When run as `Rscript R/chat_azure.R "your prompt"`, print the reply.
if (sys.nframe() == 0L && !interactive()) {
  args <- commandArgs(trailingOnly = TRUE)
  if (length(args) == 0L) {
    cat("Usage: Rscript R/chat_azure.R \"your prompt\"\n")
  } else {
    cat(chat_azure(paste(args, collapse = " ")), "\n")
  }
}
