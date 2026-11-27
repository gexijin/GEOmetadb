#!/usr/bin/env Rscript

# Hermetic contract tests for organism-specific Stage-2 codegen and execution.

suppressPackageStartupMessages({library(DBI);library(RSQLite);library(digest)})
source("R/codegen_deseq2.R")
source("R/codegen_parallel.R")
source("R/execute_deseq2.R")

passes<-0L
check<-function(x,label){if(!isTRUE(x))stop("FAIL: ",label,call.=FALSE);passes<<-passes+1L;cat("ok -",label,"\n")}
fails<-function(expr,pattern,label){e<-tryCatch({force(expr);NULL},error=function(e)e);check(inherits(e,"error")&&grepl(pattern,conditionMessage(e),ignore.case=TRUE),label)}

main_samples<-function(){
  data.frame(gsm=paste0("GSM",1:8),title=rep(c("control","drug"),each=4),
    source_name_ch1="cultured cells",organism_ch1="Homo sapiens",
    characteristics_ch1=paste0("group: ",rep(c("control","drug"),each=4),
      ";\tbatch: ",rep(c("B1","B2"),4)),molecule_ch1="total RNA",gpl="GPLX",
    treatment_protocol_ch1="",stringsAsFactors=FALSE)
}
make_unit<-function(id="GSETEST__archs4_rnaseq__human",samples=main_samples()){
  brief<-paste(c("RNA sequencing of drug and control cultured cells.",samples$title,
                 samples$characteristics_ch1),collapse="\n")
  list(analysis_id=id,gse=strsplit(id,"__",fixed=TRUE)[[1]][1],
    platform=STAGE2_PLATFORM,organism=tail(strsplit(id,"__",fixed=TRUE)[[1]],1),
    samples=samples,attrs=sample_attrs(samples),brief=brief,brief_hash=stage2_hash(brief),
    matrix_fingerprint="synthetic-matrix",study=list(title="Synthetic drug study",
      summary="RNA sequencing of drug and control cultured cells.",
      overall_design="Four drug and four control samples."))
}

MAIN_CODE<-'geomine_design(
 factors=list(
  geomine_factor(name="treatment",source_kind="characteristic",source_field="group",
   map=list(geomine_map(raw="control",level="control"),geomine_map(raw="drug",level="drug")),
   reference="control",role="primary",factor_type="treatment"),
  geomine_factor(name="batch",source_kind="characteristic",source_field="batch",
   map=list(geomine_map(raw="B1",level="B1"),geomine_map(raw="B2",level="B2")),
   reference="B1",role="adjuster",factor_type="batch")),
 contrasts=list(geomine_main_contrast(factor="treatment",numerator="drug",denominator="control",
  strata=list(),annotation=geomine_annotation(focal_entity="drug",entity_class="compound",
   action="treatment",numerator_description="drug-treated cultured cells",
   denominator_description="control cultured cells",context=geomine_context(tissue="",cell="cultured cells",
    model="",treatment="drug",dose="",time=""),
   evidence=list(
    geomine_evidence(claims=list("factor_type","focal_entity","entity_class","action","numerator_description","context.treatment"),field="characteristic.group",value="drug"),
    geomine_evidence(claims=list("denominator_description"),field="characteristic.group",value="control"),
    geomine_evidence(claims=list("context.cell"),field="sample.source_name",value="cultured cells"))))),note="synthetic")'

cat("request envelope and cache routing\n")
captured_call<-NULL;real_chat_azure<-chat_azure
chat_azure<-function(input,...){captured_call<<-list(...);MAIN_CODE}
invisible(call_stage2_model(make_unit()))
chat_azure<-real_chat_azure
check(identical(captured_call$timeout,STAGE2_REQUEST_TIMEOUT)&&
      identical(captured_call$max_tokens,STAGE2_MAX_OUTPUT_TOKENS),
      "Stage 2 passes its bounded timeout and output cap to every model call")
STAGE2_FIRST_SWEEP<-TRUE;captured_call<-NULL
chat_azure<-function(input,...){captured_call<<-list(...);MAIN_CODE}
invisible(call_stage2_model(make_unit()))
chat_azure<-real_chat_azure;STAGE2_FIRST_SWEEP<-FALSE
check(identical(captured_call$max_tries,1L),
      "first-sweep mode makes one HTTP attempt per request-making unit")
expected_key<-stage2_cache_key("GSETEST__archs4_rnaseq__human")
check(identical(captured_call$prompt_cache_key,expected_key)&&
      identical(expected_key,stage2_cache_key("gsetest__archs4_rnaseq__human"))&&
      nchar(expected_key,type="bytes")<=64L,
      "Stage 2 uses valid deterministic case-insensitive prompt-cache shards")
