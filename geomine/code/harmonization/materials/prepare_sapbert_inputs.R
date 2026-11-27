#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/materials/routing.R")

prepare_material_sapbert_inputs <- function(con,
  aliases_path = file.path(MATERIAL_HARMONIZATION_CACHE_DIR, "uberon_biofluid_aliases.tsv"),
  queries_path = file.path(MATERIAL_HARMONIZATION_CACHE_DIR, "biofluid_queries.jsonl")) {
  aliases <- dbGetQuery(con, "SELECT a.alias_id,a.concept_id,a.alias
    FROM ontology_alias a WHERE a.bundle_ver=? AND a.active_concept=1
      AND EXISTS (SELECT 1 FROM ontology_root_member r WHERE r.bundle_ver=a.bundle_ver
        AND r.concept_id=a.concept_id) ORDER BY a.concept_id,a.alias_norm,a.alias",
    params = list(UBERON_BUNDLE_VER))
  aliases$alias_id <- seq_len(nrow(aliases))
  dir.create(dirname(aliases_path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("material-sapbert-alias-", tmpdir = dirname(aliases_path))
  write.table(aliases, tmp, sep = "\t", quote = TRUE, row.names = FALSE, na = "")
  if (!file.rename(tmp, aliases_path)) stop("could not replace ", aliases_path, call. = FALSE)
  terms <- dbGetQuery(con, "SELECT mapping_key,normalized_term,input_hash
    FROM material_term WHERE active=1 AND resolver_profile='material_uberon'
      AND material_type='biofluid'
    ORDER BY mapping_key")
  manifest_hash <- dbGetQuery(con, "SELECT manifest_hash FROM ontology_release WHERE bundle_ver=?",
    params = list(UBERON_BUNDLE_VER))$manifest_hash
  if (length(manifest_hash) != 1L) stop("prepare UBERON before SapBERT inputs", call. = FALSE)
  lines <- vapply(seq_len(nrow(terms)), function(i) {
    query_key <- material_query_key("material_uberon", terms$normalized_term[[i]],
      bundle_manifest_hash = manifest_hash[[1]])
    mh_canonical_json(list(query_key = query_key, mapping_key = terms$mapping_key[[i]],
      term = terms$normalized_term[[i]], queries = mh_json_array(terms$normalized_term[[i]]),
      input_hash = terms$input_hash[[i]]))
  }, character(1))
  mh_atomic_write_lines(lines, queries_path)
  manifest <- list(driver_version = MATERIAL_SAPBERT_DRIVER_VER,
    model = MATERIAL_SAPBERT_MODEL, revision = MATERIAL_SAPBERT_REVISION,
    max_tokens = 25L, pooling = "cls", normalization = "l2", bundle_ver = UBERON_BUNDLE_VER,
    retrieval_ver = MATERIAL_RETRIEVAL_VER, aliases_path = aliases_path,
    aliases_sha256 = mh_sha256_file(aliases_path), alias_count = nrow(aliases),
    queries_path = queries_path, queries_sha256 = mh_sha256_file(queries_path),
    query_key_count = nrow(terms))
  mh_atomic_write_lines(mh_canonical_json(manifest),
    file.path(MATERIAL_HARMONIZATION_CACHE_DIR, "sapbert_inputs_manifest.json"))
  manifest
}

if (sys.nframe() == 0L) {
  con <- open_material_store(); on.exit(dbDisconnect(con), add = TRUE)
  print(prepare_material_sapbert_inputs(con))
}
