#!/usr/bin/env Rscript

if (!exists("RETRIEVAL_VER", inherits = TRUE)) source("harmonization/common.R")
if (!exists("resolve_unique_exact", inherits = TRUE)) source("harmonization/ontology.R")
suppressPackageStartupMessages(library(Matrix))

split_composite_queries <- function(term) {
  whole <- normalize_disease_term(term)
  pieces <- unlist(strsplit(whole,
    "\\s+(?:and|with|plus|versus|vs)\\s+|[&+/;,]", perl=TRUE), use.names=FALSE)
  pieces <- unique(trimws(pieces[nzchar(trimws(pieces))]))
  unique(c(whole, if (length(pieces) >= 2L) pieces else character()))
}

char_ngrams <- function(x, n_min=3L, n_max=5L) {
  x <- paste0("^", normalize_disease_term(x), "$")
  chars <- strsplit(x, "", fixed=TRUE)[[1]]
  out <- character()
  for (n in seq.int(n_min,n_max)) {
    if (length(chars) < n) next
    out <- c(out, vapply(seq_len(length(chars)-n+1L), function(i)
      paste0(chars[i:(i+n-1L)],collapse=""), character(1)))
  }
  unique(out)
}

word_ngrams <- function(x, n_min=1L, n_max=2L) {
  words <- strsplit(normalize_disease_term(x), " ", fixed=TRUE)[[1]]
  words <- words[nzchar(words)]
  out <- character()
  for (n in seq.int(n_min,n_max)) {
    if (length(words) < n) next
    out <- c(out, vapply(seq_len(length(words)-n+1L), function(i)
      paste(words[i:(i+n-1L)],collapse="_"), character(1)))
  }
  unique(out)
}

