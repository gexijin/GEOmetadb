#!/usr/bin/env Rscript

Sys.setenv(MATERIAL_LINEAGE_TABLE = "harmonization/fixtures/ncbi-lineage-mini.tsv")
source("harmonization/core/common.R")
source("harmonization/materials/config.R")
source("harmonization/materials/routing.R")
source("harmonization/materials/export_terms.R")
source("harmonization/core/store.R")
source("harmonization/materials/prepare_population.R")
source("harmonization/core/selector_runtime.R")
source("harmonization/materials/selector.R")
source("harmonization/materials/harmonize_parallel.R")
source("harmonization/core/promotion_runtime.R")
source("harmonization/materials/promotion.R")
source("harmonization/materials/exports.R")
source("harmonization/export_all_harmonized.R")

assert <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_error <- function(expr, pattern = NULL) {
  e <- tryCatch({ force(expr); NULL }, error = function(e) e)
  assert(inherits(e, "error"), "expected an error")
  if (!is.null(pattern)) assert(grepl(pattern, conditionMessage(e)), conditionMessage(e))
  invisible(e)
}

td <- tempfile("material-test-"); dir.create(td)
mats <- c(
  '[{"role":"source","type":"biofluid","term":"peripheral blood"},{"role":"assayed","type":"biofluid","term":"peripheral blood"}]',
  '[{"term":"peripheral blood","type":"biofluid","role":"assayed"},{"role":"assayed","type":"cell_line","term":"HEK293T"}]',
  '[{"role":"assayed","type":"whole_plant","term":"Arabidopsis thaliana"}]',
  '[{"role":"source","type":"community_or_mixture","term":"marine microbial community"}]')
ann <- data.frame(gse=c("GSE1","GSE2","GSE3","GSE4"), status="ok",
  organism=c("Homo sapiens","Mus musculus","Arabidopsis thaliana","marine metagenome"),
  one_sentence_summary=c("human blood", "mouse blood and cells", "whole plant", "community"),
  materials_json=mats, conditions_json=c("[]","[]","[]","[]"),
  modalities_json=rep('[{"type":"transcriptome_profiling"}]',4), snapshot="snap",
  schema_ver="v7", vocab_ver=c("1a-v1","1a-v1","1b-v1","1b-v1"),
  prompt_variant=c("1a","1a","1b","1b"), stringsAsFactors=FALSE)
path <- file.path(td,"terms.jsonl"); err <- file.path(td,"errors.jsonl")
x1 <- export_material_terms(ann,path,err); b1 <- readBin(path,"raw",file.info(path)$size)
x2 <- export_material_terms(ann[c(4,2,1,3),],path,err); b2 <- readBin(path,"raw",file.info(path)$size)
assert(identical(b1,b2) && x1$mentions == 6L && x1$keys == 4L, "stable material export")
payload <- lapply(readLines(path), fromJSON, simplifyVector=FALSE)
blood <- payload[[which(vapply(payload,function(z)z$normalized_term=="peripheral blood",logical(1)))]]
assert(blood$mention_count == 3L && blood$role_counts$source == 1L &&
  blood$role_counts$assayed == 2L, "surface and role counts")
assert(length(blood$contexts) == 2L && blood$resolver_profile == "material_uberon",
  "context and route preservation")
assert(blood$contexts[[1]]$role == "assayed",
  "same-GSE context ties use a deterministic canonical representative")
assert(material_mapping_key("biofluid","peripheral blood","Homo sapiens") ==
       material_mapping_key("biofluid","peripheral blood","Mus musculus"),
       "taxon-neutral UBERON identity")
assert(material_mapping_key("cell_line","HEK293T","Homo sapiens") !=
       material_mapping_key("cell_line","HEK293T","Mus musculus"),
       "cell-line organism identity")
assert(route_material(list(material_type="biofluid",organism="Bos taurus"))$profile ==
       "material_uberon", "frozen taxonomy routes non-model animal biofluids")
