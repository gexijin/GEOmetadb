#!/usr/bin/env Rscript

if(!exists("SELECTOR_PROMPT_VER",inherits=TRUE))source("harmonization/common.R")
if(!exists("candidate_hash",inherits=TRUE))source("harmonization/retrieval.R")

SELECTOR_MODEL<-"gpt-5.6-luna"
SELECTOR_EFFORT<-"low"
SELECTOR_OUTCOMES<-c("exact","target_broader","target_narrower","composite","ambiguous","none")
SELECTOR_OPERATORS<-c("all_of","any_of","unspecified")
SELECTOR_RELATIONS<-c("exact","broader","narrower","component")
SELECTOR_CONFIDENCE<-c("low","medium","high")
SELECTOR_ASSERTION_ROLES<-c("clinical_disease","spontaneous_animal_disease",
  "animal_model","in_vitro_model","infection_or_exposure","phenotype","unclear")
SELECTOR_QUALIFIER_KINDS<-c("stage","grade","course","metastatic_status",
  "treatment_response","acuity","anatomy","etiology","molecular_subtype",
  "inheritance","other")
SELECTOR_QUALIFIER_STATUS<-c("entailed","not_represented","uncertain")
SELECTOR_EVIDENCE_SOURCES<-c("candidate_label","candidate_alias",
  "candidate_definition","candidate_parent","none")
SELECTOR_EXACTNESS<-c("pass","fail","not_applicable")