lock_db<-tempfile(fileext=".sqlite");lock1<-acquire_codegen_lock(lock_db)
lock_probe<-tempfile(fileext=".R")
writeLines(c(
  "suppressPackageStartupMessages(library(filelock))",
  sprintf("lk<-filelock::lock(%s,timeout=0)",
          encodeString(codegen_lock_path(lock_db),quote='"')),
  "quit(save='no',status=if(is.null(lk))0L else 1L)"),lock_probe)
probe_status<-system2(file.path(R.home("bin"),"Rscript"),c("--vanilla",lock_probe),
                      stdout=FALSE,stderr=FALSE)
check(probe_status==0L,"a second codegen runner cannot target the same store")
filelock::unlock(lock1);unlink(c(lock_db,paste0(lock_db,".codegen.lock"),lock_probe))

cat("schema migration and analysis-unit routing\n")
check(!identical(normalizePath(STAGE2_DB,mustWork=FALSE),
                 normalizePath(STORE_DB,mustWork=FALSE)),
      "Stage 2 defaults to a database separate from Stage 1")
lean_db<-tempfile(fileext=".sqlite");lean_con<-dbConnect(SQLite(),lean_db)
init_codegen_store(lean_con)
lean_tables<-dbListTables(lean_con)
check(setequal(lean_tables,c("de_codegen_run","de_script","de_codegen_attempt")),
      "codegen initializes only the minimal durable tables")
dbDisconnect(lean_con);unlink(lean_db)
dbfile<-tempfile(fileext=".sqlite");con<-dbConnect(SQLite(),dbfile)
dbExecute(con,"CREATE TABLE de_script (gse TEXT PRIMARY KEY, script TEXT)")
dbExecute(con,"CREATE TABLE de_study (gse TEXT PRIMARY KEY, status TEXT)")
dbExecute(con,"CREATE TABLE de_result (gse TEXT, contrast_label TEXT)")
init_stage2_store(con)
record_codegen_run(con,STAGE2_PROMPT_HASH,STAGE2_SYSTEM_PROMPT)
check(all(c("analysis_id","code_hash")%in%stage2_table_columns(con,"de_script")),
      "legacy Stage-2 schema migrates to analysis_id keys")
check(dbExistsTable(con,"de_script_legacy_v1")&&dbExistsTable(con,"de_study_legacy_v1")&&
      dbExistsTable(con,"de_result_legacy_v1"),"legacy rows remain recoverable")
members<-data.frame(gse=c("GSEMIX","GSEMIX"),organism=c("human","mouse"),n_archs4=c(5L,6L),
  gsms_json=c(stage2_json(as.list(paste0("H",1:5))),stage2_json(as.list(paste0("M",1:6)))),
  stringsAsFactors=FALSE)
units<-enumerate_analysis_units(memberships=members)
check(nrow(units)==2L&&length(unique(units$analysis_id))==2L,
      "mixed-organism GSE splits into independent human and mouse units")
check(all(grepl("GSEMIX__archs4_rnaseq__(human|mouse)",units$analysis_id)),
      "analysis_id is GSE plus platform plus organism")
join_con<-dbConnect(SQLite(),":memory:")
dbExecute(join_con,"CREATE TABLE gse_gsm (gse TEXT,gsm TEXT)")
dbExecute(join_con,"CREATE TABLE gsm (gsm TEXT)")
dbExecute(join_con,"INSERT INTO gse_gsm VALUES ('GSEJOIN','GSM1'),('GSEJOIN','GSM2'),
  ('GSEJOIN','GSM3'),('GSEJOIN','GSM4')")
dbExecute(join_con,"INSERT INTO gsm VALUES ('GSM1'),('GSM2'),('GSM3')")
join_members<-data.frame(gse="GSEJOIN",organism="human",n_archs4=4L,
  gsms_json=stage2_json(as.list(paste0("GSM",1:4))),stringsAsFactors=FALSE)
check(nrow(enumerate_analysis_units(join_con,memberships=join_members))==0L,
      "enumeration excludes gse_gsm links with no joinable gsm snapshot row")
dbDisconnect(join_con)

cat("\nmatrix fingerprint contract\n")
fp_file<-tempfile(fileext=".h5")
writeBin(as.raw(1:16),fp_file);fp1<-matrix_fingerprint(fp_file,c("GSM2","GSM1"))
writeBin(as.raw(rep(255L,64)),fp_file)                      # different bytes and size, fresh mtime
Sys.setFileTime(fp_file,as.POSIXct("2001-01-01",tz="UTC"))  # and an unrelated mtime
fp2<-matrix_fingerprint(fp_file,c("GSM1","GSM2"))
check(identical(fp1,fp2),
      "fingerprint ignores mtime/size/content and is order-independent; a re-synced matrix does not invalidate stored designs")
check(!identical(fp1,matrix_fingerprint(fp_file,c("GSM1","GSM2","GSM3"))),
      "fingerprint changes when unit membership changes")
legacy_fp<-stage2_hash("legacy path, size, mtime, and membership")
dbExecute(con,"INSERT INTO de_script
  (analysis_id,gse,platform,organism,n_samples,gsms_json,script,status,n_contrasts,
   run_id,brief_hash,code_hash,canonical_hash,matrix_fingerprint,error,run_at)
   VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",params=list(
    "GSELEGACY__archs4_rnaseq__human","GSELEGACY",STAGE2_PLATFORM,"human",2L,
    stage2_json(as.list(c("GSM1","GSM2"))),"old validated DSL","validated",1L,
    STAGE2_RUN_ID,"brief","code","canonical",legacy_fp,NA_character_,stage2_now()))
