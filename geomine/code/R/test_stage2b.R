#!/usr/bin/env Rscript

# Hermetic Stage-2b routing, interaction, and limma tests. No model calls and no
# production database access.

suppressPackageStartupMessages({library(DBI);library(RSQLite);library(digest)})
source("R/codegen_microarray.R")
source("R/execute_limma.R")

passes<-0L
check<-function(x,label){
  if(!isTRUE(x))stop("FAIL: ",label,call.=FALSE)
  passes<<-passes+1L;cat("ok -",label,"\n")
}
fails<-function(expr,pattern,label){
  e<-tryCatch({force(expr);NULL},error=function(e)e)
  check(inherits(e,"error")&&grepl(pattern,conditionMessage(e),ignore.case=TRUE),label)
}

check(!identical(normalizePath(STAGE2_DB,mustWork=FALSE),
                 normalizePath(STAGE2A_DB,mustWork=FALSE)),
      "Stage 2b defaults to a store separate from Stage 2a")
check(identical(NA_character_%||%"fallback","fallback"),
      "Stage 2b codegen preserves the NA-aware metadata fallback operator")
check(identical(STAGE2_UNIT_TIMEOUT,480)&&STAGE2_UNIT_TIMEOUT>STAGE2_REQUEST_TIMEOUT&&
      identical(with_stage2b_unit_timeout(42,timeout=0),42),
      "Stage 2b bounds each request-plus-validation unit independently")
check(identical(STAGE2_RESULTS,"results/limma")&&
      DESIGN_SRC=="declarative_r_microarray_v2_units"&&
      EXECUTION_SRC=="limma_ashr_v4_units"&&
      NORMALIZATION_SRC=="affymetrix_value_scale_v1",
      "Stage 2b has independent output and execution provenance")
check(all(vapply(c(
  "Never encode subject-specific numeric covariates",
  "Four or more scheduled time points require this decision",
  "not automatically imply a continuous model",
  "baseline-versus-time-point comparisons",
  "trend or rate of change",
  "continuous nuisance/confounder",
  "disguise it as a factor"),grepl,logical(1),x=STAGE2_SYSTEM_PROMPT,fixed=TRUE)),
  "Stage 2b prompt distinguishes categorical time courses from unsupported numeric regression")
check(setequal(STAGE2B_PLATFORM_MAP$gpl,
  c("GPL570","GPL96","GPL571","GPL6244","GPL1261","GPL6246")),
  "the explicit platform map contains exactly the six supported arrays")

members<-data.frame(
  gse=c("GSEMULTI","GSEMULTI"),
  platform=c("affymetrix_gpl570","affymetrix_gpl96"),
  organism=c("human","human"),n_matrix=c(4L,5L),
  gsms_json=c(stage2_json(as.list(paste0("A",1:4))),
              stage2_json(as.list(paste0("B",1:5)))),stringsAsFactors=FALSE)
units<-enumerate_analysis_units(memberships=members)
check(nrow(units)==2L&&length(unique(units$analysis_id))==2L&&
      all(grepl("^GSEMULTI__affymetrix_gpl(570|96)__human$",units$analysis_id)),
      "a multi-platform GSE becomes two platform-specific analysis units")

