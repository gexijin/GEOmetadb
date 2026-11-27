#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/materials/harmonize_parallel.R")

prefix<-Sys.getenv("MATERIAL_HARMONIZATION_FULL_PREFIX","")
if(!nzchar(prefix))stop("MATERIAL_HARMONIZATION_FULL_PREFIX is required",call.=FALSE)
keys<-readLines(file.path(MATERIAL_HARMONIZATION_RESULTS,"runs",prefix,"canary_500_keys.txt"),warn=FALSE)
con<-open_material_store(readonly=TRUE);on.exit(dbDisconnect(con),add=TRUE)
marks<-paste(rep("?",length(keys)),collapse=",")
rows<-dbGetQuery(con,paste0("SELECT mapping_key,status FROM material_mapping WHERE mapping_key IN (",marks,")"),
  params=as.list(keys))
missing<-setdiff(keys,rows$mapping_key)
bad<-rows$mapping_key[!rows$status%in%MATERIAL_TERMINAL_STATUSES]
stale<-vapply(keys,function(key){
  mapping<-dbGetQuery(con,"SELECT * FROM material_mapping WHERE mapping_key=?",params=list(key))
  standard<-tryCatch(material_selector_task(con,key,FALSE),error=function(e)NULL)
  expanded<-tryCatch(material_selector_task(con,key,TRUE),error=function(e)NULL)
  is.null(standard)||!(material_mapping_is_current(mapping,standard)||
    (!is.null(expanded)&&material_mapping_is_current(mapping,expanded)))
},logical(1))
violations<-dbGetQuery(con,paste0("SELECT COUNT(*) n FROM mapping_component mc
  LEFT JOIN ontology_concept o ON o.bundle_ver=mc.bundle_ver AND o.concept_id=mc.concept_id
  WHERE mc.mapping_key IN (",marks,") AND (o.concept_id IS NULL OR o.active<>1)"),params=as.list(keys))$n[[1]]
unfinished<-dbGetQuery(con,"SELECT COUNT(*) n FROM selector_attempt WHERE run_id=?
  AND status='in_progress'",params=list(paste0(prefix,"-canary")))$n[[1]]
if(length(missing)||length(bad)||any(stale)||violations||unfinished)
  stop("canary rejected: missing=",length(missing)," nonterminal=",length(bad),
       " stale=",sum(stale)," inactive_selected=",violations,
       " unfinished_attempts=",unfinished,call.=FALSE)
cat("material canary accepted\n")