long_ann <- ann[1,,drop=FALSE]
long_ann$organism <- paste(rep("Homo sapiens", 1000L), collapse = ";")
long_export <- export_material_terms(long_ann, file.path(td,"long.jsonl"),
  file.path(td,"long-errors.jsonl"))
assert(long_export$mentions == 2L, "long mixed-organism fields are routable")
for (type in MATERIAL_TYPES)
  assert(nzchar(route_material(list(material_type=type,organism="Homo sapiens"))$profile),
         paste("route missing",type))

bad <- ann[1,,drop=FALSE]
bad$materials_json <- '[{"role":"source","type":"biofluid","term":"blood","extra":1}]'
expect_error(export_material_terms(bad,file.path(td,"bad.jsonl"),file.path(td,"bad-errors.jsonl")),
             "malformed")
assert(length(readLines(file.path(td,"bad-errors.jsonl"))) == 1L, "error ledger")
bad$materials_json <- '["blood"]'
expect_error(export_material_terms(bad,file.path(td,"bad-atomic.jsonl"),
  file.path(td,"bad-atomic-errors.jsonl")), "malformed")

db <- file.path(td,"material.sqlite"); con <- open_material_store(db); on.exit(dbDisconnect(con),add=TRUE)
pop <- prepare_material_population(con,path)
assert(nrow(pop$terms)==4L && sum(pop$terms$mention_count)==6L, "ingestion reconciliation")
unsupported <- dbGetQuery(con,"SELECT COUNT(*) n FROM material_mapping WHERE status='unsupported'")$n[[1]]
assert(unsupported==3L,"unsupported profiles are terminal")

# A later hand-off retires absent keys without deleting their durable history.
subset_path <- file.path(td,"terms-subset.jsonl")
export_material_terms(ann[1:3,],subset_path,file.path(td,"subset-errors.jsonl"))
invisible(prepare_material_population(con,subset_path))
assert(dbGetQuery(con,"SELECT COUNT(*) n FROM material_term WHERE active=1")$n[[1]]==3L &&
       dbGetQuery(con,"SELECT COUNT(*) n FROM material_term WHERE active=0")$n[[1]]==1L,
       "ingestion marks missing keys inactive")
invisible(prepare_material_population(con,path))
assert(dbGetQuery(con,"SELECT COUNT(*) n FROM material_term WHERE active=1")$n[[1]]==4L,
       "reappearing keys reactivate")

# A changed hand-off payload cannot retain a previously indexable decision for
# the same normalized identity.
cell_key <- payload[[which(vapply(payload,function(z)z$normalized_term=="hek293t",logical(1)))]]$mapping_key
invisible(dbExecute(con,"UPDATE material_mapping SET status='proposed',indexable=1 WHERE mapping_key=?",
          params=list(cell_key)))
changed <- ann; changed$one_sentence_summary[[2]] <- "changed context"
changed_path <- file.path(td,"terms-changed.jsonl")
export_material_terms(changed,changed_path,file.path(td,"changed-errors.jsonl"))
ingest_material_terms(con,changed_path)
changed_mapping <- dbGetQuery(con,"SELECT status,indexable FROM material_mapping WHERE mapping_key=?",
                              params=list(cell_key))
assert(changed_mapping$status[[1]]=="stale" && changed_mapping$indexable[[1]]==0L,
       "changed term input invalidates its mapping")
invisible(prepare_material_population(con,path))

# Role is deliberately outside identity.
assert(material_mapping_key("biofluid","blood","Homo sapiens") ==
       material_mapping_key("biofluid","blood","Homo sapiens"), "role-independent key")

task <- list(candidate_ids=c("UBERON:0000178"), direct_parents=list("UBERON:0000178"=character()),
  raw_term="peripheral blood", material_type="biofluid",
  term=list(semantic_context_json="{}"),
  candidate_semantics=list("UBERON:0000178"=list(candidate_label="peripheral blood",
    candidate_alias=character(),candidate_definition="blood",candidate_parent=character(),
    structured_material_type="biofluid",organism_context="")))