SELECTOR_SYSTEM_PROMPT<-paste0(
"You harmonize raw GEO disease terms to MONDO using ONLY the supplied candidates. ",
"Preserve uncertainty and every disease-defining modifier. Never invent an identifier. ",
"Study context may disambiguate an acronym, but it cannot erase raw-term semantics, turn ",
"infection into clinical disease, turn a phenotype into a syndrome, or imply that a model ",
"organism actually has the modeled disease.\n\n",
"RELATION CONTRACT\n",
"exact means bidirectional semantic equivalence between the COMPLETE raw term and the ",
"candidate. Every stage, grade, course, recurrence, resistance, metastatic/localized status, ",
"acuity, anatomy, etiology, molecular subtype, and inheritance qualifier must be entailed by ",
"the candidate label, supplied alias, definition, or parent. Confidence in the disease family ",
"is not confidence that the relation is exact. If the candidate drops any defining qualifier, ",
"use target_broader. A more specific candidate is target_narrower and is rejected from the ",
"strict index. Infection or exposure is not exactly a clinical syndrome unless the supplied ",
"MONDO evidence explicitly treats them as synonymous.\n\n",
"Examples: BCLC stage C hepatocellular carcinoma -> hepatocellular carcinoma is ",
"target_broader because stage C is lost. Non-metastatic pancreatic cancer -> malignant ",
"pancreatic neoplasm is target_broader. Stage V chronic kidney disease -> end-stage renal ",
"failure may be exact because the stage meaning is preserved. ALK-driven neuroblastoma -> an ",
"ALK-defined neuroblastoma concept may be exact when its alias/definition explicitly requires ",
"ALK. SARS-CoV-2 infection in cultured cells -> COVID-19 is not exact.\n\n",
"COMPOSITES\n",
"Use composite only when the raw term asserts at least two INDEPENDENT diseases that coexist. ",
"Do not compose a concept with its ancestor/subtype, a disease spectrum, a slash-separated ",
"cohort label, alternative diagnoses, stage, biomarker, or generic injury. all_of requires ",
"coexistence in the asserted entity; any_of is for alternatives; unspecified is for unresolved ",
"set semantics. Every component must cover a distinct raw phrase.\n\n",
"ASSERTION ROLE AND CONFIDENCE\n",
"Choose clinical_disease for an affected human clinical cohort, spontaneous_animal_disease for ",
"naturally occurring animal disease, animal_model for an induced/genetic whole-animal model, ",
"in_vitro_model for cultured cells/organoids modeling a disease, infection_or_exposure when the ",
"samples are challenged or infected without evidence of the clinical syndrome, phenotype for a ",
"trait rather than a disease, and unclear when contexts conflict. High confidence requires both ",
"a clearly identified concept AND a clearly correct relation. If the concept is clear but any ",
"qualifier or entity-type treatment is uncertain, confidence cannot exceed medium.\n\n",
"QUALIFIER COVERAGE\n",
"List every disease-defining qualifier, including ones beyond any required_semantics hints. ",
"The raw field must be a verbatim span from raw_term, never text inferred only from study ",
"context or candidate evidence. ",
"For entailed, cite one selected concept_id and a VERBATIM span from its supplied label, alias, ",
"definition, or parent. evidence_source must be exactly candidate_label, candidate_alias, ",
"candidate_definition, or candidate_parent; never abbreviate these enum values. For ",
"not_represented or uncertain, concept_id, evidence_source, and evidence must each be JSON null, ",
"even when the study context suggests an explanation. exact requires every qualifier entailed ",
"and exactness_check=pass. ",
"target_broader normally has a not_represented qualifier and exactness_check=fail.\n\n",
"Return exactly one JSON object and no markdown. Required keys are exactly: outcome, operator, ",
"selected, alternatives, confidence, missing_candidate_terms, assertion_role, ",
"qualifier_coverage, exactness_check, relation_summary. outcome is exact|target_broader|",
"target_narrower|composite|ambiguous|none. operator is all_of|any_of|unspecified only for ",
"composite, otherwise null. selected is an array of {id,relation}; relation is exact|broader|",
"narrower|component. alternatives is an array of candidate IDs. confidence is low|medium|high. ",
"missing_candidate_terms is an array of at most five short disease phrases or []. assertion_role ",
"is clinical_disease|spontaneous_animal_disease|animal_model|in_vitro_model|",
"infection_or_exposure|phenotype|unclear. qualifier_coverage is an array of objects with exactly ",
"{raw,kind,status,concept_id,evidence_source,evidence}; kind is stage|grade|course|",
"metastatic_status|treatment_response|acuity|anatomy|etiology|molecular_subtype|inheritance|",
"other; status is entailed|not_represented|uncertain; evidence_source is candidate_label|",
"candidate_alias|candidate_definition|candidate_parent for entailed and null otherwise. ",
"exactness_check is pass|fail|not_applicable. ",
"relation_summary is one concise sentence. exact/broader/narrower select exactly one concept; ",
"composite selects at least two.")

strip_json_fence<-function(x){
  x<-trimws(as.character(x%||%""));x<-sub("^```(?:json)?\\s*","",x,perl=TRUE)
  sub("\\s*```$","",x,perl=TRUE)
}

candidate_frame<-function(con,mapping_key,expanded=FALSE){
  dbGetQuery(con,"SELECT c.concept_id,c.fused_rank,c.fused_score,c.methods_json,
      o.preferred_label,o.definition,o.parents_json,o.xrefs_json
    FROM candidate c JOIN ontology_concept o USING(concept_id)
    WHERE c.mapping_key=? AND c.expanded=? AND c.ontology_bundle_ver=?
      AND c.retrieval_ver=? AND o.active=1 ORDER BY c.fused_rank",
    params=list(mapping_key,as.integer(expanded),MONDO_BUNDLE_VER,RETRIEVAL_VER))
}

