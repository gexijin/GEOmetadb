#!/usr/bin/env Rscript

if(!exists("HARMONIZATION_RESULTS",inherits=TRUE))source("harmonization/common.R")

mapping_export_frame<-function(con){
  x<-dbGetQuery(con,"SELECT t.mapping_key,t.normalized_term,t.organism_context,
      t.surface_forms_json,t.mention_count,t.contexts_json,t.input_hash,
      m.status,m.outcome,m.operator,m.confidence,m.selected_json,m.alternatives_json,
      m.missing_candidate_terms_json,m.indexable,m.error,m.model,m.reasoning_effort,
      m.disease_schema_ver,m.ontology_bundle_ver,m.retrieval_ver,
      m.selector_prompt_ver,m.candidate_hash,m.run_id,m.mapped_at,
      m.assertion_role,m.qualifier_coverage_json,m.exactness_check,m.relation_summary,
      p.policy_ver AS promotion_policy_ver,p.promotion_run_id,p.promoted_at
    FROM disease_term t LEFT JOIN disease_mapping m USING(mapping_key)
    LEFT JOIN (
      SELECT mp.* FROM mapping_promotion mp
      JOIN mapping_promotion_run pr USING(promotion_run_id)
      WHERE pr.status='completed' AND mp.policy_ver=?
        AND mp.promotion_run_id=(SELECT mp2.promotion_run_id
          FROM mapping_promotion mp2 JOIN mapping_promotion_run pr2 USING(promotion_run_id)
          WHERE mp2.mapping_key=mp.mapping_key AND mp2.policy_ver=mp.policy_ver
            AND pr2.status='completed'
          ORDER BY pr2.finished_at DESC,mp2.promotion_run_id DESC LIMIT 1)
    ) p USING(mapping_key)
    ORDER BY t.mapping_key",params=list(PROMOTION_POLICY_VER))
  x$status[is.na(x$status)]<-"unmapped"
  concepts<-dbGetQuery(con,"SELECT concept_id,preferred_label
    FROM ontology_concept WHERE ontology_bundle_ver=?",params=list(MONDO_BUNDLE_VER))
  label_lookup<-setNames(concepts$preferred_label,concepts$concept_id)
  labels<-function(selected_json){
    z<-tryCatch(fromJSON(selected_json,simplifyVector=FALSE),error=function(e)list())
    if(!length(z))return("[]")
    ids<-vapply(z,`[[`,character(1),"id")
    enriched<-lapply(z,function(a){
      label<-label_lookup[[a$id]]
      list(id=a$id,relation=a$relation,label=label%||%NA_character_)
    })
    canonical_json(enriched)
  }
  x$selected_concepts_json<-vapply(x$selected_json,labels,character(1))
  strict<-rep(NA_character_,nrow(x))
  for(i in which(x$indexable==1L)){
    z<-fromJSON(x$selected_json[[i]],simplifyVector=FALSE)
    ids<-sort(vapply(z,`[[`,character(1),"id"))
    strict[[i]]<-if(length(ids)>1L)paste(x$operator[[i]],paste(ids,collapse="+"),sep=":") else ids[[1]]
  }
  x$strict_group_key<-strict
  x$selected_json<-NULL
  x
}

annotation_mapping_json<-function(row,mapping_lookup,key_fn=disease_mapping_key){
  conditions<-tryCatch(fromJSON(row$conditions_json,simplifyVector=FALSE),error=function(e)list())
  json_or_empty<-function(x)if(is.null(x)||length(x)!=1L||is.na(x)||!nzchar(x))list()else
    tryCatch(fromJSON(x,simplifyVector=FALSE),error=function(e)list())
  out<-list()
  for(z in conditions){
    if(!identical(as.character(z$type%||%""),"disease")||!nzchar(as.character(z$term%||%"")))next
    key<-key_fn(z$term,row$organism,z$context%||%"")
    m<-mapping_lookup[[key]]
    out[[length(out)+1L]]<-list(raw_term=z$term,condition_context=z$context%||%NULL,
      mapping_key=key,status=m$status%||%"unmapped",outcome=m$outcome%||%NULL,
      operator=m$operator%||%NULL,indexable=isTRUE(as.integer(m$indexable)==1L),
      assertion_role=m$assertion_role%||%NULL,
      qualifier_coverage=json_or_empty(m$qualifier_coverage_json),
      exactness_check=m$exactness_check%||%NULL,
      selected=json_or_empty(m$selected_concepts_json),
      strict_group_key=m$strict_group_key%||%NULL)
  }
  canonical_json(out)
}

export_harmonization<-function(con,annotations_path="results/annotations.csv",
                               out_dir=HARMONIZATION_RESULTS){
  dir.create(out_dir,recursive=TRUE,showWarnings=FALSE)
  mappings<-mapping_export_frame(con)
  atomic_write_csv(mappings,file.path(out_dir,"disease_mappings.csv"))
  if(!file.exists(annotations_path))stop("missing raw catalogue: ",annotations_path,call.=FALSE)
  annotations<-read.csv(annotations_path,stringsAsFactors=FALSE,check.names=FALSE)
  lookup<-setNames(lapply(seq_len(nrow(mappings)),function(i)as.list(mappings[i,,drop=FALSE])),
                   mappings$mapping_key)
  key_cache<-new.env(hash=TRUE,parent=emptyenv())
  cached_key<-function(term,organism,context){
    raw<-paste(as.character(term%||%""),as.character(organism%||%""),
               as.character(context%||%""),sep="\u001f")
    if(exists(raw,envir=key_cache,inherits=FALSE))return(get(raw,envir=key_cache,inherits=FALSE))
    value<-disease_mapping_key(term,organism,context);assign(raw,value,envir=key_cache);value
  }
  mapped_json<-rep("[]",nrow(annotations))
  has_disease<-grepl('"type":"disease"',annotations$conditions_json,fixed=TRUE)
  idx<-which(!is.na(has_disease)&has_disease)
  mapped_json[idx]<-vapply(idx,function(i)
    annotation_mapping_json(as.list(annotations[i,,drop=FALSE]),lookup,cached_key),character(1))
  annotations$disease_mapping_json<-mapped_json
  atomic_write_csv(annotations,file.path(out_dir,"annotations_harmonized.csv"))
  unresolved<-mappings[is.na(mappings$indexable)|mappings$indexable!=1L,
    c("mapping_key","normalized_term","organism_context","mention_count","status",
      "outcome","error","missing_candidate_terms_json"),drop=FALSE]
  atomic_write_csv(unresolved,file.path(out_dir,"unresolved.csv"))
  release<-dbGetQuery(con,"SELECT * FROM ontology_release WHERE bundle_ver=?",
                      params=list(MONDO_BUNDLE_VER))
  manifest<-list(generated_at=format(Sys.time(),"%Y-%m-%dT%H:%M:%S%z"),
    disease_schema_ver=DISEASE_SCHEMA_VER,ontology_bundle_ver=MONDO_BUNDLE_VER,
    retrieval_ver=RETRIEVAL_VER,selector_prompt_ver=SELECTOR_PROMPT_VER,
    promotion_policy_ver=PROMOTION_POLICY_VER,
    ontology=if(nrow(release))as.list(release[1,,drop=FALSE])else NULL,
    term_export_sha256=if(file.exists(DISEASE_TERMS_JSONL))sha256_file(DISEASE_TERMS_JSONL)else NULL,
    mappings_sha256=sha256_file(file.path(out_dir,"disease_mappings.csv")),
    annotations_harmonized_sha256=sha256_file(file.path(out_dir,"annotations_harmonized.csv")),
    counts=as.list(table(mappings$status)),
    calibration="Deterministic unique label/exact-synonym matches and selector-v2 exact/high mappings whose explicit qualifier coverage passes the separately versioned promotion guard are indexable. Promotion still requires gold calibration before an accuracy claim.")
  atomic_write_lines(canonical_json(manifest),file.path(out_dir,"provenance_manifest.json"))
  invisible(manifest)
}
