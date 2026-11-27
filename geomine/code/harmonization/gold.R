#!/usr/bin/env Rscript

if(!exists("HARMONIZATION_RESULTS",inherits=TRUE))source("harmonization/common.R")
if(!exists("split_composite_queries",inherits=TRUE))source("harmonization/retrieval.R")

stable_sample<-function(keys,n,salt){
  keys<-unique(keys);if(!length(keys))return(character())
  ord<-order(vapply(keys,function(k)sha256_text(paste(salt,k,sep="|")),character(1)),keys)
  head(keys[ord],min(as.integer(n),length(keys)))
}

review_population<-function(con){
  x<-dbGetQuery(con,"SELECT t.mapping_key,t.normalized_term,t.organism_context,
      t.mention_count,t.contexts_json,t.surface_forms_json,
      m.status AS mapping_status,
      c.fused_score,c.methods_json,c.concept_id,o.preferred_label
    FROM disease_term t
    LEFT JOIN disease_mapping m USING(mapping_key)
    LEFT JOIN candidate c ON c.mapping_key=t.mapping_key AND c.expanded=0 AND c.fused_rank=1
      AND c.ontology_bundle_ver=? AND c.retrieval_ver=?
    LEFT JOIN ontology_concept o ON o.concept_id=c.concept_id
    ORDER BY t.mapping_key",params=list(MONDO_BUNDLE_VER,RETRIEVAL_VER))
  x$mapping_status[is.na(x$mapping_status)]<-"unmapped"
  x$likely_composite<-vapply(x$normalized_term,function(z)length(split_composite_queries(z))>=3L,logical(1))
  x$method_disagreement<-vapply(x$methods_json,function(z){
    if(is.na(z)||!nzchar(z))return(TRUE);m<-fromJSON(z,simplifyDataFrame=TRUE)
    if(!is.data.frame(m)||!nrow(m))return(TRUE)
    length(unique(sub("_q[0-9]+$","",m$method)))<2L
  },logical(1))
  nonexact<-x$mapping_status!="accepted_exact"&!is.na(x$fused_score)
  q<-quantile(x$fused_score[nonexact],c(1/3,2/3),na.rm=TRUE,names=FALSE)
  x$score_band<-ifelse(is.na(x$fused_score),"none",ifelse(x$fused_score>=q[[2]],"high",
    ifelse(x$fused_score>=q[[1]],"middle","low")))
  fq<-quantile(x$mention_count[nonexact],0.75,na.rm=TRUE,names=FALSE)
  x$frequency_band<-ifelse(x$mention_count>=fq,"high","ordinary")
  x
}

choose_disjoint<-function(pool,n,salt,used=character())stable_sample(setdiff(pool,used),n,salt)

review_rows<-function(con,keys,include_stratum=TRUE,strata=NULL){
  if(!length(keys))return(data.frame())
  t<-dbGetQuery(con,paste0("SELECT * FROM disease_term WHERE mapping_key IN (",
    paste(rep("?",length(keys)),collapse=","),")"),params=as.list(keys))
  t<-t[match(keys,t$mapping_key),,drop=FALSE]
  candidate_json<-vapply(keys,function(key){
    c<-dbGetQuery(con,"SELECT c.concept_id,c.fused_rank,c.fused_score,o.preferred_label,o.definition
      FROM candidate c JOIN ontology_concept o USING(concept_id)
      WHERE c.mapping_key=? AND c.expanded=0 AND c.ontology_bundle_ver=?
      AND c.retrieval_ver=? ORDER BY c.fused_rank",params=list(key,MONDO_BUNDLE_VER,RETRIEVAL_VER))
    if(!nrow(c)){
      selected<-dbGetQuery(con,"SELECT selected_json FROM disease_mapping
        WHERE mapping_key=? AND status='accepted_exact'",params=list(key))
      if(nrow(selected)){
        ids<-vapply(fromJSON(selected$selected_json[[1]],simplifyVector=FALSE),`[[`,
                    character(1),"id")
        if(length(ids))c<-dbGetQuery(con,paste0("SELECT concept_id,1 AS fused_rank,
          1.0 AS fused_score,preferred_label,definition FROM ontology_concept
          WHERE concept_id IN (",paste(rep("?",length(ids)),collapse=","),")"),
          params=as.list(ids))
      }
    }
    canonical_json(lapply(seq_len(nrow(c)),function(i)as.list(c[i,,drop=FALSE])))
  },character(1))
  raw_terms<-vapply(t$surface_forms_json,function(z){
    s<-fromJSON(z,simplifyVector=FALSE)
    if(length(s))as.character(s[[1]]$term)else""
  },character(1))
  out<-data.frame(review_id=sprintf("DH%04d",seq_along(keys)),mapping_key=keys,
    raw_term=raw_terms,normalized_term=t$normalized_term,organism_context=t$organism_context,
    mention_count=t$mention_count,contexts_json=t$contexts_json,candidates_json=candidate_json,
    primary_outcome="",primary_operator="",primary_concept_ids="",primary_notes="",
    secondary_status="pending",secondary_outcome="",secondary_concept_ids="",
    stringsAsFactors=FALSE)
  if(include_stratum)out$stratum<-strata
  out
}

generate_review_sets<-function(con,out_dir=HARMONIZATION_RESULTS){
  pop<-review_population(con);used<-character();chosen<-character();strata<-character()
  add<-function(keys,label){used<<-c(used,keys);chosen<<-c(chosen,keys);strata<<-c(strata,rep(label,length(keys)))}
  k<-choose_disjoint(pop$mapping_key[pop$mapping_status=="accepted_exact"],200,"gold-exact",used);add(k,"exact")
  unresolved<-pop[pop$mapping_status!="accepted_exact"&!pop$likely_composite,,drop=FALSE]
  for(score in c("high","middle","low"))for(freq in c("high","ordinary")){
    k<-choose_disjoint(unresolved$mapping_key[unresolved$score_band==score&
      unresolved$frequency_band==freq],100,paste("gold",score,freq),used)
    add(k,paste("unresolved",score,freq,sep="_"))
  }
  k<-choose_disjoint(pop$mapping_key[pop$likely_composite],100,"gold-composite",used);add(k,"likely_composite")
  hard<-pop$mapping_key[pop$score_band%in%c("low","none")|pop$method_disagreement|
                         grepl("unspecified|other|disease|syndrome",pop$normalized_term)]
  k<-choose_disjoint(hard,100,"gold-hard",used);add(k,"hard_noisy_broad")
  if(length(chosen)<1000L){k<-choose_disjoint(pop$mapping_key,1000L-length(chosen),"gold-fill",used);add(k,"deterministic_fill")}
  gold<-review_rows(con,head(chosen,1000L),TRUE,head(strata,1000L))
  atomic_write_csv(gold,file.path(out_dir,"gold_1000.csv"))

  # Balanced blind audit. Review IDs reveal neither stratum nor current mapping.
  audit_keys<-character()
  for(label in c("exact","unresolved","likely_composite","hard_noisy_broad")){
    n<-switch(label,exact=40L,unresolved=120L,likely_composite=20L,hard_noisy_broad=20L)
    pool<-if(label=="exact")pop$mapping_key[pop$mapping_status=="accepted_exact"] else
      if(label=="likely_composite")pop$mapping_key[pop$likely_composite] else
      if(label=="hard_noisy_broad")hard else unresolved$mapping_key
    audit_keys<-c(audit_keys,choose_disjoint(pool,n,paste0("audit-",label),c(chosen,audit_keys)))
  }
  audit<-review_rows(con,audit_keys,FALSE);audit$review_id<-sprintf("AUD%04d",seq_len(nrow(audit)))
  atomic_write_csv(audit,file.path(out_dir,"audit_blind_200.csv"))

  smoke<-character()
  strata_smoke<-list(
    high_frequency=unresolved$mapping_key[unresolved$frequency_band=="high"],
    high_score=unresolved$mapping_key[unresolved$score_band=="high"],
    middle_score=unresolved$mapping_key[unresolved$score_band=="middle"],
    low_score=unresolved$mapping_key[unresolved$score_band=="low"],
    likely_composite=pop$mapping_key[pop$likely_composite&pop$mapping_status!="accepted_exact"])
  smoke_rows<-list()
  for(nm in names(strata_smoke)){
    k<-choose_disjoint(strata_smoke[[nm]],10,paste0("smoke-",nm),smoke)
    smoke<-c(smoke,k);smoke_rows[[nm]]<-data.frame(mapping_key=k,stratum=nm)
  }
  smoke_df<-do.call(rbind,smoke_rows)
  atomic_write_csv(smoke_df,file.path(out_dir,"smoke_50.csv"))
  atomic_write_lines(smoke_df$mapping_key,file.path(out_dir,"smoke_50_keys.txt"))
  invisible(list(gold=nrow(gold),audit=nrow(audit),smoke=nrow(smoke_df)))
}
