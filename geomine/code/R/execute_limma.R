#!/usr/bin/env Rscript

# Stage 3b: execute validated Stage-2b declarative designs with limma. This
# program has no model client dependency and never calls an LLM. It classifies
# the stored value scale before fitting: log2-like values pass through, uniformly
# raw Affymetrix-like values receive a versioned shifted-log2 plus quantile
# normalization, and centered/mixed/unrecognized values are recorded as skipped.

source("R/stage2b_common.R")

load_unit_expression <- function(u) {
  matrix_gsms <- as.character(rhdf5::h5read(u$h5file,"meta/samples/geo_accession"))
  idx <- match(u$samples$gsm, matrix_gsms)
  if (anyNA(idx))
    stop("matrix membership changed: not every validated GSM is present",call.=FALSE)
  ord <- order(idx)
  expression <- rhdf5::h5read(u$h5file,"data/expression",
                              index=list(idx[ord],NULL))
  expression <- t(expression[order(ord),,drop=FALSE])
  probe_id <- as.character(rhdf5::h5read(u$h5file,"meta/genes/probe_id"))
  if (length(probe_id) != nrow(expression) || anyDuplicated(probe_id))
    stop("probe identifiers are missing or duplicated",call.=FALSE)
  probe_annotation <- data.frame(
    probe_id=probe_id,
    gene_id=as.character(rhdf5::h5read(u$h5file,"meta/genes/gene_id")),
    gene_symbol=as.character(rhdf5::h5read(u$h5file,"meta/genes/gene_symbol")),
    gene_name=as.character(rhdf5::h5read(u$h5file,"meta/genes/gene_name")),
    stringsAsFactors=FALSE)
  rhdf5::H5close()
  rownames(expression) <- probe_id
  colnames(expression) <- u$samples$gsm
  if (any(!nzchar(probe_annotation$gene_id)))
    stop("platform contains probes without a gene identifier",call.=FALSE)
  # Keep probe-set values until after scale-specific preprocessing. Averaging
  # raw intensities before taking logs is not equivalent to averaging their
  # normalized log2 summaries.
  list(expression=expression,annotation=probe_annotation,
       matrix_hash=execution_matrix_hash(expression,probe_annotation))
}

# Result CSVs contain both expression-derived statistics and platform probe
# annotations. Both therefore participate in execution reuse provenance.
execution_matrix_hash <- function(expression, annotation)
  digest(list(expression=expression,annotation=annotation),algo="sha256")

canonical_coldata <- function(canonical,u) {
  cd <- data.frame(.gsm=u$samples$gsm,stringsAsFactors=FALSE)
  eu<-canonical$experimental_unit
  if(identical(eu$type,"independent_gsms")) unit_values<-cd$.gsm else {
    raw<-factor_source_values(eu,u$samples,u$attrs)
    mr<-vapply(eu$map,function(z)z$raw,character(1))
    ml<-vapply(eu$map,function(z)z$level,character(1))
    unit_values<-ml[match(raw,mr)]
    if(anyNA(unit_values))stop("canonical experimental-unit map no longer covers samples",call.=FALSE)
  }
  cd$.unit<-factor(unit_values,levels=unique(unit_values))
  for(f in canonical$factors) {
    raw <- switch(f$source_kind,
      characteristic=attr_column(u$attrs,f$source_field),
      title=flatten_ws(u$samples$title),
      source_name=flatten_ws(u$samples$source_name_ch1),
      treatment_protocol=flatten_ws(u$samples$treatment_protocol_ch1),
      sample_column=flatten_ws(u$samples[[f$source_field]]),
      stop("invalid canonical source",call.=FALSE))
    mr <- vapply(f$map,function(z)z$raw,character(1))
    ml <- vapply(f$map,function(z)z$level,character(1))
    cd[[f$name]] <- factor(ml[match(raw,mr)],levels=f$levels)
    if (anyNA(cd[[f$name]])) stop("canonical map no longer covers ",f$name,call.=FALSE)
  }
  rownames(cd)<-cd$.gsm
  cd
}

stage2b_scale_diagnostics <- function(expression) {
  apply(expression,2L,function(x) {
    x<-x[is.finite(x)]
    if(!length(x))return(c(q01=NA_real_,median=NA_real_,q99=NA_real_,negative=NA_real_))
    c(q01=unname(quantile(x,.01)),median=median(x),q99=unname(quantile(x,.99)),
      negative=mean(x<0))
  })
}

