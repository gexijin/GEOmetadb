#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")

material_review_population <- function(con) {
  x <- dbGetQuery(con, "SELECT t.mapping_key,t.material_type,t.resolver_profile,
      t.normalized_term,t.surface_forms_json,t.role_counts_json,t.mention_count,
      t.contexts_json,t.prompt_variants_json,t.input_hash,
      COALESCE(m.status,'unmapped') disposition,
      m.outcome,m.confidence,m.selected_json,m.qualifier_coverage_json,m.exactness_check
    FROM material_term t LEFT JOIN material_mapping m USING(mapping_key)
    WHERE t.active=1
    ORDER BY t.mapping_key")
  candidates <- dbGetQuery(con, "SELECT tq.mapping_key,c.concept_id,c.fused_rank,
      c.fused_score,c.methods_json,o.preferred_label,o.definition
    FROM material_term_query tq JOIN candidate c USING(query_key)
    JOIN material_term t USING(mapping_key)
    JOIN ontology_concept o ON o.bundle_ver=c.bundle_ver AND o.concept_id=c.concept_id
    WHERE t.active=1 AND c.expanded=0 AND c.retrieval_ver=? AND o.active=1
    ORDER BY tq.mapping_key,c.fused_rank", params = list(MATERIAL_RETRIEVAL_VER))
  by_key <- split(seq_len(nrow(candidates)), candidates$mapping_key)
  x$candidate_count <- vapply(x$mapping_key, function(key)
    length(by_key[[key]] %||% integer()), integer(1))
  x$candidates_json <- vapply(x$mapping_key, function(key) {
    rows <- by_key[[key]] %||% integer()
    mh_canonical_json(lapply(rows, function(i) list(id = candidates$concept_id[[i]],
      label = candidates$preferred_label[[i]], rank = candidates$fused_rank[[i]],
      score = candidates$fused_score[[i]], definition = candidates$definition[[i]],
      methods = fromJSON(candidates$methods_json[[i]], simplifyVector = FALSE))))
  }, character(1))
  x$frequency_band <- ifelse(x$mention_count==1L,"singleton",
    ifelse(x$mention_count<=5L,"2-5",ifelse(x$mention_count<=25L,"6-25","26+")))
  x$qualifier_cue <- grepl("tumou?r|cancer|primary|cultured|cd[0-9]+|organoid|xenograft|mixed|community",
    x$normalized_term,ignore.case=TRUE)
  x$review_order <- vapply(x$mapping_key,function(key)
    mh_sha256_text(paste0("material-review-v1|",key)),character(1))
  x
}

stratified_take <- function(x, n) {
  strata <- interaction(x$resolver_profile,x$material_type,x$frequency_band,x$disposition,
    x$qualifier_cue,drop=TRUE,lex.order=TRUE)
  groups <- split(seq_len(nrow(x)),strata)
  groups <- lapply(groups,function(i)i[order(x$review_order[i])])
  chosen <- integer(); cursor <- 1L
  while(length(chosen)<min(n,nrow(x))){
    added <- FALSE
    for(g in sort(names(groups))){
      if(cursor<=length(groups[[g]])){chosen<-c(chosen,groups[[g]][[cursor]]);added<-TRUE
        if(length(chosen)>=n)break}
    }
    if(!added)break
    cursor<-cursor+1L
  }
  x[chosen,,drop=FALSE]
}

generate_material_review_sets <- function(con,out_dir=MATERIAL_HARMONIZATION_RESULTS){
  dir.create(out_dir,recursive=TRUE,showWarnings=FALSE)
  review_files<-file.path(out_dir,c("gold_1000.csv","audit_blind_200.csv","smoke_50.csv",
                                    "smoke_50_keys.txt"))
  if(any(file.exists(review_files))&&
     dbGetQuery(con,"SELECT COUNT(*) n FROM selector_attempt")$n[[1]]>0L)
    stop("review sets are frozen after the first selector attempt",call.=FALSE)
  population<-material_review_population(con)
  gold<-stratified_take(population,1000L)
  left<-population[!population$mapping_key%in%gold$mapping_key,,drop=FALSE]
  blind<-stratified_take(left,200L)
  left<-left[!left$mapping_key%in%blind$mapping_key,,drop=FALSE]
  smoke<-stratified_take(left[left$resolver_profile=="material_uberon"&
    left$material_type=="biofluid"&left$disposition=="unmapped"&
    left$candidate_count>0L,,drop=FALSE],50L)
  reviewer_columns<-function(x){
    x$reviewer_outcome<-"";x$reviewer_selected_ids<-"";x$reviewer_exactness<-""
    x$reviewer_qualifier_loss<-"";x$reviewer_notes<-"";x
  }
  mh_atomic_write_csv(reviewer_columns(gold),file.path(out_dir,"gold_1000.csv"))
  mh_atomic_write_csv(reviewer_columns(blind),file.path(out_dir,"audit_blind_200.csv"))
  mh_atomic_write_csv(reviewer_columns(smoke),file.path(out_dir,"smoke_50.csv"))
  mh_atomic_write_lines(smoke$mapping_key,file.path(out_dir,"smoke_50_keys.txt"))
  manifest<-list(generator_ver="material_review_sets_v2",population_keys=nrow(population),
    population_hash=mh_sha256_text(paste0(population$mapping_key,"|",population$input_hash,
      "|",population$disposition,"|",population$candidates_json,"\n")),
    gold_count=nrow(gold),blind_count=nrow(blind),smoke_count=nrow(smoke),
    gold_sha256=mh_sha256_file(file.path(out_dir,"gold_1000.csv")),
    blind_sha256=mh_sha256_file(file.path(out_dir,"audit_blind_200.csv")),
    smoke_sha256=mh_sha256_file(file.path(out_dir,"smoke_50.csv")),
    smoke_keys_sha256=mh_sha256_file(file.path(out_dir,"smoke_50_keys.txt")))
  mh_atomic_write_lines(mh_canonical_json(manifest),file.path(out_dir,"review_sets_manifest.json"))
  invisible(list(gold=nrow(gold),blind=nrow(blind),smoke=nrow(smoke)))
}

if(sys.nframe()==0L){con<-open_material_store(readonly=TRUE);on.exit(dbDisconnect(con),add=TRUE)
  print(generate_material_review_sets(con))}