check(migrate_stage2_matrix_fingerprints(con,files=c(human=fp_file))==1L&&
      dbGetQuery(con,"SELECT matrix_fingerprint FROM de_script WHERE analysis_id=?",
        params=list("GSELEGACY__archs4_rnaseq__human"))$matrix_fingerprint==fp2,
      "legacy size/mtime fingerprints migrate without invalidating stored codegen")
dbExecute(con,"DELETE FROM de_script WHERE analysis_id='GSELEGACY__archs4_rnaseq__human'")
unlink(fp_file)

cat("\nDSL and deterministic validator\n")
u<-make_unit();design<-parse_design_dsl(MAIN_CODE);canonical<-canonicalize_design(design,u)
check(length(canonical$contrasts)==1L&&canonical$contrasts[[1]]$arm_counts$numerator==4L,
      "valid exact-mapped main contrast canonicalizes with arm counts")
check(identical(attr(canonical,"canonical_hash"),attr(canonicalize_design(parse_design_dsl(MAIN_CODE),u),"canonical_hash")),
      "canonical replay and contrast identity are deterministic")
fails(parse_design_dsl('geomine_design(factors=list(system("id")),contrasts=list())'),"forbidden call",
      "arbitrary R calls are rejected by the AST whitelist")
fails(parse_design_dsl('x <- geomine_design(factors=list(),contrasts=list())'),"forbidden call|exactly one",
      "assignment is rejected")
bad_map<-sub('raw="drug",level="drug"','raw="not present",level="drug"',MAIN_CODE,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(bad_map),u),"unmapped raw",
      "GSE185819/GSE135408 class: exhaustive maps prevent silent sample loss")
bad_level<-sub('numerator="drug"','numerator="unreachable"',MAIN_CODE,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(bad_level),u),"unreachable",
      "GSE213481/GSE149520 class: unreachable contrast factors are refused")
colliding_levels<-MAIN_CODE
for (replacement in list(c('level="control"','level="arm-"'),
                         c('level="drug"','level="arm+"'),
                         c('reference="control"','reference="arm-"'),
                         c('numerator="drug"','numerator="arm+"'),
                         c('denominator="control"','denominator="arm-"'),
                         c('[drug]','[arm+]'),c('[control]','[arm-]')))
  colliding_levels<-gsub(replacement[[1]],replacement[[2]],colliding_levels,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(colliding_levels),u),"collide after R make.names",
      "GSE176552 class: factor levels that DESeq2 cannot distinguish are refused")
bad_na_samples<-main_samples()
bad_na_samples$characteristics_ch1[1:4]<-paste0("group: NA;\tbatch: ",rep(c("B1","B2"),2))
bad_na<-sub('geomine_map\\(raw="control",level="control"\\)',
            'geomine_map(raw="NA",level="control")',MAIN_CODE)
fails(canonicalize_design(parse_design_dsl(bad_na),make_unit(samples=bad_na_samples)),
      "missing metadata into a biological level",
      "GSE199089 class: a missing baseline cannot be swallowed by a default")
bad_evidence<-sub('value="drug"','value="invented drug"',MAIN_CODE,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(bad_evidence),u),"not verbatim",
      "normalized interpretation requires cited verbatim evidence")
fails(canonicalize_design(parse_design_dsl(sub('field="characteristic.group"',
  'field="Sample characteristics group"',MAIN_CODE,fixed=TRUE)),u),
  "unknown evidence field identifier",
  "display labels cannot masquerade as stable evidence source IDs")
expected_estimand<-"Compare drug-treated cultured cells [drug] against control cultured cells [control]; positive log2FC means higher expression in drug-treated cultured cells."
check(identical(canonical$contrasts[[1]]$annotation$estimand,expected_estimand)&&
      identical(canonical$contrasts[[1]]$annotation$held_fixed,list())&&
      identical(canonical$contrasts[[1]]$annotation$nuisance_adjusters,list("batch")),
      "mechanical annotation fields are derived from the executable contrast")
bad_direction<-sub('evidence=list(',paste0('estimand="',
  'Compare control cultured cells [control] against drug-treated cultured cells [drug]",evidence=list('),
  MAIN_CODE,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(bad_direction),u),"mechanically directed template",
      "a supplied annotation/executable direction mismatch is rejected")
