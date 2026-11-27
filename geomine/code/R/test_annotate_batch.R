#!/usr/bin/env Rscript

# Hermetic checks for the Stage-1 Batch runner (R/annotate_batch.R): request parity
# with the synchronous path, size splitting, the full prepare -> submit -> poll ->
# ingest -> repair lifecycle, idempotent re-runs, adoption of an unrecorded remote
# batch, and supersession. A fake Batch API and a fake brief builder replace OpenAI
# and GEOmetadb: no network, no key, no paid call.

tmp <- tempfile("batchtest-"); dir.create(tmp)
Sys.setenv(GEOMINE_STORE_DB = file.path(tmp, "store.sqlite"),
           GEOMINE_USAGE_LOG = file.path(tmp, "usage.tsv"),
           GEOMINE_RATE_LOG = "", GEOMINE_RETRY_LOG = "",
           ANNOT_BATCH_DIR = file.path(tmp, "batch"),
           ANNOT_MODEL = "gpt-6.2-sol", ANNOT_REASONING = "low", ANNOT_VARIANT = "1a",
           GEOMINE_RUN_ID = "test-batch-run", ANNOT_CACHE_SHARDS = "12")
suppressMessages(source("R/annotate_batch.R"))

assert <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("ok -", label, "\n")
}
eq <- function(a, b, label) assert(identical(a, b), label)
fails <- function(expr, pattern, label) {
  err <- tryCatch({ force(expr); NULL }, error = function(e) conditionMessage(e))
  assert(!is.null(err) && grepl(pattern, err), label)
}
quiet <- function(expr) suppressMessages(expr)

# ------------------------------------------------------------------ fixtures --
BRIEF_FAILS <- "GSE5"
label_input <- function(geo, gse) {         # replaces the GEOmetadb brief builder
  if (gse %in% BRIEF_FAILS) return(list(status = "brief_fail", error = "no such series"))
  if (gse == "GSE6") return(list(status = "routing_fail", error = "routing mismatch"))
  brief <- paste("BRIEF for", gse, strrep("x", 200))
  list(status = "ok", brief = brief, brief_hash = digest(brief, algo = "xxhash64"),
       organism = "Homo sapiens", n_samples = 4L, series_type = "series")
}

valid <- list(
  one_sentence_summary = "Expression profiling of human monocytes compared treated and untreated cells.",
  biological_topics = list("immune response"), conditions = list(),
  biological_materials = list(list(role = "assayed", type = "cell_type_or_population",
                                   term = "monocyte")),
  focal_entities = list(), perturbations = list(), comparison_dimensions = list(),
  data_modalities = list(list(type = "transcriptome_profiling", method = "RNA-seq",
                              resolution = "bulk")),
  design_features = list(),
  curation_status = list(status = "complete", ambiguous_fields = list()))
VALID_JSON <- as.character(toJSON(valid, auto_unbox = TRUE))
bad_enum <- valid; bad_enum$biological_materials[[1]]$type <- "primary_material"
BAD_ENUM_JSON <- as.character(toJSON(bad_enum, auto_unbox = TRUE))

response_body <- function(text) list(
  id = "resp_x", object = "response", status = "completed", created_at = 100,
  completed_at = 103,
  output = list(list(type = "reasoning", summary = list()),
                list(type = "message", content = list(list(type = "output_text", text = text)))),
  usage = list(input_tokens = 100L, output_tokens = 20L, total_tokens = 120L,
               input_tokens_details = list(cached_tokens = 40L, cache_write_tokens = 50L,
                 cache_write_tokens_details = list(ttl_30m_tokens = 50L, ttl_12h_tokens = 0L)),
               output_tokens_details = list(reasoning_tokens = 0L)))