ontology_document_list <- function(con) {
  aliases <- dbGetQuery(con, "SELECT DISTINCT concept_id,alias_norm
    FROM ontology_alias WHERE ontology_bundle_ver=? AND active_concept=1
      AND alias_norm<>'' ORDER BY concept_id,alias_norm", params=list(MONDO_BUNDLE_VER))
  split(aliases$alias_norm, aliases$concept_id)
}

build_tfidf_index <- function(documents, feature_fun, kind) {
  message("building ", kind, " TF-IDF for ", length(documents), " concepts")
  features <- lapply(documents, function(names) unique(unlist(
    lapply(names, feature_fun), use.names=FALSE)))
  vocabulary <- sort(unique(unlist(features, use.names=FALSE)))
  ii <- rep.int(seq_along(features), lengths(features))
  jj <- match(unlist(features, use.names=FALSE), vocabulary)
  m <- sparseMatrix(i=ii,j=jj,x=1,
                    dims=c(length(features),length(vocabulary)),
                    dimnames=list(names(documents),vocabulary))
  df <- Matrix::colSums(m > 0)
  idf <- log((1+nrow(m))/(1+df))+1
  m <- m %*% Diagonal(x=as.numeric(idf))
  norms <- sqrt(Matrix::rowSums(m^2)); norms[norms==0] <- 1
  m <- Diagonal(x=1/as.numeric(norms)) %*% m
  list(kind=kind,retrieval_ver=RETRIEVAL_VER,
       ontology_bundle_ver=MONDO_BUNDLE_VER,concept_ids=names(documents),
       vocabulary=vocabulary,idf=as.numeric(idf),matrix=as(m,"dgCMatrix"))
}

lexical_index_path <- function(kind)
  file.path(CACHE_DIR,paste0("mondo_",kind,"_",substr(sha256_text(
    paste(RETRIEVAL_VER,MONDO_BUNDLE_VER,sep="|")),1,16),".rds"))

ensure_lexical_indices <- function(con, force=FALSE) {
  dir.create(CACHE_DIR,recursive=TRUE,showWarnings=FALSE)
  paths <- setNames(vapply(c("char3_5","word1_2"),lexical_index_path,character(1)),
                    c("char","word"))
  if (force || any(!file.exists(paths))) {
    docs <- ontology_document_list(con)
    if (force || !file.exists(paths[["char"]]))
      saveRDS(build_tfidf_index(docs,char_ngrams,"char3_5"),paths[["char"]],
              compress=FALSE)
    if (force || !file.exists(paths[["word"]]))
      saveRDS(build_tfidf_index(docs,word_ngrams,"word1_2"),paths[["word"]],
              compress=FALSE)
  }
  paths
}

tfidf_query <- function(index, query, feature_fun, top_n=100L) {
  f <- feature_fun(query); j <- match(f,index$vocabulary); j <- j[!is.na(j)]
  if (!length(j)) return(data.frame(concept_id=character(),score=numeric(),rank=integer()))
  w <- index$idf[j]; norm <- sqrt(sum(w^2)); if (!is.finite(norm)||norm==0) norm <- 1
  score <- as.numeric(index$matrix[,j,drop=FALSE] %*% (w/norm))
  # Radix order is stable, so the fixed concept-index order is also the
  # deterministic tie break.  Avoid sorting a second 32k-element character key
  # for every query (the original form dominated full-vocabulary runtime).
  take <- head(order(score,decreasing=TRUE,method="radix"),as.integer(top_n))
  take <- take[score[take] > 0]
  data.frame(concept_id=index$concept_ids[take],score=score[take],
             rank=seq_along(take),stringsAsFactors=FALSE)
}

read_sapbert_hits <- function(path) {
  if (!file.exists(path)) return(list())
  lines <- readLines(path,warn=FALSE,encoding="UTF-8")
  out <- lapply(lines[nzchar(lines)], function(x) fromJSON(x,simplifyDataFrame=TRUE))
  setNames(out,vapply(out,`[[`,character(1),"mapping_key"))
}

method_rows <- function(x, method) {
  if (!nrow(x)) return(data.frame())
  x$method <- method
  x[,c("concept_id","score","rank","method")]
}

fuse_candidate_lists <- function(methods, limit=50L, k=60) {
  methods <- methods[vapply(methods,nrow,integer(1))>0]
  if (!length(methods)) return(data.frame())
  all <- do.call(rbind,methods)
  all$rrf <- 1/(k+all$rank)
  groups <- split(seq_len(nrow(all)), factor(all$concept_id,
    levels=sort(unique(all$concept_id))))
  scores<-vapply(groups,function(idx)sum(all$rrf[idx]),numeric(1))
  chosen<-head(order(-scores,names(groups)),as.integer(limit))
  methods_json<-vapply(chosen,function(g){
    z<-all[groups[[g]],,drop=FALSE]
    details<-lapply(order(z$method,z$rank),function(i)
      list(method=z$method[[i]],rank=as.integer(z$rank[[i]]),score=z$score[[i]]))
    canonical_json(details)
  },character(1))
  ans<-data.frame(concept_id=names(groups)[chosen],fused_score=unname(scores[chosen]),
                  methods_json=methods_json,fused_rank=seq_along(chosen),
                  stringsAsFactors=FALSE)
  ans
}

semantic_methods_for <- function(sapbert_entry) {
  if (is.null(sapbert_entry) || is.null(sapbert_entry$hits)) return(list())
  hits <- sapbert_entry$hits
  if (is.list(hits) && !is.data.frame(hits)) hits <- as.data.frame(hits)
  if (!nrow(hits)) return(list())
  split_hits <- split(hits,hits$query_index)
  lapply(seq_along(split_hits),function(i) {
    z <- split_hits[[i]]
    # Alias hits can repeat a concept.  Highest score/rank wins before RRF.
    z <- z[order(z$rank,z$concept_id),,drop=FALSE]
    z <- z[!duplicated(z$concept_id),,drop=FALSE]
    z$rank <- seq_len(nrow(z))
    method_rows(z,paste0("sapbert_q",names(split_hits)[[i]]))
  })
}

retrieve_one <- function(term,char_index,word_index,sapbert_entry=NULL,top_each=100L) {
  queries <- split_composite_queries(term)
  methods <- list(); mi <- 0L
  for (i in seq_along(queries)) {
    mi<-mi+1L; methods[[mi]]<-method_rows(
      tfidf_query(char_index,queries[[i]],char_ngrams,top_each),paste0("char_q",i))
    mi<-mi+1L; methods[[mi]]<-method_rows(
      tfidf_query(word_index,queries[[i]],word_ngrams,top_each),paste0("word_q",i))
  }
  methods <- c(methods,semantic_methods_for(sapbert_entry))
  fuse_candidate_lists(methods,limit=50L)
}

candidate_hash <- function(candidates) sha256_text(canonical_json(lapply(
  seq_len(nrow(candidates)),function(i) list(
    id=candidates$concept_id[[i]],rank=candidates$fused_rank[[i]],
    score=candidates$fused_score[[i]],methods=fromJSON(candidates$methods_json[[i]],
                                                       simplifyVector=FALSE)))))

store_mapping <- function(con, term_row, status, outcome, selected=list(),
                          operator=NULL, confidence=NULL, alternatives=list(),
                          missing=list(), indexable=FALSE, error=NA_character_,
                          candidate_hash_value="deterministic_exact", model=NA_character_,
                          effort=NA_character_, run_id=NA_character_,
                          assertion_role="unclear", qualifier_coverage=list(),
                          exactness_check=NULL, relation_summary=NULL) {
  now <- format(Sys.time(),"%Y-%m-%d %H:%M:%S")
  if(is.null(exactness_check))exactness_check<-if(identical(outcome,"exact"))"pass"else"not_applicable"
  if(is.null(relation_summary))relation_summary<-if(identical(status,"accepted_exact"))
    "Deterministic unique label or exact-synonym match." else NA_character_
  dbWithTransaction(con, {
    dbExecute(con,"INSERT INTO disease_mapping
      (mapping_key,status,outcome,operator,confidence,selected_json,alternatives_json,
       missing_candidate_terms_json,indexable,error,model,reasoning_effort,
       disease_schema_ver,ontology_bundle_ver,retrieval_ver,selector_prompt_ver,
       term_input_hash,candidate_hash,run_id,mapped_at,assertion_role,
       qualifier_coverage_json,exactness_check,relation_summary)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(mapping_key) DO UPDATE SET
       status=excluded.status,outcome=excluded.outcome,operator=excluded.operator,
       confidence=excluded.confidence,selected_json=excluded.selected_json,
       alternatives_json=excluded.alternatives_json,
       missing_candidate_terms_json=excluded.missing_candidate_terms_json,
       indexable=excluded.indexable,error=excluded.error,model=excluded.model,
       reasoning_effort=excluded.reasoning_effort,
       disease_schema_ver=excluded.disease_schema_ver,
       ontology_bundle_ver=excluded.ontology_bundle_ver,
       retrieval_ver=excluded.retrieval_ver,
       selector_prompt_ver=excluded.selector_prompt_ver,
       term_input_hash=excluded.term_input_hash,candidate_hash=excluded.candidate_hash,
       run_id=excluded.run_id,mapped_at=excluded.mapped_at,
       assertion_role=excluded.assertion_role,
       qualifier_coverage_json=excluded.qualifier_coverage_json,
       exactness_check=excluded.exactness_check,
       relation_summary=excluded.relation_summary",
      params=list(term_row$mapping_key,status,outcome %||% NA_character_,
        operator %||% NA_character_,confidence %||% NA_character_,
        canonical_json(selected),canonical_json(alternatives),canonical_json(missing),
        as.integer(indexable),if(is.na(error)) NA_character_ else error,model,effort,
        DISEASE_SCHEMA_VER,MONDO_BUNDLE_VER,RETRIEVAL_VER,SELECTOR_PROMPT_VER,
        term_row$input_hash,candidate_hash_value,run_id,now,assertion_role,
        canonical_json(qualifier_coverage),exactness_check,
        relation_summary%||%NA_character_))
    dbExecute(con,"DELETE FROM mapping_component WHERE mapping_key=?",
              params=list(term_row$mapping_key))
    if (length(selected)) for (i in seq_along(selected)) dbExecute(con,
      "INSERT INTO mapping_component(mapping_key,component_index,concept_id,relation,indexable)
       VALUES (?,?,?,?,?)",params=list(term_row$mapping_key,i,selected[[i]]$id,
       selected[[i]]$relation,as.integer(indexable)))
  })
  invisible(status)
}

