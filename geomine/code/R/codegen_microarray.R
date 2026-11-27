#!/usr/bin/env Rscript

# Stage 2b: metadata-only microarray design/code generation. The generated
# artifact is constrained declarative R; this process never reads expression
# values, runs limma, or writes differential-expression results.

source("R/chat_azure.R")
# Load the pipeline helpers after the transport wrapper. chat_azure.R retains a
# legacy NULL-only `%||%`; GEO metadata also needs NA to fall back, or codegen and
# execution build different briefs for missing study fields.
source("R/stage2b_common.R")

STAGE2_SYSTEM_PROMPT <- paste0('
You design one Affymetrix microarray differential-expression analysis from a GEO metadata
brief. Return either exactly one declarative R expression or one abstention line.
The expression is DATA, not executable analysis code. It will be parsed through
an AST whitelist and evaluated with only the constructors listed below.

The analysis unit contains one GSE, one explicit Affymetrix GPL platform, and one
organism. Every sample in the brief is present in that platform-specific matrix.
The statistical executor uses limma on a versioned log2 expression matrix. It passes
through uniformly log2/RMA-like values, transforms uniformly raw Affymetrix-like values,
and skips centered, mixed, or unrecognized scales. You decide only the biological design,
never normalization or fitting. Derive the design independently; there is no Stage-1
annotation and you must not assume one.

DESIGN RULES
1. Refuse ambiguity. Abstain if the control, factor assignment, or interpretable
   primary effect is uncertain, confounded, continuous, single-cell, or lacks
   replication. Replication means independently obtained biological units, not
   multiple arrays, aliquots, tissues, time points, or technical replicates from
   the same subject, donor, animal, organoid, culture, or cell line. Use:
   #ABSTAIN: <short reason>
2. EVERY design must declare experimental_unit. Use geomine_independent_gsms()
   only when each listed GSM is an independently obtained biological unit. If
   multiple GSMs come from the same unit, use geomine_unit with an exhaustive
   exact map from a metadata field to stable unit IDs. Study prose can establish
   that repeated samples exist, but the executable map must use exact sample
   metadata. If unit identity cannot be mapped confidently, abstain. Do not also
   create an ordinary factor for the same unit.
3. The validator counts distinct experimental units in each arm. It mechanically
   averages arrays with the same unit and identical factor values, uses a fixed
   unit effect for complete paired designs, and records a repeated-measure block
   when the tested factor is between units. Partial or irregular pairing is
   rejected. You never choose the fitting mode.
4. Before creating a factor, distinguish categorical groups from numeric
   measurements or axes. Never encode subject-specific numeric covariates such
   as exact age, BMI, or tumour purity, or a dense numeric dose/time axis, as a
   many-level categorical factor merely because this DSL supports factors. Age
   recorded per subject remains continuous even when its raw strings include
   units such as years or months; explicitly defined age cohorts may be
   categorical. Four or more scheduled time points require this decision but do
   not automatically imply a continuous model: keep time categorical when the
   stated objective is baseline-versus-time-point comparisons or a potentially
   nonlinear/transient response and each time point is independently replicated.
   Time is continuous when the stated objective is a trend or rate of change on
   a numeric scale with meaningful units. This DSL does not support numeric
   regression, so abstain if a continuous primary predictor or a necessary
   continuous nuisance/confounder is required; never omit it silently or
   disguise it as a factor.
5. Create a categorical factor for every genuinely categorical varying
   biological variable and every categorical nuisance needed in the model. Do
   not create factors for continuous variables refused under rule 4. role is
   "primary" for a tested or stratified biological factor and "adjuster" for a
   pooled/nuisance variable. Adjusters retain all samples; strata subset. Never
   use the same factor both ways.
6. source_kind is one of characteristic, title, source_name,
   treatment_protocol, sample_column. A characteristic source_field is its exact
   key. title/source_name/treatment_protocol use source_field="". sample_column
   may use only organism_ch1, molecule_ch1, or gpl.
7. Every factor or experimental-unit map is exact raw-value-to-level assignment.
   Enumerate EVERY distinct raw
   value in that source, including values from arms that look redundant. Do not
   use regex, substrings, defaults, fall-through, or normalization. A raw "NA"
   may map only to level "NA"; if omitted metadata really denotes control, select
   an exact title/source field that distinguishes it. Never contrast against NA.
8. Split compound raw fields into separate exact-mapped factors. A contrast may
   change one factor only. Every other primary factor must occur exactly once in
   strata. Every adjuster that still varies inside that stratum is automatically
   included in the formula; a constant one is mechanically omitted.
9. Main contrasts support two-group, every non-reference level versus reference,
   pooled adjusted effects, and stratified effects. Each arm must have >=2.
10. REGULAR CONTRASTS ARE THE DEFAULT, including in complex or factorial studies.
   Use geomine_interaction_contrast only when you are HIGHLY CONFIDENT about BOTH:
   (a) the experimental setup is a clean, fully crossed 2x2, and
   (b) the stated biological question asks whether the modifier changes the
   primary effect. A 2x2-looking sample table alone is not enough. Both conclusions
   require verbatim evidence. If either is uncertain, emit ordinary primary-effect
   contrasts within each modifier stratum instead. Never infer an interaction just
   because two factors vary. For a qualified interaction, all four primary x
   modifier cells must have >=2. Its sign is exactly:
   (primary numerator - denominator under modifier numerator) -
   (primary numerator - denominator under modifier denominator).
   Abstain on larger interactions. Other primary factors remain strata.
11. References are explicit controls/baselines. Formula rank, aliasing, reachability,
   exact coverage, replication, and unique contrast identity are checked mechanically.

BIOLOGICAL ANNOTATION RULES
Every contrast needs geomine_annotation. Keep exact executable strings separate
from normalized interpretation. factor_type is declared on the tested factor and
must be one of treatment, genotype, disease_status, time, dose, cell_type, tissue,
biological_state, environmental_exposure, sex, age, donor, subject, batch, other.
entity_class is gene, compound, disease, environmental_exposure, biological_state,
or other. action is knockout, knockdown, overexpression, inhibition, activation,
exposure, treatment, case, recovery, time_change, dose_change, or other.
Context fields tissue/cell/model/treatment/dose/time contain only directly
supported concise strings or "". Do not emit held_fixed, nuisance_adjusters, or
estimand: the validator derives them exactly from the executable contrast.
Evidence must use one of these stable field identifiers:
- study.title, study.summary, study.overall_design for a contiguous verbatim
  excerpt from the corresponding study prose;
- sample.title, sample.source_name, sample.treatment_protocol, sample.organism,
  sample.gpl for an exact whole value from that sample-table column;
- characteristic.KEY for an exact whole value of the backticked characteristic
  KEY shown in the brief (for example characteristic.tissue).
Do not invent display labels such as "Study title" or "Sample characteristics",
and do not cite the generated mechanical relationship or blocking prose.
Each evidence item has claims=list(...) linking that raw
evidence to one or more normalized claims. Every factor_type, focal_entity,
entity_class, action, numerator_description, denominator_description, and every
nonempty context field must be covered. Claim names for context are
context.tissue, context.cell, context.model, context.treatment, context.dose,
and context.time.
For an interaction, evidence must additionally cover interaction_setup,
interaction_question, and interaction_rationale. The question evidence must come
from study prose that explicitly supports an effect-modification question, not
merely from the existence of two sample factors.

ONLY THESE CONSTRUCTORS ARE ALLOWED
geomine_design(factors=list(...), experimental_unit=geomine_independent_gsms(),
  contrasts=list(...), note="...")
geomine_independent_gsms()
geomine_unit(name="subject", source_kind="characteristic|title|source_name|treatment_protocol|sample_column",
  source_field="exact field or empty", map=list(geomine_map(raw="exact raw",level="unit_id"), ...))
geomine_factor(name="...", source_kind="...", source_field="...",
  map=list(geomine_map(raw="exact raw", level="level"), ...),
  reference="level", role="primary|adjuster", factor_type="...")
geomine_main_contrast(factor="...", numerator="...", denominator="...",
  strata=list(geomine_stratum(factor="...", level="..."), ...),
  annotation=geomine_annotation(...))
geomine_interaction_contrast(factor="...", numerator="...", denominator="...",
  modifier_factor="...", modifier_numerator="...", modifier_denominator="...",
  setup_confidence="high", question_confidence="high",
  interaction_rationale="One evidence-grounded sentence.",
  strata=list(...), annotation=geomine_annotation(...))
geomine_annotation(focal_entity="normalized term", entity_class="...", action="...",
  numerator_description="...", denominator_description="...",
  context=geomine_context(tissue="",cell="",model="",treatment="",dose="",time=""),
  evidence=list(geomine_evidence(claims=list("focal_entity","action"),
    field="study.title",value="verbatim text"), ...))

Output only the expression. No assignments, braces, operators, indexing, helper
calls, arbitrary R, limma calls, guards, comments, file writes, or markdown.
')

STAGE2_PROMPT_HASH <- stage2_hash(STAGE2_SYSTEM_PROMPT)
if(STAGE2_PROMPT_HASH!=CURRENT_STAGE2_PROMPT_HASH)
  stop("CURRENT_STAGE2_PROMPT_HASH must be updated with the changed Stage-2 prompt",call.=FALSE)

# Stage 2b uses the model/effort declared in stage2b_common.R.
STAGE2_REQUEST_TIMEOUT <- as.numeric(Sys.getenv("STAGE2B_REQUEST_TIMEOUT", "120"))
if (!is.finite(STAGE2_REQUEST_TIMEOUT) || STAGE2_REQUEST_TIMEOUT < 5)
  stop("STAGE2_REQUEST_TIMEOUT must be at least 5 seconds", call. = FALSE)
STAGE2_UNIT_TIMEOUT <- as.numeric(Sys.getenv("STAGE2B_UNIT_TIMEOUT", "480"))
if (!is.finite(STAGE2_UNIT_TIMEOUT) ||
    (STAGE2_UNIT_TIMEOUT != 0 && STAGE2_UNIT_TIMEOUT < STAGE2_REQUEST_TIMEOUT))
  stop("STAGE2B_UNIT_TIMEOUT must be 0 or at least STAGE2B_REQUEST_TIMEOUT seconds",
       call. = FALSE)
STAGE2_MAX_OUTPUT_TOKENS <- as.integer(Sys.getenv("STAGE2B_MAX_OUTPUT_TOKENS", "8000"))
if (is.na(STAGE2_MAX_OUTPUT_TOKENS) || STAGE2_MAX_OUTPUT_TOKENS < 4000L)
  stop("STAGE2_MAX_OUTPUT_TOKENS must be an integer >= 4000", call. = FALSE)
STAGE2_FIRST_SWEEP <- tolower(Sys.getenv("STAGE2B_FIRST_SWEEP", "false")) %in%
  c("1", "true", "yes", "on")

# Bound the whole request-plus-validation lifecycle, not just the HTTP call. A
# pathological declarative response can otherwise keep R-level validation busy
# indefinitely and prevent parLapplyLB from completing the pass. Zero is an
# explicit debugging escape hatch; production uses the 480-second default.
with_stage2b_unit_timeout <- function(code, timeout = STAGE2_UNIT_TIMEOUT) {
  if (!is.finite(timeout) || timeout < 0)
    stop("Stage-2b unit timeout must be a nonnegative finite number", call. = FALSE)
  if (timeout == 0) return(force(code))
  setTimeLimit(elapsed = timeout, transient = TRUE)
  on.exit(setTimeLimit(), add = TRUE)
  force(code)
}

# Prefix caching needs a small stable key pool: a unique key per analysis would
# defeat sharing, while one hot key bottlenecks at high concurrency. The parallel
# runner sets the worker-scaled default before sourcing this file.
STAGE2_CACHE_SHARDS <- as.integer(Sys.getenv("STAGE2B_CACHE_SHARDS", "12"))
if (is.na(STAGE2_CACHE_SHARDS) || STAGE2_CACHE_SHARDS < 1L)
  stop("STAGE2_CACHE_SHARDS must be a positive integer", call. = FALSE)
STAGE2_CACHE_SHARD_WIDTH <- max(2L, nchar(as.character(STAGE2_CACHE_SHARDS - 1L)))
cache_provenance <- paste(DESIGN_SRC, STAGE2_PROMPT_HASH, STAGE2_MODEL,
                          STAGE2_EFFORT, sep = ":")
STAGE2_CACHE_NAMESPACE <- Sys.getenv(
  "STAGE2B_CACHE_NAMESPACE",
  paste0("geomine-s2b-", substr(stage2_hash(cache_provenance), 1L, 39L)))
if (!nzchar(STAGE2_CACHE_NAMESPACE) ||
    nchar(STAGE2_CACHE_NAMESPACE, type = "bytes") + 1L + STAGE2_CACHE_SHARD_WIDTH > 64L)
  stop("STAGE2_CACHE_NAMESPACE is too long for Azure's 64-byte prompt_cache_key limit",
       call. = FALSE)

stage2_cache_key <- function(x) {
  analysis_id <- if (is.list(x)) as.character(x$analysis_id[[1]]) else as.character(x[[1]])
  shard <- as.integer(digest::digest2int(toupper(analysis_id)) %% STAGE2_CACHE_SHARDS)
  sprintf(paste0("%s-%0", STAGE2_CACHE_SHARD_WIDTH, "d"),
          STAGE2_CACHE_NAMESPACE, shard)
}

warm_stage2_cache <- function(analysis_id) {
  input <- list(
    list(role = "system", content = STAGE2_SYSTEM_PROMPT),
    list(role = "user", content =
      "Prompt-cache warm-up. Reply with exactly: #ABSTAIN: cache warm-up"))
  invisible(chat_azure(
    input, model = STAGE2_MODEL, max_tokens = 64L, raw = TRUE,
    reasoning_effort = STAGE2_EFFORT, timeout = 20, max_tries = 2L,
    prompt_cache_key = stage2_cache_key(analysis_id)))
  TRUE
}

stage2_user_prompt <- function(u, repair = NULL, previous = NULL) {
  base <- paste0("ANALYSIS UNIT\nanalysis_id: ",u$analysis_id,"\norganism: ",u$organism,
                 "\nplatform: ",u$platform,"\n\nSTUDY BRIEF\n",u$brief)
  if (is.null(repair)) return(base)
  paste0(base,"\n\nYOUR PREVIOUS OUTPUT\n",previous,
         "\n\nDECLARATIVE VALIDATION ERROR\n",repair,
         "\n\nReturn one fully corrected expression, or abstain if correction would require guessing.")
}

call_stage2_model <- function(u, repair = NULL, previous = NULL) {
  input <- list(list(role="system",content=STAGE2_SYSTEM_PROMPT),
                list(role="user",content=stage2_user_prompt(u,repair,previous)))
  strip_code_fences(chat_azure(
    input, model = STAGE2_MODEL, max_tokens = STAGE2_MAX_OUTPUT_TOKENS,
    reasoning_effort = STAGE2_EFFORT, timeout = STAGE2_REQUEST_TIMEOUT,
    max_tries = if (STAGE2_FIRST_SWEEP) 1L else AZURE_MAX_TRIES,
    prompt_cache_key = stage2_cache_key(u)))
}

codegen_is_current <- function(con,u) {
  x <- dbGetQuery(con,"SELECT s.status FROM de_script s
    JOIN de_codegen_run r ON r.run_id=s.run_id
    WHERE s.analysis_id=? AND s.status IN ('validated','abstained','superseries_skipped')
    AND r.model=? AND r.effort=? AND r.design_src=? AND r.prompt_hash=?
    AND s.brief_hash=? AND r.snapshot=? AND s.matrix_fingerprint=?",params=list(
      u$analysis_id,STAGE2_MODEL,STAGE2_EFFORT,DESIGN_SRC,STAGE2_PROMPT_HASH,
      u$brief_hash,GEOMETADB_SNAPSHOT,u$matrix_fingerprint))
  nrow(x)>0L
}

