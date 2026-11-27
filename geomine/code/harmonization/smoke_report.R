#!/usr/bin/env Rscript

source("harmonization/common.R");source("harmonization/exports.R")
con<-open_harmonization_store();on.exit(dbDisconnect(con),add=TRUE)
init_harmonization_store(con)
run<-dbGetQuery(con,"SELECT * FROM harmonization_run WHERE mode LIKE 'smoke_%'
  ORDER BY started_at DESC LIMIT 1")
if(!nrow(run))stop("no smoke harmonization run found",call.=FALSE)
rid<-run$run_id[[1]]
keys<-readLines(file.path(HARMONIZATION_RESULTS,"smoke_50_keys.txt"),warn=FALSE)
m<-dbGetQuery(con,paste0("SELECT * FROM disease_mapping WHERE mapping_key IN (",
  paste(rep("?",length(keys)),collapse=","),")"),params=as.list(keys))
a<-dbGetQuery(con,"SELECT * FROM selector_attempt WHERE run_id=? ORDER BY attempt_id",params=list(rid))
bad_components<-dbGetQuery(con,"SELECT mc.mapping_key,mc.concept_id,
    o.concept_id IS NULL AS nonexistent,
    NOT EXISTS(SELECT 1 FROM candidate c WHERE c.mapping_key=mc.mapping_key
      AND c.concept_id=mc.concept_id AND c.ontology_bundle_ver=? AND c.retrieval_ver=?) AS outside
  FROM mapping_component mc JOIN disease_mapping m USING(mapping_key)
  LEFT JOIN ontology_concept o ON o.concept_id=mc.concept_id AND o.active=1
  WHERE m.run_id=?",params=list(MONDO_BUNDLE_VER,RETRIEVAL_VER,rid))

usage<-data.frame();usage_path<-Sys.getenv("GEOMINE_USAGE_LOG","results/llm_usage.tsv")
if(file.exists(usage_path)){
  usage<-read.delim(usage_path,stringsAsFactors=FALSE)
  usage<-usage[usage$run_id==rid&usage$stage=="disease_harmonization",,drop=FALSE]
}
nums<-c("input_tokens","cached_tokens","output_tokens","total_tokens","elapsed_s")
for(n in intersect(nums,names(usage)))usage[[n]]<-as.numeric(usage[[n]])
rates<-read.csv("config/llm_rates.csv",comment.char="#",stringsAsFactors=FALSE)
rate<-rates[rates$model=="gpt-5.6-luna",,drop=FALSE];cost<-NA_real_
if(nrow(usage)&&nrow(rate)){
  fresh<-pmax(usage$input_tokens-usage$cached_tokens,0)
  cost<-sum(fresh*as.numeric(rate$input_usd_per_1m)+
    usage$cached_tokens*as.numeric(rate$cached_input_usd_per_1m)+
    usage$output_tokens*as.numeric(rate$output_usd_per_1m),na.rm=TRUE)/1e6
}

export_harmonization(con);h1<-c(
  mappings=sha256_file(file.path(HARMONIZATION_RESULTS,"disease_mappings.csv")),
  annotations=sha256_file(file.path(HARMONIZATION_RESULTS,"annotations_harmonized.csv")))
export_harmonization(con);h2<-c(
  mappings=sha256_file(file.path(HARMONIZATION_RESULTS,"disease_mappings.csv")),
  annotations=sha256_file(file.path(HARMONIZATION_RESULTS,"annotations_harmonized.csv")))
lat<-a$elapsed_s[is.finite(a$elapsed_s)]
stats<-list(run_id=rid,requested_keys=length(keys),durable_mapping_outcomes=nrow(m),
  outcome_counts=as.list(table(m$status)),attempt_rows=nrow(a),
  unfinished_attempts=sum(a$status=="in_progress"),request_failures=sum(a$status=="request_failed"),
  schema_repairs=sum(grepl("_repair$",a$phase)),expanded_calls=sum(a$phase=="expanded"),
  candidate_misses=sum(m$missing_candidate_terms_json!="[]"),
  nonexistent_selected_ids=sum(bad_components$nonexistent%in%1L),
  out_of_candidate_selected_ids=sum(bad_components$outside%in%1L),
  usage_rows=nrow(usage),input_tokens=if(nrow(usage))sum(usage$input_tokens)else 0,
  cached_tokens=if(nrow(usage))sum(usage$cached_tokens)else 0,
  output_tokens=if(nrow(usage))sum(usage$output_tokens)else 0,
  estimated_cost_usd=cost,
  latency_seconds=if(length(lat))list(median=unname(median(lat)),p95=unname(quantile(lat,.95)),
    max=max(lat))else list(),exports_reproducible=identical(h1,h2),
  retry_keys=sum(!m$status%in%terminal_mapping_statuses)+(length(keys)-nrow(m)))
atomic_write_lines(canonical_json(stats),file.path(HARMONIZATION_RESULTS,"smoke_report.json"))
L<-c("# Disease harmonization — 50-key smoke report","",paste0("Run: `",rid,"`"),"",
  paste0("- Requested / durable outcomes: ",length(keys)," / ",nrow(m)),
  paste0("- Outcomes: ",paste(names(table(m$status)),as.integer(table(m$status)),sep="=",collapse=", ")),
  paste0("- Durable call rows: ",nrow(a),"; request failures: ",sum(a$status=="request_failed"),
         "; unfinished: ",sum(a$status=="in_progress")),
  paste0("- Schema repairs: ",sum(grepl("_repair$",a$phase)),"; expanded calls: ",sum(a$phase=="expanded"),
         "; candidate misses: ",sum(m$missing_candidate_terms_json!="[]")),
  paste0("- Invalid selected IDs (nonexistent / outside candidates): ",sum(bad_components$nonexistent%in%1L),
         " / ",sum(bad_components$outside%in%1L)),
  paste0("- Tokens in/cached/out: ",stats$input_tokens," / ",stats$cached_tokens," / ",stats$output_tokens,
         "; estimated cost: $",sprintf("%.4f",cost)),
  paste0("- API latency median/p95/max seconds: ",if(length(lat))paste(round(c(median(lat),quantile(lat,.95),max(lat)),1),collapse=" / ")else"NA"),
  paste0("- Reproducible additive exports: ",identical(h1,h2)),
  paste0("- Runnable retry keys: ",stats$retry_keys),"",
  "Accuracy is not claimed: primary gold review is pending and the secondary audit remains pending.")
atomic_write_lines(L,file.path(HARMONIZATION_RESULTS,"SMOKE_REPORT.md"));cat(paste(L,collapse="\n"),"\n")