promote_deterministic_exact <- function(con, term_row) {
  exact <- resolve_unique_exact(con,term_row$normalized_term)
  if (identical(exact$disposition,"accepted_exact")) {
    selected <- list(list(id=exact$concept_id[[1]],relation="exact"))
    store_mapping(con,term_row,"accepted_exact","exact",selected=selected,
                  confidence="high",indexable=TRUE,
                  candidate_hash_value=paste0("exact:",exact$match_scope))
    return(TRUE)
  }
  if (identical(exact$disposition,"obsolete_abstain")) {
    store_mapping(con,term_row,"ambiguous","ambiguous",confidence="high",
                  error=exact$reason,candidate_hash_value="obsolete_abstain")
    return(TRUE)
  }
  FALSE
}

build_all_candidates <- function(con,sapbert_hits_path=NULL,force=FALSE,
                                 lexical_only=FALSE) {
  init_harmonization_store(con)
  terms <- dbGetQuery(con,"SELECT * FROM disease_term ORDER BY mapping_key")
  paths <- ensure_lexical_indices(con,force=force)
  char_index<-readRDS(paths[["char"]]); word_index<-readRDS(paths[["word"]])
  sap <- if (!is.null(sapbert_hits_path)) read_sapbert_hits(sapbert_hits_path) else list()
  if (!lexical_only && !length(sap))
    stop("SapBERT hits are required (or pass lexical_only=TRUE for tests)",call.=FALSE)
  now<-format(Sys.time(),"%Y-%m-%d %H:%M:%S")
  counts<-c(exact=0L,retrieved=0L,cached=0L,failed=0L)
  if(force)dbExecute(con,"DELETE FROM candidate WHERE ontology_bundle_ver=? AND retrieval_ver=?",
                     params=list(MONDO_BUNDLE_VER,RETRIEVAL_VER))
  existing<-dbGetQuery(con,"SELECT mapping_key,term_input_hash,expanded,COUNT(*) n
    FROM candidate WHERE ontology_bundle_ver=? AND retrieval_ver=?
    GROUP BY mapping_key,term_input_hash,expanded",params=list(MONDO_BUNDLE_VER,RETRIEVAL_VER))
  existing_id<-paste(existing$mapping_key,existing$term_input_hash,sep="|")
  complete_candidate_ids<-names(Filter(function(idx){
    z<-existing[idx,,drop=FALSE]
    any(z$expanded==0L&z$n>=20L)&&any(z$expanded==1L&z$n>=50L)
  },split(seq_len(nrow(existing)),existing_id)))
  mapped_exact<-dbGetQuery(con,"SELECT mapping_key,term_input_hash,status,candidate_hash
    FROM disease_mapping WHERE disease_schema_ver=? AND ontology_bundle_ver=?
      AND retrieval_ver=? AND selector_prompt_ver=?
      AND (status='accepted_exact' OR (status='ambiguous' AND candidate_hash='obsolete_abstain'))",
    params=list(DISEASE_SCHEMA_VER,MONDO_BUNDLE_VER,RETRIEVAL_VER,SELECTOR_PROMPT_VER))
  exact_terminal_ids<-paste(mapped_exact$mapping_key,mapped_exact$term_input_hash,sep="|")
  buffer<-list();buffer_n<-0L
  flush_buffer<-function(){
    if(!length(buffer))return(invisible())
    dbWriteTable(con,"candidate",do.call(rbind,buffer),append=TRUE,row.names=FALSE)
    buffer<<-list();buffer_n<<-0L
  }
  for (i in seq_len(nrow(terms))) {
    tr<-as.list(terms[i,,drop=FALSE])
    work_id<-paste(tr$mapping_key,tr$input_hash,sep="|")
    if(work_id%in%exact_terminal_ids){counts[["exact"]]<-counts[["exact"]]+1L;next}
    if(!force&&work_id%in%complete_candidate_ids){
      counts[["cached"]]<-counts[["cached"]]+1L;next
    }
    if (promote_deterministic_exact(con,tr)) { counts[["exact"]]<-counts[["exact"]]+1L; next }
    fused<-retrieve_one(tr$normalized_term,char_index,word_index,sap[[tr$mapping_key]])
    if (!nrow(fused)) { counts[["failed"]]<-counts[["failed"]]+1L; next }
    dbExecute(con,"DELETE FROM candidate WHERE mapping_key=? AND ontology_bundle_ver=?
      AND retrieval_ver=?",params=list(tr$mapping_key,MONDO_BUNDLE_VER,RETRIEVAL_VER))
    for (expanded in c(0L,1L)) {
      z<-head(fused,if(expanded)50L else 20L)
      buffer_n<-buffer_n+1L
      buffer[[buffer_n]]<-data.frame(mapping_key=tr$mapping_key,
        concept_id=z$concept_id,fused_rank=as.integer(z$fused_rank),
        fused_score=z$fused_score,methods_json=z$methods_json,
        expanded=expanded,term_input_hash=tr$input_hash,
        ontology_bundle_ver=MONDO_BUNDLE_VER,retrieval_ver=RETRIEVAL_VER,
        created_at=now,stringsAsFactors=FALSE)
    }
    if(buffer_n>=500L)flush_buffer()
    counts[["retrieved"]]<-counts[["retrieved"]]+1L
    if (i%%1000L==0L) message("candidate keys: ",i,"/",nrow(terms))
  }
  flush_buffer()
  counts
}