candidate_prompt_metadata<-function(con,cand,raw_term=""){
  ids<-cand$concept_id
  marks<-paste(rep("?",length(ids)),collapse=",")
  alias_rows<-dbGetQuery(con,paste0("SELECT concept_id,alias,scope FROM ontology_alias
    WHERE active_concept=1 AND ontology_bundle_ver=? AND scope<>'label'
      AND concept_id IN (",marks,")"),params=c(list(MONDO_BUNDLE_VER),as.list(ids)))
  parent_ids<-sort(unique(unlist(lapply(cand$parents_json,function(x)
    fromJSON(x,simplifyVector=TRUE)),use.names=FALSE)))
  parent_rows<-if(length(parent_ids))dbGetQuery(con,paste0(
    "SELECT concept_id,preferred_label FROM ontology_concept WHERE concept_id IN (",
    paste(rep("?",length(parent_ids)),collapse=","),")"),params=as.list(parent_ids)) else
    data.frame(concept_id=character(),preferred_label=character())
  scope_order<-c(exact=1L,broad=2L,narrow=3L,related=4L)
  prompts<-vector("list",nrow(cand));semantics<-vector("list",nrow(cand))
  direct_parents<-vector("list",nrow(cand))
  for(i in seq_len(nrow(cand))){
    aliases<-alias_rows[alias_rows$concept_id==ids[[i]],,drop=FALSE]
    if(nrow(aliases)){
      aliases$priority<-unname(scope_order[aliases$scope]);aliases$priority[is.na(aliases$priority)]<-9L
      alias_norm<-normalize_disease_term(aliases$alias);raw_norm<-normalize_disease_term(raw_term)
      partial_match<-vapply(alias_norm,function(a)
        grepl(raw_norm,a,fixed=TRUE)||grepl(a,raw_norm,fixed=TRUE),logical(1))
      aliases$raw_match<-ifelse(alias_norm==raw_norm,0L,
        ifelse(partial_match,1L,2L))
      aliases<-aliases[order(aliases$raw_match,aliases$priority,alias_norm),,drop=FALSE]
      aliases<-aliases[!duplicated(paste(aliases$scope,aliases$alias)),,drop=FALSE]
      aliases<-head(aliases,12L)
    }
    parents<-fromJSON(cand$parents_json[[i]],simplifyVector=TRUE)
    parent_objects<-lapply(parents,function(id)list(id=id,
      label=parent_rows$preferred_label[match(id,parent_rows$concept_id)]%||%NA_character_))
    alias_objects<-if(nrow(aliases))lapply(seq_len(nrow(aliases)),function(j)
      list(text=aliases$alias[[j]],scope=aliases$scope[[j]]))else list()
    prompts[[i]]<-list(id=ids[[i]],label=cand$preferred_label[[i]],aliases=alias_objects,
      definition=cand$definition[[i]],parents=parent_objects,
      rank=as.integer(cand$fused_rank[[i]]),score=cand$fused_score[[i]],
      retrieval=fromJSON(cand$methods_json[[i]],simplifyVector=FALSE))
    semantics[[i]]<-list(
      candidate_label=cand$preferred_label[[i]],
      candidate_alias=if(nrow(aliases))aliases$alias else character(),
      exact_alias=if(nrow(aliases))aliases$alias[aliases$scope=="exact"]else character(),
      candidate_definition=cand$definition[[i]],
      candidate_parent=vapply(parent_objects,function(z)as.character(z$label%||%""),character(1)))
    direct_parents[[i]]<-parents
  }
  names(semantics)<-ids;names(direct_parents)<-ids
  list(prompts=prompts,semantics=semantics,direct_parents=direct_parents)
}

detect_required_qualifiers<-function(term){
  term<-normalize_disease_term(term)
  patterns<-list(
    stage="(?:bclc\\s+)?stage\\s+[a-z0-9]+|early stage|late stage|advanced stage|end stage",
    grade="(?:high|low) grade|grade\\s+[a-z0-9]+",
    course="recurrent|relapsed|refractory",
    metastatic_status="non metastatic|metastatic|localized|locally advanced",
    treatment_response="(?:castration|hormone|platinum|drug)?\\s*resistant",
    acuity="acute|chronic",
    etiology="induced|associated|due to|related",
    molecular_subtype="positive|negative|mutant|wild type|driven")
  out<-list();n<-0L
  for(kind in names(patterns)){
    hits<-regmatches(term,gregexpr(paste0("\\b(?:",patterns[[kind]],")\\b"),term,perl=TRUE))[[1]]
    if(length(hits)&&!identical(hits,""))for(hit in unique(hits)){
      n<-n+1L;out[[n]]<-list(kind=kind,text=hit)
    }
  }
  out
}

selector_task<-function(con,mapping_key,expanded=FALSE){
  term<-dbGetQuery(con,"SELECT * FROM disease_term WHERE mapping_key=?",params=list(mapping_key))
  if(nrow(term)!=1L)stop("unknown disease mapping key: ",mapping_key,call.=FALSE)
  cand<-candidate_frame(con,mapping_key,expanded)
  if(!nrow(cand))stop("no candidates for ",mapping_key,call.=FALSE)
  metadata<-candidate_prompt_metadata(con,cand,term$normalized_term[[1]])
  body<-list(raw_term=term$normalized_term[[1]],
    surface_forms=fromJSON(term$surface_forms_json[[1]],simplifyVector=FALSE),
    organism_context=term$organism_context[[1]],
    representative_contexts=fromJSON(term$contexts_json[[1]],simplifyVector=FALSE),
    required_semantics=detect_required_qualifiers(term$normalized_term[[1]]),
    candidates=metadata$prompts)
  list(mapping_key=mapping_key,term=as.list(term[1,,drop=FALSE]),candidates=cand,
       candidate_ids=cand$concept_id,candidate_hash=candidate_hash(cand),
       candidate_semantics=metadata$semantics,direct_parents=metadata$direct_parents,
       raw_term=term$normalized_term[[1]],
       messages=list(list(role="system",content=SELECTOR_SYSTEM_PROMPT),
                     list(role="user",content=canonical_json(body))))
}

validate_selector_result<-function(raw,candidate_ids,raw_term="",
                                    candidate_semantics=NULL,direct_parents=NULL){
  parsed<-tryCatch(fromJSON(strip_json_fence(raw),simplifyVector=FALSE),error=function(e)e)
  if(inherits(parsed,"error"))stop("invalid JSON: ",conditionMessage(parsed),call.=FALSE)
  required<-c("outcome","operator","selected","alternatives","confidence",
              "missing_candidate_terms","assertion_role","qualifier_coverage",
              "exactness_check","relation_summary")
  if(!is.list(parsed)||!setequal(names(parsed),required))
    stop("JSON must contain exactly: ",paste(required,collapse=", "),call.=FALSE)
  scalar<-function(x,name){
    if(is.null(x)||length(x)!=1L||is.list(x)||is.na(x[[1]]))stop(name," must be a scalar",call.=FALSE)
    as.character(x[[1]])
  }
  nullable_scalar<-function(x,name){
    if(is.null(x))return(NULL)
    if(length(x)!=1L||is.list(x)||is.na(x[[1]]))stop(name," must be a scalar or null",call.=FALSE)
    as.character(x[[1]])
  }
  outcome<-scalar(parsed$outcome,"outcome")
  if(!outcome%in%SELECTOR_OUTCOMES)stop("invalid outcome",call.=FALSE)
  confidence<-scalar(parsed$confidence,"confidence")
  if(!confidence%in%SELECTOR_CONFIDENCE)stop("invalid confidence",call.=FALSE)
  assertion_role<-scalar(parsed$assertion_role,"assertion_role")
  if(!assertion_role%in%SELECTOR_ASSERTION_ROLES)stop("invalid assertion_role",call.=FALSE)
  exactness_check<-scalar(parsed$exactness_check,"exactness_check")
  if(!exactness_check%in%SELECTOR_EXACTNESS)stop("invalid exactness_check",call.=FALSE)
  relation_summary<-scalar(parsed$relation_summary,"relation_summary")
  if(!nzchar(trimws(relation_summary))||nchar(relation_summary)>500L)
    stop("relation_summary must be a concise nonempty sentence",call.=FALSE)
  operator<-if(is.null(parsed$operator))NULL else scalar(parsed$operator,"operator")
  selected<-parsed$selected%||%list();alternatives<-parsed$alternatives%||%list()
  missing<-parsed$missing_candidate_terms%||%list();coverage<-parsed$qualifier_coverage%||%list()
  if(!is.list(selected)||!is.list(alternatives)||!is.list(missing)||!is.list(coverage))
    stop("selected, alternatives, missing_candidate_terms, and qualifier_coverage must be arrays",call.=FALSE)
  normalized_selected<-lapply(selected,function(z){
    if(!is.list(z)||!setequal(names(z),c("id","relation")))
      stop("each selected item must have exactly id and relation",call.=FALSE)
    id<-scalar(z$id,"selected.id");rel<-scalar(z$relation,"selected.relation")
    if(!id%in%candidate_ids)stop("selected ID is outside candidates: ",id,call.=FALSE)
    if(!rel%in%SELECTOR_RELATIONS)stop("invalid selected relation",call.=FALSE)
    list(id=id,relation=rel)
  })
  selected_ids<-vapply(normalized_selected,`[[`,character(1),"id")
  if(anyDuplicated(selected_ids))stop("selected IDs must be unique",call.=FALSE)
  alternatives<-vapply(alternatives,function(z)scalar(z,"alternative"),character(1))
  if(any(!alternatives%in%candidate_ids))stop("alternative ID is outside candidates",call.=FALSE)
  missing<-vapply(missing,function(z)scalar(z,"missing_candidate_term"),character(1))
  missing<-unique(normalize_disease_term(missing[nzchar(missing)]))
  if(length(missing)>5L)stop("at most five missing candidate terms",call.=FALSE)
  raw_norm<-normalize_disease_term(raw_term)
  normalized_coverage<-lapply(coverage,function(z){
    fields<-c("raw","kind","status","concept_id","evidence_source","evidence")
    if(!is.list(z)||!setequal(names(z),fields))
      stop("each qualifier_coverage item must contain exactly: ",paste(fields,collapse=", "),call.=FALSE)
    raw_value<-scalar(z$raw,"qualifier_coverage.raw")
    kind<-scalar(z$kind,"qualifier_coverage.kind")
    status<-scalar(z$status,"qualifier_coverage.status")
    concept_id<-nullable_scalar(z$concept_id,"qualifier_coverage.concept_id")
    evidence_source<-nullable_scalar(z$evidence_source,"qualifier_coverage.evidence_source")
    evidence<-nullable_scalar(z$evidence,"qualifier_coverage.evidence")
    if(!kind%in%SELECTOR_QUALIFIER_KINDS)stop("invalid qualifier kind",call.=FALSE)
    if(!status%in%SELECTOR_QUALIFIER_STATUS)stop("invalid qualifier status",call.=FALSE)
    if(nzchar(raw_norm)&&!grepl(normalize_disease_term(raw_value),raw_norm,fixed=TRUE))
      stop("qualifier raw text is not present in raw_term: ",raw_value,call.=FALSE)
    if(status=="entailed"){
      if(is.null(concept_id)||!concept_id%in%selected_ids)
        stop("entailed qualifier must cite a selected concept",call.=FALSE)
      if(is.null(evidence_source)||!evidence_source%in%setdiff(SELECTOR_EVIDENCE_SOURCES,"none")||
         is.null(evidence)||!nzchar(evidence))
        stop("entailed qualifier requires candidate evidence",call.=FALSE)
      if(!is.null(candidate_semantics)){
        corpus<-candidate_semantics[[concept_id]][[evidence_source]]%||%character()
        evidence_norm<-normalize_disease_term(evidence)
        if(!length(corpus)||!any(vapply(corpus,function(x)
          grepl(evidence_norm,normalize_disease_term(x),fixed=TRUE),logical(1))))
          stop("qualifier evidence is not a verbatim candidate span",call.=FALSE)
      }
    }else if(!is.null(concept_id)||!is.null(evidence_source)||!is.null(evidence))
      stop("unrepresented/uncertain qualifier evidence fields must be null",call.=FALSE)
    list(raw=raw_value,kind=kind,status=status,concept_id=concept_id,
         evidence_source=evidence_source,evidence=evidence)
  })
  n<-length(normalized_selected)
  if(outcome=="composite"){
    if(n<2L)stop("composite requires at least two selected concepts",call.=FALSE)
    if(is.null(operator)||!operator%in%SELECTOR_OPERATORS)stop("composite requires an operator",call.=FALSE)
    if(!is.null(direct_parents))for(id in selected_ids){
      overlap<-intersect(direct_parents[[id]]%||%character(),selected_ids)
      if(length(overlap))stop("composite concepts overlap directly in the ontology hierarchy",call.=FALSE)
    }
  }else{
    if(!is.null(operator))stop("operator must be null outside composite",call.=FALSE)
    if(outcome%in%c("exact","target_broader","target_narrower")&&n!=1L)
      stop(outcome," requires exactly one selected concept",call.=FALSE)
    if(outcome%in%c("ambiguous","none")&&n!=0L)stop(outcome," cannot select a concept",call.=FALSE)
  }
  want_rel<-c(exact="exact",target_broader="broader",target_narrower="narrower")
  if(outcome%in%names(want_rel)&&normalized_selected[[1]]$relation!=want_rel[[outcome]])
    stop("selected relation conflicts with outcome",call.=FALSE)
  if(outcome=="composite"&&any(!vapply(normalized_selected,`[[`,character(1),"relation")%in%
     c("exact","component")))stop("composite relations must be exact/component",call.=FALSE)
  if(outcome=="exact"){
    if(exactness_check!="pass")stop("exact requires exactness_check=pass",call.=FALSE)
    if(length(normalized_coverage)&&any(vapply(normalized_coverage,`[[`,character(1),"status")!="entailed"))
      stop("exact requires every qualifier to be entailed",call.=FALSE)
    cues<-detect_required_qualifiers(raw_term)
    coverage_raw<-vapply(normalized_coverage,function(z)normalize_disease_term(z$raw),character(1))
    for(cue in cues)if(!length(coverage_raw)||!any(grepl(normalize_disease_term(cue$text),coverage_raw,fixed=TRUE)))
      stop("exact omitted required qualifier: ",cue$text,call.=FALSE)
    if(grepl("\\binfection\\b",raw_norm,perl=TRUE)&&!is.null(candidate_semantics)){
      semantic_text<-unlist(lapply(selected_ids,function(id)c(
        candidate_semantics[[id]]$candidate_label,candidate_semantics[[id]]$exact_alias)),use.names=FALSE)
      if(!any(grepl("\\binfection\\b",normalize_disease_term(semantic_text),perl=TRUE)))
        stop("infection cannot be exact to a candidate without infection label/exact-alias evidence",call.=FALSE)
    }
  }else if(exactness_check=="pass")stop("only exact may have exactness_check=pass",call.=FALSE)
  list(outcome=outcome,operator=operator,selected=normalized_selected,
       alternatives=as.list(alternatives),confidence=confidence,
       missing_candidate_terms=as.list(missing),assertion_role=assertion_role,
       qualifier_coverage=normalized_coverage,exactness_check=exactness_check,
       relation_summary=relation_summary)
}

disease_cache_key<-function(mapping_key,shards=as.integer(Sys.getenv(
  "HARMONIZATION_CACHE_SHARDS","12"))){
  shard<-strtoi(substr(sha256_text(mapping_key),1,7),16L)%%max(1L,shards)
  sprintf("geomine-disease-%s-%02d",SELECTOR_PROMPT_VER,shard)
}

call_selector_once<-function(messages,mapping_key,phase,call_fn=NULL){
  started<-Sys.time();pid<-Sys.getpid()
  if(is.null(call_fn)){
    if(!exists("chat_azure",mode="function"))source("R/chat_azure.R")
    call_fn<-function(input)chat_azure(input,model=SELECTOR_MODEL,max_tokens=1800L,
      reasoning_effort=SELECTOR_EFFORT,timeout=60,max_tries=3L,max_backoff=8,
      prompt_cache_key=disease_cache_key(mapping_key))
  }
  ans<-tryCatch(call_fn(messages),error=function(e)e)
  elapsed<-as.numeric(difftime(Sys.time(),started,units="secs"))
  if(inherits(ans,"error"))return(list(phase=phase,started_at=format(started,"%Y-%m-%d %H:%M:%S"),
    worker_pid=pid,elapsed_s=elapsed,status="request_failed",error=conditionMessage(ans),raw=NA_character_))
  list(phase=phase,started_at=format(started,"%Y-%m-%d %H:%M:%S"),worker_pid=pid,
       elapsed_s=elapsed,status="response_received",error=NA_character_,raw=as.character(ans))
}

repair_messages<-function(task,raw,error){
  c(task$messages,list(list(role="assistant",content=raw%||%""),
    list(role="user",content=paste0("Your response failed validation: ",error,
      ". Return a corrected JSON object only. IDs and evidence must remain in the supplied candidates."))))
}

run_selector_task<-function(task,expanded_task=NULL,call_fn=NULL){
  calls<-list();repaired<-FALSE
  do_phase<-function(t,phase){
    res<-call_selector_once(t$messages,t$mapping_key,phase,call_fn);calls[[length(calls)+1L]]<<-res
    if(res$status=="request_failed")return(list(error=res$error,status="request_failed",
                                                  candidate_hash=t$candidate_hash))
    validate<-function(raw)validate_selector_result(raw,t$candidate_ids,t$raw_term,
      t$candidate_semantics,t$direct_parents)
    val<-tryCatch(validate(res$raw),error=function(e)e)
    if(inherits(val,"error")){
      calls[[length(calls)]]$status<<-"invalid_schema";calls[[length(calls)]]$error<<-conditionMessage(val)
    }else calls[[length(calls)]]$status<<-"validated"
    if(inherits(val,"error")&&!repaired){
      repaired<<-TRUE
      rep<-call_selector_once(repair_messages(t,res$raw,conditionMessage(val)),t$mapping_key,
                              paste0(phase,"_repair"),call_fn)
      calls[[length(calls)+1L]]<<-rep
      if(rep$status=="request_failed")return(list(error=rep$error,status="request_failed",
                                                   candidate_hash=t$candidate_hash))
      val<-tryCatch(validate(rep$raw),error=function(e)e)
      if(inherits(val,"error")){
        calls[[length(calls)]]$status<<-"invalid_schema";calls[[length(calls)]]$error<<-conditionMessage(val)
      }else calls[[length(calls)]]$status<<-"validated"
    }
    if(inherits(val,"error"))return(list(error=conditionMessage(val),status="validation_failed",
                                          candidate_hash=t$candidate_hash))
    list(value=val,status="ok",candidate_hash=t$candidate_hash)
  }
  final<-do_phase(task,"initial")
  if(identical(final$status,"ok")&&length(final$value$missing_candidate_terms)&&
     !is.null(expanded_task))final<-do_phase(expanded_task,"expanded")
  list(mapping_key=task$mapping_key,calls=calls,final=final)
}

mapping_status_for_result<-function(x)switch(x$outcome,
  exact="proposed",target_broader="proposed",composite="proposed",
  target_narrower="rejected_narrower",ambiguous="ambiguous",none="none")
