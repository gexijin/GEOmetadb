#!/usr/bin/env Rscript

# Shared, dependency-light helpers for the disease harmonization subsystem.
# This directory is deliberately independent of Stage 2 and never queries the
# Stage-1 annotation table.  The only hand-off is the JSONL produced by the pure
# exporter called from R/make_report.R.

suppressPackageStartupMessages({
  library(DBI)
  library(RSQLite)
  library(jsonlite)
  library(digest)
  library(stringi)
  library(filelock)
})

`%||%` <- function(x, y) if (is.null(x) || !length(x)) y else x

DISEASE_SCHEMA_VER <- "disease_harmonization_v2"
MONDO_RELEASE <- "v2026-07-06"
MONDO_SHA256 <- "80b8658b4ec7da7699f7f8f6460425396e42f1bb7fbead837469ebf1907f7c30"
MONDO_BUNDLE_VER <- paste0("mondo_", MONDO_RELEASE, "_", substr(MONDO_SHA256, 1, 12))
MONDO_URL <- paste0(
  "https://github.com/monarch-initiative/mondo/releases/download/",
  MONDO_RELEASE, "/mondo.json")
RETRIEVAL_VER <- "tfidf_char3-5_word1-2_sapbert_rrf60_v1"
SELECTOR_PROMPT_VER <- "disease_selector_v3_evidence_enums"
PROMOTION_POLICY_VER <- "luna_exact_qualifier_guard_v2"
SAPBERT_MODEL <- "cambridgeltl/SapBERT-from-PubMedBERT-fulltext"
SAPBERT_REVISION <- "090663c3ae57bf35ffe4d0d468a2a88d03051a4d"

HARMONIZATION_DB <- Sys.getenv(
  "GEOMINE_HARMONIZATION_DB", "data/geomine_harmonization.sqlite")
HARMONIZATION_RESULTS <- Sys.getenv(
  "GEOMINE_HARMONIZATION_RESULTS", "results/harmonization")
DISEASE_TERMS_JSONL <- file.path(HARMONIZATION_RESULTS, "disease_terms.jsonl")
MONDO_JSON <- Sys.getenv(
  "MONDO_JSON",
  file.path("data/harmonization/mondo", MONDO_RELEASE, "mondo.json"))
CACHE_DIR <- Sys.getenv("HARMONIZATION_CACHE_DIR", "data/harmonization/cache")

sha256_text <- function(x) digest(enc2utf8(paste0(x, collapse = "")),
                                  algo = "sha256", serialize = FALSE)
sha256_file <- function(path) digest(path, algo = "sha256", file = TRUE,
                                     serialize = FALSE)

canonicalize <- function(x) {
  if (is.data.frame(x)) x <- lapply(x, identity)
  if (!is.list(x)) return(x)
  if (!is.null(names(x)) && any(nzchar(names(x)))) {
    x <- x[order(names(x))]
    return(lapply(x, canonicalize))
  }
  lapply(x, canonicalize)
}

canonical_json <- function(x) as.character(toJSON(
  canonicalize(x), auto_unbox = TRUE, null = "null", na = "null",
  digits = NA, POSIXt = "ISO8601"))

# jsonlite's auto_unbox is useful for object scalars but would turn a singleton
# vocabulary/context array into a scalar.  AsIs marks fields whose array shape is
# part of the interchange contract.
json_array <- function(x) {
  if (is.null(x)) x <- character()
  I(unname(x))
}