asamp<-main_samples()
asamp$characteristics_ch1<-paste0("group: ",rep(c("control","drug"),each=4),
                                  ";\tbatch: ",rep(c("B1","B2"),each=4))
fails(canonicalize_design(parse_design_dsl(MAIN_CODE),make_unit(samples=asamp)),"rank deficient",
      "GSE173667 class: aliased technical confounding is refused")

cat("\ncardinality ceilings refuse a pathological factor space before the model.matrix build\n")
one_contrast<-'geomine_main_contrast(factor="treatment",numerator="drug",denominator="control",strata=list(),annotation=geomine_annotation(focal_entity="drug",entity_class="compound",action="treatment",numerator_description="drug",denominator_description="control",context=geomine_context(tissue="",cell="",model="",treatment="drug",dose="",time=""),evidence=list()))'
one_factor<-function(nm,role="adjuster",ft="batch")sprintf('geomine_factor(name="%s",source_kind="characteristic",source_field="group",map=list(geomine_map(raw="control",level="control"),geomine_map(raw="drug",level="drug")),reference="control",role="%s",factor_type="%s")',nm,role,ft)
# STAGE2_MAX_FACTORS+1 factors, refused before any factor or contrast is validated.
many_factors<-sprintf('geomine_design(factors=list(%s),contrasts=list(%s))',
  paste(vapply(seq_len(STAGE2_MAX_FACTORS+1L),function(i)one_factor(paste0("f",i)),character(1)),collapse=","),one_contrast)
fails(canonicalize_design(parse_design_dsl(many_factors),u),"factors \\(cap",
      "an over-wide factor space is refused in O(1), not fitted")
# STAGE2_MAX_CONTRASTS+1 contrasts, refused before the per-contrast model.matrix loop.
many_contrasts<-sprintf('geomine_design(factors=list(%s),contrasts=list(%s))',
  one_factor("treatment","primary","treatment"),paste(rep(one_contrast,STAGE2_MAX_CONTRASTS+1L),collapse=","))
fails(canonicalize_design(parse_design_dsl(many_contrasts),u),"contrasts \\(cap",
      "a runaway contrast list is refused before any model.matrix build")
cat("\n2x2 interaction direction and replication\n")
cell<-expand.grid(treatment=c("control","drug"),genotype=c("WT","mutant"),rep=1:2,
                  stringsAsFactors=FALSE)
is<-data.frame(gsm=paste0("I",1:8),title=paste(cell$treatment,cell$genotype),
 source_name_ch1="cells",organism_ch1="Homo sapiens",
 characteristics_ch1=paste0("group: ",cell$treatment,";\tgenotype: ",cell$genotype),
 molecule_ch1="total RNA",gpl="GPLX",treatment_protocol_ch1="",stringsAsFactors=FALSE)
iu<-make_unit("GSEINT__archs4_rnaseq__human",is)
interaction_question<-"This fully crossed 2x2 experiment tests whether mutant genotype changes the transcriptional response to drug."
iu$study$overall_design<-interaction_question
iu$brief<-paste(iu$brief,interaction_question,sep="\n")
INT_CODE<-'geomine_design(factors=list(
 geomine_factor(name="treatment",source_kind="characteristic",source_field="group",map=list(
  geomine_map(raw="control",level="control"),geomine_map(raw="drug",level="drug")),
  reference="control",role="primary",factor_type="treatment"),
 geomine_factor(name="genotype",source_kind="characteristic",source_field="genotype",map=list(
  geomine_map(raw="WT",level="WT"),geomine_map(raw="mutant",level="mutant")),
  reference="WT",role="primary",factor_type="genotype")),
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
ic<-canonicalize_design(parse_design_dsl(INT_CODE),iu)
check(all(unlist(ic$contrasts[[1]]$arm_counts)==2L),"2x2 stores all four cell counts")
check(ic$contrasts[[1]]$setup_confidence=="high"&&
      ic$contrasts[[1]]$question_confidence=="high",
      "interaction stores high-confidence setup and question declarations")
iu$brief_hash<-stage2_hash(iu$brief)
record_codegen_terminal(con,iu,STAGE2_PROMPT_HASH,"validated",INT_CODE,ic)
check(dbGetQuery(con,"SELECT COUNT(*) n FROM de_contrast WHERE analysis_id=?",
                 params=list(iu$analysis_id))$n==0L,
      "codegen does not materialize duplicated contrast documents")
materialize_execution_plan(con,ic)
stored_interaction<-dbGetQuery(con,"SELECT interaction_setup_confidence,
  interaction_question_confidence,interaction_rationale FROM de_contrast WHERE analysis_id=?",
  params=list(iu$analysis_id))
check(nrow(stored_interaction)==1L&&stored_interaction$interaction_setup_confidence=="high"&&
      stored_interaction$interaction_question_confidence=="high"&&
      nzchar(stored_interaction$interaction_rationale),
      "interaction confidence and rationale are queryable in de_contrast")