rquote<-function(x)encodeString(x,quote='"')
unit_fixture<-function(group,unit_id,region=NULL){
  n<-length(group)
  fields<-Map(function(g,u,r){
    z<-c(paste0("group: ",g),paste0("unit: ",u))
    if(!is.null(region))z<-c(z,paste0("region: ",r))
    paste(z,collapse=";\t")
  },group,unit_id,if(is.null(region))rep("",n) else region)
  samples<-data.frame(gsm=paste0("GSMU",seq_len(n)),title=paste("sample",seq_len(n)),
    source_name_ch1="cells",organism_ch1="Homo sapiens",
    characteristics_ch1=unlist(fields),molecule_ch1="total RNA",gpl="GPL570",
    treatment_protocol_ch1="",stringsAsFactors=FALSE)
  question<-"Independent biological units were compared between drug and control groups."
  u<-list(analysis_id="GSEUNIT__affymetrix_gpl570__human",gse="GSEUNIT",
    platform="affymetrix_gpl570",organism="human",samples=samples,
    attrs=sample_attrs(samples),brief=paste(samples$characteristics_ch1,collapse="\n"),
    matrix_fingerprint="synthetic-unit-matrix",
    study=list(title="Synthetic unit study",summary=question,overall_design=question))
  u$brief_hash<-stage2_hash(u$brief);u
}
unit_design_code<-function(u,with_region=FALSE,unit_levels=NULL){
  groups<-unique(attr_column(u$attrs,"group"))
  group_maps<-paste(vapply(groups,function(z)sprintf(
    'geomine_map(raw=%s,level=%s)',rquote(z),rquote(z)),character(1)),collapse=",")
  raw_units<-unique(attr_column(u$attrs,"unit"))
  if(is.null(unit_levels))unit_levels<-raw_units
  unit_maps<-paste(vapply(seq_along(raw_units),function(i)sprintf(
    'geomine_map(raw=%s,level=%s)',rquote(raw_units[[i]]),rquote(unit_levels[[i]])),
    character(1)),collapse=",")
  region_factor<-if(with_region)',geomine_factor(name="region",source_kind="characteristic",
    source_field="region",map=list(geomine_map(raw="A",level="A"),
    geomine_map(raw="B",level="B")),reference="A",role="adjuster",factor_type="tissue")' else ""
  sprintf('geomine_design(factors=list(
    geomine_factor(name="group",source_kind="characteristic",source_field="group",
      map=list(%s),reference="control",role="primary",factor_type="treatment")%s),
    experimental_unit=geomine_unit(name="biological_unit",source_kind="characteristic",
      source_field="unit",map=list(%s)),
    contrasts=list(geomine_main_contrast(factor="group",numerator="drug",denominator="control",
      strata=list(),annotation=geomine_annotation(focal_entity="drug",entity_class="compound",
      action="treatment",numerator_description="drug-treated units",
      denominator_description="control units",
      context=geomine_context(tissue="",cell="",model="",treatment="",dose="",time=""),
      evidence=list(
       geomine_evidence(claims=list("factor_type","focal_entity","entity_class","action","numerator_description"),field="characteristic.group",value="drug"),
       geomine_evidence(claims=list("denominator_description"),field="characteristic.group",value="control"))))),note="unit test")',
    group_maps,region_factor,unit_maps)
}

technical_u<-unit_fixture(rep(c("control","drug"),each=4),
  rep(c("C1","C2","D1","D2"),each=2))
missing_unit_design<-parse_design_dsl(unit_design_code(technical_u))
missing_unit_design$experimental_unit<-NULL
fails(canonicalize_design(missing_unit_design,technical_u),"experimental_unit",
  "every validated design must declare its experimental unit")
flagged_independent<-parse_design_dsl(unit_design_code(technical_u))
flagged_independent$experimental_unit<-geomine_independent_gsms()
flagged_u<-technical_u;flagged_u$independence_flags<-"repeated unit titles"
fails(canonicalize_design(flagged_independent,flagged_u),"detected repeated-unit structure",
      "independent-GSM assertions cannot bypass deterministic unit warnings")
technical_can<-validate_stored_design(unit_design_code(technical_u),technical_u)
technical_c<-technical_can$contrasts[[1]]
check(technical_c$dependence_mode=="technical_replicates"&&
      identical(unlist(technical_c$arm_counts,use.names=FALSE),c(2L,2L))&&
      identical(unlist(technical_c$arm_sample_counts,use.names=FALSE),c(4L,4L))&&
      length(technical_c$raw_execution$unit_cells)==4L,
      "technical arrays count as two independent units per arm")
