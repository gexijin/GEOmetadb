#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/export_terms.R")
source("harmonization/ontology.R")
source("harmonization/retrieval.R")
source("harmonization/sapbert_inputs.R")
source("harmonization/selector.R")
source("harmonization/exports.R")
source("harmonization/harmonize_parallel.R")
source("harmonization/promotion.R")
source("harmonization/reporting.R")

assert<-function(ok,msg)if(!isTRUE(ok))stop(msg,call.=FALSE)
expect_error<-function(expr,pattern=NULL){
  e<-tryCatch({force(expr);NULL},error=function(e)e)
  assert(inherits(e,"error"),"expected an error")
  if(!is.null(pattern))assert(grepl(pattern,conditionMessage(e)),paste("wrong error:",conditionMessage(e)))
  invisible(e)
}

assert(normalize_disease_term("β-thalassaemia; paediatric tumour") ==
       "beta thalassaemia pediatric tumor","normalization variants")
k1<-disease_mapping_key("Alpha disease","Homo sapiens","human")
k2<-disease_mapping_key(" alpha-disease ","Homo sapiens","human")
assert(identical(k1,k2),"stable normalized mapping key")
ctx<-list(
  list(gse="GSE3",summary="blood alpha",materials="blood",associated_conditions=character()),
  list(gse="GSE1",summary="blood alpha",materials="blood",associated_conditions=character()),
  list(gse="GSE2",summary="brain beta",materials="brain",associated_conditions="beta"))
a<-select_diverse_contexts(ctx,2);b<-select_diverse_contexts(rev(ctx),2)
assert(identical(a,b)&&a[[1]]$gse=="GSE1"&&a[[2]]$gse=="GSE2",
       "deterministic max-min contexts")

parsed<-parse_mondo_bundle("harmonization/fixtures/mondo-mini.json",verify=FALSE)
assert(nrow(parsed$concepts)==7L&&sum(parsed$concepts$active)==5L,"fixture ontology parse")
alpha<-parsed$concepts[parsed$concepts$concept_id=="MONDO:0000002",]
assert(identical(fromJSON(alpha$parents_json),"MONDO:0000001"),"parent parse")

td<-tempfile("harmonization-test-");dir.create(td)
db<-file.path(td,"harm.sqlite");con<-open_harmonization_store(db);on.exit(dbDisconnect(con),add=TRUE)
init_harmonization_store(con)
mapping_columns<-dbGetQuery(con,"PRAGMA table_info(disease_mapping)")$name
assert(all(c("assertion_role","qualifier_coverage_json","exactness_check",
             "relation_summary")%in%mapping_columns),"selector-v2 mapping columns")
dbWriteTable(con,"ontology_concept",parsed$concepts,append=TRUE,row.names=FALSE)
dbWriteTable(con,"ontology_alias",parsed$aliases,append=TRUE,row.names=FALSE)
dbExecute(con,"INSERT INTO ontology_release VALUES (?,?,?,?,?,?,?,?,?)",
  params=list(MONDO_BUNDLE_VER,MONDO_RELEASE,"fixture",MONDO_URL,MONDO_SHA256,7L,5L,nrow(parsed$aliases),"now"))

ann<-fromJSON("harmonization/fixtures/annotations-mini.json",simplifyDataFrame=TRUE)
terms_path<-file.path(td,"terms.jsonl")
x1<-export_disease_terms(ann,terms_path);bytes1<-readBin(terms_path,"raw",n=file.info(terms_path)$size)
x2<-export_disease_terms(ann[sample(seq_len(nrow(ann))),],terms_path)
bytes2<-readBin(terms_path,"raw",n=file.info(terms_path)$size)
assert(identical(bytes1,bytes2)&&x1$keys==4L,"stable pure term export")
lines<-lapply(readLines(terms_path),fromJSON,simplifyVector=FALSE)
one<-lines[[which(vapply(lines,function(z)z$normalized_term=="alpha disease",logical(1)))]]
assert(is.list(one$contexts)&&is.list(one$contexts[[1]]$materials),"singleton arrays preserved")
ingest_disease_terms(con,terms_path)