stage2b_sample_scale <- function(x) {
  finite <- x[is.finite(x)]
  nonfinite <- mean(!is.finite(x))
  if (!length(finite)) return(list(scale_class="invalid_or_sparse",
    fraction_nonfinite=1, fraction_negative=NA_real_, minimum=NA_real_, q01=NA_real_,
    q10=NA_real_, median=NA_real_, q99=NA_real_, maximum=NA_real_, skew_ratio=NA_real_))
  q <- unname(quantile(finite,c(.01,.10,.50,.99),names=FALSE))
  negative <- mean(finite<0)
  skew_ratio <- q[[4]]/max(q[[3]],1)
  scale_class <- if (nonfinite>.01) "invalid_or_sparse" else
    if (negative>.10 && abs(q[[3]])<2) "centered_or_zscore" else
    if (q[[1]]>=-2 && q[[3]]>=2 && q[[4]]<=30 && negative<=.05) "log2_like" else
    if (q[[3]]>0 && q[[4]]>100 && negative<=.05 && skew_ratio>=10) "raw_scale" else
    "unrecognized"
  list(scale_class=scale_class,fraction_nonfinite=nonfinite,
       fraction_negative=negative,minimum=min(finite),q01=q[[1]],q10=q[[2]],
       median=q[[3]],q99=q[[4]],maximum=max(finite),skew_ratio=skew_ratio)
}

stage2b_combine_sample_classes <- function(sample_class) {
  if (all(sample_class=="log2_like")) "log2_like" else
    if (all(sample_class=="raw_scale")) "raw_scale" else
    if (all(sample_class=="centered_or_zscore")) "centered_or_zscore" else
    if (length(unique(sample_class))>1L) "mixed_scale" else unique(sample_class)
}

stage2b_classify_scale <- function(expression) {
  if (!is.matrix(expression) || !nrow(expression) || !ncol(expression))
    stop("microarray expression must be a non-empty matrix",call.=FALSE)
  per_sample <- lapply(seq_len(ncol(expression)),function(i)
    stage2b_sample_scale(expression[,i]))
  sample_class <- vapply(per_sample,`[[`,character(1),"scale_class")
  names(sample_class) <- colnames(expression)
  unit_class <- stage2b_combine_sample_classes(sample_class)
  list(scale_class=unit_class,sample_class=sample_class,per_sample=per_sample)
}

stage2b_collapse_to_gene <- function(expression,probe_annotation) {
  ai <- match(rownames(expression),probe_annotation$probe_id)
  if (anyNA(ai)) stop("probe annotation does not cover expression rows",call.=FALSE)
  ann <- probe_annotation[ai,,drop=FALSE]
  gene_expression <- rowsum(expression,group=ann$gene_id,reorder=FALSE)
  probes_per_gene <- as.integer(table(ann$gene_id)[rownames(gene_expression)])
  gene_expression <- gene_expression/probes_per_gene
  first <- match(rownames(gene_expression),ann$gene_id)
  annotation <- data.frame(
    gene_id=ann$gene_id[first],gene_symbol=ann$gene_symbol[first],
    gene_name=ann$gene_name[first],n_probes=probes_per_gene,
    stringsAsFactors=FALSE,row.names=rownames(gene_expression))
  list(expression=gene_expression,annotation=annotation)
}

