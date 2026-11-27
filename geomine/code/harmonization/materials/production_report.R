#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")

material_population_report <- function(con,
  path = file.path(MATERIAL_HARMONIZATION_RESULTS, "population_manifest.json")) {
  bundle_hash <- material_bundle_manifest("material_uberon")$hash
  profile <- dbGetQuery(con, "SELECT resolver_profile,material_type,route_reason,
      COUNT(*) mapping_keys,SUM(mention_count) mentions,
      SUM(CASE WHEN mention_count=1 THEN 1 ELSE 0 END) singleton_keys
    FROM material_term WHERE active=1 GROUP BY resolver_profile,material_type,route_reason
    ORDER BY resolver_profile,material_type,route_reason")
  query <- dbGetQuery(con, "SELECT resolver_profile,COUNT(*) query_keys
    FROM retrieval_query q WHERE retrieval_ver=? AND EXISTS (
      SELECT 1 FROM material_term_query tq JOIN material_term t USING(mapping_key)
      WHERE tq.query_key=q.query_key AND t.active=1) GROUP BY resolver_profile
    ORDER BY resolver_profile", params = list(MATERIAL_RETRIEVAL_VER))
  disposition <- dbGetQuery(con, "SELECT COALESCE(status,'unmapped') status,COUNT(*) mapping_keys
    FROM material_term LEFT JOIN material_mapping USING(mapping_key) WHERE active=1
    GROUP BY COALESCE(status,'unmapped') ORDER BY status")
  candidates <- dbGetQuery(con, "SELECT expanded,COUNT(DISTINCT query_key) query_keys,
      COUNT(*) candidates,MIN(fused_rank) min_rank,MAX(fused_rank) max_rank
    FROM candidate c WHERE retrieval_ver=? AND EXISTS (
      SELECT 1 FROM material_term_query tq JOIN material_term t USING(mapping_key)
      WHERE tq.query_key=c.query_key AND t.active=1)
    GROUP BY expanded ORDER BY expanded",
    params = list(MATERIAL_RETRIEVAL_VER))
  retrieval <- dbGetQuery(con, "SELECT
      COALESCE(SUM(CASE WHEN m.status='accepted_exact'
        AND m.material_schema_ver=? AND m.normalization_ver=? AND m.routing_ver=?
        AND m.bundle_manifest_hash=? AND m.retrieval_ver=?
        AND m.term_input_hash=t.input_hash AND m.candidate_hash LIKE 'exact:%'
        THEN 1 ELSE 0 END),0)
        deterministic_exact,
      COALESCE(SUM(CASE WHEN m.status='no_candidate'
        AND m.material_schema_ver=? AND m.normalization_ver=? AND m.routing_ver=?
        AND m.bundle_manifest_hash=? AND m.retrieval_ver=?
        AND m.term_input_hash=t.input_hash AND m.candidate_hash='no_candidate'
        AND NOT EXISTS (SELECT 1 FROM material_term_query tq JOIN candidate c USING(query_key)
          WHERE tq.mapping_key=t.mapping_key AND c.retrieval_ver=?)
        THEN 1 ELSE 0 END),0)
        no_candidate,
      COALESCE(SUM(CASE WHEN EXISTS (SELECT 1 FROM candidate c JOIN material_term_query tq
          ON tq.query_key=c.query_key WHERE tq.mapping_key=t.mapping_key
          AND c.expanded=0 AND c.retrieval_ver=?) THEN 1 ELSE 0 END),0) retrieved
    FROM material_term t LEFT JOIN material_mapping m USING(mapping_key)
    WHERE t.active=1 AND t.resolver_profile='material_uberon' AND t.material_type='biofluid'",
    params = list(MATERIAL_SCHEMA_VER, MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER,
      bundle_hash, MATERIAL_RETRIEVAL_VER, MATERIAL_SCHEMA_VER, MATERIAL_NORMALIZATION_VER,
      MATERIAL_ROUTING_VER, bundle_hash, MATERIAL_RETRIEVAL_VER, MATERIAL_RETRIEVAL_VER,
      MATERIAL_RETRIEVAL_VER))
  ambiguous_exact <- dbGetQuery(con, "SELECT COUNT(*) n FROM material_term t
    WHERE t.active=1 AND t.resolver_profile='material_uberon' AND t.material_type='biofluid'
      AND (SELECT COUNT(DISTINCT a.concept_id) FROM ontology_alias a
        WHERE a.bundle_ver=? AND a.alias_norm=t.normalized_term AND a.active_concept=1
          AND a.scope IN ('label','exact') AND EXISTS (SELECT 1 FROM ontology_root_member r
            WHERE r.bundle_ver=a.bundle_ver AND r.concept_id=a.concept_id)) > 1",
    params = list(UBERON_BUNDLE_VER))$n[[1]]
  selector_calls <- dbGetQuery(con, "SELECT COUNT(*) n FROM material_term t
    LEFT JOIN material_mapping m USING(mapping_key)
    WHERE t.active=1 AND t.resolver_profile='material_uberon' AND t.material_type='biofluid'
      AND EXISTS (SELECT 1 FROM material_term_query tq JOIN candidate c USING(query_key)
        WHERE tq.mapping_key=t.mapping_key AND c.expanded=0 AND c.retrieval_ver=?)
      AND NOT COALESCE((m.status='accepted_exact' AND m.material_schema_ver=?
        AND m.normalization_ver=? AND m.routing_ver=? AND m.bundle_manifest_hash=?
        AND m.retrieval_ver=? AND m.term_input_hash=t.input_hash
        AND m.candidate_hash LIKE 'exact:%'),0)
      AND NOT COALESCE((m.status IN ('proposed','rejected_narrower','ambiguous','none')
        AND m.model=? AND m.reasoning_effort=? AND m.material_schema_ver=?
        AND m.normalization_ver=? AND m.routing_ver=? AND m.bundle_manifest_hash=?
        AND m.retrieval_ver=? AND m.selector_prompt_ver=? AND m.term_input_hash=t.input_hash
        AND EXISTS (SELECT 1 FROM material_term_query tq JOIN candidate c USING(query_key)
          WHERE tq.mapping_key=t.mapping_key AND c.retrieval_ver=?
            AND c.candidate_hash=m.candidate_hash)),0)", params = list(MATERIAL_RETRIEVAL_VER,
      MATERIAL_SCHEMA_VER, MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, bundle_hash,
      MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_MODEL, MATERIAL_SELECTOR_EFFORT,
      MATERIAL_SCHEMA_VER, MATERIAL_NORMALIZATION_VER, MATERIAL_ROUTING_VER, bundle_hash,
      MATERIAL_RETRIEVAL_VER, MATERIAL_SELECTOR_PROMPT_VER, MATERIAL_RETRIEVAL_VER))$n[[1]]
  release <- dbGetQuery(con, "SELECT * FROM ontology_release WHERE bundle_ver=?",
    params = list(UBERON_BUNDLE_VER))
  attempts <- dbGetQuery(con, "SELECT status,COUNT(*) attempts FROM selector_attempt
    GROUP BY status ORDER BY status")
  runs <- dbGetQuery(con, "SELECT status,COUNT(*) runs FROM harmonization_run
    GROUP BY status ORDER BY status")
  promotions <- dbGetQuery(con, "SELECT policy_ver,status,COUNT(*) runs,
      COALESCE(SUM(promoted_count),0) promoted,COALESCE(SUM(nonindexable_count),0) nonindexable
    FROM promotion_run GROUP BY policy_ver,status ORDER BY policy_ver,status")
  retry_csv <- file.path(MATERIAL_HARMONIZATION_RESULTS, "material_retry.csv")
  retry_txt <- file.path(MATERIAL_HARMONIZATION_RESULTS, "material_retry.txt")
  retry_rows <- if (file.exists(retry_csv)) read.csv(retry_csv, stringsAsFactors = FALSE) else data.frame()
  usage_path <- "results/llm_usage.tsv"
  usage <- if (file.exists(usage_path)) read.delim(usage_path, stringsAsFactors = FALSE) else data.frame()
  material_usage <- if (nrow(usage) && "stage" %in% names(usage))
    usage[usage$stage == "material_harmonization", , drop = FALSE] else data.frame()
  artifact_hash <- function(file) if (file.exists(file)) mh_sha256_file(file) else NULL
  retrieval_summary <- list(
    deterministic_exact = as.integer(retrieval$deterministic_exact[[1]] %||% 0L),
    ambiguous_exact = as.integer(ambiguous_exact),
    retrieved = as.integer(retrieval$retrieved[[1]] %||% 0L),
    no_candidate = as.integer(retrieval$no_candidate[[1]] %||% 0L))
  manifest <- list(material_schema_ver = MATERIAL_SCHEMA_VER,
    normalization_ver = MATERIAL_NORMALIZATION_VER, routing_ver = MATERIAL_ROUTING_VER,
    retrieval_ver = MATERIAL_RETRIEVAL_VER,
    term_export_sha256 = if (file.exists(MATERIAL_TERMS_JSONL)) mh_sha256_file(MATERIAL_TERMS_JSONL) else NULL,
    profile_population = lapply(seq_len(nrow(profile)), function(i) as.list(profile[i, , drop = FALSE])),
    query_population = lapply(seq_len(nrow(query)), function(i) as.list(query[i, , drop = FALSE])),
    dispositions = lapply(seq_len(nrow(disposition)), function(i) as.list(disposition[i, , drop = FALSE])),
    candidate_diagnostics = lapply(seq_len(nrow(candidates)), function(i) as.list(candidates[i, , drop = FALSE])),
    retrieval_summary = retrieval_summary,
    projected_selector_calls = as.integer(selector_calls),
    ontology_releases = lapply(seq_len(nrow(release)), function(i) as.list(release[i, , drop = FALSE])),
    selector_attempts = lapply(seq_len(nrow(attempts)), function(i) as.list(attempts[i, , drop = FALSE])),
    runs = lapply(seq_len(nrow(runs)), function(i) as.list(runs[i, , drop = FALSE])),
    promotion_runs = lapply(seq_len(nrow(promotions)), function(i)
      as.list(promotions[i, , drop = FALSE])),
    retry_tail_count = nrow(retry_rows),
    retry_csv_sha256 = artifact_hash(retry_csv), retry_txt_sha256 = artifact_hash(retry_txt),
    lineage_table_sha256 = artifact_hash(MATERIAL_LINEAGE_TABLE),
    sapbert_hits_sha256 = artifact_hash(file.path(MATERIAL_HARMONIZATION_CACHE_DIR,
      "biofluid_sapbert_hits.jsonl")),
    paid_calls_made = sum(attempts$attempts) > 0L || nrow(material_usage) > 0L,
    paid_usage_rows = nrow(material_usage))
  mh_atomic_write_lines(mh_canonical_json(manifest), path)
  invisible(manifest)
}

if (sys.nframe() == 0L) {
  con <- open_material_store(readonly = TRUE); on.exit(dbDisconnect(con), add = TRUE)
  material_population_report(con)
}