assert(resolve_unique_exact(con,"alpha disease")$concept_id=="MONDO:0000002","unique label exact")
assert(resolve_unique_exact(con,"a disease")$concept_id=="MONDO:0000002","unique synonym exact")
assert(resolve_unique_exact(con,"shared disease")$disposition=="collision","synonym collision")
assert(resolve_unique_exact(con,"old alpha disorder")$match_scope=="obsolete_replaced_by","obsolete redirect")
assert(resolve_unique_exact(con,"uncertain old disorder")$disposition=="obsolete_abstain","consider abstains")

docs<-split(parsed$aliases$alias_norm[parsed$aliases$active_concept==1L],
            parsed$aliases$concept_id[parsed$aliases$active_concept==1L])
ci<-build_tfidf_index(docs,char_ngrams,"char");wi<-build_tfidf_index(docs,word_ngrams,"word")
r<-retrieve_one("alpha disease and beta syndrome",ci,wi,NULL)
assert(all(c("MONDO:0000002","MONDO:0000003")%in%r$concept_id),"subphrase retrieval")
f<-fuse_candidate_lists(list(method_rows(data.frame(concept_id=c("X","Y"),score=c(.9,.8),rank=1:2),"a"),
                             method_rows(data.frame(concept_id=c("Y","X"),score=c(.9,.8),rank=1:2),"b")))
assert(nrow(f)==2L&&all(!duplicated(f$concept_id)),"RRF alias/concept collapse")

# SapBERT input/cache fingerprints are reproducible without loading a model.
m1<-prepare_sapbert_inputs(con,file.path(td,"aliases.tsv"),file.path(td,"queries.jsonl"))
m2<-prepare_sapbert_inputs(con,file.path(td,"aliases.tsv"),file.path(td,"queries.jsonl"))
assert(identical(m1$aliases_sha256,m2$aliases_sha256)&&identical(m1$queries_sha256,m2$queries_sha256),
       "cached embedding inputs reproducible")

cids<-c("MONDO:0000002","MONDO:0000003","MONDO:0000007")
valid<-function(outcome,operator=NULL,selected=list(),alternatives=list(),confidence="high",missing=list(),
                assertion_role="clinical_disease",coverage=list(),
                exactness=if(outcome=="exact")"pass"else"not_applicable",
                summary="The selected relation preserves the supplied disease semantics.")
  canonical_json(list(outcome=outcome,operator=operator,selected=selected,
    alternatives=alternatives,confidence=confidence,missing_candidate_terms=missing,
    assertion_role=assertion_role,qualifier_coverage=coverage,
    exactness_check=exactness,relation_summary=summary))
for(o in c("exact","target_broader","target_narrower")){
  rel<-switch(o,exact="exact",target_broader="broader",target_narrower="narrower")
  z<-validate_selector_result(valid(o,selected=list(list(id=cids[[1]],relation=rel))),cids)
  assert(z$outcome==o,paste("selector",o))
}
z<-validate_selector_result(valid("composite","all_of",list(
  list(id=cids[[1]],relation="component"),list(id=cids[[2]],relation="component"))),cids)
assert(length(z$selected)==2L&&z$operator=="all_of","composite/operator")
assert(validate_selector_result(valid("ambiguous",alternatives=as.list(cids[1:2])),cids)$outcome=="ambiguous",
       "ambiguous selector")
assert(validate_selector_result(valid("none"),cids)$outcome=="none","none selector")
expect_error(validate_selector_result(valid("exact",selected=list(list(id="MONDO:9999999",relation="exact"))),cids),
             "outside candidates")
expect_error(validate_selector_result(valid("composite",NULL,list(list(id=cids[[1]],relation="component"))),cids),
             "at least two")

# Selector-v2 exactness is a semantic contract, not a confidence synonym.
broader_stage<-list(list(raw="BCLC stage C",kind="stage",status="not_represented",
  concept_id=NULL,evidence_source=NULL,evidence=NULL))
expect_error(validate_selector_result(valid("exact",selected=list(
  list(id=cids[[1]],relation="exact")),coverage=broader_stage),cids,
  raw_term="BCLC stage C hepatocellular carcinoma"),"every qualifier")
expect_error(validate_selector_result(valid("exact",selected=list(
  list(id=cids[[1]],relation="exact"))),cids,
  raw_term="BCLC stage C hepatocellular carcinoma"),"omitted required qualifier")