# What the fake model does with each request, by GSE and round.
responder <- function(custom_id, body) {
  gse <- sub("^.*\\|", "", custom_id)
  round <- as.integer(sub("^.*__r([0-9]+)__.*$", "\\1", custom_id))
  ok_line <- function(text) list(id = "bl", custom_id = custom_id, error = NULL,
    response = list(status_code = 200L, request_id = "r", body = response_body(text)))
  switch(gse,
    GSE2 = if (round == 1L) ok_line("this is not json") else ok_line(VALID_JSON),
    GSE3 = ok_line(BAD_ENUM_JSON),
    GSE10 = ok_line(BAD_ENUM_JSON),
    GSE11 = ok_line(BAD_ENUM_JSON),
    GSE13 = ok_line(BAD_ENUM_JSON),
    GSE4 = list(id = "bl", custom_id = custom_id, response = NULL,
                error = list(code = "server_error", message = "boom"), .err = TRUE),
    GSE7 = list(id = "bl", custom_id = custom_id, error = NULL,
                response = list(status_code = 500L, request_id = "r",
                                body = list(error = list(code = "internal", message = "bad")))),
    ok_line(VALID_JSON))
}

fake_api <- function() {
  e <- new.env()
  e$files <- list(); e$batches <- list(); e$creates <- 0L; e$n <- 0L
  newid <- function(prefix) { e$n <- e$n + 1L; sprintf("%s_%03d", prefix, e$n) }
  e$api <- list(
    upload = function(path) { id <- newid("file"); e$files[[id]] <- readLines(path); id },
    create = function(file_id, batch_key) {
      e$creates <- e$creates + 1L
      id <- newid("batch")
      e$batches[[id]] <- list(id = id, status = "in_progress", input_file_id = file_id,
                              request_counts = list(total = length(e$files[[file_id]]),
                                                    completed = 0L, failed = 0L))
      e$batches[[id]]
    },
    retrieve = function(batch_id) e$batches[[batch_id]],
    find_by_input_file = function(file_id, since = -Inf) {
      for (b in e$batches) if (identical(b$input_file_id, file_id)) return(b)
      NULL
    },
    download = function(file_id, dest) { writeLines(e$files[[file_id]], dest); dest })
  # Finish every in-progress batch: run the responder over its input lines.
  e$complete_all <- function(status = "completed") {
    for (id in names(e$batches)) {
      b <- e$batches[[id]]
      if (b$status != "in_progress") next
      out <- character(); err <- character()
      for (ln in e$files[[b$input_file_id]]) {
        req <- fromJSON(ln, simplifyVector = FALSE)
        r <- if (status == "completed") responder(req$custom_id, req$body) else
          list(custom_id = req$custom_id, response = NULL,
               error = list(code = "batch_expired", message = "expired"), .err = TRUE)
        is_err <- isTRUE(r$.err); r$.err <- NULL
        j <- as.character(toJSON(r, auto_unbox = TRUE, null = "null"))
        if (is_err) err <- c(err, j) else out <- c(out, j)
      }
      b$status <- status
      if (length(out)) { fid <- newid("file"); e$files[[fid]] <- out; b$output_file_id <- fid }
      if (length(err)) { fid <- newid("file"); e$files[[fid]] <- err; b$error_file_id <- fid }
      e$batches[[id]] <- b
    }
  }
  e
}

store <- function() dbConnect(SQLite(), STORE_DB)
q <- function(sql, ...) { con <- store(); on.exit(dbDisconnect(con)); dbGetQuery(con, sql, ...) }

# ------------------------------------------------------------- unit pieces --
eq(split_parts(c(40, 40, 40), max_bytes = 100, max_n = 10L), c(1L, 1L, 2L),
   "parts split before exceeding the byte limit")
eq(split_parts(c(1, 1, 1, 1, 1), max_bytes = 1e6, max_n = 2L), c(1L, 1L, 2L, 2L, 3L),
   "parts split before exceeding the request limit")
fails(split_parts(c(10, 500), max_bytes = 100, max_n = 10L), "single batch request",
      "a single over-size request is refused rather than silently sent")

line <- fromJSON(batch_request_line("k|GSE1", "GSE1", "BRIEF"), simplifyVector = FALSE)
sync_body <- llm_request_body(label_messages("BRIEF"), ANNOT_MODEL, ANNOT_MAX_OUTPUT_TOKENS,
                              ANNOT_REASONING, provider = "openai",
                              prompt_cache_key = annotation_cache_key("GSE1"))
eq(line$body, fromJSON(toJSON(sync_body, auto_unbox = TRUE), simplifyVector = FALSE),
   "a Batch request body is exactly the synchronous request body")
