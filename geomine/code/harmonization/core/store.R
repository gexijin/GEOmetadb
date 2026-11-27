#!/usr/bin/env Rscript

if (!exists("MATERIAL_SCHEMA_VER", inherits = TRUE)) source("harmonization/materials/config.R")

open_material_store <- function(db = MATERIAL_HARMONIZATION_DB, readonly = FALSE) {
  if (!readonly) dir.create(dirname(db), recursive = TRUE, showWarnings = FALSE)
  con <- dbConnect(SQLite(), db, flags = if (readonly) SQLITE_RO else SQLITE_RWC)
  dbExecute(con, "PRAGMA foreign_keys=ON")
  if (!readonly) {
    dbExecute(con, "PRAGMA journal_mode=WAL")
    dbExecute(con, "PRAGMA busy_timeout=120000")
  }
  con
}

material_lock_path <- function(db = MATERIAL_HARMONIZATION_DB)
  Sys.getenv("MATERIAL_HARMONIZATION_RUN_LOCK", paste0(db, ".harmonize.lock"))

acquire_material_lock <- function(db = MATERIAL_HARMONIZATION_DB) {
  path <- material_lock_path(db)
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  lock <- filelock::lock(path, timeout = 0)
  if (is.null(lock)) stop("another material harmonization run holds ", path, call. = FALSE)
  lock
}

mh_table_columns <- function(con, table)
  dbGetQuery(con, paste0("PRAGMA table_info('", gsub("'", "''", table), "')"))$name

mh_add_columns <- function(con, table, columns) {
  have <- mh_table_columns(con, table)
  for (name in setdiff(names(columns), have))
    dbExecute(con, paste("ALTER TABLE", table, "ADD COLUMN", name, columns[[name]]))
}