technical_cd<-canonical_coldata(technical_can,technical_u)
technical_expr<-matrix(seq_len(40),5,8,
  dimnames=list(paste0("G",1:5),technical_u$samples$gsm))
technical_mat<-stage2b_materialize_unit_cells(technical_expr,technical_cd,technical_c)
check(ncol(technical_mat$expression)==4L&&
      isTRUE(all.equal(technical_mat$expression[,1],rowMeans(technical_expr[,1:2]))),
      "technical replicate arrays are averaged within unit and design cell")

one_per_arm_u<-unit_fixture(rep(c("control","drug"),each=4),rep(c("C1","D1"),each=4))
fails(validate_stored_design(unit_design_code(one_per_arm_u),one_per_arm_u),
      "independent experimental units per arm",
      "multiple arrays from one unit do not satisfy replication")

paired_u<-unit_fixture(rep(c("control","drug"),3),rep(paste0("P",1:3),each=2))
paired_can<-validate_stored_design(unit_design_code(paired_u),paired_u)
paired_c<-paired_can$contrasts[[1]]
check(paired_c$dependence_mode=="paired_fixed"&&grepl(".unit",paired_c$raw_execution$formula,fixed=TRUE)&&
      identical(unlist(paired_c$arm_counts,use.names=FALSE),c(3L,3L)),
      "complete within-unit contrasts receive a fixed unit effect")

repeated_u<-unit_fixture(rep(c("control","drug"),each=6),
  rep(c("C1","C2","C3","D1","D2","D3"),each=2),rep(c("A","B"),6))
repeated_can<-validate_stored_design(unit_design_code(repeated_u,with_region=TRUE),repeated_u)
repeated_c<-repeated_can$contrasts[[1]]
repeated_cd<-canonical_coldata(repeated_can,repeated_u)
set.seed(20260724)
subject_effect<-setNames(rnorm(6,0,.5),levels(repeated_cd$.unit))
repeated_expr<-matrix(rnorm(500*nrow(repeated_cd),6,.25),500,nrow(repeated_cd),
  dimnames=list(paste0("RG",1:500),repeated_cd$.gsm))
repeated_expr<-sweep(repeated_expr,2,subject_effect[as.character(repeated_cd$.unit)],"+")
repeated_mat<-stage2b_materialize_unit_cells(repeated_expr,repeated_cd,repeated_c)
repeated_fit<-stage2_build_limma(repeated_mat$expression,repeated_mat$coldata,
  repeated_c$raw_execution$formula,repeated_c$raw_execution$block)
check(repeated_c$dependence_mode=="repeated_correlation"&&
      identical(repeated_c$raw_execution$block,".unit")&&
      is.finite(repeated_fit$correlation),
      "between-unit effects with repeated measurements use duplicateCorrelation")

partial_u<-unit_fixture(c("control","drug","control","drug","control"),
                        c("P1","P1","P2","P2","P3"))
fails(validate_stored_design(unit_design_code(partial_u),partial_u),"partial or irregular",
      "partial pairing is rejected instead of guessed")

cell<-expand.grid(treatment=c("control","drug"),genotype=c("WT","mutant"),rep=1:2,
                  stringsAsFactors=FALSE)
samples<-data.frame(
  gsm=paste0("GSM",seq_len(nrow(cell))),title=paste(cell$treatment,cell$genotype),
  source_name_ch1="cells",organism_ch1="Homo sapiens",
  characteristics_ch1=paste0("group: ",cell$treatment,";\tgenotype: ",cell$genotype),
  molecule_ch1="total RNA",gpl="GPL570",treatment_protocol_ch1="",
  stringsAsFactors=FALSE)
question<-"This fully crossed 2x2 experiment tests whether mutant genotype changes the transcriptional response to drug."
u<-list(
  analysis_id="GSEINT__affymetrix_gpl570__human",gse="GSEINT",
  platform="affymetrix_gpl570",organism="human",samples=samples,
  attrs=sample_attrs(samples),brief=paste(samples$characteristics_ch1,question,collapse="\n"),
  matrix_fingerprint="synthetic-matrix",
  study=list(title="Synthetic interaction study",summary=question,overall_design=question))