record_codegen_failure <- function(con,u,status,error) {
  # The invalid response remains on its attempt row for diagnosis. Only a
  # validated DSL is promoted into de_script.script.
  record_codegen_terminal(con,u,STAGE2_PROMPT_HASH,status,error=error)
}

codegen_one <- function(store_con,geo_con,unit,force=FALSE,model_call=call_stage2_model) {
  u <- prepare_analysis_unit(geo_con,unit)
  if (!force && codegen_is_current(store_con,u)) {
    msg("%s: current codegen verdict reused",u$analysis_id)
    return(invisible(list(status="reused",analysis_id=u$analysis_id)))
  }
  if (is_superseries(u$study)) {
    reason <- "SuperSeries umbrella; reanalyse constituent SubSeries instead"
    record_codegen_terminal(store_con,u,STAGE2_PROMPT_HASH,"superseries_skipped",
                            error=reason)
    msg("%s: SUPERSERIES SKIPPED",u$analysis_id)
    return(invisible(list(status="superseries_skipped",analysis_id=u$analysis_id)))
  }
  first <- record_codegen_attempt_start(store_con,u,STAGE2_PROMPT_HASH)
  response <- tryCatch(model_call(u),error=function(e)e)
  if (inherits(response,"error")) {
    err <- conditionMessage(response)
    record_codegen_attempt_finish(store_con,first,"request_failed",error=err)
    record_codegen_failure(store_con,u,"request_failed",err)
    return(invisible(list(status="request_failed",error=err)))
  }
  if (is_stage2_abstention(response)) {
    reason <- stage2_abstain_reason(response)
    record_codegen_attempt_finish(store_con,first,"abstained",response=response,error=reason)
    record_codegen_terminal(store_con,u,STAGE2_PROMPT_HASH,"abstained",error=reason,
                            clear_attempt_id=first$id)
    return(invisible(list(status="abstained",reason=reason)))
  }
  canonical <- tryCatch(validate_stored_design(response,u),error=function(e)e)
  if (!inherits(canonical,"error")) {
    record_codegen_attempt_finish(store_con,first,"validated",response=response)
    record_codegen_terminal(store_con,u,STAGE2_PROMPT_HASH,"validated",response,canonical,
                            clear_attempt_id=first$id)
    msg("%s: VALIDATED (%d contrasts)",u$analysis_id,length(canonical$contrasts))
    return(invisible(list(status="validated",canonical=canonical)))
  }
  validation_error <- conditionMessage(canonical)
  record_codegen_attempt_finish(store_con,first,"validation_failed",response=response,
                                error=validation_error)
  if (STAGE2_FIRST_SWEEP) {
    record_codegen_failure(store_con,u,"validation_failed",validation_error)
    msg("%s: validation failed; deferred to the repair sweep",u$analysis_id)
    return(invisible(list(status="validation_failed",error=validation_error)))
  }
  msg("%s: validation failed; making the one allowed repair call",u$analysis_id)
  repair <- record_codegen_attempt_start(store_con,u,STAGE2_PROMPT_HASH,repair_of=first$id)
  repaired <- tryCatch(model_call(u,validation_error,response),error=function(e)e)
  if (inherits(repaired,"error")) {
    err <- conditionMessage(repaired)
    record_codegen_attempt_finish(store_con,repair,"request_failed",error=err)
    record_codegen_failure(store_con,u,"request_failed",err)
    return(invisible(list(status="request_failed",error=err)))
  }
  if (is_stage2_abstention(repaired)) {
    reason <- stage2_abstain_reason(repaired)
    record_codegen_attempt_finish(store_con,repair,"abstained",response=repaired,error=reason)
    record_codegen_terminal(store_con,u,STAGE2_PROMPT_HASH,"abstained",error=reason,
                            clear_attempt_id=repair$id)
    return(invisible(list(status="abstained",reason=reason)))
  }
  canonical <- tryCatch(validate_stored_design(repaired,u),error=function(e)e)
  if (inherits(canonical,"error")) {
    err <- conditionMessage(canonical)
    record_codegen_attempt_finish(store_con,repair,"validation_failed",response=repaired,error=err)
    record_codegen_failure(store_con,u,"validation_failed",err)
    msg("%s: VALIDATION FAILED after repair: %s",u$analysis_id,err)
    return(invisible(list(status="validation_failed",error=err)))
  }
  record_codegen_attempt_finish(store_con,repair,"validated",response=repaired)
  record_codegen_terminal(store_con,u,STAGE2_PROMPT_HASH,"validated",repaired,canonical,
                          clear_attempt_id=repair$id)
  msg("%s: VALIDATED after repair (%d contrasts)",u$analysis_id,length(canonical$contrasts))
  invisible(list(status="validated",canonical=canonical))
}