low_confidence<-sub('question_confidence="high"','question_confidence="uncertain"',INT_CODE,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(low_confidence),iu),"use regular contrasts otherwise",
      "uncertain interaction question is refused in favor of regular contrasts")
regular_annotation<-function(genotype)geomine_annotation(
  focal_entity="drug",entity_class="compound",action="treatment",
  numerator_description="drug-treated cells",denominator_description="control cells",
  context=geomine_context(tissue="",cell="cells",model="",treatment="drug",dose="",time=""),
  evidence=list(
    geomine_evidence(claims=list("factor_type","focal_entity","entity_class","action",
      "numerator_description","context.treatment"),field="characteristic.group",value="drug"),
    geomine_evidence(claims=list("denominator_description"),field="characteristic.group",value="control"),
    geomine_evidence(claims=list("context.cell"),field="sample.source_name",value="cells")))
regular_design<-geomine_design(factors=parse_design_dsl(INT_CODE)$factors,contrasts=list(
  geomine_main_contrast(factor="treatment",numerator="drug",denominator="control",
    strata=list(geomine_stratum(factor="genotype",level="WT")),
    annotation=regular_annotation("WT")),
  geomine_main_contrast(factor="treatment",numerator="drug",denominator="control",
    strata=list(geomine_stratum(factor="genotype",level="mutant")),
    annotation=regular_annotation("mutant"))))
regular_canonical<-canonicalize_design(regular_design,iu)
check(length(regular_canonical$contrasts)==2L&&
      all(vapply(regular_canonical$contrasts,function(x)x$type=="main",logical(1))),
      "uncertain 2x2 can be represented as regular within-stratum contrasts")
unsupported_question<-sub('"interaction_question","interaction_rationale"','"interaction_rationale"',
                          INT_CODE,fixed=TRUE)
fails(canonicalize_design(parse_design_dsl(unsupported_question),iu),"lack linked verbatim evidence",
      "interaction question requires its own linked verbatim evidence")
cd<-canonical_coldata(ic,iu)
if(requireNamespace("DESeq2",quietly=TRUE)){
  m<-matrix(rep(90:97,20),20,8,byrow=TRUE,
            dimnames=list(paste0("E",1:20),is$gsm))
  dds<-DESeq2::DESeqDataSetFromMatrix(m,cd,design=~treatment*genotype)
  v<-interaction_contrast_vector(dds,ic$contrasts[[1]])
  check(isTRUE(all.equal(v,c(0,0,0,1))),
        "interaction vector is (drug-control under mutant) minus (drug-control under WT)")
  set.seed(9)
  im<-matrix(rnbinom(400*8,mu=100,size=10),400,8,
             dimnames=list(paste0("IE",1:400),is$gsm))
  interaction_cell<-cell$treatment=="drug"&cell$genotype=="mutant"
  im[,interaction_cell]<-im[,interaction_cell]*4L
  # The group is the fit's, not the contrast's marginal arm: this is an interaction
  # over a 2x2, so stage2_filter_group returns the four cells.
  igroup<-stage2_filter_group(cd,ic$contrasts[[1]])
  check(nlevels(igroup)==4L&&min(tabulate(igroup))>=2L,
        "interaction filter group is the 2x2 cell, replicated")
  idds<-stage2_build_dds(im,cd,"~treatment*genotype",igroup)
  ipath<-tempfile(fileext=".csv")
  stage2_run_contrast(idds,ic$contrasts[[1]],
                      setNames(paste0("IG",1:400),rownames(im)),ipath)
  iout<-read.csv(ipath);unlink(ipath)
  check(all(c("shrunken_log2_fold_change","shrunken_lfc_posterior_sd")%in%names(iout))&&
        any(is.finite(iout$shrunken_log2_fold_change)),
        "ashr shrinkage supports numeric interaction contrasts")
}
short<-iu;short$samples<-short$samples[-1,,drop=FALSE];short$attrs<-sample_attrs(short$samples)
short$brief<-paste(short$samples$characteristics_ch1,collapse="\n")
fails(canonicalize_design(parse_design_dsl(INT_CODE),short),"all four cells",
      "2x2 rejects a cell with fewer than two replicates")

cat("\ncodegen attempts, repair, persistence, and resumability\n")
prepare_real<-prepare_analysis_unit
prepare_analysis_unit<-function(...)u
calls<-0L;fake_model<-function(...){calls<<-calls+1L;MAIN_CODE}
r1<-codegen_one(con,NULL,data.frame(analysis_id=u$analysis_id),model_call=fake_model)
check(r1$status=="validated"&&calls==1L,"codegen validates and stores declarative R without execution")
check(dbGetQuery(con,"SELECT COUNT(*) n FROM de_result")$n==0L&&
      dbGetQuery(con,"SELECT COUNT(*) n FROM de_study")$n==0L,
      "codegen creates no DE result or execution study")