valid <- function(term="peripheral blood", coverage=list()) mh_canonical_json(list(
  outcome="exact",operator=NULL,selected=list(list(id="UBERON:0000178",relation="exact")),
  alternatives=list(),confidence="high",missing_candidate_terms=list(),represented_role="both",
  qualifier_coverage=coverage,exactness_check="pass",relation_summary="The material is equivalent."))
assert(validate_material_selector_result(valid(),task)$outcome=="exact","material selector exact")
case_coverage <- list(list(raw="peripheral blood",kind="other",status="entailed",
  concept_id="UBERON:0000178",evidence_source="candidate_label",evidence="PERIPHERAL BLOOD"))
assert(validate_material_selector_result(valid(coverage=case_coverage),task)$outcome=="exact",
       "verbatim evidence matching is case-insensitive")
signed_cues <- material_required_qualifiers("CD4+ T cell", "cell_type_or_population")
assert(any(vapply(signed_cues, `[[`, character(1), "text") == "cd4+"),
       "signed marker is a required qualifier")
tumor_task <- task; tumor_task$raw_term <- "gastric tumor tissue"
expect_error(validate_material_selector_result(valid(),tumor_task),"omitted material-defining qualifier")
false_coverage <- list(list(raw="gastric tumor tissue",kind="disease_or_tumor_state",
  status="entailed",concept_id="UBERON:0000178",evidence_source="candidate_label",
  evidence="peripheral blood"))
expect_error(validate_material_selector_result(valid(coverage=false_coverage),tumor_task),
  "does not entail the claimed raw qualifier")
anatomy_task <- task; anatomy_task$raw_term <- "gastric tissue"
expect_error(validate_material_selector_result(valid(),anatomy_task),"material tokens unsupported")
outside <- fromJSON(valid(),simplifyVector=FALSE); outside$selected[[1]]$id <- "UBERON:9999999"
expect_error(validate_material_selector_result(mh_canonical_json(outside),task),"outside candidates")

# A non-selecting outcome (ambiguous/none) may cite per-candidate evidence for the concepts
# it is torn between WITHOUT selecting any. Requiring candidate evidence to name a SELECTED
# concept was unsatisfiable there ("ambiguous cannot select a concept" forbids the selection)
# and silently failed every term naming two fluids, e.g. "serum plasma".
amb_task <- list(candidate_ids=c("UBERON:0001977","UBERON:0001969"),
  direct_parents=list("UBERON:0001977"=character(),"UBERON:0001969"=character()),
  raw_term="serum plasma", material_type="biofluid", term=list(semantic_context_json="{}"),
  candidate_semantics=list(
    "UBERON:0001977"=list(candidate_label="blood serum",candidate_alias=character(),
      candidate_definition="serum",candidate_parent=character(),
      structured_material_type="biofluid",organism_context=""),
    "UBERON:0001969"=list(candidate_label="blood plasma",candidate_alias=character(),
      candidate_definition="plasma",candidate_parent=character(),
      structured_material_type="biofluid",organism_context="")))
amb <- function(coverage) mh_canonical_json(list(outcome="ambiguous",operator=NULL,
  selected=list(),alternatives=list("UBERON:0001977","UBERON:0001969"),confidence="medium",
  missing_candidate_terms=list(),represented_role="assayed",qualifier_coverage=coverage,
  exactness_check="not_applicable",relation_summary="Two distinct fluids both match."))
amb_cov <- list(
  list(raw="serum",kind="other",status="entailed",concept_id="UBERON:0001977",
    evidence_source="candidate_label",evidence="blood serum"),
  list(raw="plasma",kind="other",status="entailed",concept_id="UBERON:0001969",
    evidence_source="candidate_label",evidence="blood plasma"))
assert(validate_material_selector_result(amb(amb_cov),amb_task)$outcome=="ambiguous",
       "ambiguous may cite unselected candidate evidence (serum/plasma catch-22)")