init_material_store <- function(con) {
  ddl <- c(
    "CREATE TABLE IF NOT EXISTS schema_migration (
       migration_id TEXT PRIMARY KEY, applied_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS harmonization_run (
       run_id TEXT PRIMARY KEY, profile TEXT NOT NULL, mode TEXT NOT NULL,
       started_at TEXT NOT NULL, finished_at TEXT, model TEXT, reasoning_effort TEXT,
       material_schema_ver TEXT NOT NULL, normalization_ver TEXT NOT NULL,
       routing_ver TEXT NOT NULL, retrieval_ver TEXT NOT NULL,
       selector_prompt_ver TEXT NOT NULL, bundle_manifest_hash TEXT NOT NULL,
       input_hash TEXT, status TEXT NOT NULL, error TEXT)",
    "CREATE TABLE IF NOT EXISTS material_term (
       mapping_key TEXT PRIMARY KEY, field TEXT NOT NULL, material_type TEXT NOT NULL,
       resolver_profile TEXT NOT NULL, route_reason TEXT NOT NULL,
       normalized_term TEXT NOT NULL, semantic_context_json TEXT NOT NULL,
       surface_forms_json TEXT NOT NULL, role_counts_json TEXT NOT NULL,
       mention_count INTEGER NOT NULL, contexts_json TEXT NOT NULL,
       snapshots_json TEXT NOT NULL, label_schemas_json TEXT NOT NULL,
       vocab_versions_json TEXT NOT NULL, prompt_variants_json TEXT NOT NULL,
       input_hash TEXT NOT NULL, material_schema_ver TEXT NOT NULL,
       normalization_ver TEXT NOT NULL, routing_ver TEXT NOT NULL,
       ingested_at TEXT NOT NULL, active INTEGER NOT NULL DEFAULT 1)",
    "CREATE INDEX IF NOT EXISTS material_term_profile_idx
       ON material_term(resolver_profile,material_type,mapping_key)",
    "CREATE TABLE IF NOT EXISTS ontology_release (
       bundle_ver TEXT PRIMARY KEY, profile TEXT NOT NULL, release_id TEXT NOT NULL,
       source_path TEXT NOT NULL, source_url TEXT NOT NULL, sha256 TEXT NOT NULL,
       manifest_hash TEXT NOT NULL, concept_count INTEGER NOT NULL,
       active_count INTEGER NOT NULL, alias_count INTEGER NOT NULL, parsed_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS ontology_concept (
       bundle_ver TEXT NOT NULL, concept_id TEXT NOT NULL, preferred_label TEXT,
       label_norm TEXT NOT NULL, active INTEGER NOT NULL, definition TEXT NOT NULL,
       parents_json TEXT NOT NULL, xrefs_json TEXT NOT NULL,
       replaced_by_json TEXT NOT NULL, consider_json TEXT NOT NULL,
       taxon_json TEXT NOT NULL DEFAULT '[]', PRIMARY KEY(bundle_ver,concept_id),
       FOREIGN KEY(bundle_ver) REFERENCES ontology_release(bundle_ver))",
    "CREATE TABLE IF NOT EXISTS ontology_alias (
       bundle_ver TEXT NOT NULL, alias_id INTEGER NOT NULL, concept_id TEXT NOT NULL,
       alias TEXT NOT NULL, alias_norm TEXT NOT NULL, scope TEXT NOT NULL,
       active_concept INTEGER NOT NULL, PRIMARY KEY(bundle_ver,alias_id),
       UNIQUE(bundle_ver,concept_id,alias,scope),
       FOREIGN KEY(bundle_ver,concept_id) REFERENCES ontology_concept(bundle_ver,concept_id))",
    "CREATE INDEX IF NOT EXISTS ontology_alias_lookup_idx
       ON ontology_alias(bundle_ver,alias_norm,scope,active_concept)",
    "CREATE TABLE IF NOT EXISTS ontology_root_member (
       bundle_ver TEXT NOT NULL, root_id TEXT NOT NULL, concept_id TEXT NOT NULL,
       PRIMARY KEY(bundle_ver,root_id,concept_id),
       FOREIGN KEY(bundle_ver,concept_id) REFERENCES ontology_concept(bundle_ver,concept_id))",
    "CREATE TABLE IF NOT EXISTS retrieval_query (
       query_key TEXT PRIMARY KEY, resolver_profile TEXT NOT NULL,
       normalized_query TEXT NOT NULL, constraints_json TEXT NOT NULL,
       bundle_ver TEXT NOT NULL, bundle_manifest_hash TEXT NOT NULL,
       retrieval_ver TEXT NOT NULL, query_hash TEXT NOT NULL, created_at TEXT NOT NULL,
       FOREIGN KEY(bundle_ver) REFERENCES ontology_release(bundle_ver))",
    "CREATE TABLE IF NOT EXISTS material_term_query (
       mapping_key TEXT NOT NULL, query_key TEXT NOT NULL,
       PRIMARY KEY(mapping_key,query_key), FOREIGN KEY(mapping_key) REFERENCES material_term(mapping_key),
       FOREIGN KEY(query_key) REFERENCES retrieval_query(query_key))",
    "CREATE TABLE IF NOT EXISTS candidate (
       query_key TEXT NOT NULL, bundle_ver TEXT NOT NULL, concept_id TEXT NOT NULL,
       fused_rank INTEGER NOT NULL, fused_score REAL NOT NULL, methods_json TEXT NOT NULL,
       expanded INTEGER NOT NULL, candidate_hash TEXT NOT NULL, retrieval_ver TEXT NOT NULL,
       created_at TEXT NOT NULL, PRIMARY KEY(query_key,bundle_ver,concept_id,expanded,retrieval_ver),
       FOREIGN KEY(query_key) REFERENCES retrieval_query(query_key),
       FOREIGN KEY(bundle_ver,concept_id) REFERENCES ontology_concept(bundle_ver,concept_id))",
    "CREATE INDEX IF NOT EXISTS candidate_rank_idx
       ON candidate(query_key,expanded,fused_rank)",
    "CREATE TABLE IF NOT EXISTS material_mapping (
       mapping_key TEXT PRIMARY KEY, status TEXT NOT NULL, outcome TEXT,
       operator TEXT, confidence TEXT, represented_role TEXT,
       selected_json TEXT NOT NULL, alternatives_json TEXT NOT NULL,
       missing_candidate_terms_json TEXT NOT NULL, qualifier_coverage_json TEXT NOT NULL,
       exactness_check TEXT, relation_summary TEXT, indexable INTEGER NOT NULL DEFAULT 0,
       error TEXT, model TEXT, reasoning_effort TEXT, material_schema_ver TEXT NOT NULL,
       normalization_ver TEXT NOT NULL, routing_ver TEXT NOT NULL,
       bundle_manifest_hash TEXT NOT NULL, retrieval_ver TEXT NOT NULL,
       selector_prompt_ver TEXT NOT NULL, term_input_hash TEXT NOT NULL,
       candidate_hash TEXT NOT NULL, run_id TEXT, mapped_at TEXT NOT NULL,
       FOREIGN KEY(mapping_key) REFERENCES material_term(mapping_key))",
    "CREATE INDEX IF NOT EXISTS material_mapping_terminal_idx
       ON material_mapping(status,material_schema_ver,normalization_ver,routing_ver,
                           retrieval_ver,selector_prompt_ver)",
    "CREATE TABLE IF NOT EXISTS mapping_component (
       mapping_key TEXT NOT NULL, component_index INTEGER NOT NULL,
       bundle_ver TEXT NOT NULL, concept_id TEXT NOT NULL, relation TEXT NOT NULL,
       indexable INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(mapping_key,component_index),
       FOREIGN KEY(mapping_key) REFERENCES material_mapping(mapping_key),
       FOREIGN KEY(bundle_ver,concept_id) REFERENCES ontology_concept(bundle_ver,concept_id))",
    "CREATE TABLE IF NOT EXISTS selector_attempt (
       attempt_id INTEGER PRIMARY KEY AUTOINCREMENT, mapping_key TEXT NOT NULL,
       query_key TEXT NOT NULL, run_id TEXT NOT NULL, phase TEXT NOT NULL,
       model TEXT NOT NULL, reasoning_effort TEXT NOT NULL,
       material_schema_ver TEXT NOT NULL, normalization_ver TEXT NOT NULL,
       routing_ver TEXT NOT NULL, bundle_manifest_hash TEXT NOT NULL,
       retrieval_ver TEXT NOT NULL, selector_prompt_ver TEXT NOT NULL,
       term_input_hash TEXT NOT NULL, candidate_hash TEXT NOT NULL, worker_pid INTEGER,
       started_at TEXT NOT NULL, finished_at TEXT, elapsed_s REAL,
       status TEXT NOT NULL, error TEXT, raw_response TEXT,
       FOREIGN KEY(mapping_key) REFERENCES material_term(mapping_key))",
    "CREATE INDEX IF NOT EXISTS selector_attempt_provenance_idx
       ON selector_attempt(mapping_key,model,reasoning_effort,material_schema_ver,
                           normalization_ver,routing_ver,bundle_manifest_hash,
                           retrieval_ver,selector_prompt_ver,attempt_id)",
    "CREATE TABLE IF NOT EXISTS promotion_run (
       promotion_run_id TEXT PRIMARY KEY, policy_ver TEXT NOT NULL,
       bundle_manifest_hash TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT,
       status TEXT NOT NULL, promoted_count INTEGER, nonindexable_count INTEGER, error TEXT)",
    "CREATE TABLE IF NOT EXISTS mapping_promotion (
       promotion_run_id TEXT NOT NULL, mapping_key TEXT NOT NULL, policy_ver TEXT NOT NULL,
       source_run_id TEXT, source_model TEXT, outcome TEXT NOT NULL, confidence TEXT,
       selected_json TEXT NOT NULL, indexable INTEGER NOT NULL, reason TEXT NOT NULL,
       promoted_at TEXT NOT NULL, PRIMARY KEY(promotion_run_id,mapping_key),
       FOREIGN KEY(promotion_run_id) REFERENCES promotion_run(promotion_run_id),
       FOREIGN KEY(mapping_key) REFERENCES material_term(mapping_key))",
    "CREATE INDEX IF NOT EXISTS mapping_promotion_lookup_idx
       ON mapping_promotion(mapping_key,policy_ver,promotion_run_id)",
    "CREATE TABLE IF NOT EXISTS mapping_override (
       mapping_key TEXT NOT NULL, gse TEXT NOT NULL, status TEXT NOT NULL,
       selected_json TEXT NOT NULL, operator TEXT, evidence TEXT, reviewer TEXT,
       reviewed_at TEXT, PRIMARY KEY(mapping_key,gse),
       FOREIGN KEY(mapping_key) REFERENCES material_term(mapping_key))")
  dbWithTransaction(con, for (sql in ddl) dbExecute(con, sql))
  mh_add_columns(con, "material_term", c(active = "INTEGER NOT NULL DEFAULT 1"))
  dbExecute(con, "INSERT OR IGNORE INTO schema_migration VALUES (?,?)",
    params = list("material_schema_v1", mh_now()))
  dbExecute(con, "INSERT OR IGNORE INTO schema_migration VALUES (?,?)",
    params = list("material_term_active_v1", mh_now()))
  invisible(con)
}