stage2b_preprocess_expression <- function(expression,probe_annotation) {
  classification <- stage2b_classify_scale(expression)
  keep <- apply(expression,1L,function(x)all(is.finite(x)))
  diagnostics <- list(
    normalization_src=NORMALIZATION_SRC,
    scale_class=classification$scale_class,
    sample_classes=as.list(classification$sample_class),
    sample_diagnostics=classification$per_sample,
    n_probes_input=nrow(expression),n_probes_nonfinite_removed=sum(!keep),
    floor=NA_real_,offset=NA_real_)
  if (!classification$scale_class%in%c("log2_like","raw_scale")) {
    diagnostics$normalization_method <- "none_unsupported"
    return(list(supported=FALSE,scale_class=classification$scale_class,
      normalization_method=diagnostics$normalization_method,
      diagnostics=diagnostics,diagnostics_json=stage2_json(diagnostics)))
  }
  m <- expression[keep,,drop=FALSE]
  if (!nrow(m)) stop("no probes have finite expression in every sample",call.=FALSE)
  if (classification$scale_class=="raw_scale") {
    if (!requireNamespace("limma",quietly=TRUE)) stop("limma is not installed",call.=FALSE)
    floor <- 0
    clamped <- pmax(m,floor)
    offset <- max(1,unname(quantile(clamped,.10,names=FALSE)))
    m <- log2(offset+clamped)
    m <- limma::normalizeBetweenArrays(m,method="quantile")
    method <- "shifted_log2_quantile"
    diagnostics$floor <- floor
    diagnostics$offset <- offset
  } else {
    method <- "pass_through_log2"
  }
  diagnostics$normalization_method <- method
  collapsed <- stage2b_collapse_to_gene(m,probe_annotation)
  diagnostics$n_genes_output <- nrow(collapsed$expression)
  list(supported=TRUE,expression=collapsed$expression,annotation=collapsed$annotation,
       scale_class=classification$scale_class,normalization_method=method,
       diagnostics=diagnostics,diagnostics_json=stage2_json(diagnostics))
}

stage2b_materialize_unit_cells <- function(expression,cd,c) {
  cells<-c$raw_execution$unit_cells
  if(!length(cells))stop("stored contrast has no experimental-unit cells",call.=FALSE)
  all_gsms<-unlist(lapply(cells,function(z)unlist(z$gsms,use.names=FALSE)),use.names=FALSE)
  if(anyDuplicated(all_gsms)||!setequal(all_gsms,colnames(expression)))
    stop("stored experimental-unit cells do not exactly partition included GSMs",call.=FALSE)
  out<-vapply(cells,function(z){
    gsms<-as.character(unlist(z$gsms,use.names=FALSE))
    if(length(gsms)==1L)expression[,gsms] else rowMeans(expression[,gsms,drop=FALSE])
  },numeric(nrow(expression)))
  if(is.null(dim(out)))out<-matrix(out,ncol=1L)
  rownames(out)<-rownames(expression)
  cell_ids<-vapply(cells,`[[`,character(1),"cell_id")
  colnames(out)<-cell_ids
  first_gsm<-vapply(cells,function(z)as.character(unlist(z$gsms,use.names=FALSE)[[1]]),character(1))
  out_cd<-cd[first_gsm,,drop=FALSE]
  out_cd$.gsm<-cell_ids
  unit_values<-vapply(cells,`[[`,character(1),"unit")
  out_cd$.unit<-factor(unit_values,levels=unique(unit_values))
  rownames(out_cd)<-cell_ids
  list(expression=out,coldata=out_cd)
}

stage2_build_limma <- function(expression,cd,formula_text,block=NULL) {
  if (!requireNamespace("limma",quietly=TRUE)) stop("limma is not installed",call.=FALSE)
  if (nrow(cd)<STAGE2_MIN_N) stop("fewer than four included samples",call.=FALSE)
  if (!identical(rownames(cd),colnames(expression)))
    stop("expression/colData GSM order differs",call.=FALSE)
  if (anyNA(cd)) stop("colData contains an unmapped value",call.=FALSE)
  formula <- as.formula(formula_text)
  mm <- model.matrix(formula,cd)
  if (qr(mm)$rank<ncol(mm)) stop("execution model matrix is rank deficient",call.=FALSE)
  scale <- stage2b_scale_diagnostics(expression)
  if (anyNA(scale) || any(scale["q01",] < -2 | scale["median",] < 2 |
                          scale["q99",] > 30 | scale["negative",] > .05))
    stop("matrix has not been converted to a uniform log2-like scale",call.=FALSE)
  keep <- apply(expression,1L,function(x)all(is.finite(x)))
  m <- expression[keep,,drop=FALSE]
  if (!nrow(m)) stop("no probes have finite expression in every sample",call.=FALSE)
  correlation<-NA_real_
  if(!is.null(block)){
    if(!block%in%names(cd))stop("limma block column is absent",call.=FALSE)
    block_values<-droplevels(factor(cd[[block]]))
    if(nlevels(block_values)<2L||all(table(block_values)==1L))
      stop("repeated-measure fit requires at least two repeated experimental units",call.=FALSE)
    dc<-limma::duplicateCorrelation(m,mm,block=block_values)
    correlation<-unname(dc$consensus.correlation)
    if(!is.finite(correlation))stop("duplicateCorrelation did not estimate a finite correlation",call.=FALSE)
    fit<-limma::lmFit(m,mm,block=block_values,correlation=correlation)
  } else fit <- limma::lmFit(m,mm)
  list(fit=fit,formula=formula,design=mm,coldata=cd,
       block=block,correlation=correlation)
}