assert(validate_selector_result(valid("target_broader",selected=list(
  list(id=cids[[1]],relation="broader")),coverage=broader_stage,exactness="fail"),cids,
  raw_term="BCLC stage C hepatocellular carcinoma")$outcome=="target_broader",
  "modifier loss is target_broader")
stage_semantics<-setNames(list(list(candidate_label="end stage renal failure",
  candidate_alias=character(),exact_alias=character(),
  candidate_definition="End-stage renal failure is chronic kidney disease stage V.",
  candidate_parent=character())),cids[[1]])
stage_coverage<-list(
  list(raw="stage V",kind="stage",status="entailed",concept_id=cids[[1]],
       evidence_source="candidate_definition",evidence="stage V"),
  list(raw="chronic kidney disease",kind="acuity",status="entailed",concept_id=cids[[1]],
       evidence_source="candidate_definition",evidence="chronic kidney disease"))
assert(validate_selector_result(valid("exact",selected=list(
  list(id=cids[[1]],relation="exact")),coverage=stage_coverage),cids,
  raw_term="stage V chronic kidney disease",candidate_semantics=stage_semantics)$outcome=="exact",
  "semantically equivalent stage mapping remains exact")
infection_semantics<-setNames(list(list(candidate_label="COVID-19",
  candidate_alias="coronavirus disease 2019",exact_alias="coronavirus disease 2019",
  candidate_definition="A respiratory disease caused by SARS-CoV-2.",candidate_parent=character())),cids[[1]])
infection_coverage<-list(list(raw="infection",kind="etiology",status="entailed",
  concept_id=cids[[1]],evidence_source="candidate_definition",evidence="SARS-CoV-2"))
expect_error(validate_selector_result(valid("exact",selected=list(
  list(id=cids[[1]],relation="exact")),coverage=infection_coverage),cids,
  raw_term="SARS-CoV-2 infection",candidate_semantics=infection_semantics),
  "infection cannot be exact")
hierarchy<-setNames(list(cids[[2]],character(),character()),cids)
expect_error(validate_selector_result(valid("composite","all_of",list(
  list(id=cids[[1]],relation="component"),list(id=cids[[2]],relation="component"))),
  cids,direct_parents=hierarchy),"overlap directly")

task<-list(mapping_key="key",candidate_ids=cids,candidate_hash="h",messages=list(),
  term=list(input_hash="i"),raw_term="",candidate_semantics=NULL,direct_parents=NULL)
responses<-c("not json",valid("exact",selected=list(list(id=cids[[1]],relation="exact"))))
mock<-function(input){ans<-responses[[1]];responses<<-responses[-1];ans}
rr<-run_selector_task(task,call_fn=mock)
assert(rr$final$status=="ok"&&length(rr$calls)==2L&&grepl("repair",rr$calls[[2]]$phase),"invalid JSON repair")
expanded<-task;expanded$candidate_ids<-c(cids,"MONDO:0000004");expanded$candidate_hash<-"h2"
responses<-c(valid("none",missing=list("gamma syndrome")),
             valid("exact",selected=list(list(id="MONDO:0000004",relation="exact"))))
rr<-run_selector_task(task,expanded,mock)
assert(rr$final$status=="ok"&&rr$final$candidate_hash=="h2"&&length(rr$calls)==2L,"expanded retrieval")
assert(mapping_status_for_result(list(outcome="target_narrower"))=="rejected_narrower",
       "invented specificity rejected")

# Attempts are durable and a new attempt stales its unfinished predecessor.
tr<-as.list(dbGetQuery(con,"SELECT * FROM disease_term LIMIT 1")[1,])
std<-task;std$mapping_key<-tr$mapping_key;std$term<-tr
id1<-start_attempt(con,std,"run1");id2<-start_attempt(con,std,"run2")
st<-dbGetQuery(con,"SELECT status FROM selector_attempt WHERE attempt_id=?",params=list(id1))$status[[1]]
assert(st=="stale"&&id2>id1,"stale attempts")
assert(usage_reconciliation_complete(100L,100L,0L)&&
       usage_reconciliation_complete(100L,159L,20L)&&
       !usage_reconciliation_complete(100L,161L,20L),
       "usage reconciliation bounds interrupted nested responses")

# Production CLI parsing and the full-run gate are independently testable.
opts<-parse_runner_options(c("--input=keys.txt","--max-keys=500","--workers","32",
                             "--retry-list=retry.txt","--report=run.json"))