eq(c(line$method, line$url, line$custom_id), c("POST", "/v1/responses", "k|GSE1"),
   "Batch lines target POST /v1/responses with the item's custom_id")
eq(line$body$store, FALSE, "Batch requests are not stored server-side")
rep_line <- fromJSON(batch_request_line("k|GSE1", "GSE1", "BRIEF", repair = "bad enum"),
                     simplifyVector = FALSE)
eq(length(rep_line$body$input), 3L, "a repair request appends exactly one corrective turn")
assert(grepl("failed schema validation: bad enum", rep_line$body$input[[3]]$content, fixed = TRUE),
       "the repair turn carries the validation problem, as the synchronous path does")

# ---------------------------------------------------------- full lifecycle --
gses <- c("GSE1", "GSE2", "GSE3", "GSE4", "GSE5", "GSE6", "GSE7")
fk <- fake_api()

n <- quiet(batch_run(gses, wait = FALSE, api = fk$api, geo = "fake"))
eq(n, 1L, "first pass prepares and submits one batch and leaves it in flight")
b1 <- q("SELECT * FROM annotation_batch")
eq(nrow(b1), 1L, "one batch row recorded")
eq(b1$status, "submitted", "the batch is recorded as submitted")
eq(b1$n_requests, 5L, "brief_fail and routing_fail GSEs are settled locally, not sent")
items <- q("SELECT * FROM annotation_batch_item ORDER BY gse")
eq(items$gse, c("GSE1", "GSE2", "GSE3", "GSE4", "GSE7"), "one item per sendable GSE")
assert(all(items$status == "pending"), "items are pending while the batch runs")
input <- lapply(readLines(b1$input_path), fromJSON, simplifyVector = FALSE)
eq(sort(vapply(input, `[[`, "", "custom_id")), sort(items$custom_id),
   "the input file holds exactly the recorded custom_ids")
assert(all(vapply(input, function(l) l$body$model, "") == "gpt-6.2-sol"),
       "every line in a file uses the one model")
att <- q("SELECT gse,status,transport,batch_key FROM annotation_attempt ORDER BY gse")
eq(att$status[att$gse %in% items$gse], rep("in_progress", 5L),
   "sent GSEs hold an in_progress attempt while the batch runs")
assert(all(att$transport == "batch"), "batch attempts are marked transport=batch")
eq(att$status[att$gse == "GSE5"], "brief_fail", "a brief failure is recorded like the sync path")
eq(att$status[att$gse == "GSE6"], "routing_fail", "a routing failure is recorded like the sync path")
eq(q("SELECT status FROM annotation WHERE gse='GSE5'")$status, "brief_fail",
   "a brief failure writes the same annotation row as the sync path")

n <- quiet(batch_run(gses, wait = FALSE, api = fk$api, geo = "fake"))
eq(fk$creates, 1L, "re-running while the batch is in flight creates no second batch")
eq(nrow(q("SELECT * FROM annotation_batch")), 1L, "and prepares nothing new")

sleeps <- 0L
quiet(batch_run(gses, wait = TRUE, api = fk$api, geo = "fake",
                sleep = function(s) { sleeps <<- sleeps + 1L; fk$complete_all() }))
eq(sleeps, 2L, "--wait polls until round 1 and the repair round are both ingested")
ann <- q("SELECT gse,status,model,error FROM annotation ORDER BY gse")
st <- setNames(ann$status, ann$gse)
eq(unname(st["GSE1"]), "ok", "a valid reply is stored ok")
eq(unname(st["GSE2"]), "ok", "an invalid first reply is repaired in round 2")
eq(unname(st["GSE3"]), "llm_fail", "invalid after the repair round is llm_fail")
assert(!"GSE4" %in% ann$gse, "an error-file request writes no annotation row")
assert(!"GSE7" %in% ann$gse, "an HTTP-error response writes no annotation row")
assert(all(ann$model[ann$status == "ok"] == "gpt-6.2-sol"), "rows carry the Batch model")
eq(q("SELECT round FROM annotation_batch ORDER BY round")$round, c(1L, 2L),
   "exactly one repair batch was created")