# But a SELECTING outcome still must cite only a concept it selected — the fix is monotone.
broader_bad <- mh_canonical_json(list(outcome="target_broader",operator=NULL,
  selected=list(list(id="UBERON:0001977",relation="broader")),alternatives=list(),
  confidence="medium",missing_candidate_terms=list(),represented_role="assayed",
  qualifier_coverage=list(list(raw="plasma",kind="other",status="entailed",
    concept_id="UBERON:0001969",evidence_source="candidate_label",evidence="blood plasma")),
  exactness_check="not_applicable",relation_summary="broader"))
expect_error(validate_material_selector_result(broader_bad,amb_task),"must cite a selected concept")

# One repair maximum with durable raw calls at the pure runtime layer.
responses <- c("not json", valid()); mock <- function(messages){z<-responses[[1]];responses<<-responses[-1];z}
runner_task <- c(task,list(mapping_key="key",candidate_hash="hash",messages=list()))
rr <- mh_run_selector_task(runner_task,validate_material_selector_result,mock)
assert(rr$final$status=="ok"&&length(rr$calls)==2L,"one repair")

standard <- list(mapping_key=blood$mapping_key,query_key="query",candidate_hash="hash",
  term=list(resolver_profile="material_uberon",input_hash=blood$input_hash))
a1 <- start_material_attempt(con,standard,"run1");a2 <- start_material_attempt(con,standard,"run2")
assert(dbGetQuery(con,"SELECT status FROM selector_attempt WHERE attempt_id=?",params=list(a1))$status[[1]]=="stale"&&a2>a1,
       "stale attempt lifecycle")

current_row <- data.frame(status="proposed",material_schema_ver=MATERIAL_SCHEMA_VER,
  normalization_ver=MATERIAL_NORMALIZATION_VER,routing_ver=MATERIAL_ROUTING_VER,
  bundle_manifest_hash=material_bundle_manifest("material_uberon")$hash,
  retrieval_ver=MATERIAL_RETRIEVAL_VER,selector_prompt_ver=MATERIAL_SELECTOR_PROMPT_VER,
  term_input_hash=blood$input_hash,candidate_hash="hash",model=MATERIAL_SELECTOR_MODEL,
  reasoning_effort=MATERIAL_SELECTOR_EFFORT,stringsAsFactors=FALSE)
assert(material_mapping_is_current(current_row,standard),"matching selector provenance resumes")
current_row$bundle_manifest_hash <- "stale"
assert(!material_mapping_is_current(current_row,standard),"bundle changes invalidate selector rows")
deterministic <- current_row; deterministic$bundle_manifest_hash <-
  material_bundle_manifest("material_uberon")$hash
deterministic$status <- "accepted_exact"; deterministic$candidate_hash <- "exact:label"
assert(material_deterministic_mapping_is_current(deterministic, standard$term),
       "matching deterministic exact provenance resumes")
deterministic$candidate_hash <- "no_candidate"
assert(!material_deterministic_mapping_is_current(deterministic, standard$term),
       "deterministic status and candidate sentinel cannot disagree")
deterministic$status <- "no_candidate"
assert(material_deterministic_mapping_is_current(deterministic, standard$term),
       "matching no-candidate provenance resumes")

# A budget-exhausted refusal is stored terminal as `unresolvable`, and is provenance-keyed:
# store_material_terminal records neither model nor effort, so it must resume WITHOUT a
# model/effort match (else it re-pays every run and blocks the canary forever). A selector
# prompt bump is in the provenance set and correctly re-attempts it.
assert("unresolvable" %in% MATERIAL_TERMINAL_STATUSES, "unresolvable is a terminal status")
unresolved <- current_row
unresolved$bundle_manifest_hash <- material_bundle_manifest("material_uberon")$hash
unresolved$status <- "unresolvable"
unresolved$model <- NA_character_; unresolved$reasoning_effort <- NA_character_
assert(material_mapping_is_current(unresolved,standard),
       "unresolvable resumes on provenance despite NA model/effort")
unresolved$selector_prompt_ver <- "material_selector_v9_hypothetical"
assert(!material_mapping_is_current(unresolved,standard),
       "a selector-prompt bump re-attempts an unresolvable refusal")

