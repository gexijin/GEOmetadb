#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")

prepare_full_material_population <- function(prefix,profile="material_uberon",type="biofluid"){
  if(!nzchar(prefix)||grepl("[^A-Za-z0-9._-]",prefix))
    stop("invalid material full-run prefix",call.=FALSE)
  con<-open_material_store(readonly=TRUE);on.exit(dbDisconnect(con),add=TRUE)
  keys<-dbGetQuery(con,"SELECT DISTINCT t.mapping_key FROM material_term t
    JOIN material_term_query q USING(mapping_key)
    JOIN candidate c ON c.query_key=q.query_key
    WHERE t.active=1 AND t.resolver_profile=? AND t.material_type=?
      AND c.expanded=0 AND c.retrieval_ver=? ORDER BY t.mapping_key",
    params=list(profile,type,MATERIAL_RETRIEVAL_VER))$mapping_key
  order_hash<-vapply(keys,function(k)mh_sha256_text(paste0("material-canary-v1|",k)),character(1))
  canary<-head(keys[order(order_hash,keys)],500L)
  run_dir<-file.path(MATERIAL_HARMONIZATION_RESULTS,"runs",prefix)
  manifest<-list(prefix=prefix,profile=profile,material_type=type,key_count=length(keys),
    keys_sha256=mh_sha256_text(paste0(keys,"\n")),canary_count=length(canary),
    canary_sha256=mh_sha256_text(paste0(canary,"\n")),
    material_schema_ver=MATERIAL_SCHEMA_VER,normalization_ver=MATERIAL_NORMALIZATION_VER,
    routing_ver=MATERIAL_ROUTING_VER,retrieval_ver=MATERIAL_RETRIEVAL_VER,
    selector_prompt_ver=MATERIAL_SELECTOR_PROMPT_VER,
    bundle_manifest_hash=material_bundle_manifest(profile)$hash)
  manifest_path<-file.path(run_dir,"population_manifest.json")
  if(file.exists(manifest_path)){
    prior<-fromJSON(manifest_path,simplifyVector=FALSE)
    if(!identical(mh_canonical_json(prior),mh_canonical_json(manifest)))
      stop("full-run prefix already owns a different frozen population",call.=FALSE)
    population_path<-file.path(run_dir,"population_keys.txt")
    canary_path<-file.path(run_dir,"canary_500_keys.txt")
    if(!file.exists(population_path)||!file.exists(canary_path)||
       !identical(mh_sha256_file(population_path),manifest$keys_sha256)||
       !identical(mh_sha256_file(canary_path),manifest$canary_sha256))
      stop("frozen population files do not match their manifest",call.=FALSE)
    return(invisible(manifest))
  }
  dir.create(run_dir,recursive=TRUE,showWarnings=FALSE)
  mh_atomic_write_lines(keys,file.path(run_dir,"population_keys.txt"))
  mh_atomic_write_lines(canary,file.path(run_dir,"canary_500_keys.txt"))
  mh_atomic_write_lines(mh_canonical_json(manifest),manifest_path)
  invisible(manifest)
}

if(sys.nframe()==0L){
  args<-commandArgs(trailingOnly=TRUE)
  value<-function(prefix,default){hit<-grep(paste0("^",prefix,"="),args,value=TRUE)
    if(length(hit))sub(paste0("^",prefix,"="),"",hit[[1]])else default}
  unknown<-args[!grepl("^--(?:prefix|profile|type)=",args)]
  if(length(unknown))stop("unknown option: ",unknown[[1]],call.=FALSE)
  prefix<-value("--prefix",Sys.getenv("MATERIAL_HARMONIZATION_FULL_PREFIX",""))
  profile<-value("--profile","material_uberon");type<-value("--type","biofluid")
  if(!nzchar(prefix))stop("MATERIAL_HARMONIZATION_FULL_PREFIX is required",call.=FALSE)
  print(prepare_full_material_population(prefix,profile,type))
}