assert(opts$workers==32L&&opts$max_keys==500L&&opts$input=="keys.txt"&&
       opts$retry_txt=="retry.txt"&&opts$report=="run.json","production CLI options")
current_row<-data.frame(status="proposed",model=SELECTOR_MODEL,
  reasoning_effort=SELECTOR_EFFORT,term_input_hash="i",candidate_hash="h",
  disease_schema_ver=DISEASE_SCHEMA_VER,ontology_bundle_ver=MONDO_BUNDLE_VER,
  retrieval_ver=RETRIEVAL_VER,selector_prompt_ver=SELECTOR_PROMPT_VER,
  stringsAsFactors=FALSE)
assert(mapping_is_current(current_row,task),"terminal key is skipped on resume")
current_row$candidate_hash<-"changed"
assert(!mapping_is_current(current_row,task),"changed provenance is retried")
old_gate<-Sys.getenv("DISEASE_HARMONIZATION_ENABLE_FULL",unset=NA_character_)
Sys.unsetenv("DISEASE_HARMONIZATION_ENABLE_FULL")
expect_error(validate_full_gate(opts),"safety-gated")
Sys.setenv(DISEASE_HARMONIZATION_ENABLE_FULL="yes")
assert(isTRUE(validate_full_gate(opts)),"full-run gate")
if(is.na(old_gate))Sys.unsetenv("DISEASE_HARMONIZATION_ENABLE_FULL") else
  Sys.setenv(DISEASE_HARMONIZATION_ENABLE_FULL=old_gate)

# The persistent queue returns out of order, durably invokes the master callback
# immediately, and turns an ordinary PSOCK worker exception into retryable work.
queue_items<-list(
  list(tag="slow",payload=list(delay=.12,value="slow")),
  list(tag="fast",payload=list(delay=.01,value="fast")),
  list(tag="middle",payload=list(delay=.03,value="middle")),
  list(tag="broken",payload=list(delay=0,value="broken",fail=TRUE)))
qi<-0L;next_queue_item<-function(){qi<<-qi+1L;if(qi>length(queue_items))NULL else queue_items[[qi]]}
completed_order<-character();dispatched<-character();failed<-character()
queue_worker<-function(x){Sys.sleep(x$delay);if(isTRUE(x$fail))stop("mock worker failure");x$value}
run_dynamic_psock_queue(next_queue_item,queue_worker,
  on_dispatch=function(item){dispatched<<-c(dispatched,item$tag);item$tag},
  on_result=function(value,item,token){
    completed_order<<-c(completed_order,value)
    assert(length(completed_order)<=length(dispatched),"result was handled immediately")
  },
  on_worker_error=function(value,item,token)failed<<-c(failed,item$tag),workers=2L)
assert(identical(head(completed_order,2),c("fast","middle"))&&
       identical(failed,"broken"),"dynamic out-of-order queue and worker error")

# An interrupted master has at most one in-progress row per active worker. Work
# already returned is terminal, and a later dispatch stales an unfinished row.
qdb<-file.path(td,"queue.sqlite");qcon<-dbConnect(SQLite(),qdb)
dbExecute(qcon,"CREATE TABLE q(key TEXT, status TEXT)")
interrupt_items<-lapply(1:8,function(i)list(tag=paste0("q",i),
  payload=list(delay=if(i<=2).01 else .2,value=paste0("q",i))))
ii<-0L;next_interrupt<-function(){ii<<-ii+1L;if(ii>length(interrupt_items))NULL else interrupt_items[[ii]]}
interrupted<-tryCatch({run_dynamic_psock_queue(next_interrupt,queue_worker,
  on_dispatch=function(item){dbExecute(qcon,"INSERT INTO q VALUES (?,'in_progress')",
                                       params=list(item$tag));item$tag},
  on_result=function(value,item,token)dbExecute(qcon,"UPDATE q SET status='done' WHERE key=?",
                                                params=list(item$tag)),
  on_worker_error=function(value,item,token)NULL,workers=2L,
  after_result=function(completed,active)if(completed==1L)stop("mock interrupt"));FALSE},
  error=function(e)TRUE)
