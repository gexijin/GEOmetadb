#!/usr/bin/env Rscript

source("harmonization/core/common.R")
source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/ontologies/obo_graph.R")
source("harmonization/core/ontology_store.R")
source("harmonization/core/retrieval.R")
source("harmonization/core/selector_runtime.R")
source("harmonization/core/parallel_runner.R")

assert <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_error <- function(expr, pattern = NULL) {
  e <- tryCatch({ force(expr); NULL }, error = function(e) e)
  assert(inherits(e, "error"), "expected an error")
  if (!is.null(pattern)) assert(grepl(pattern, conditionMessage(e)), conditionMessage(e))
}

assert(mh_normalize("β-cell / Plasma") == "beta cell plasma", "normalization")
assert(mh_normalize("CD4+ T cell") != mh_normalize("CD4- T cell"),
       "signed population markers remain distinct")
assert(mh_normalize("CD4+ T cell") == "cd4+ t cell" &&
       mh_normalize("Wnt-") == "wnt-", "signed markers remain attached")
assert(identical(mh_canonical_json(list(b = 1, a = 2)),
                 mh_canonical_json(list(a = 2, b = 1))), "canonical object order")

parsed <- parse_obo_graph("harmonization/fixtures/uberon-mini.obo", "fixture_v1",
                          "^UBERON:[0-9]{7}$")
assert(nrow(parsed$concepts) == 6L && sum(parsed$concepts$active) == 5L, "OBO parse")
assert("UBERON:9000003" %in% parsed$concepts$concept_id,
       "final term before a non-Term stanza is retained")
assert(all(c("UBERON:0000178", "UBERON:0001969") %in%
  obo_descendants(parsed$concepts, "UBERON:0006314")), "root closure")
plasma_parents <- fromJSON(parsed$concepts$parents_json[
  parsed$concepts$concept_id == "UBERON:0001969"])
assert(identical(plasma_parents, "UBERON:0000178"),
       "qualified is_a clauses retain a bare parent ID")

td <- tempfile("material-core-"); dir.create(td)
db <- file.path(td, "material.sqlite"); con <- open_material_store(db)
on.exit(dbDisconnect(con), add = TRUE); init_material_store(con)
checksum <- mh_sha256_file("harmonization/fixtures/uberon-mini.obo")
prepare_obo_bundle(con, parsed, "material_uberon", "fixture", 
  "harmonization/fixtures/uberon-mini.obo", "fixture://uberon", checksum, "fixture_v1",
  "UBERON:0006314")
release <- dbGetQuery(con, "SELECT * FROM ontology_release")
assert(release$concept_count[[1]] == 6L && release$active_count[[1]] == 5L, "release counts")
expect_error(prepare_obo_bundle(con, parsed, "material_uberon", "changed-release",
  "harmonization/fixtures/uberon-mini.obo", "fixture://uberon", checksum, "fixture_v1",
  "UBERON:0006314"), "identity collision")
expect_error(prepare_obo_bundle(con, parsed, "material_uberon", "bad",
  "harmonization/fixtures/uberon-mini.obo", "fixture://uberon", paste(rep("0",64),collapse=""),
  "bad_bundle"), "checksum mismatch")
excluded_parsed <- parse_obo_graph("harmonization/fixtures/uberon-mini.obo",
  "fixture_excluded", "^UBERON:[0-9]{7}$")
prepare_obo_bundle(con, excluded_parsed, "material_uberon", "excluded-fixture",
  "harmonization/fixtures/uberon-mini.obo", "fixture://uberon", checksum,
  "fixture_excluded", "UBERON:0006314", adapter_ver="fixture-v2",
  excluded_concepts="UBERON:9000001")
assert(!"UBERON:9000001" %in% dbGetQuery(con,
  "SELECT concept_id FROM ontology_root_member WHERE bundle_ver='fixture_excluded'")$concept_id,
  "explicit route exclusions are removed before exact matching and retrieval")
assert(resolve_profile_exact(con, "first collision", "fixture_excluded",
  "UBERON:0006314")$disposition == "unresolved",
  "excluded route concepts cannot become deterministic exact mappings")
assert(resolve_profile_exact(con, "plasma", "fixture_v1", "UBERON:0006314")$concept_id ==
       "UBERON:0001969", "unique exact")