limma_model_row <- function(fit_object, values=list()) {
  cd <- fit_object$coldata
  formula <- fit_object$formula
  vars <- all.vars(formula)
  template <- cd[1,vars,drop=FALSE]
  refs <- lapply(cd[,vars,drop=FALSE],function(x) if(is.factor(x))levels(x)[1] else x[[1]])
  z<-template
  for(nm in vars) {
    value <- values[[nm]] %||% refs[[nm]]
    if(is.factor(cd[[nm]])) z[[nm]]<-factor(value,levels=levels(cd[[nm]]))
    else z[[nm]]<-value
  }
  model.matrix(formula,z)[1,]
}

limma_contrast_vector <- function(fit_object,c) {
  row_for <- function(primary,modifier=NULL) {
    values<-setNames(list(primary),c$factor)
    if(!is.null(modifier))values[[c$modifier_factor]]<-modifier
    limma_model_row(fit_object,values)
  }
  v <- if(c$type=="main") row_for(c$numerator)-row_for(c$denominator) else
    row_for(c$numerator,c$modifier_numerator)-row_for(c$denominator,c$modifier_numerator)-
    row_for(c$numerator,c$modifier_denominator)+row_for(c$denominator,c$modifier_denominator)
  if (length(v)!=ncol(fit_object$design))
    stop("interaction contrast vector does not match fitted coefficients",call.=FALSE)
  setNames(unname(v),colnames(fit_object$design))
}

stage2_run_contrast <- function(fit_object,c,annotation,out_path) {
  if (!requireNamespace("ashr",quietly=TRUE))
    stop("ashr is required for limma log2-fold-change shrinkage",call.=FALSE)
  v <- limma_contrast_vector(fit_object,c)
  contrast_matrix <- matrix(v,ncol=1L,dimnames=list(names(v),"contrast"))
  fit <- limma::eBayes(limma::contrasts.fit(fit_object$fit,contrast_matrix))
  ids <- rownames(fit$coefficients)
  standard_error <- fit$stdev.unscaled[,1] * sqrt(fit$s2.post)
  coefficient <- fit$coefficients[,1]
  shrinkable <- is.finite(coefficient) & is.finite(standard_error) & standard_error>0
  shrunken_lfc <- shrunken_sd <- rep(NA_real_,length(coefficient))
  if (any(shrinkable)) {
    ash_fit <- ashr::ash(betahat=coefficient[shrinkable],
                         sebetahat=standard_error[shrinkable],
                         mixcompdist="normal",method="fdr")
    shrunken_lfc[shrinkable] <- ashr::get_pm(ash_fit)
    shrunken_sd[shrinkable] <- ashr::get_psd(ash_fit)
  }
  p_value <- fit$p.value[,1]
  adjusted_p_value <- p.adjust(p_value,method="BH")
  ann <- annotation[ids,,drop=FALSE]
  out <- data.frame(
    gene_id=ann$gene_id,gene_symbol=ann$gene_symbol,gene_name=ann$gene_name,
    n_probes=ann$n_probes,average_expression=fit$Amean,
    fold_change=2^coefficient,log2_fold_change=coefficient,
    standard_error=standard_error,statistic=fit$t[,1],
    moderated_standard_error=standard_error,moderated_t=fit$t[,1],
    shrunken_fold_change=2^shrunken_lfc,
    shrunken_log2_fold_change=shrunken_lfc,
    shrunken_lfc_posterior_sd=shrunken_sd,
    p_value=p_value,adjusted_p_value=adjusted_p_value,
    log_odds=fit$lods[,1],
    stringsAsFactors=FALSE)
  dir.create(dirname(out_path),recursive=TRUE,showWarnings=FALSE)
  tmp<-paste0(out_path,".tmp-",Sys.getpid())
  write.csv(out,tmp,row.names=FALSE,na="")
  if (!file.rename(tmp,out_path)) { unlink(tmp); stop("could not atomically publish result CSV",call.=FALSE) }
  ok<-!is.na(adjusted_p_value); sig<-ok & adjusted_p_value<0.05
  top<-if(any(ok))which(ok)[which.min(adjusted_p_value[ok])] else NA_integer_
  top_label<-if(is.na(top))NA_character_ else if(nzchar(ann$gene_symbol[[top]]))
    ann$gene_symbol[[top]] else ann$gene_id[[top]]
  list(n_genes=nrow(out),n_deg=sum(sig),
       n_up=sum(sig & coefficient>0),n_down=sum(sig & coefficient<0),
       top_gene=top_label,
       top_padj=if(is.na(top))NA_real_ else adjusted_p_value[[top]],result_path=out_path)
}