check(!dbExistsTable(con,"de_design"),"canonical JSON is not persisted in a de_design table")
check(is.na(dbGetQuery(con,"SELECT response FROM de_codegen_attempt WHERE analysis_id=?",
                       params=list(u$analysis_id))$response[[1]]),
      "successful attempt response is deduplicated after promotion to de_script")
r2<-codegen_one(con,NULL,data.frame(analysis_id=u$analysis_id),model_call=function(...)stop("paid call repeated"))
check(r2$status=="reused","validated codegen is resumable without another model call")
u2<-u;u2$analysis_id<-"GSEFIX__archs4_rnaseq__human";u2$gse<-"GSEFIX"
prepare_analysis_unit<-function(...)u2
repair_calls<-0L;repair_model<-function(...){repair_calls<<-repair_calls+1L;if(repair_calls==1L)bad_map else MAIN_CODE}
rr<-codegen_one(con,NULL,data.frame(analysis_id=u2$analysis_id),model_call=repair_model)
check(rr$status=="validated"&&repair_calls==2L,"one repair call follows declarative validation failure")
check(dbGetQuery(con,"SELECT COUNT(*) n FROM de_codegen_attempt WHERE analysis_id=?",
                 params=list(u2$analysis_id))$n==2L,"both codegen attempts are durable")
