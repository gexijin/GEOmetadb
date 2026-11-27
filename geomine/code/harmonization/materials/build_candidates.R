#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/materials/routing.R")
source("harmonization/core/store.R")
source("harmonization/core/ontology_store.R")
source("harmonization/core/retrieval.R")
source("harmonization/materials/prepare_population.R")

material_ontology_docs <- function(con) {
  aliases <- dbGetQuery(con, "SELECT a.concept_id,a.alias_norm
    FROM ontology_alias a WHERE a.bundle_ver=? AND a.active_concept=1
      AND EXISTS (SELECT 1 FROM ontology_root_member r WHERE r.bundle_ver=a.bundle_ver
        AND r.concept_id=a.concept_id) ORDER BY a.concept_id,a.alias_norm",
    params = list(UBERON_BUNDLE_VER))
  split(aliases$alias_norm, aliases$concept_id)
}

upsert_material_query <- function(con, term) {
  manifest <- material_bundle_manifest("material_uberon")
  release_hash <- dbGetQuery(con,
    "SELECT manifest_hash FROM ontology_release WHERE bundle_ver=?", params = list(UBERON_BUNDLE_VER))
  if (nrow(release_hash)) manifest$hash <- release_hash$manifest_hash[[1]]
  key <- material_query_key("material_uberon", term$normalized_term,
    bundle_manifest_hash = manifest$hash)
  constraints <- list(approved_roots = sort(UBERON_APPROVED_BIOFLUID_ROOTS), taxon = character())
  qhash <- mh_sha256_text(mh_canonical_json(list(query = term$normalized_term,
    constraints = constraints, bundle_manifest_hash = manifest$hash,
    retrieval_ver = MATERIAL_RETRIEVAL_VER)))
  dbExecute(con, "INSERT INTO retrieval_query VALUES (?,?,?,?,?,?,?,?,?)
    ON CONFLICT(query_key) DO UPDATE SET normalized_query=excluded.normalized_query,
      constraints_json=excluded.constraints_json,bundle_ver=excluded.bundle_ver,
      bundle_manifest_hash=excluded.bundle_manifest_hash,retrieval_ver=excluded.retrieval_ver,
      query_hash=excluded.query_hash,created_at=excluded.created_at",
    params = list(key, "material_uberon", term$normalized_term, mh_canonical_json(constraints),
      UBERON_BUNDLE_VER, manifest$hash, MATERIAL_RETRIEVAL_VER, qhash, mh_now()))
  dbExecute(con, "INSERT OR IGNORE INTO material_term_query VALUES (?,?)",
    params = list(term$mapping_key, key))
  list(query_key = key, manifest_hash = manifest$hash)
}