qstate<-dbGetQuery(qcon,"SELECT status,COUNT(*) n FROM q GROUP BY status")
assert(interrupted&&sum(qstate$n[qstate$status=="in_progress"])<=2L&&
       sum(qstate$n[qstate$status=="done"])==1L,"bounded interrupted work")
dbDisconnect(qcon)

lk<-acquire_harmonization_lock(db)
pool<-parallel::makePSOCKcluster(1L)
locked<-parallel::clusterCall(pool,function(path){
  source("harmonization/common.R")
  tryCatch({z<-acquire_harmonization_lock(path);filelock::unlock(z);"acquired"},
           error=function(e)conditionMessage(e))
},db)[[1]]
parallel::stopCluster(pool);filelock::unlock(lk)
assert(grepl("another harmonization",locked),"single-run locking")

# Additive export copies the raw catalogue and adds exactly one mapping column.
rawcsv<-file.path(td,"annotations.csv");write.csv(ann,rawcsv,row.names=FALSE)
store_mapping(con,tr,"accepted_exact","exact",list(list(id="MONDO:0000002",relation="exact")),
              confidence="high",indexable=TRUE)
export_harmonization(con,rawcsv,td)
raw<-read.csv(rawcsv,check.names=FALSE);harm<-read.csv(file.path(td,"annotations_harmonized.csv"),check.names=FALSE)
assert(identical(names(harm),c(names(raw),"disease_mapping_json"))&&nrow(harm)==nrow(raw),"additive export")

# Promotion is separately versioned and exhaustive: only Luna exact/high model
# judgments join deterministic exact mappings in the index.
base_row<-list(status="proposed",outcome="exact",confidence="high",
  model="gpt-5.6-luna",reasoning_effort="low",disease_schema_ver=DISEASE_SCHEMA_VER,
  ontology_bundle_ver=MONDO_BUNDLE_VER,retrieval_ver=RETRIEVAL_VER,
  selector_prompt_ver=SELECTOR_PROMPT_VER,
  exactness_check="pass",qualifier_coverage_json="[]",
  selected_json=canonical_json(list(list(id="MONDO:0000002",relation="exact"))))
for(outcome in SELECTOR_OUTCOMES)for(confidence in SELECTOR_CONFIDENCE){
  z<-base_row;z$outcome<-outcome;z$confidence<-confidence
  z$status<-mapping_status_for_result(list(outcome=outcome))
  if(outcome!="exact")z$selected_json<-"[]"
  assert(promotion_eligible(z)==(outcome=="exact"&&confidence=="high"),
         paste("promotion policy",outcome,confidence))
}
term_rows<-dbGetQuery(con,"SELECT * FROM disease_term ORDER BY mapping_key")
eligible_term<-as.list(term_rows[2,,drop=FALSE]);medium_term<-as.list(term_rows[3,,drop=FALSE])
store_mapping(con,eligible_term,"proposed","exact",
  list(list(id="MONDO:0000002",relation="exact")),confidence="high",indexable=FALSE,
  model="gpt-5.6-luna",effort="low",run_id="selector")
store_mapping(con,medium_term,"proposed","exact",
  list(list(id="MONDO:0000003",relation="exact")),confidence="medium",indexable=TRUE,
  model="gpt-5.6-luna",effort="low",run_id="selector")
promotion<-promote_mappings(con,"promotion-test")
promoted_state<-dbGetQuery(con,"SELECT mapping_key,indexable FROM disease_mapping")
assert(promoted_state$indexable[match(tr$mapping_key,promoted_state$mapping_key)]==1L&&
       promoted_state$indexable[match(eligible_term$mapping_key,promoted_state$mapping_key)]==1L&&
       promoted_state$indexable[match(medium_term$mapping_key,promoted_state$mapping_key)]==0L&&
       promotion$promoted==1L,"promotion indexability")

# Static boundary: harmonization sources may consume the exported catalogue but
# may not query the Stage-1 storage table.
files<-list.files("harmonization",pattern="[.][Rr]$",full.names=TRUE)
bad<-vapply(files,function(f)any(grepl("(?:FROM|JOIN|UPDATE|INTO)\\s+annotation(?:\\s|$)",
  readLines(f,warn=FALSE),ignore.case=TRUE,perl=TRUE)),logical(1))
assert(!any(bad),paste("forbidden Stage-1 query in",paste(files[bad],collapse=", ")))

cat("harmonization hermetic tests passed\n")