repair_attempts<-dbGetQuery(con,"SELECT status,response FROM de_codegen_attempt WHERE analysis_id=?
  ORDER BY started_at",params=list(u2$analysis_id))
check(!is.na(repair_attempts$response[repair_attempts$status=="validation_failed"])&&
      is.na(repair_attempts$response[repair_attempts$status=="validated"]),
      "failed response is retained while repaired success is deduplicated")
validated_before<-dbGetQuery(con,"SELECT script,canonical_hash,status FROM de_script
  WHERE analysis_id=?",params=list(u2$analysis_id))
record_codegen_failure(con,u2,"validation_failed","transient re-run failure")
preserved<-dbGetQuery(con,"SELECT script,canonical_hash,status FROM de_script
  WHERE analysis_id=?",params=list(u2$analysis_id))
check(preserved$status=="validation_failed"&&identical(preserved$script,validated_before$script)&&
      identical(preserved$canonical_hash,validated_before$canonical_hash),
      "a transient failure preserves the prior script but marks it non-current")
record_codegen_failure(con,u2,"request_failed","second transient re-run failure")
preserved_twice<-dbGetQuery(con,"SELECT script,canonical_hash,status FROM de_script
  WHERE analysis_id=?",params=list(u2$analysis_id))
check(preserved_twice$status=="request_failed"&&
      identical(preserved_twice$script,validated_before$script)&&
      identical(preserved_twice$canonical_hash,validated_before$canonical_hash),
      "repeated failures do not erase the retained validated script")
check(!codegen_is_current(con,u2),"a preserved script with a newer failure is retried")
record_codegen_terminal(con,u2,STAGE2_PROMPT_HASH,"validated",MAIN_CODE,
                        canonicalize_design(parse_design_dsl(MAIN_CODE),u2))

cat("\ncontent-filter and retry-cap terminalization\n")
check(is_content_filter_error("Azure OpenAI request failed [HTTP 400]: Invalid prompt: we've limited access to this content for safety reasons.")&&
      is_content_filter_error("boom: limited access to this content for safety reasons")&&
      !is_content_filter_error("Failed to perform HTTP request.\nCaused by error in curl::curl_fetch_memory()")&&
      !is_content_filter_error("Azure OpenAI request failed [HTTP 500]: The server had an error")&&
      !is_content_filter_error(NA_character_),
      "content-filter detector matches the deterministic 400 safety block, not transient failures")
ucf<-u;ucf$analysis_id<-"GSECF__archs4_rnaseq__human";ucf$gse<-"GSECF"
prepare_analysis_unit<-function(...)ucf
cf_calls<-0L
cf_model<-function(...){cf_calls<<-cf_calls+1L
  stop("Azure OpenAI request failed [HTTP 400]: Invalid prompt: we've limited access to this content for safety reasons.")}
rcf<-codegen_one(con,NULL,data.frame(analysis_id=ucf$analysis_id),model_call=cf_model)
check(rcf$status=="content_filtered"&&cf_calls==1L,
      "a dual-use-biology 400 is recorded as terminal content_filtered")
check(codegen_is_current(con,ucf),"content_filtered is terminal and skipped on resume, not re-paid")
ucap<-u;ucap$analysis_id<-"GSECAP__archs4_rnaseq__human";ucap$gse<-"GSECAP"
prepare_analysis_unit<-function(...)ucap
for(i in seq_len(STAGE2_VALFAIL_CAP)){
  cap_a<-record_codegen_attempt_start(con,ucap,STAGE2_PROMPT_HASH)
  record_codegen_attempt_finish(con,cap_a,"validation_failed",response="bad",error="invalid design")
}
cap_calls<-0L
rcap<-codegen_one(con,NULL,data.frame(analysis_id=ucap$analysis_id),
                  model_call=function(...){cap_calls<<-cap_calls+1L;MAIN_CODE})
check(rcap$status=="abstained"&&cap_calls==0L,
      "a unit past the validation-failure retry cap abstains without another paid call")
check(codegen_is_current(con,ucap),"the retry-cap abstention is terminal and not retried")
prepare_analysis_unit<-prepare_real

cat("\nparallel retry accounting\n")
u3<-u;u3$analysis_id<-"GSEFAIL__archs4_rnaseq__human";u3$gse<-"GSEFAIL"
record_codegen_failure(con,u3,"request_failed","synthetic request failure")
report_units<-data.frame(
  analysis_id=c(u$analysis_id,u3$analysis_id),gse=c(u$gse,u3$gse),
  platform=STAGE2_PLATFORM,organism="human",stringsAsFactors=FALSE)
report_outcomes<-data.frame(
  analysis_id=report_units$analysis_id,status=c("reused","request_failed"),
  error=c(NA_character_,"synthetic request failure"),stringsAsFactors=FALSE)
retry<-build_codegen_retry_report(con,report_units,report_outcomes)
check(nrow(retry)==1L&&retry$analysis_id==u3$analysis_id&&
      retry$status=="request_failed",
      "parallel accounting treats reused/terminal units as done and reports request failures")
retry_tsv<-tempfile(fileext=".tsv");retry_txt<-tempfile(fileext=".txt")
written_retry<-write_codegen_retry_report(dbfile,report_units,retry_tsv,retry_txt,
                                          report_outcomes)
check(nrow(written_retry$rows)==1L&&identical(readLines(retry_txt),u3$gse),
      "parallel retry artifacts are atomic and directly runnable as a GSE list")
unlink(c(retry_tsv,retry_txt))

cat("\nexecution accounting and replay\n")
prepare_analysis_unit<-function(...)u
set.seed(7);counts<-matrix(rnbinom(500*8,mu=100,size=10),500,8,
 dimnames=list(paste0("ENSG",1:500),u$samples$gsm));counts[1:10,5:8]<-counts[1:10,5:8]*4L
symbols<-setNames(paste0("GENE",1:500),rownames(counts))
check(execution_matrix_hash(counts,symbols)!=execution_matrix_hash(counts,sub("GENE1","UPDATED",symbols)),
      "execution hash changes when output gene-symbol metadata changes")
loader_calls<-0L;loader<-function(x){loader_calls<<-loader_calls+1L;list(counts=counts,
 symbol=symbols,matrix_hash=execution_matrix_hash(counts,symbols))}
old_results<-STAGE2_RESULTS;STAGE2_RESULTS<-tempfile("stage2-results-");temp_results<-STAGE2_RESULTS
er<-execute_one(con,NULL,u$analysis_id,counts_loader=loader)
check(er$status=="ok","executor emits every planned contrast")
study<-dbGetQuery(con,"SELECT * FROM de_study WHERE analysis_id=?",params=list(u$analysis_id))
res<-dbGetQuery(con,"SELECT * FROM de_result WHERE analysis_id=?",params=list(u$analysis_id))
check(study$n_contrasts_planned==study$n_contrasts_ok&&nrow(res)==1L&&res$status=="ok",
      "planned-versus-emitted accounting is complete")
out<-read.csv(res$result_path)
check(all(c("ensembl_gene","archs4_gene_symbol","base_mean","fold_change",
            "log2_fold_change","standard_error","shrunken_fold_change",
            "shrunken_log2_fold_change","shrunken_lfc_posterior_sd","statistic",
            "p_value","adjusted_p_value")%in%names(out))&&
      isTRUE(all.equal(out$fold_change,2^out$log2_fold_change))&&
      isTRUE(all.equal(out$shrunken_fold_change,2^out$shrunken_log2_fold_change)),
      "result CSV exposes raw and shrunken gene statistics")
check(any(abs(out$shrunken_log2_fold_change)<abs(out$log2_fold_change),na.rm=TRUE),
      "ashr moderates at least one raw log2 fold change")
check(study$execution_src==EXECUTION_SRC&&all(res$execution_src==EXECUTION_SRC),
      "execution rows carry independently versioned statistic provenance")
dbExecute(con,"UPDATE de_study SET execution_src=NULL WHERE analysis_id=?",
          params=list(u$analysis_id))
dbExecute(con,"UPDATE de_result SET execution_src=NULL WHERE analysis_id=?",
          params=list(u$analysis_id))
er_stale<-execute_one(con,NULL,u$analysis_id,counts_loader=loader)
check(!isTRUE(er_stale$reused)&&loader_calls==2L,
      "a stale statistic implementation is recomputed without new codegen")
er2<-execute_one(con,NULL,u$analysis_id,counts_loader=loader)
check(isTRUE(er2$reused)&&loader_calls==3L,"execution rechecks the matrix hash then reuses a complete run")
check(nrow(dbGetQuery(con,"SELECT * FROM de_execution_attempt WHERE analysis_id=?",
                      params=list(u$analysis_id)))==3L,"execution attempts, including replay, are durable")

prepare_analysis_unit<-function(...)u2
real_builder<-stage2_build_dds
stage2_build_dds<-function(...)stop("synthetic fit interruption")
failed_run<-execute_one(con,NULL,u2$analysis_id,counts_loader=loader)
check(failed_run$status=="failed"&&dbGetQuery(con,
  "SELECT status FROM de_result WHERE analysis_id=?",params=list(u2$analysis_id))$status=="failed",
  "a failed execution records an outcome for its planned contrast")
stage2_build_dds<-real_builder
retry_run<-execute_one(con,NULL,u2$analysis_id,counts_loader=loader)
check(retry_run$status=="ok","failed execution resumes from stored code without another LLM call")
check(dbGetQuery(con,"SELECT COUNT(*) n FROM de_codegen_attempt WHERE analysis_id=?",
                 params=list(u2$analysis_id))$n==2L,
      "execution retry does not add a codegen attempt")

# ------------------------------------------------------- low-count gene filter --
# The pre-filter feeds size-factor estimation, the dispersion trend and the number
# of tests entering BH, so a silent change of selector or group is a silent change
# of every downstream statistic.
set.seed(11)
fg<-factor(rep(c("ctl","trt"),each=4))
fm<-matrix(0L,6,8,dimnames=list(paste0("F",1:6),paste0("GSM",1:8)))
fm["F1",]<-rep(500L,8)                       # expressed everywhere
fm["F2",]<-c(300L,300L,300L,300L,0L,0L,0L,0L) # a full arm
fm["F3",]<-c(20L,0L,0L,0L,0L,0L,0L,0L)        # 20 counts in ONE sample
fm["F4",]<-rep(2L,8)                          # 16 spread one-ish per sample
fm["F5",]<-c(1L,0L,0L,0L,0L,0L,0L,0L)         # below every threshold
fm["F6",]<-rep(100L,8)
keep_rs<-stage2_gene_filter(fm,fg,method="rowsums10")
check(identical(unname(keep_rs),unname(rowSums(fm)>=10L))&&keep_rs[["F4"]]&&!keep_rs[["F5"]],
      "rowsums10 reproduces the pre-2026-08 absolute threshold exactly")
keep_fbe<-stage2_gene_filter(fm,fg,method="filterbyexpr")
check(keep_fbe[["F1"]]&&keep_fbe[["F2"]]&&!keep_fbe[["F5"]],
      "filterbyexpr keeps genes concentrated in at least a full arm")
check(keep_rs[["F4"]]&&!keep_fbe[["F4"]],
      "counts merely SPREAD across samples pass rowsums10 but not filterbyexpr")
fails(stage2_gene_filter(fm,NULL,method="filterbyexpr"),"needs a group",
      "filterbyexpr refuses a NULL group rather than silently filtering otherwise")
fails(stage2_gene_filter(fm,factor(rep("only",8)),method="filterbyexpr"),
      "needs a group with >=2 levels","filterbyexpr refuses a single-level group")
fails(stage2_gene_filter(fm,fg,method="rowsums20"),"unknown gene filter",
      "an unrecognised selector is refused, never defaulted")

# The group a fit is filtered under, and the cache key that must track it.
main_c<-list(type="main",factor="treatment")
int_c<-list(type="interaction",factor="treatment",modifier_factor="genotype")
gcd<-data.frame(treatment=factor(rep(c("control","drug"),each=4)),
                genotype=factor(rep(c("WT","mutant"),4)))
check(nlevels(stage2_filter_group(gcd,main_c))==2L,
      "a main contrast is filtered on its own factor")
gi<-stage2_filter_group(gcd,int_c)
check(nlevels(gi)==4L&&min(tabulate(gi))==2L&&
      min(tabulate(stage2_filter_group(gcd,main_c)))==4L,
      "an interaction is filtered on the 2x2 cell, whose smallest arm is half the marginal")
check(stage2_group_key(main_c)!=stage2_group_key(int_c),
      "the cache key separates a main and an interaction contrast on the same factor")
check(stage2_group_key(list(factor="ab",modifier_factor=NULL))!=
      stage2_group_key(list(factor="a",modifier_factor="b")),
      "the cache key delimiter is explicit, so factor/modifier cannot alias")

prepare_analysis_unit<-prepare_real;STAGE2_RESULTS<-old_results
unlink(temp_results,recursive=TRUE);dbDisconnect(con);unlink(dbfile)
cat("\n",passes," Stage-2 checks passed\n",sep="")