normalization_fields <- function(normalization=NULL) list(
  normalization_src=NORMALIZATION_SRC,
  scale_class=normalization$scale_class%||%NA_character_,
  normalization_method=normalization$normalization_method%||%NA_character_,
  diagnostics_json=normalization$diagnostics_json%||%NA_character_)

record_execution_result <- function(con,u,c,status,canonical_hash,matrix_fingerprint,
                                    matrix_hash,summary=NULL,error=NA_character_,
                                    normalization=NULL) {
  nf<-normalization_fields(normalization)
  dbExecute(con,"INSERT OR REPLACE INTO de_result
    (contrast_id,analysis_id,gse,status,contrast_type,factor,numerator,denominator,
     n_samples,n_units,dependence_mode,n_genes,n_deg,n_up,n_down,top_gene,top_padj,result_path,
     canonical_hash,matrix_fingerprint,matrix_hash,execution_src,
     normalization_src,scale_class,normalization_method,error,run_at)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",params=list(c$contrast_id,
      u$analysis_id,u$gse,status,c$type,c$factor,c$numerator,c$denominator,
      length(c$included_gsms),c$n_units,c$dependence_mode,
      summary$n_genes%||%NA,summary$n_deg%||%NA,
      summary$n_up%||%NA,summary$n_down%||%NA,summary$top_gene%||%NA,
      summary$top_padj%||%NA,summary$result_path%||%NA,canonical_hash,
      matrix_fingerprint,matrix_hash,EXECUTION_SRC,nf$normalization_src,nf$scale_class,
      nf$normalization_method,error,stage2_now()))
}

record_study_outcome <- function(con,u,row,canonical,status,matrix_hash,
                                 n_contrasts_ok,normalization,output="",
                                 error=NA_character_) {
  nf<-normalization_fields(normalization)
  dbExecute(con,"INSERT OR REPLACE INTO de_study
    (analysis_id,gse,platform,organism,status,n_samples,n_units,n_contrasts_planned,
     n_contrasts_ok,canonical_hash,code_hash,brief_hash,matrix_fingerprint,
     matrix_hash,execution_src,normalization_src,scale_class,normalization_method,
     normalization_diagnostics_json,output,error,run_at)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",params=list(
      u$analysis_id,u$gse,u$platform,u$organism,status,nrow(u$samples),
      canonical$n_units,length(canonical$contrasts),n_contrasts_ok,attr(canonical,"canonical_hash"),
      row$code_hash[[1]],u$brief_hash,u$matrix_fingerprint,matrix_hash,EXECUTION_SRC,
      nf$normalization_src,nf$scale_class,nf$normalization_method,nf$diagnostics_json,
      output,error,stage2_now()))
}

execution_attempt_start <- function(con,u,row) {
  id<-stage2_id("execute")
  dbExecute(con,"INSERT INTO de_execution_attempt
    (attempt_id,run_id,analysis_id,platform,organism,design_src,execution_src,snapshot,
     normalization_src,canonical_hash,code_hash,brief_hash,matrix_fingerprint,
     worker_pid,started_at,status)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
    params=list(id,Sys.getenv("GEOMINE_RUN_ID",""),u$analysis_id,
      u$platform,u$organism,row$run_design_src,EXECUTION_SRC,row$run_snapshot,
      NORMALIZATION_SRC,row$canonical_hash,row$code_hash,row$brief_hash,
      row$matrix_fingerprint,Sys.getpid(),stage2_now(),"in_progress"))
  list(id=id,started=Sys.time())
}

