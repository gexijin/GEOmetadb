#!/usr/bin/env Rscript

# Hermetic checks for provider routing in chat_azure.R, the usage-log header
# migration, and provider/tier pricing in llm_cost.R. No network, no API key use.

source("R/chat_azure.R")
source("R/llm_cost.R")   # inert when sourced: defines read_usage/read_rates/cost_of

assert <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("ok -", label, "\n")
}
eq <- function(a, b, label) assert(identical(a, b), label)
near <- function(a, b, label, tol = 1e-9) assert(isTRUE(abs(a - b) < tol), label)
fails <- function(expr, pattern, label) {
  err <- tryCatch({ force(expr); NULL }, error = function(e) conditionMessage(e))
  assert(!is.null(err) && grepl(pattern, err), label)
}

# ----------------------------------------------------------------- routing --
eq(llm_provider("gpt-6.2-sol", forced = ""), "openai", "gpt-6.2-sol routes to OpenAI direct")
eq(llm_provider("gpt-5.6-sol", forced = ""), "azure", "gpt-5.6-sol stays on Azure")
eq(llm_provider("gpt-5.6-luna", forced = ""), "azure", "an unlisted model defaults to Azure")
eq(llm_provider("gpt-5.6-sol", forced = "openai"), "openai", "GEOMINE_LLM_PROVIDER forces a provider")
fails(llm_provider("gpt-5.6-sol", forced = "bedrock"), "must be one of", "an unknown forced provider is refused")
eq(llm_api_key_var("openai"), "OPENAI_API_KEY", "OpenAI reads OPENAI_API_KEY")
eq(llm_api_key_var("azure"), "AZURE_API_KEY", "Azure reads AZURE_API_KEY")

# ------------------------------------------------------------ request parity --
msgs <- list(list(role = "system", content = "S"), list(role = "user", content = "U"))
b_oa <- llm_request_body(msgs, "gpt-6.2-sol", 3000L, "low", provider = "openai",
                         prompt_cache_key = "k1")
b_az <- llm_request_body(msgs, "gpt-6.2-sol", 3000L, "low", provider = "azure",
                         prompt_cache_key = "k1")
eq(b_oa[setdiff(names(b_oa), "store")], b_az,
   "request body is identical across providers apart from store")
eq(b_oa$store, FALSE, "OpenAI requests default to store=false")
assert(is.null(b_az$store), "Azure requests are unchanged (no store field)")
eq(llm_request_body(msgs, "m", 10L, provider = "openai", store = TRUE)$store, TRUE,
   "an explicit store value is respected")
eq(b_oa$reasoning, list(effort = "low"), "reasoning effort is the nested Responses form")
eq(b_oa$max_output_tokens, 3000L, "max_output_tokens is an integer cap")
assert(is.null(llm_request_body(msgs, "m", 10L, provider = "openai")$reasoning),
       "NULL effort omits the reasoning object")

r_oa <- llm_base_request("openai", "dummy-key")
eq(r_oa$url, "https://api.openai.com/v1/responses", "OpenAI URL is /v1/responses with no api-version")
r_az <- llm_base_request("azure", "dummy-key", endpoint = "https://x.example.com",
                         api_version = "2025-04-01-preview")
eq(r_az$url, "https://x.example.com/openai/responses?api-version=2025-04-01-preview",
   "Azure URL keeps the deployment path and api-version")
fails(llm_base_request("bedrock", "k"), "unknown LLM provider", "an unknown provider has no request")

local({
  old <- Sys.getenv("OPENAI_API_KEY", unset = NA)
  Sys.unsetenv("OPENAI_API_KEY")
  on.exit(if (!is.na(old)) Sys.setenv(OPENAI_API_KEY = old))
  fails(chat_azure("hi", model = "gpt-6.2-sol"), "OPENAI_API_KEY is not set",
        "a missing OpenAI key fails before any request, naming the right variable")
})

# --------------------------------------------------------------- usage rows --
parsed <- list(usage = list(
  input_tokens = 1000L, output_tokens = 200L, total_tokens = 1200L,
  input_tokens_details = list(cached_tokens = 600L, cache_write_tokens = 300L,
    cache_write_tokens_details = list(ttl_30m_tokens = 100L, ttl_12h_tokens = 200L)),
  output_tokens_details = list(reasoning_tokens = 50L)))