u$brief_hash<-stage2_hash(u$brief)

INT_CODE<-'geomine_design(factors=list(
 geomine_factor(name="treatment",source_kind="characteristic",source_field="group",map=list(
  geomine_map(raw="control",level="control"),geomine_map(raw="drug",level="drug")),
  reference="control",role="primary",factor_type="treatment"),
 geomine_factor(name="genotype",source_kind="characteristic",source_field="genotype",map=list(
  geomine_map(raw="WT",level="WT"),geomine_map(raw="mutant",level="mutant")),
  reference="WT",role="primary",factor_type="genotype")),
 experimental_unit=geomine_independent_gsms(),
 contrasts=list(geomine_interaction_contrast(factor="treatment",numerator="drug",denominator="control",
 modifier_factor="genotype",modifier_numerator="mutant",modifier_denominator="WT",strata=list(),
 setup_confidence="high",question_confidence="high",
 interaction_rationale="The stated biological question asks whether mutant genotype changes the drug response.",
 annotation=geomine_annotation(focal_entity="drug",entity_class="compound",action="treatment",
 numerator_description="drug-treated cells",denominator_description="control cells",
 context=geomine_context(tissue="",cell="cells",model="",treatment="drug",dose="",time=""),
 evidence=list(
  geomine_evidence(claims=list("factor_type","focal_entity","entity_class","action","numerator_description","context.treatment"),field="characteristic.group",value="drug"),
  geomine_evidence(claims=list("denominator_description"),field="characteristic.group",value="control"),
  geomine_evidence(claims=list("context.cell"),field="sample.source_name",value="cells"),
  geomine_evidence(claims=list("interaction_setup"),field="characteristic.genotype",value="mutant"),
  geomine_evidence(claims=list("interaction_question","interaction_rationale"),field="study.overall_design",value="This fully crossed 2x2 experiment tests whether mutant genotype changes the transcriptional response to drug."))))),note="2x2")'
canonical<-validate_stored_design(INT_CODE,u)
check(length(canonical$contrasts)==1L&&canonical$contrasts[[1]]$type=="interaction"&&
      all(unlist(canonical$contrasts[[1]]$arm_counts)==2L),
      "Stage 2b retains Stage 2a interaction evidence and replication gates")

cd<-canonical_coldata(canonical,u)
set.seed(20260722)
expression<-matrix(rnorm(500*8,6,.35),500,8,
                   dimnames=list(paste0("P",1:500),samples$gsm))
interaction_cell<-cell$treatment=="drug"&cell$genotype=="mutant"
expression[,interaction_cell]<-expression[,interaction_cell]+2
fit<-stage2_build_limma(expression,cd,"~treatment*genotype")
v<-limma_contrast_vector(fit,canonical$contrasts[[1]])
check(isTRUE(all.equal(unname(v),c(0,0,0,1))),
      "limma interaction is (drug-control under mutant) minus (drug-control under WT)")

annotation<-data.frame(probe_id=rownames(expression),gene_id=paste0("ID",1:500),
  gene_symbol=paste0("GENE",1:500),gene_name=paste("Gene",1:500),
  stringsAsFactors=FALSE,row.names=rownames(expression))
annotation$n_probes<-1L
out_path<-tempfile(fileext=".csv")
summary<-stage2_run_contrast(fit,canonical$contrasts[[1]],annotation,out_path)
out<-read.csv(out_path);unlink(out_path)
check(summary$n_genes==500L&&all(c("gene_id","gene_symbol","n_probes","average_expression",
      "log2_fold_change","moderated_standard_error","moderated_t","p_value",
      "adjusted_p_value","log_odds","shrunken_fold_change","shrunken_log2_fold_change",
      "shrunken_lfc_posterior_sd","standard_error","statistic")%in%names(out))&&
      median(out$log2_fold_change)>1.5&&
      all(is.finite(out$shrunken_log2_fold_change))&&
      any(abs(out$shrunken_log2_fold_change)<abs(out$log2_fold_change)),
      "limma emits raw statistics plus ashr-shrunken effect sizes")