atomic_write_lines <- function(lines, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("harmonization-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(enc2utf8(lines), tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

atomic_write_csv <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("harmonization-", tmpdir = dirname(path), fileext = ".csv")
  on.exit(unlink(tmp), add = TRUE)
  write.csv(x, tmp, row.names = FALSE, na = "")
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

# Conservative term normalization.  It removes distinctions that are spelling
# or typography only, but deliberately does not stem or delete disease words.
# Exact matching must not silently turn a related disease into the target.
normalize_disease_term <- function(x) {
  x <- ifelse(is.na(x), "", enc2utf8(as.character(x)))
  greek <- c(
    "α"=" alpha ", "β"=" beta ", "γ"=" gamma ", "δ"=" delta ",
    "ε"=" epsilon ", "κ"=" kappa ", "λ"=" lambda ", "μ"=" mu ",
    "τ"=" tau ", "ω"=" omega ",
    "Α"=" alpha ", "Β"=" beta ", "Γ"=" gamma ", "Δ"=" delta ",
    "Ε"=" epsilon ", "Κ"=" kappa ", "Λ"=" lambda ", "Μ"=" mu ",
    "Τ"=" tau ", "Ω"=" omega ")
  for (g in names(greek)) x <- gsub(g, greek[[g]], x, fixed = TRUE)
  x <- stri_trans_nfkc(x)
  x <- stri_trans_general(x, "Latin-ASCII")
  x <- tolower(x)
  # Frequent British/American disease spelling variants in MONDO and GEO.
  replacements <- c(
    "tumours"="tumors", "tumour"="tumor",
    "leukaemias"="leukemias", "leukaemia"="leukemia",
    "lymphomata"="lymphomas",
    "oesophageal"="esophageal", "oesophagus"="esophagus",
    "paediatric"="pediatric", "foetal"="fetal",
    "haemorrhagic"="hemorrhagic", "haemorrhage"="hemorrhage",
    "haemoglobin"="hemoglobin", "haematologic"="hematologic",
    "haematological"="hematological", "haematopoietic"="hematopoietic",
    "diarrhoea"="diarrhea", "oedema"="edema", "anaemia"="anemia")
  for (from in names(replacements))
    x <- gsub(paste0("\\b", from, "\\b"), replacements[[from]], x,
              perl = TRUE)
  x <- gsub("[[:punct:]]+", " ", x, perl = TRUE)
  x <- gsub("\\s+", " ", trimws(x), perl = TRUE)
  x
}

normalize_context <- function(organism, condition_context = NA_character_) {
  org <- normalize_disease_term(organism %||% "")
  ctx <- normalize_disease_term(condition_context %||% "")
  paste(org, ctx, sep = "|")
}

disease_mapping_key <- function(term, organism, condition_context = NA_character_) {
  identity <- list(
    source = "conditions", type = "disease",
    term = normalize_disease_term(term),
    organism_context = normalize_context(organism, condition_context))
  paste0("dh_", substr(sha256_text(canonical_json(identity)), 1, 24))
}

token_set <- function(...) {
  x <- normalize_disease_term(paste(..., collapse = " "))
  unique(strsplit(x, " ", fixed = TRUE)[[1]][nzchar(strsplit(x, " ", fixed = TRUE)[[1]])])
}

jaccard_distance <- function(a, b) {
  u <- union(a, b)
  if (!length(u)) return(0)
  1 - length(intersect(a, b)) / length(u)
}

# Greedy max-min context diversity.  The first context maximizes available
# information; every next context maximizes its distance from the selected set.
# GSE is the final tie breaker, making the result independent of input row order.
select_diverse_contexts <- function(contexts, limit = 8L) {
  if (!length(contexts)) return(list())
  by_gse <- split(contexts, vapply(contexts, `[[`, character(1), "gse"))
  contexts <- lapply(sort(names(by_gse)), function(g) by_gse[[g]][[1]])
  feats <- lapply(contexts, function(z) token_set(
    z$summary %||% "", paste(z$materials %||% character(), collapse = " "),
    paste(z$associated_conditions %||% character(), collapse = " ")))
  info <- lengths(feats)
  first <- order(-info, vapply(contexts, `[[`, character(1), "gse"))[1]
  chosen <- first
  while (length(chosen) < min(as.integer(limit), length(contexts))) {
    remaining <- setdiff(seq_along(contexts), chosen)
    score <- vapply(remaining, function(i)
      min(vapply(chosen, function(j) jaccard_distance(feats[[i]], feats[[j]]),
                 numeric(1))), numeric(1))
    pick <- remaining[order(-score, -info[remaining],
                            vapply(contexts[remaining], `[[`, character(1), "gse"))[1]]
    chosen <- c(chosen, pick)
  }
  contexts[chosen]
}

mondo_id <- function(x) {
  x <- as.character(x %||% "")
  m <- regexpr("MONDO[_:]([0-9]{7})", x, perl = TRUE)
  out <- rep(NA_character_, length(x))
  yes <- m > 0
  out[yes] <- paste0("MONDO:", sub(".*MONDO[_:]([0-9]{7}).*", "\\1", x[yes],
                                   perl = TRUE))
  out
}

harmonization_lock_path <- function(db = HARMONIZATION_DB)
  Sys.getenv("HARMONIZATION_RUN_LOCK", paste0(db, ".harmonize.lock"))

acquire_harmonization_lock <- function(db = HARMONIZATION_DB) {
  path <- harmonization_lock_path(db)
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  lk <- filelock::lock(path, timeout = 0)
  if (is.null(lk)) stop("another harmonization run holds ", path, call. = FALSE)
  lk
}

open_harmonization_store <- function(db = HARMONIZATION_DB, readonly = FALSE) {
  dir.create(dirname(db), recursive = TRUE, showWarnings = FALSE)
  con <- dbConnect(SQLite(), db, flags = if (readonly) SQLITE_RO else SQLITE_RWC)
  if (!readonly) {
    dbExecute(con, "PRAGMA journal_mode=WAL")
    dbExecute(con, "PRAGMA busy_timeout=120000")
  }
  con
}

init_harmonization_store <- function(con) {
  ddl <- c(
    "CREATE TABLE IF NOT EXISTS harmonization_run (
       run_id TEXT PRIMARY KEY, started_at TEXT NOT NULL, finished_at TEXT,
       mode TEXT NOT NULL, model TEXT, reasoning_effort TEXT,
       disease_schema_ver TEXT NOT NULL, ontology_bundle_ver TEXT NOT NULL,
       retrieval_ver TEXT NOT NULL, selector_prompt_ver TEXT NOT NULL,
       term_export_hash TEXT, status TEXT NOT NULL, error TEXT)",
    "CREATE TABLE IF NOT EXISTS disease_term (
       mapping_key TEXT PRIMARY KEY, normalized_term TEXT NOT NULL,
       organism_context TEXT NOT NULL, organism_context_norm TEXT NOT NULL,
       surface_forms_json TEXT NOT NULL, mention_count INTEGER NOT NULL,
       contexts_json TEXT NOT NULL, snapshots_json TEXT NOT NULL,
       label_schemas_json TEXT NOT NULL, vocab_versions_json TEXT NOT NULL,
       input_hash TEXT NOT NULL, disease_schema_ver TEXT NOT NULL,
       ingested_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS ontology_release (
       bundle_ver TEXT PRIMARY KEY, release_id TEXT NOT NULL, source_path TEXT NOT NULL,
       source_url TEXT NOT NULL, sha256 TEXT NOT NULL, concept_count INTEGER NOT NULL,
       active_count INTEGER NOT NULL, alias_count INTEGER NOT NULL, parsed_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS ontology_concept (
       concept_id TEXT PRIMARY KEY, preferred_label TEXT, label_norm TEXT,
       active INTEGER NOT NULL, definition TEXT NOT NULL, parents_json TEXT NOT NULL,
       xrefs_json TEXT NOT NULL, replaced_by_json TEXT NOT NULL,
       consider_json TEXT NOT NULL, ontology_bundle_ver TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS ontology_alias (
       alias_id INTEGER PRIMARY KEY AUTOINCREMENT, concept_id TEXT NOT NULL,
       alias TEXT NOT NULL, alias_norm TEXT NOT NULL, scope TEXT NOT NULL,
       active_concept INTEGER NOT NULL, ontology_bundle_ver TEXT NOT NULL,
       UNIQUE(concept_id,alias,scope,ontology_bundle_ver))",
    "CREATE INDEX IF NOT EXISTS ontology_alias_norm_idx
       ON ontology_alias(alias_norm,scope,active_concept,ontology_bundle_ver)",
    "CREATE TABLE IF NOT EXISTS candidate (
       mapping_key TEXT NOT NULL, concept_id TEXT NOT NULL, fused_rank INTEGER NOT NULL,
       fused_score REAL NOT NULL, methods_json TEXT NOT NULL, expanded INTEGER NOT NULL,
       term_input_hash TEXT NOT NULL, ontology_bundle_ver TEXT NOT NULL,
       retrieval_ver TEXT NOT NULL, created_at TEXT NOT NULL,
       PRIMARY KEY(mapping_key,concept_id,expanded,ontology_bundle_ver,retrieval_ver))",
    "CREATE INDEX IF NOT EXISTS candidate_key_rank_idx
       ON candidate(mapping_key,expanded,fused_rank)",
    "CREATE TABLE IF NOT EXISTS disease_mapping (
       mapping_key TEXT PRIMARY KEY, status TEXT NOT NULL, outcome TEXT,
       operator TEXT, confidence TEXT, selected_json TEXT NOT NULL,
       alternatives_json TEXT NOT NULL, missing_candidate_terms_json TEXT NOT NULL,
       indexable INTEGER NOT NULL, error TEXT, model TEXT,
       reasoning_effort TEXT, disease_schema_ver TEXT NOT NULL,
       ontology_bundle_ver TEXT NOT NULL, retrieval_ver TEXT NOT NULL,
       selector_prompt_ver TEXT NOT NULL, term_input_hash TEXT NOT NULL,
       candidate_hash TEXT NOT NULL, run_id TEXT, mapped_at TEXT NOT NULL,
       assertion_role TEXT, qualifier_coverage_json TEXT NOT NULL DEFAULT '[]',
       exactness_check TEXT, relation_summary TEXT)",
    "CREATE TABLE IF NOT EXISTS mapping_component (
       mapping_key TEXT NOT NULL, component_index INTEGER NOT NULL,
       concept_id TEXT NOT NULL, relation TEXT NOT NULL, indexable INTEGER NOT NULL,
       PRIMARY KEY(mapping_key,component_index))",
    "CREATE TABLE IF NOT EXISTS mapping_override (
       mapping_key TEXT NOT NULL, gse TEXT NOT NULL, status TEXT NOT NULL,
       selected_json TEXT NOT NULL, operator TEXT, evidence TEXT,
       reviewer TEXT, reviewed_at TEXT, PRIMARY KEY(mapping_key,gse))",
    "CREATE TABLE IF NOT EXISTS selector_attempt (
       attempt_id INTEGER PRIMARY KEY AUTOINCREMENT, mapping_key TEXT NOT NULL,
       run_id TEXT NOT NULL, phase TEXT NOT NULL, model TEXT NOT NULL,
       reasoning_effort TEXT NOT NULL, disease_schema_ver TEXT NOT NULL,
       ontology_bundle_ver TEXT NOT NULL, retrieval_ver TEXT NOT NULL,
       selector_prompt_ver TEXT NOT NULL, term_input_hash TEXT NOT NULL,
       candidate_hash TEXT NOT NULL, worker_pid INTEGER,
       started_at TEXT NOT NULL, finished_at TEXT, elapsed_s REAL,
       status TEXT NOT NULL, error TEXT, raw_response TEXT)",
    "CREATE INDEX IF NOT EXISTS selector_attempt_key_idx
       ON selector_attempt(mapping_key,model,reasoning_effort,disease_schema_ver,
                           ontology_bundle_ver,retrieval_ver,selector_prompt_ver,attempt_id)",
    "CREATE TABLE IF NOT EXISTS mapping_promotion_run (
       promotion_run_id TEXT PRIMARY KEY, policy_ver TEXT NOT NULL,
       started_at TEXT NOT NULL, finished_at TEXT, status TEXT NOT NULL,
       deterministic_exact_count INTEGER, promoted_count INTEGER,
       nonindexable_count INTEGER, error TEXT)",
    "CREATE TABLE IF NOT EXISTS mapping_promotion (
       promotion_run_id TEXT NOT NULL, mapping_key TEXT NOT NULL,
       policy_ver TEXT NOT NULL, source_run_id TEXT, source_model TEXT NOT NULL,
       outcome TEXT NOT NULL, confidence TEXT NOT NULL, selected_json TEXT NOT NULL,
       promoted_at TEXT NOT NULL,
       PRIMARY KEY(promotion_run_id,mapping_key))",
    "CREATE INDEX IF NOT EXISTS mapping_promotion_key_idx
       ON mapping_promotion(mapping_key,policy_ver,promotion_run_id)"
  )
  for (sql in ddl) dbExecute(con, sql)
  # SQLite's CREATE TABLE IF NOT EXISTS does not add columns to an existing
  # production store.  Keep selector-v2's adjudication fields additive so the
  # v1 proposals remain recoverable and diagnosable during a clean rerun.
  mapping_columns <- dbGetQuery(con, "PRAGMA table_info(disease_mapping)")$name
  additions <- c(
    assertion_role = "TEXT",
    qualifier_coverage_json = "TEXT NOT NULL DEFAULT '[]'",
    exactness_check = "TEXT",
    relation_summary = "TEXT")
  for (name in setdiff(names(additions), mapping_columns))
    dbExecute(con, paste("ALTER TABLE disease_mapping ADD COLUMN", name,
                         additions[[name]]))
  invisible(con)
}

terminal_mapping_statuses <- c(
  "accepted_exact", "proposed", "ambiguous", "none", "rejected_narrower")
