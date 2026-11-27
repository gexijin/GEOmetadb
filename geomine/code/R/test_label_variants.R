#!/usr/bin/env Rscript

# Hermetic checks for the unified non-h/m/r Stage-1b prompt and validator.

Sys.setenv(ANNOT_VARIANT = "1b")
suppressPackageStartupMessages(library(jsonlite))
source("R/annotate_gse.R")

assert <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("ok -", label, "\n")
}

assert(identical(PROMPT_VARIANT, "1b"), "active variant is 1b")
assert(identical(VOCAB_VER, "v2"), "1b vocabulary version is v2")
assert(setequal(names(VARIANT_PROMPTS), c("1a", "1b")),
       "registry has exactly the two documented prompt variants")
assert(grepl("NO sample whose organism is exactly", SYSTEM_PROMPT, fixed = TRUE),
       "1b opening states the frozen complement boundary")
assert(grepl("it does not itself measure", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("translation or protein synthesis", SYSTEM_PROMPT, fixed = TRUE),
       "1b summary rule refuses unmeasured downstream endpoints")
assert(grepl("only by experiments elsewhere", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("in the paper", SYSTEM_PROMPT, fixed = TRUE),
       "1b topic rule excludes paper-wide phenotype leakage")
assert(grepl("strict deposited-evidence test", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("not directly assay a pathway", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("histone-mark", SYSTEM_PROMPT, fixed = TRUE),
       "1b topic rule rejects result-derived pathway and phenotype topics")
assert(grepl("several assays from the paper", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("root-exudate imaging", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("represented by deposited samples", SYSTEM_PROMPT, fixed = TRUE),
       "1b topic rule isolates deposited assays from paper-wide experiments")
assert(grepl("technical dimensions and must use `other`", SYSTEM_PROMPT,
             fixed = TRUE) &&
       grepl("never dose", SYSTEM_PROMPT, fixed = TRUE),
       "1b comparison rule reserves dose for biological perturbations")
assert(grepl("No focal_entities entry duplicates a perturbation target", SYSTEM_PROMPT,
             fixed = TRUE),
       "1b final validation blocks focal/perturbation duplication")
assert(grepl("routine invariant culture phase", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("log-versus-stationary", SYSTEM_PROMPT, fixed = TRUE),
       "1b microbe rule excludes incidental shared growth phases")
assert(grepl("Never emit the same normalized", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("No condition term duplicates a perturbation term", SYSTEM_PROMPT,
             fixed = TRUE),
       "1b state/cause rule blocks condition-perturbation duplication")
assert(grepl("Count whitespace-separated summary words", SYSTEM_PROMPT,
             fixed = TRUE) &&
       grepl("hyphenated compound counts as one word", SYSTEM_PROMPT,
             fixed = TRUE) &&
       grepl("identified/revealed/found/demonstrated", SYSTEM_PROMPT, fixed = TRUE),
       "1b final validation enforces summary length and purpose framing")
assert(grepl("empty vectors", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("Controls may remain dimension levels", SYSTEM_PROMPT, fixed = TRUE),
       "1b perturbation rule excludes negative-control constructs")
assert(all(vapply(c("Non-h/m/r animals", "Plants and green algae",
                    "Fungi, bacteria, archaea, and protists",
                    "Synthetic, environmental, mixed, unknown"),
                  grepl, logical(1), x = SYSTEM_PROMPT, fixed = TRUE)),
       "one 1b prompt contains all organism-specific branches")

# All schema paths outside condition context/type and material type remain exactly
# shared with 1a. The prompt's generated output schema and validator drift check
# already ran while sourcing annotate_gse.R.
variant_paths <- c("conditions.type", "conditions.context",
                   "biological_materials.type")
shared_paths <- setdiff(names(ENUMS_1A), variant_paths)
assert(all(vapply(shared_paths,
                  function(p) identical(ENUMS[[p]], ENUMS_1A[[p]]), logical(1))),
       "1b inherits every organism-agnostic enum from 1a")

needed_conditions <- c("disease", "injury", "abiotic_stress", "biotic_stress",
                       "nutrient_status", "growth_or_physiological_state",
                       "stress_response", "life_cycle_state", "host_interaction",
                       "trait")
assert(all(needed_conditions %in% ENUMS[["conditions.type"]]),
       "unified 1b condition enum covers animal, plant, and microbe states")
needed_materials <- c("whole_animal", "whole_plant", "protoplast", "biofilm",
                      "microbial_community", "molecular_system")
assert(all(needed_materials %in% ENUMS[["biological_materials.type"]]),
       "unified 1b material enum covers animal, plant, microbe, and acellular systems")

mk <- function(condition_type, context, material_type, term) list(
  one_sentence_summary = paste(
    "RNA-seq profiled", term,
    "by comparing the stated biological condition against its documented comparator."),
  conditions = list(list(type = condition_type, term = "supported state",
                         context = context)),
  biological_materials = list(list(role = "assayed", type = material_type,
                                   term = term)),
  data_modalities = list(list(type = "transcriptome_profiling", method = "RNA-seq",
                              resolution = "bulk")))

examples <- list(
  mk("injury", "spontaneous_animal", "tissue_or_organ", "zebrafish fin"),
  mk("abiotic_stress", "experimentally_induced", "whole_plant", "Arabidopsis seedling"),
  mk("life_cycle_state", "in_culture", "cell_culture", "Plasmodium culture"),
  mk("biological_state", "unclear", "molecular_system", "synthetic reporter library"))
assert(all(vapply(examples, function(x)
  isTRUE(tryCatch({ validate(x); TRUE }, error = function(e) FALSE)), logical(1))),
  "representative animal, plant, microbe, and catch-all objects validate")

bad <- examples[[2]]
bad$conditions[[1]]$type <- "made_up_state"
assert(inherits(try(validate(bad), silent = TRUE), "try-error"),
       "1b rejects an unknown condition type")

cat("all label-variant tests passed\n")