build_material_candidates <- function(con, sapbert_hits_path = NULL, lexical_only = FALSE,
                                      force = FALSE) {
  init_material_store(con)
  release <- dbGetQuery(con, "SELECT * FROM ontology_release WHERE bundle_ver=?",
    params = list(UBERON_BUNDLE_VER))
  if (!nrow(release)) stop("prepare the frozen UBERON bundle first", call. = FALSE)
  terms <- dbGetQuery(con, "SELECT * FROM material_term
    WHERE active=1 AND resolver_profile='material_uberon' AND material_type='biofluid'
    ORDER BY mapping_key")
  docs <- material_ontology_docs(con)
  char_index <- mh_build_tfidf_index(docs, mh_char_ngrams)
  word_index <- mh_build_tfidf_index(docs, mh_word_ngrams)
  queries <- lapply(seq_len(nrow(terms)), function(i)
    upsert_material_query(con, as.list(terms[i, , drop = FALSE])))
  expected_query_keys <- vapply(queries, `[[`, character(1), "query_key")
  semantic <- if (!is.null(sapbert_hits_path)) mh_read_semantic_hits(sapbert_hits_path) else list()
  if (!lexical_only && !length(semantic))
    stop("SapBERT hits are required (lexical_only=TRUE is test-only)", call. = FALSE)
  if (!lexical_only) {
    manifest_path <- sub("[.]jsonl$", ".manifest.json", sapbert_hits_path)
    if (!file.exists(manifest_path))
      stop("missing SapBERT hit manifest: ", manifest_path, call. = FALSE)
    manifest <- fromJSON(manifest_path, simplifyVector = TRUE)
    corpus_path <- file.path(MATERIAL_HARMONIZATION_CACHE_DIR,
      "uberon_biofluid_embeddings.npz")
    required_manifest <- c("driver_version", "model", "revision", "max_tokens", "pooling", "normalization",
      "corpus_sha256", "output_sha256", "queries_sha256", "query_key_count", "top_k")
    if (!all(required_manifest %in% names(manifest)) ||
        !identical(manifest$driver_version, MATERIAL_SAPBERT_DRIVER_VER) ||
        !identical(manifest$model, MATERIAL_SAPBERT_MODEL) ||
        !identical(manifest$revision, MATERIAL_SAPBERT_REVISION) ||
        as.integer(manifest$max_tokens) != 25L || !identical(manifest$pooling, "cls") ||
        !identical(manifest$normalization, "l2") || !file.exists(corpus_path) ||
        !identical(manifest$corpus_sha256, mh_sha256_file(corpus_path)) ||
        !identical(manifest$output_sha256, mh_sha256_file(sapbert_hits_path)) ||
        !identical(manifest$queries_sha256, mh_sha256_file(file.path(
          MATERIAL_HARMONIZATION_CACHE_DIR, "biofluid_queries.jsonl"))) ||
        as.integer(manifest$query_key_count) != length(expected_query_keys) ||
        as.integer(manifest$top_k) < 50L)
      stop("SapBERT hit manifest does not match current material inputs", call. = FALSE)
    if (!setequal(names(semantic), expected_query_keys))
      stop("SapBERT hits do not cover exactly the current material queries", call. = FALSE)
    allowed_ids <- names(docs)
    for (key in names(semantic)) {
      hits <- semantic[[key]]$hits
      if (is.list(hits) && !is.data.frame(hits)) hits <- as.data.frame(hits)
      if (!is.data.frame(hits) || !all(c("query_index", "concept_id", "rank", "score") %in%
                                      names(hits)) ||
          any(!hits$concept_id %in% allowed_ids) || any(as.integer(hits$query_index) != 1L) ||
          any(as.integer(hits$rank) < 1L) || any(!is.finite(as.numeric(hits$score))) ||
          anyDuplicated(hits$concept_id) || anyDuplicated(as.integer(hits$rank)))
        stop("SapBERT hits contain invalid or route-incompatible candidates for ", key,
             call. = FALSE)
    }
  }
  counts <- c(deterministic_exact = 0L, ambiguous_exact = 0L, retrieved = 0L,
              no_candidate = 0L, cached = 0L)
  for (i in seq_len(nrow(terms))) {
    term <- as.list(terms[i, , drop = FALSE]); query <- queries[[i]]
    exact <- resolve_profile_exact(con, term$normalized_term, UBERON_BUNDLE_VER,
      UBERON_APPROVED_BIOFLUID_ROOTS)
    if (identical(exact$disposition, "accepted_exact")) {
      store_material_terminal(con, term, "accepted_exact", outcome = "exact",
        selected = list(list(id = exact$concept_id[[1]], relation = "exact")),
        bundle_hash = query$manifest_hash, candidate_hash = paste0("exact:", exact$match_scope))
      counts[["deterministic_exact"]] <- counts[["deterministic_exact"]] + 1L
      next
    }
    if (identical(exact$disposition, "collision"))
      counts[["ambiguous_exact"]] <- counts[["ambiguous_exact"]] + 1L
    if (!identical(exact$disposition, "accepted_exact")) {
      dbExecute(con, "UPDATE material_mapping SET status='stale',indexable=0,
        error='deterministic exact no longer applies' WHERE mapping_key=?
          AND status='accepted_exact'", params = list(term$mapping_key))
      dbExecute(con, "UPDATE mapping_component SET indexable=0 WHERE mapping_key=?",
        params = list(term$mapping_key))
    }
    cached_rows <- dbGetQuery(con, "SELECT concept_id,fused_rank,fused_score,methods_json,
        expanded,candidate_hash FROM candidate WHERE query_key=? AND retrieval_ver=?
      ORDER BY expanded,fused_rank",
      params = list(query$query_key, MATERIAL_RETRIEVAL_VER))
    have <- nrow(cached_rows)
    if (have > 0L) {
      dbExecute(con, "UPDATE material_mapping SET status='stale',indexable=0,
        error='retrieval now returns candidates' WHERE mapping_key=?
          AND status='no_candidate'", params = list(term$mapping_key))
      dbExecute(con, "UPDATE mapping_component SET indexable=0 WHERE mapping_key=?",
        params = list(term$mapping_key))
    }
    cache_valid <- FALSE
    if (!force && have > 0L) {
      standard <- cached_rows[cached_rows$expanded == 0L, , drop = FALSE]
      expanded <- cached_rows[cached_rows$expanded == 1L, , drop = FALSE]
      expected_standard <- min(20L, nrow(expanded))
      cache_valid <- nrow(expanded) %in% seq_len(50L) &&
        nrow(standard) == expected_standard &&
        identical(standard$fused_rank, seq_len(expected_standard)) &&
        identical(expanded$fused_rank, seq_len(nrow(expanded))) &&
        identical(standard$concept_id, head(expanded$concept_id, expected_standard)) &&
        length(unique(standard$candidate_hash)) == 1L &&
        length(unique(expanded$candidate_hash)) == 1L &&
        identical(unique(standard$candidate_hash), mh_candidate_hash(standard)) &&
        identical(unique(expanded$candidate_hash), mh_candidate_hash(expanded))
    }
    if (cache_valid) { counts[["cached"]] <- counts[["cached"]] + 1L; next }
    fused <- mh_retrieve_one(term$normalized_term, char_index, word_index,
      semantic[[query$query_key]])
    if (!nrow(fused)) {
      store_material_terminal(con, term, "no_candidate", error = "retrieval returned no candidate",
        bundle_hash = query$manifest_hash, candidate_hash = "no_candidate")
      counts[["no_candidate"]] <- counts[["no_candidate"]] + 1L
      next
    }
    # A prior no-candidate verdict is deterministic only for an actually empty
    # current retrieval.  Do not let it remain resumably terminal if candidate
    # generation now succeeds (for example after a retrieval-version rebuild).
    if (have == 0L) {
      dbExecute(con, "UPDATE material_mapping SET status='stale',indexable=0,
        error='retrieval now returns candidates' WHERE mapping_key=?
          AND status='no_candidate'", params = list(term$mapping_key))
      dbExecute(con, "UPDATE mapping_component SET indexable=0 WHERE mapping_key=?",
        params = list(term$mapping_key))
    }
    dbExecute(con, "DELETE FROM candidate WHERE query_key=? AND retrieval_ver=?",
      params = list(query$query_key, MATERIAL_RETRIEVAL_VER))
    for (expanded in c(0L, 1L)) {
      z <- head(fused, if (expanded) 50L else 20L)
      hash <- mh_candidate_hash(z)
      rows <- data.frame(query_key = query$query_key, bundle_ver = UBERON_BUNDLE_VER,
        concept_id = z$concept_id, fused_rank = as.integer(z$fused_rank),
        fused_score = z$fused_score, methods_json = z$methods_json, expanded = expanded,
        candidate_hash = hash, retrieval_ver = MATERIAL_RETRIEVAL_VER,
        created_at = mh_now(), stringsAsFactors = FALSE)
      dbWriteTable(con, "candidate", rows, append = TRUE, row.names = FALSE)
    }
    counts[["retrieved"]] <- counts[["retrieved"]] + 1L
  }
  counts
}

if (sys.nframe() == 0L) {
  args <- commandArgs(trailingOnly = TRUE)
  lexical_only <- "--lexical-only" %in% args
  hit_arg <- grep("^--sapbert-hits=", args, value = TRUE)
  hits <- if (length(hit_arg)) sub("^--sapbert-hits=", "", hit_arg[[1]]) else NULL
  con <- open_material_store(); on.exit(dbDisconnect(con), add = TRUE)
  print(build_material_candidates(con, hits, lexical_only = lexical_only))
}
