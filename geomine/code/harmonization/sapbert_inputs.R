#!/usr/bin/env Rscript

if (!exists("SAPBERT_MODEL",inherits=TRUE))source("harmonization/common.R")
if (!exists("split_composite_queries",inherits=TRUE))source("harmonization/retrieval.R")

prepare_sapbert_inputs <- function(con,
  aliases_path=file.path(CACHE_DIR,"sapbert_aliases.tsv"),
  queries_path=file.path(CACHE_DIR,"sapbert_queries.jsonl")) {
  aliases<-dbGetQuery(con,"SELECT concept_id,MIN(alias) AS alias,alias_norm
    FROM ontology_alias WHERE ontology_bundle_ver=? AND active_concept=1
      AND alias_norm<>'' GROUP BY concept_id,alias_norm ORDER BY concept_id,alias_norm",
    params=list(MONDO_BUNDLE_VER))
  aliases$alias_id<-seq_len(nrow(aliases))
  aliases<-aliases[,c("alias_id","concept_id","alias")]
  dir.create(dirname(aliases_path),recursive=TRUE,showWarnings=FALSE)
  tmp<-tempfile("sapbert-aliases-",tmpdir=dirname(aliases_path))
  write.table(aliases,tmp,sep="\t",quote=TRUE,row.names=FALSE,na="")
  if(!file.rename(tmp,aliases_path))stop("could not replace ",aliases_path,call.=FALSE)

  # Unique active exact matches never need a model.  Everything else receives
  # semantic retrieval, including exact-synonym collisions and related synonyms.
  terms<-dbGetQuery(con,"WITH exact_active AS (
      SELECT alias_norm,COUNT(DISTINCT concept_id) AS n
      FROM ontology_alias WHERE ontology_bundle_ver=? AND active_concept=1
        AND scope IN ('label','exact') GROUP BY alias_norm)
    SELECT t.mapping_key,t.normalized_term,t.input_hash
    FROM disease_term t LEFT JOIN exact_active e
      ON e.alias_norm=t.normalized_term
    WHERE COALESCE(e.n,0)<>1 ORDER BY t.mapping_key",params=list(MONDO_BUNDLE_VER))
  lines<-vapply(seq_len(nrow(terms)),function(i)canonical_json(list(
    mapping_key=terms$mapping_key[[i]],term=terms$normalized_term[[i]],
    queries=json_array(split_composite_queries(terms$normalized_term[[i]])),
    input_hash=terms$input_hash[[i]])),character(1))
  atomic_write_lines(lines,queries_path)
  manifest<-list(model=SAPBERT_MODEL,revision=SAPBERT_REVISION,max_tokens=25L,
    pooling="cls",normalization="l2",ontology_bundle_ver=MONDO_BUNDLE_VER,
    retrieval_ver=RETRIEVAL_VER,aliases_path=aliases_path,
    aliases_sha256=sha256_file(aliases_path),alias_count=nrow(aliases),
    queries_path=queries_path,queries_sha256=sha256_file(queries_path),
    query_key_count=nrow(terms))
  atomic_write_lines(canonical_json(manifest),file.path(CACHE_DIR,"sapbert_inputs_manifest.json"))
  manifest
}