execution_attempt_finish <- function(con,a,status,matrix_hash=NA_character_,stdout="",
                                     stderr="",error=NA_character_,normalization=NULL) {
  nf<-normalization_fields(normalization)
  dbExecute(con,"UPDATE de_execution_attempt SET finished_at=?,elapsed_s=?,status=?,
    matrix_hash=?,normalization_src=?,scale_class=?,normalization_method=?,
    normalization_diagnostics_json=?,stdout=?,stderr=?,error=? WHERE attempt_id=?",
    params=list(stage2_now(),
      as.numeric(difftime(Sys.time(),a$started,units="secs")),status,matrix_hash,
      nf$normalization_src,nf$scale_class,nf$normalization_method,nf$diagnostics_json,
      stdout,stderr,error,a$id))
}

execute_one <- function(store_con,geo_con,analysis_id,force=FALSE,
                        expression_loader=load_unit_expression) {
  row<-dbGetQuery(store_con,"SELECT s.*,r.model AS run_model,r.effort AS run_effort,
    r.design_src AS run_design_src,r.prompt_hash AS run_prompt_hash,r.snapshot AS run_snapshot
    FROM de_script s JOIN de_codegen_run r ON r.run_id=s.run_id
    WHERE s.analysis_id=?",params=list(analysis_id))
  if(nrow(row)!=1L || row$status[[1]]!="validated") stop("no validated stored design for ",analysis_id,call.=FALSE)
  if(row$run_design_src[[1]]!=DESIGN_SRC) stop("stored design schema is stale",call.=FALSE)
  if(row$run_model[[1]]!=STAGE2_MODEL || row$run_effort[[1]]!=STAGE2_EFFORT ||
     row$run_snapshot[[1]]!=GEOMETADB_SNAPSHOT ||
     row$run_prompt_hash[[1]]!=CURRENT_STAGE2_PROMPT_HASH)
    stop("stored codegen provenance is stale",call.=FALSE)
  p<-parse_analysis_id(analysis_id)
  if(row$gse[[1]]!=p$gse || row$platform[[1]]!=p$platform || row$organism[[1]]!=p$organism)
    stop("analysis_id disagrees with stored routing fields",call.=FALSE)
  unit<-data.frame(gse=p$gse,organism=p$organism,platform=p$platform,analysis_id=analysis_id,
                   gsms_json=row$gsms_json[[1]],stringsAsFactors=FALSE)
  u<-prepare_analysis_unit(geo_con,unit)
  if(u$brief_hash!=row$brief_hash[[1]]) stop("brief hash changed; regenerate design",call.=FALSE)
  if(u$matrix_fingerprint!=row$matrix_fingerprint[[1]]) stop("matrix fingerprint changed; regenerate design",call.=FALSE)
  code<-row$script[[1]]
  if(stage2_hash(code)!=row$code_hash[[1]]) stop("stored code hash mismatch",call.=FALSE)
  canonical<-validate_stored_design(code,u)
  ch<-attr(canonical,"canonical_hash")
  if(ch!=row$canonical_hash[[1]]) stop("canonical design hash mismatch",call.=FALSE)
  materialize_execution_plan(store_con,canonical)
  a<-execution_attempt_start(store_con,u,row)
  logs<-character(); warns<-character()
  normalization<-NULL; mh<-NA_character_
  message_lines<-character()
  message_con<-textConnection("message_lines","w",local=TRUE)
  sink(message_con,type="message")
  stdout_lines<-capture.output(result<-tryCatch(withCallingHandlers({
    loaded<-expression_loader(u)
    mh<-loaded$matrix_hash
    normalization<-stage2b_preprocess_expression(loaded$expression,loaded$annotation)
    prior<-dbGetQuery(store_con,"SELECT status,canonical_hash,matrix_fingerprint,matrix_hash,
      execution_src,normalization_src,scale_class,normalization_method
      FROM de_study WHERE analysis_id=?",params=list(analysis_id))
    reusable_status<-c("ok","unsupported_scale")
    reused <- !force && nrow(prior)==1L && prior$status[[1]]%in%reusable_status &&
      prior$canonical_hash[[1]]==ch && prior$matrix_fingerprint[[1]]==u$matrix_fingerprint &&
      prior$matrix_hash[[1]]==mh && identical(prior$execution_src[[1]],EXECUTION_SRC) &&
      identical(prior$normalization_src[[1]],NORMALIZATION_SRC) &&
      identical(prior$scale_class[[1]],normalization$scale_class) &&
      identical(prior$normalization_method[[1]],normalization$normalization_method)
    if(reused) list(reused=TRUE,status=prior$status[[1]],matrix_hash=mh,
                    normalization=normalization) else if(!normalization$supported) {
      err<-paste0("unsupported microarray value scale: ",normalization$scale_class)
      logs<-c(logs,err)
      for(c in canonical$contrasts)
        record_execution_result(store_con,u,c,"unsupported_scale",ch,
          u$matrix_fingerprint,mh,error=err,normalization=normalization)
      record_study_outcome(store_con,u,row,canonical,"unsupported_scale",mh,0L,
                           normalization,paste(logs,collapse="\n"),err)
      list(reused=FALSE,status="unsupported_scale",matrix_hash=mh,
           normalization=normalization)
    } else {
      cd<-canonical_coldata(canonical,u)
      cache<-new.env(parent=emptyenv())
      for(c in canonical$contrasts) {
      already<-dbGetQuery(store_con,"SELECT status,canonical_hash,matrix_fingerprint,matrix_hash,
        execution_src,normalization_src,scale_class,normalization_method
        FROM de_result WHERE contrast_id=?",params=list(c$contrast_id))
      if(!force && nrow(already)==1L && already$status[[1]]=="ok" &&
         already$canonical_hash[[1]]==ch && already$matrix_fingerprint[[1]]==u$matrix_fingerprint &&
         already$matrix_hash[[1]]==mh && identical(already$execution_src[[1]],EXECUTION_SRC) &&
         identical(already$normalization_src[[1]],NORMALIZATION_SRC) &&
         identical(already$scale_class[[1]],normalization$scale_class) &&
         identical(already$normalization_method[[1]],normalization$normalization_method)) next
      one<-tryCatch({
        ids<-as.character(unlist(c$included_gsms,use.names=FALSE))
        subcd<-droplevels(cd[ids,,drop=FALSE])
        subexpression<-normalization$expression[,ids,drop=FALSE]
        materialized<-stage2b_materialize_unit_cells(subexpression,subcd,c)
        key<-stage2_hash(stage2_json(list(formula=c$raw_execution$formula,
          block=c$raw_execution$block,cells=c$raw_execution$unit_cells)))
        if(!exists(key,envir=cache,inherits=FALSE)) {
          logs<-c(logs,sprintf("fit %s (%d arrays, %d units; %s)",c$contrast_id,
            length(ids),c$n_units,c$dependence_mode))
          assign(key,stage2_build_limma(materialized$expression,materialized$coldata,
            c$raw_execution$formula,c$raw_execution$block),
                 envir=cache)
        }
        fit_object<-get(key,envir=cache,inherits=FALSE)
        out_path<-file.path(STAGE2_RESULTS,u$analysis_id,paste0(c$contrast_id,".csv"))
        summary<-stage2_run_contrast(fit_object,c,normalization$annotation,out_path)
        record_execution_result(store_con,u,c,"ok",ch,u$matrix_fingerprint,mh,summary,
                                normalization=normalization)
        logs<-c(logs,paste("ok",c$contrast_id)); TRUE
      },error=function(e){
        err<-conditionMessage(e)
        record_execution_result(store_con,u,c,"failed",ch,u$matrix_fingerprint,mh,error=err,
                                normalization=normalization)
        warns<<-c(warns,paste(c$contrast_id,err)); FALSE
      })
      }
      rs<-dbGetQuery(store_con,"SELECT contrast_id,status FROM de_result WHERE analysis_id=?
        AND canonical_hash=? AND matrix_fingerprint=? AND matrix_hash=? AND execution_src=?
        AND normalization_src=? AND scale_class=? AND normalization_method=?",
        params=list(analysis_id,ch,u$matrix_fingerprint,mh,EXECUTION_SRC,NORMALIZATION_SRC,
                    normalization$scale_class,normalization$normalization_method))
      planned<-vapply(canonical$contrasts,function(z)z$contrast_id,character(1))
      good<-rs$contrast_id[rs$status=="ok"]
      all_ok<-setequal(planned,good)
      status<-if(all_ok)"ok" else if(length(intersect(planned,good)))"partial" else "failed"
      record_study_outcome(store_con,u,row,canonical,status,mh,
        length(intersect(planned,good)),normalization,paste(logs,collapse="\n"),
        if(length(warns))paste(warns,collapse="\n") else NA)
      list(status=status,matrix_hash=mh,reused=FALSE,normalization=normalization)
    }
  },warning=function(w){warns<<-c(warns,conditionMessage(w));invokeRestart("muffleWarning")}),
  error=function(e)e),type="output")
  sink(type="message");close(message_con)
  captured_out<-paste(c(logs,stdout_lines),collapse="\n")
  captured_err<-paste(c(message_lines,warns),collapse="\n")
  if(inherits(result,"error")) {
    err<-conditionMessage(result)
    execution_attempt_finish(store_con,a,"failed",mh,captured_out,
                             captured_err,err,normalization)
    for(c in canonical$contrasts) {
      old<-dbGetQuery(store_con,"SELECT status,canonical_hash,matrix_fingerprint,execution_src
        FROM de_result
        WHERE contrast_id=?",params=list(c$contrast_id))
      if(!nrow(old)||old$status[[1]]!="ok"||old$canonical_hash[[1]]!=ch||
         old$matrix_fingerprint[[1]]!=u$matrix_fingerprint||
         !identical(old$execution_src[[1]],EXECUTION_SRC))
        record_execution_result(store_con,u,c,"failed",ch,u$matrix_fingerprint,mh,error=err,
                                normalization=normalization)
    }
    record_study_outcome(store_con,u,row,canonical,"failed",mh,0L,normalization,
                         captured_out,err)
    stop(err,call.=FALSE)
  }
  execution_attempt_finish(store_con,a,if(isTRUE(result$reused))"reused" else result$status,
    result$matrix_hash,captured_out,captured_err,normalization=result$normalization)
  msg("%s: execution %s",analysis_id,if(isTRUE(result$reused))"reused" else toupper(result$status))
  invisible(result)
}

EXEC_USAGE<-paste("Usage:",
  "  Rscript R/execute_limma.R --all",
  "  Rscript R/execute_limma.R GSE123 [GSE456 ...]",
  "  Rscript R/execute_limma.R --analysis-id GSE123__affymetrix_gpl570__human",
  "  [--limit N] [--force]",sep="\n")

execute_main<-function(args=commandArgs(trailingOnly=TRUE)){
  if(!length(args)){cat(EXEC_USAGE,"\n");return(invisible())}
  force<-"--force"%in%args; limit<-if("--limit"%in%args)as.integer(args[match("--limit",args)+1L])else Inf
  con<-dbConnect(SQLite(),STAGE2_DB); geo<-open_geometadb()
  on.exit({dbDisconnect(con);dbDisconnect(geo)},add=TRUE)
  dbExecute(con,"PRAGMA journal_mode=WAL");dbExecute(con,"PRAGMA busy_timeout=180000");init_execution_store(con)
  ids<-if("--analysis-id"%in%args)args[match("--analysis-id",args)+1L] else {
    q<-dbGetQuery(con,"SELECT s.analysis_id,s.gse FROM de_script s
      JOIN de_codegen_run r ON r.run_id=s.run_id WHERE s.status='validated'
      AND r.design_src=? AND r.model=? AND r.effort=? AND r.prompt_hash=? AND r.snapshot=?",
      params=list(DESIGN_SRC,STAGE2_MODEL,STAGE2_EFFORT,CURRENT_STAGE2_PROMPT_HASH,
                  GEOMETADB_SNAPSHOT))
    if("--all"%in%args)q$analysis_id else q$analysis_id[q$gse%in%toupper(args[grepl("^GSE[0-9]+$",toupper(args))])]
  }
  ids<-unique(ids);if(length(ids)>limit)ids<-ids[seq_len(limit)]
  msg("=== Stage 3b limma execute: %d analysis unit(s) ===",length(ids))
  # Same contract as the DESeq2 executor: a per-contrast failure is returned, not
  # thrown, so both paths have to reach the exit code. See R/execute_deseq2.R.
  ok<-vapply(ids,function(id) tryCatch({
    r<-execute_one(con,geo,id,force)
    isTRUE(r$reused)||identical(r$status,"ok")
  },error=function(e){msg("%s: ERROR: %s",id,conditionMessage(e));FALSE}),logical(1))
  msg("=== %d/%d unit(s) ok ===",sum(ok),length(ok))
  invisible(ok)
}

if(sys.nframe()==0L&&!all(execute_main()))quit(status=1L,save="no")