ingest_material_terms <- function(con, path = MATERIAL_TERMS_JSONL) {
  if (!file.exists(path)) stop("missing material term export: ", path, call. = FALSE)
  init_material_store(con)
  lines <- readLines(path, warn = FALSE, encoding = "UTF-8")
  now <- mh_now()
  dbWithTransaction(con, {
    dbExecute(con, "UPDATE material_term SET active=0")
    for (line in lines[nzchar(lines)]) {
      z <- fromJSON(line, simplifyVector = FALSE)
      required <- c("mapping_key", "field", "material_type", "resolver_profile",
        "route_reason", "normalized_term", "semantic_context", "surface_forms",
        "role_counts", "mention_count", "contexts", "snapshots", "label_schemas",
        "vocab_versions", "prompt_variants", "material_schema_ver",
        "normalization_ver", "routing_ver", "input_hash")
      if (!is.list(z) || !setequal(names(z), required))
        stop("invalid material term payload shape", call. = FALSE)
      payload <- z; payload$input_hash <- NULL
      if (!identical(z$input_hash, mh_sha256_text(mh_canonical_json(payload))))
        stop("material term input hash mismatch: ", z$mapping_key, call. = FALSE)
      identity <- list(field = z$field, material_type = z$material_type,
        normalized_term = z$normalized_term, material_schema_ver = z$material_schema_ver,
        normalization_ver = z$normalization_ver, routing_ver = z$routing_ver,
        resolver_profile = z$resolver_profile, semantic_context = z$semantic_context)
      expected_key <- paste0("mh_", substr(mh_sha256_text(mh_canonical_json(identity)), 1, 24))
      if (!identical(z$mapping_key, expected_key))
        stop("material term mapping key mismatch: ", z$mapping_key, call. = FALSE)
      if (!identical(z$material_schema_ver, MATERIAL_SCHEMA_VER) ||
          !identical(z$normalization_ver, MATERIAL_NORMALIZATION_VER) ||
          !identical(z$routing_ver, MATERIAL_ROUTING_VER))
        stop("material term versions do not match the current material code", call. = FALSE)
      surface_n <- sum(vapply(z$surface_forms, function(x) as.integer(x$count), integer(1)))
      role_n <- sum(vapply(z$role_counts, as.integer, integer(1)))
      if (!identical(as.integer(z$mention_count), as.integer(surface_n)) ||
          !identical(as.integer(z$mention_count), as.integer(role_n)))
        stop("material term mention counts do not reconcile: ", z$mapping_key, call. = FALSE)
      prior <- dbGetQuery(con, "SELECT input_hash FROM material_term WHERE mapping_key=?",
        params = list(z$mapping_key))
      dbExecute(con, "INSERT INTO material_term
      (mapping_key,field,material_type,resolver_profile,route_reason,normalized_term,
       semantic_context_json,surface_forms_json,role_counts_json,mention_count,contexts_json,
       snapshots_json,label_schemas_json,vocab_versions_json,prompt_variants_json,input_hash,
       material_schema_ver,normalization_ver,routing_ver,ingested_at,active)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1)
      ON CONFLICT(mapping_key) DO UPDATE SET
       field=excluded.field,material_type=excluded.material_type,
       resolver_profile=excluded.resolver_profile,route_reason=excluded.route_reason,
       normalized_term=excluded.normalized_term,semantic_context_json=excluded.semantic_context_json,
       surface_forms_json=excluded.surface_forms_json,role_counts_json=excluded.role_counts_json,
       mention_count=excluded.mention_count,contexts_json=excluded.contexts_json,
       snapshots_json=excluded.snapshots_json,label_schemas_json=excluded.label_schemas_json,
       vocab_versions_json=excluded.vocab_versions_json,
       prompt_variants_json=excluded.prompt_variants_json,input_hash=excluded.input_hash,
       material_schema_ver=excluded.material_schema_ver,
       normalization_ver=excluded.normalization_ver,routing_ver=excluded.routing_ver,
       ingested_at=excluded.ingested_at,active=1",
      params = list(z$mapping_key, z$field, z$material_type, z$resolver_profile, z$route_reason,
        z$normalized_term, mh_canonical_json(z$semantic_context), mh_canonical_json(z$surface_forms),
        mh_canonical_json(z$role_counts), as.integer(z$mention_count), mh_canonical_json(z$contexts),
        mh_canonical_json(z$snapshots), mh_canonical_json(z$label_schemas),
        mh_canonical_json(z$vocab_versions), mh_canonical_json(z$prompt_variants), z$input_hash,
        z$material_schema_ver, z$normalization_ver, z$routing_ver, now))
      if (nrow(prior) && !identical(prior$input_hash[[1]], z$input_hash)) {
        dbExecute(con, "UPDATE material_mapping SET status='stale',indexable=0,
          error='material term input changed' WHERE mapping_key=?",
          params = list(z$mapping_key))
        dbExecute(con, "UPDATE mapping_component SET indexable=0 WHERE mapping_key=?",
          params = list(z$mapping_key))
      }
    }
  })
  invisible(length(lines[nzchar(lines)]))
}