probe_annotation<-data.frame(probe_id=rownames(expression),
  gene_id=paste0("ID",1:500),gene_symbol=paste0("GENE",1:500),
  gene_name=paste("Gene",1:500),stringsAsFactors=FALSE)
set.seed(20260723)
raw_expression<-matrix(rlnorm(500*8,log(50),1.8),500,8,
  dimnames=dimnames(expression))
raw_norm<-stage2b_preprocess_expression(raw_expression,probe_annotation)
check(raw_norm$supported&&raw_norm$scale_class=="raw_scale"&&
      raw_norm$normalization_method=="shifted_log2_quantile"&&
      raw_norm$diagnostics$floor==0&&raw_norm$diagnostics$offset>=1&&
      max(abs(apply(raw_norm$expression,2,sort)-
              apply(raw_norm$expression,2,sort)[,1]))<1e-10,
      "raw Affymetrix-like values receive shifted-log2 quantile normalization")
fails(stage2_build_limma(raw_expression,cd,"~treatment*genotype"),
      "not been converted",
      "raw values cannot bypass the normalization path")
centered_expression<-expression-rowMeans(expression)
centered_norm<-stage2b_preprocess_expression(centered_expression,probe_annotation)
check(!centered_norm$supported&&
      centered_norm$scale_class%in%c("centered_or_zscore","mixed_scale")&&
      centered_norm$normalization_method=="none_unsupported",
      "centered data receive an explicit unsupported-scale outcome")
mixed_norm<-stage2b_preprocess_expression(
  cbind(expression[,1:4],raw_expression[,5:8]),probe_annotation)
check(!mixed_norm$supported&&mixed_norm$scale_class=="mixed_scale",
      "mixed-scale units are skipped instead of partially transformed")

schema_con<-dbConnect(SQLite(),":memory:");init_execution_store(schema_con)
materialize_execution_plan(schema_con,repeated_can)
test_norm<-list(scale_class="log2_like",normalization_method="pass_through_log2",
  diagnostics_json="{}")
invisible(record_execution_result(schema_con,repeated_u,repeated_c,"failed","canonical",
  repeated_u$matrix_fingerprint,"matrix",error="synthetic",normalization=test_norm))
invisible(record_study_outcome(schema_con,repeated_u,data.frame(code_hash="code"),repeated_can,
  "failed","matrix",0L,test_norm,error="synthetic"))
stored_unit_plan<-dbGetQuery(schema_con,"SELECT dependence_mode,experimental_unit_json,
  unit_cells_json FROM de_contrast")
check(all(c("normalization_src","scale_class","normalization_method",
            "normalization_diagnostics_json","n_units")%in%
            dbListFields(schema_con,"de_study"))&&
      all(c("normalization_src","scale_class","normalization_method","n_units",
            "dependence_mode")%in%dbListFields(schema_con,"de_result"))&&
      all(c("experimental_unit_json","dependence_mode","unit_cells_json")%in%
            dbListFields(schema_con,"de_contrast"))&&
      nrow(stored_unit_plan)==1L&&
      stored_unit_plan$dependence_mode[[1]]=="repeated_correlation"&&
      grepl("biological_unit",stored_unit_plan$experimental_unit_json[[1]],fixed=TRUE)&&
      dbGetQuery(schema_con,"SELECT n_units FROM de_result")$n_units[[1]]==6L&&
      dbGetQuery(schema_con,"SELECT n_units FROM de_study")$n_units[[1]]==6L,
      "execution schema persists normalization and experimental-unit provenance")
dbDisconnect(schema_con)

cat("PASS:",passes,"Stage-2b checks\n")