row <- usage_row(parsed, "gpt-6.2-sol", "low", "ok", 1.25, provider = "openai", tier = "batch")
eq(length(row), length(USAGE_COLS), "a usage row has one field per column")
names(row) <- USAGE_COLS
eq(unname(row[c("provider", "tier", "cache_write_tokens", "cache_write_30m_tokens",
                "cache_write_12h_tokens")]), c("openai", "batch", "300", "100", "200"),
   "provider, tier and cache-write tokens are logged")
eq(unname(row["cached_tokens"]), "600", "cached tokens are logged as before")

# ------------------------------------------------------ usage header upgrade --
tmp <- tempfile(fileext = ".tsv")
old_cols <- USAGE_COLS[1:12]
writeLines(c(paste(old_cols, collapse = "\t"),
             paste(c("r1", "2026-09-19 10:00:00", "annotate", "gpt-5.6-sol", "low",
                     "1000", "500", "100", "10", "1100", "2.0", "ok"), collapse = "\t")), tmp)
eq(ensure_usage_header(tmp), TRUE, "an old 12-column header is migrated")
eq(strsplit(readLines(tmp, n = 1), "\t")[[1]], USAGE_COLS, "the migrated header is the full column set")
eq(length(readLines(tmp)), 2L, "migration keeps every existing row")
eq(ensure_usage_header(tmp), FALSE, "a current header is left alone")
log_usage(parsed, "gpt-6.2-sol", "low", "ok", 1.0, provider = "openai", tier = "standard",
          path = tmp)
u <- read_usage(tmp)
eq(nrow(u), 2L, "old and new rows read back together")
eq(u$provider, c("azure", "openai"), "a pre-migration row reads as provider azure")
eq(u$tier, c("standard", "standard"), "a pre-migration row reads as tier standard")
eq(u$cache_write_tokens, c(0, 300), "missing cache-write counts read as zero")
writeLines(c("run_id\tts\tmodel"), tmp2 <- tempfile())
fails(ensure_usage_header(tmp2), "not a prefix", "a foreign header is refused, not overwritten")
fresh <- tempfile()
ensure_usage_header(fresh)
eq(strsplit(readLines(fresh, n = 1), "\t")[[1]], USAGE_COLS, "a new log gets the full header")

# ------------------------------------------------------------------ pricing --
rates <- read_rates("config/llm_rates.csv")
# Azure gpt-5.6-sol, no cache writes: 400 fresh * 5 + 600 cached * 0.5 + 100 out * 30.
near(cost_of(rates, "azure", "gpt-5.6-sol", "standard", 1000, 600, 100),
     (400 * 5 + 600 * 0.5 + 100 * 30) / 1e6, "Azure gpt-5.6-sol prices as before")
# OpenAI gpt-6.2-sol standard with writes: fresh = 1000-600-300 = 100.
near(cost_of(rates, "openai", "gpt-6.2-sol", "standard", 1000, 600, 200, 300, 100, 200),
     (100 * 2 + 600 * 0.1 + 100 * 2.5 + 200 * 5 + 200 * 10) / 1e6,
     "OpenAI standard bills cache writes at their TTL rate instead of the input rate")
near(cost_of(rates, "openai", "gpt-6.2-sol", "batch", 1000, 600, 200, 300, 100, 200),
     cost_of(rates, "openai", "gpt-6.2-sol", "standard", 1000, 600, 200, 300, 100, 200) / 2,
     "Batch is exactly half of standard for gpt-6.2-sol")
near(cost_of(rates, "openai", "gpt-6.2-sol", "standard", 1000, 0, 0, 300, 0, 0),
     (700 * 2 + 300 * 5) / 1e6, "writes with no TTL split are billed at the 12h rate")
assert(is.na(cost_of(rates, "openai", "gpt-5.6-sol", "standard", 1, 0, 1)),
       "an unpriced provider/model/tier is NA, not $0")
dup <- tempfile(fileext = ".csv")
writeLines(c("provider,model,tier,input_usd_per_1m,cached_input_usd_per_1m,output_usd_per_1m",
             "azure,m,standard,1,,1", "azure,m,standard,2,,2"), dup)
fails(read_rates(dup), "duplicate", "duplicate provider/model/tier rates are refused")
legacy <- tempfile(fileext = ".csv")
writeLines(c("model,input_usd_per_1m,cached_input_usd_per_1m,output_usd_per_1m",
             "gpt-5.6-sol,5.00,0.50,30.00"), legacy)
near(cost_of(read_rates(legacy), "azure", "gpt-5.6-sol", "standard", 1000, 600, 100),
     (400 * 5 + 600 * 0.5 + 100 * 30) / 1e6, "a pre-Nov-2026 rate file reads as azure/standard")

cat("all llm-provider tests passed\n")