CODEGEN_USAGE <- paste(
  "Usage:",
  "  Rscript R/codegen_microarray.R GSE123 [GSE456 ...]",
  "  Rscript R/codegen_microarray.R --analysis-id GSE123__affymetrix_gpl570__human",
  "  Rscript R/codegen_microarray.R --file gses.txt | --all",
  "  [--limit N] [--force]",sep="\n")

codegen_main <- function(args=commandArgs(trailingOnly=TRUE)) {
  if (!length(args)) { cat(CODEGEN_USAGE,"\n"); return(invisible()) }
  force <- "--force"%in%args
  limit <- if ("--limit"%in%args) as.integer(args[match("--limit",args)+1L]) else Inf
  if (!dir.exists(dirname(STAGE2_DB))) dir.create(dirname(STAGE2_DB),recursive=TRUE)
  run_lock <- acquire_codegen_lock(STAGE2_DB)
  on.exit(filelock::unlock(run_lock), add=TRUE)
  geo <- open_geometadb(); store <- dbConnect(SQLite(),STAGE2_DB)
  on.exit({finish_codegen_run(store);dbDisconnect(geo);dbDisconnect(store)},add=TRUE)
  dbExecute(store,"PRAGMA journal_mode=WAL"); dbExecute(store,"PRAGMA busy_timeout=180000")
  init_codegen_store(store);record_codegen_run(store,STAGE2_PROMPT_HASH,STAGE2_SYSTEM_PROMPT)
  requested_id <- if ("--analysis-id"%in%args) args[match("--analysis-id",args)+1L] else NULL
  gses <- if ("--all"%in%args) NULL else if ("--file"%in%args)
    toupper(trimws(readLines(args[match("--file",args)+1L]))) else if (!is.null(requested_id))
      parse_analysis_id(requested_id)$gse else toupper(args[grepl("^GSE[0-9]+$",toupper(args))])
  units <- enumerate_analysis_units(geo,gses)
  if (!is.null(requested_id)) units <- units[units$analysis_id==requested_id,,drop=FALSE]
  if (nrow(units)>limit) units<-units[seq_len(limit),,drop=FALSE]
  msg("=== Stage 2b codegen: %d analysis unit(s) ===",nrow(units))
  for(i in seq_len(nrow(units))) tryCatch(codegen_one(store,geo,units[i,,drop=FALSE],force),
    error=function(e)msg("%s: ERROR: %s",units$analysis_id[i],conditionMessage(e)))
}

if (sys.nframe()==0L) codegen_main()