r2 <- q("SELECT * FROM annotation_batch WHERE round=2")
eq(sort(q("SELECT gse FROM annotation_batch_item WHERE batch_key=?",
          params = list(r2$batch_key))$gse), c("GSE2", "GSE3"),
   "only validation failures go to the repair round")
r2l <- lapply(readLines(r2$input_path), fromJSON, simplifyVector = FALSE)
assert(all(vapply(r2l, function(l) grepl("failed schema validation",
                                          l$body$input[[3]]$content), logical(1))),
       "repair requests carry the corrective message")
att2 <- q("SELECT gse,status FROM annotation_attempt WHERE gse='GSE2' ORDER BY attempt_id")
eq(att2$status, c("repair_requested", "ok"), "the ledger shows repair_requested then ok")
eq(q("SELECT status FROM annotation_attempt WHERE gse='GSE4'")$status, "request_failed",
   "an error-file request closes its attempt as request_failed")
assert(grepl("server_error", q("SELECT error FROM annotation_attempt WHERE gse='GSE4'")$error),
       "the error-file code is kept for diagnosis")
eq(q("SELECT status FROM annotation_attempt WHERE gse='GSE7'")$status, "request_failed",
   "a non-200 response closes its attempt as request_failed")
eq(nrow(q("SELECT * FROM annotation_batch WHERE status!='ingested'")), 0L,
   "every batch ends ingested")

u <- read.delim(Sys.getenv("GEOMINE_USAGE_LOG"), colClasses = "character")
eq(nrow(u), 5L, "one usage row per billed response (GSE1/2/3 round 1, GSE2/3 round 2)")
assert(all(u$tier == "batch" & u$provider == "openai"), "usage rows are tier=batch, provider=openai")
assert(all(u$run_id == "test-batch-run"), "usage rows carry the batch's run id")
eq(unique(u$cache_write_tokens), "50", "cache-write tokens are logged from Batch responses")

# Idempotent re-ingest: nothing pending, nothing re-logged, nothing rewritten.
before <- q("SELECT gse,status,annotated_at FROM annotation ORDER BY gse")
con <- store()
quiet(for (i in seq_len(nrow(b <- current_batches(con)))) ingest_batch(con, fk$api, b[i, ]))
dbDisconnect(con)
eq(q("SELECT gse,status,annotated_at FROM annotation ORDER BY gse"), before,
   "re-ingesting settled batches changes no annotation row")
eq(nrow(read.delim(Sys.getenv("GEOMINE_USAGE_LOG"))), 5L, "re-ingesting logs no usage twice")

# A full re-run sends only what is not terminal (llm_fail + request_failed), once.
creates0 <- fk$creates
quiet(batch_run(gses, wait = FALSE, api = fk$api, geo = "fake"))
last <- q("SELECT * FROM annotation_batch WHERE status='submitted'")
eq(sort(q("SELECT gse FROM annotation_batch_item WHERE batch_key=?",
          params = list(last$batch_key))$gse), c("GSE3", "GSE4", "GSE7"),
   "a re-run resends exactly the unresolved GSEs")
eq(fk$creates, creates0 + 1L, "the re-run creates exactly one new batch")
# The batch expires. Ingesting it is one invocation's work; a later invocation
# resends once more, and that batch expires too, which ends the --wait loop.
fk$complete_all("expired")
quiet(batch_run(gses, wait = TRUE, api = fk$api, geo = "fake",
                sleep = function(s) fk$complete_all("expired")))
eq(q("SELECT status FROM annotation_attempt WHERE gse='GSE4' ORDER BY attempt_id DESC LIMIT 1")$status,
   "request_failed", "an expired request is request_failed, retried on the next run")