assert(resolve_profile_exact(con, "blood plasma", "fixture_v1", "UBERON:0006314")$match_scope ==
       "label", "label wins deterministically when an identical exact synonym also matches")
assert(resolve_profile_exact(con, "shared fluid", "fixture_v1", "UBERON:0006314")$disposition ==
       "collision", "exact collision")
assert(resolve_profile_exact(con, "old fluid", "fixture_v1")$disposition ==
       "obsolete_abstain", "obsolete abstains")

docs <- split(parsed$aliases$alias_norm[parsed$aliases$active_concept == 1L],
              parsed$aliases$concept_id[parsed$aliases$active_concept == 1L])
ci <- mh_build_tfidf_index(docs, mh_char_ngrams); wi <- mh_build_tfidf_index(docs, mh_word_ngrams)
r1 <- mh_retrieve_one("blood plasma", ci, wi); r2 <- mh_retrieve_one("blood plasma", ci, wi)
assert(identical(r1, r2) && r1$concept_id[[1]] == "UBERON:0001969", "retrieval reproducibility")
fused <- mh_fuse_candidates(list(
  mh_method_rows(data.frame(concept_id=c("X","Y"),score=c(.9,.8),rank=1:2),"a"),
  mh_method_rows(data.frame(concept_id=c("Y","X"),score=c(.9,.8),rank=1:2),"b")))
assert(nrow(fused) == 2L && !anyDuplicated(fused$concept_id), "RRF concept collapse")
duplicate_hits <- file.path(td, "duplicate-hits.jsonl")
writeLines(c('{"query_key":"q","hits":[]}', '{"query_key":"q","hits":[]}'), duplicate_hits)
expect_error(mh_read_semantic_hits(duplicate_hits), "duplicate query keys")

valid <- list(outcome="exact",operator=NULL,
  selected=list(list(id="UBERON:0001969",relation="exact")),alternatives=list())
env <- mh_validate_outcome_envelope(valid, c("UBERON:0001969"))
assert(env$outcome == "exact", "selector envelope")
bad <- valid; bad$selected[[1]]$id <- "UBERON:9999999"
expect_error(mh_validate_outcome_envelope(bad, c("UBERON:0001969")), "outside candidates")

# The repair budget is per phase, and a failing expansion must not discard a validated
# standard result. A shared flag made any key that needed a repair AND named a missing
# candidate fail with a content verdict, which aborted whole sweeps at the fail-fast probe.
mk_task <- function(hash) list(mapping_key="mh_t",candidate_hash=hash,messages=list())
phases <- character(); replies <- NULL
call_stub <- function(messages) { phases <<- c(phases, replies[[length(phases)+1L]]); "raw" }
validate_stub <- function(raw, t) if (identical(phases[[length(phases)]], "bad"))
  stop("invalid", call.=FALSE) else list(missing_candidate_terms="x")

replies <- list("bad","good","bad","bad")   # initial fails, repairs; expansion fails twice
res <- mh_run_selector_task(mk_task("h1"), validate_stub, call_stub, mk_task("h2"))
assert(length(res$calls) == 4L, "each phase gets its own repair attempt")
assert(identical(vapply(res$calls,`[[`,character(1),"phase"),
  c("initial","initial_repair","expanded","expanded_repair")), "phase labels")
assert(identical(res$final$status, "ok") && identical(res$final$candidate_hash, "h1"),
  "failed expansion falls back to the validated standard result")

phases <- character(); replies <- list("bad","good","bad","good")
res <- mh_run_selector_task(mk_task("h1"), validate_stub, call_stub, mk_task("h2"))
assert(identical(res$final$candidate_hash, "h2"), "a repaired expansion still wins")

queue <- list(list(tag="slow",payload=list(delay=.08,value="slow")),
  list(tag="fast",payload=list(delay=.01,value="fast")))
at <- 0L; next_item <- function() { at <<- at+1L; if (at>length(queue)) NULL else queue[[at]] }
order <- character()
run_dynamic_psock_queue(next_item, function(x){Sys.sleep(x$delay);x$value},
  function(x)x$tag, function(v,item,token) order <<- c(order,v),
  function(v,item,token)stop("worker error"), workers=2L)
assert(order[[1]] == "fast", "dynamic scheduling")

cat("core harmonization tests passed\n")