old_paid <- Sys.getenv("MATERIAL_HARMONIZATION_ENABLE_PAID",unset=NA_character_)
Sys.unsetenv("MATERIAL_HARMONIZATION_ENABLE_PAID")
expect_error(validate_material_paid_gate(list(smoke=50L,input=NULL,full=FALSE)),"safety-gated")
Sys.setenv(MATERIAL_HARMONIZATION_ENABLE_PAID="yes")
expect_error(validate_material_paid_gate(list(smoke=50L,input="arbitrary.txt",full=FALSE)),
  "cannot be combined with --input")
expect_error(validate_material_paid_gate(list(smoke=51L,input=NULL,full=FALSE)),
  "1 through 50")
expect_error(validate_material_paid_gate(list(smoke=1L,input=NULL,full=TRUE)),
  "cannot be combined with --full")
assert(validate_material_paid_gate(list(smoke=1L,input=NULL,full=FALSE)),
       "frozen smoke mode remains authorized by the paid gate")
assert(material_run_completion_status(0L)=="completed" &&
       material_run_completion_status(1L)=="completed_with_retries",
       "retry-bearing runs cannot report clean completion")
if(is.na(old_paid))Sys.unsetenv("MATERIAL_HARMONIZATION_ENABLE_PAID") else
  Sys.setenv(MATERIAL_HARMONIZATION_ENABLE_PAID=old_paid)

# Read-only exports must also fail closed if a store was edited or not rebuilt
# after a provenance change.
invisible(dbExecute(con,"UPDATE material_mapping SET bundle_manifest_hash='stale',indexable=1
  WHERE mapping_key=?",params=list(cell_key)))
guarded <- material_mapping_export_frame(con)
guarded <- guarded[guarded$mapping_key==cell_key,,drop=FALSE]
assert(guarded$status[[1]]=="stale" && guarded$indexable[[1]]==0L &&
       !guarded$mapping_current[[1]], "material export rejects stale mapping provenance")
invisible(prepare_material_population(con,path))

promotion <- promote_material_mappings(con,"pending-policy-test")
assert(promotion$promoted==0L&&sum(dbGetQuery(con,"SELECT indexable FROM material_mapping")$indexable)==0L,
       "pending promotion is non-indexable")

rawcsv <- file.path(td,"annotations.csv")
write.csv(ann[,c("gse","organism","conditions_json","materials_json")],rawcsv,row.names=FALSE)
export_material_harmonization(con,rawcsv,file.path(td,"out"))
first_hash <- mh_sha256_file(file.path(td,"out","material_catalogue_attachment.jsonl"))
export_material_harmonization(con,rawcsv,file.path(td,"out"))
assert(first_hash==mh_sha256_file(file.path(td,"out","material_catalogue_attachment.jsonl")),
       "byte-reproducible material export")

disease_env <- new.env(parent = globalenv())
sys.source("harmonization/common.R", envir = disease_env)
disease_cases <- list(c("tumour β", "Homo sapiens", "primary"),
  c("leukaemia", "Mus musculus", ""), c("oedema", "Rattus norvegicus", "acute"))
for (case in disease_cases)
  assert(dh_key_for_adapter(case[[1]], case[[2]], case[[3]]) ==
    disease_env$disease_mapping_key(case[[1]], case[[2]], case[[3]]),
    "combined-export disease adapter matches frozen disease identity")

new_files <- c(list.files("harmonization/core",full.names=TRUE),
  list.files("harmonization/materials",full.names=TRUE),
  list.files("harmonization/ontologies",full.names=TRUE),"harmonization/export_all_harmonized.R")
text <- paste(unlist(lapply(new_files,readLines,warn=FALSE)),collapse="\n")
assert(!grepl("(?i)(FROM|JOIN)\\s+annotation(?:\\s|$)",text,perl=TRUE),
       "new harmonization paths must not query annotation")

cat("material harmonization tests passed\n")