assert(grepl("batch_expired", q("SELECT error FROM annotation_attempt WHERE gse='GSE4'
                                ORDER BY attempt_id DESC LIMIT 1")$error),
       "the expiry code is recorded")

# --------------------------------------------- adopt an unrecorded remote batch --
con <- store()
invisible(quiet(prepare_batches(con, "fake", "GSE8")))
b <- current_batches(con, "prepared")
fid <- fk$api$upload(b$input_path)
invisible(fk$api$create(fid, b$batch_key))            # created remotely ...
invisible(dbExecute(con, "UPDATE annotation_batch SET input_file_id=? WHERE batch_key=?",
          params = list(fid, b$batch_key)))           # ... but the id was never recorded
creates0 <- fk$creates
quiet(submit_batch(con, fk$api, current_batches(con, "prepared")))
eq(fk$creates, creates0, "a batch created before a crash is adopted, not created twice")
eq(current_batches(con, "submitted")$batch_id, names(fk$batches)[length(fk$batches)],
   "the adopted batch id is recorded")

# --------------------------------------------------------------- supersession --
invisible(start_annotation_attempt(con, "GSE8"))      # another runner takes GSE8 over
fk$complete_all()
b <- poll_batch(con, fk$api, current_batches(con, "submitted"))
quiet(ingest_batch(con, fk$api, current_batches(con, "submitted")))
eq(dbGetQuery(con, "SELECT status FROM annotation_batch_item WHERE gse='GSE8'")$status,
   "superseded", "a superseded attempt is never written by ingest")
eq(nrow(dbGetQuery(con, "SELECT * FROM annotation WHERE gse='GSE8'")), 0L,
   "a superseded item leaves the annotation table untouched")

# A tampered input file is refused before upload.
invisible(quiet(prepare_batches(con, "fake", "GSE9")))
b <- current_batches(con, "prepared")
cat("tamper\n", file = b$input_path, append = TRUE)
fails(submit_batch(con, fk$api, b), "changed on disk", "a modified input file is never uploaded")
dbDisconnect(con)

# --------------------------------------------------------------- retry report --
r <- write_annotation_retry_report(STORE_DB, gses, file.path(tmp, "retry.tsv"),
                                   file.path(tmp, "retry.txt"), ANNOT_MODEL, ANNOT_REASONING,
                                   LABEL_SCHEMA_VER, VOCAB_VER, PROMPT_VARIANT,
                                   GEOMETADB_SNAPSHOT)
eq(sort(r$rows$gse), c("GSE3", "GSE4", "GSE5", "GSE6", "GSE7"),
   "the retry report lists exactly the unresolved GSEs")

# ------------------------------------------- review regressions (2026-11-25) --
# A create whose response is lost must be adopted, not retried into a second batch.
con <- store()
k12 <- quiet(prepare_batches(con, "fake", "GSE12"))
lossy <- fk$api
lossy$create <- function(file_id, batch_key) {
  fk$api$create(file_id, batch_key)             # the server creates it ...
  stop("HTTP 502 Bad Gateway")                  # ... but the response is lost
}
creates0 <- fk$creates
pb <- current_batches(con, "prepared")
quiet(submit_batch(con, lossy, pb[pb$batch_key == k12, ]))
eq(fk$creates, creates0 + 1L, "a create with a lost response is adopted, never sent twice")
eq(current_batches(con, "submitted")$batch_key, k12, "the adopted batch is recorded as submitted")
# Retire the deliberately tampered GSE9 batch so later runs do not try to submit it.
invisible(dbExecute(con, "UPDATE annotation_batch SET status='ingested' WHERE status='prepared'"))
fk$complete_all(); dbDisconnect(con)
quiet(batch_run("GSE12", wait = TRUE, api = fk$api, geo = "fake", sleep = function(s) NULL))
eq(q("SELECT status FROM annotation WHERE gse='GSE12'")$status, "ok", "the adopted batch is ingested")

# A GSE labelled ok after its first reply failed is not repaired (no overwrite).
quiet(batch_run("GSE10", wait = FALSE, api = fk$api, geo = "fake"))
fk$complete_all()
quiet(batch_run("GSE10", wait = FALSE, api = fk$api, geo = "fake"))   # ingest -> repair queued
eq(q("SELECT status FROM annotation_batch_item WHERE gse='GSE10' AND round=2")$status, "pending",
   "precondition: GSE10 has a repair in flight")
con <- store()
invisible(store_row(con, "GSE10", "Homo sapiens", 4L, valid,
                    toJSON(valid, auto_unbox = TRUE), "h"))       # a sync run labels it ok
dbDisconnect(con)
fk$complete_all()
quiet(batch_run("GSE10", wait = TRUE, api = fk$api, geo = "fake", sleep = function(s) NULL))
eq(q("SELECT status FROM annotation WHERE gse='GSE10'")$status, "ok",
   "a failed repair never overwrites an ok label")
eq(q("SELECT status FROM annotation_batch_item WHERE gse='GSE10' AND round=2")$status,
   "superseded", "the failed repair is recorded as superseded")

# A needs_repair item labelled ok before its repair is prepared is settled, not sent.
quiet(batch_run("GSE13", wait = FALSE, api = fk$api, geo = "fake"))
fk$complete_all()
con <- store()
invisible(poll_batch(con, fk$api, current_batches(con, "submitted")))
quiet(ingest_batch(con, fk$api, current_batches(con, "submitted")))
invisible(store_row(con, "GSE13", "Homo sapiens", 4L, valid, toJSON(valid, auto_unbox = TRUE), "h"))
dbDisconnect(con)
quiet(batch_run("GSE13", wait = TRUE, api = fk$api, geo = "fake", sleep = function(s) NULL))
eq(nrow(q("SELECT * FROM annotation_batch_item WHERE gse='GSE13' AND round=2")), 0L,
   "no repair is sent for a GSE already labelled ok")
eq(q("SELECT status FROM annotation_batch_item WHERE gse='GSE13'")$status, "superseded",
   "its needs_repair item is settled as superseded")

# A repair whose brief cannot be rebuilt settles instead of looping forever.
quiet(batch_run("GSE11", wait = FALSE, api = fk$api, geo = "fake"))
fk$complete_all()
BRIEF_FAILS <- c("GSE5", "GSE11")                 # GEOmetadb read fails at repair time
loops <- 0L
quiet(batch_run("GSE11", wait = TRUE, api = fk$api, geo = "fake", sleep = function(s) {
  loops <<- loops + 1L
  if (loops > 5L) stop("--wait did not terminate")
  fk$complete_all()
}))
assert(loops <= 5L, "--wait terminates when a repair brief cannot be built")
eq(q("SELECT status FROM annotation_batch_item WHERE gse='GSE11'")$status, "brief_fail",
   "the needs_repair item is settled with the brief failure")
BRIEF_FAILS <- "GSE5"

# A process refused the store lock does not overwrite the active runner's report.
# filelock locks are per process, so the competing runner must be another process.
lock_path <- annotation_lock_path(STORE_DB); ready <- file.path(tmp, "lock_ready")
holder <- sprintf("l <- filelock::lock('%s'); file.create('%s'); Sys.sleep(30)", lock_path, ready)
system2(file.path(R.home("bin"), "Rscript"), c("-e", shQuote(holder)), wait = FALSE,
        stdout = FALSE, stderr = FALSE)
for (i in 1:100) if (file.exists(ready)) break else Sys.sleep(0.1)
assert(file.exists(ready), "precondition: another process holds the store lock")
rep_tsv <- file.path(tmp, "locked_retry.tsv"); rep_txt <- file.path(tmp, "locked_retry.txt")
fails(batch_run("GSE1", api = fk$api, geo = "fake",
                report = list(tsv = rep_tsv, txt = rep_txt)), "holds the store lock",
      "a second runner is refused the store lock")
assert(!file.exists(rep_tsv) && !file.exists(rep_txt),
       "the refused runner writes no retry report")
system2("pkill", c("-f", shQuote(basename(ready))), stdout = FALSE, stderr = FALSE)
for (i in 1:50) { l <- filelock::lock(lock_path, timeout = 0); if (!is.null(l)) break; Sys.sleep(0.1) }
filelock::unlock(l)
quiet(batch_run("GSE1", api = fk$api, geo = "fake", report = list(tsv = rep_tsv, txt = rep_txt)))
assert(file.exists(rep_txt), "the lock holder writes the retry report")

# ------------------------------------------------------------- provider guard --
ANNOT_MODEL <- "gpt-5.6-sol"
fails(batch_run("GSE1", api = fk$api, geo = "fake"), "OpenAI-direct models only",
      "an Azure-routed model is refused by the Batch runner")

cat("all annotate-batch tests passed\n")
