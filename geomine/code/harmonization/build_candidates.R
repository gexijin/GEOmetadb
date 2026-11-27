#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/export_terms.R")
source("harmonization/ontology.R")
source("harmonization/retrieval.R")

args<-commandArgs(trailingOnly=TRUE)
force<-"--force"%in%args
lexical_only<-"--lexical-only"%in%args
hits_arg<-grep("^--sapbert-hits=",args,value=TRUE)
hits<-if(length(hits_arg))sub("^--sapbert-hits=","",hits_arg[[1]]) else
  file.path(CACHE_DIR,"sapbert_query_hits.jsonl")
con<-open_harmonization_store(); on.exit(dbDisconnect(con),add=TRUE)
init_harmonization_store(con)
ingest_disease_terms(con)
prepare_mondo(con)
print(build_all_candidates(con,hits,force=force,lexical_only=lexical_only))

