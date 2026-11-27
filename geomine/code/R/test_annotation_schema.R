#!/usr/bin/env Rscript

# Hermetic checks for the Stage-1 label schema and JSON storage helpers. Sourcing
# annotate_gse.R is inert because its main() runs only at top-level execution.

Sys.unsetenv("ANNOT_VARIANT")
suppressPackageStartupMessages(library(jsonlite))
source("R/annotate_gse.R")

assert <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("ok -", label, "\n")
}

assert(identical(LABEL_SCHEMA_VER, "v7"), "label schema is v7")
assert(!"primary_material" %in% ENUMS[["biological_materials.type"]],
       "primary_material is retired")
assert(!grepl("primary_material", SYSTEM_PROMPT, fixed = TRUE),
       "retired material type is absent from the prompt")
assert(grepl("total RNA", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("genomic DNA", SYSTEM_PROMPT, fixed = TRUE) &&
       grepl("assay inputs, NOT materials", SYSTEM_PROMPT, fixed = TRUE),
       "prompt excludes routine nucleic-acid inputs")
assert(grepl("Explicitly cultured cells", SYSTEM_PROMPT, fixed = TRUE),
       "prompt defines cultured-primary routing")
assert(grepl("tissue/biofluid origin for isolated or derived cells", SYSTEM_PROMPT,
             fixed = TRUE) &&
       grepl("that source is REQUIRED", SYSTEM_PROMPT, fixed = TRUE),
       "prompt requires supported source context")
assert(grepl("Never broaden an explicitly supported subtype", SYSTEM_PROMPT,
             fixed = TRUE),
       "prompt preserves supported ontology specificity")
assert(grepl("self-organized three-dimensional organ-bud", SYSTEM_PROMPT,
             fixed = TRUE) &&
       grepl("another cellular compartment", SYSTEM_PROMPT, fixed = TRUE),
       "prompt defines rare material boundaries operationally")

one <- as_jsonarr(list("one value"))
assert(identical(jsonlite::validate(one), TRUE), "singleton JSON is valid")
assert(identical(substr(as.character(one), 1L, 1L), "["),
       "singleton JSON stays an array")
assert(identical(fromJSON(one), "one value"), "singleton array round-trips")
assert(identical(as_jsonarr(list()), "[]"), "empty JSON array stays empty")

minimal <- list(
  one_sentence_summary = "Expression profiling of human monocytes compared treated and untreated cells.",
  biological_topics = list("immune response"),
  conditions = list(),
  biological_materials = list(list(
    role = "assayed", type = "cell_type_or_population", term = "monocyte")),
  focal_entities = list(),
  perturbations = list(),
  comparison_dimensions = list(),
  data_modalities = list(list(
    type = "transcriptome_profiling", method = "RNA-seq", resolution = "bulk")),
  design_features = list(),
  curation_status = list(status = "complete", ambiguous_fields = list()))
assert(isTRUE(tryCatch({ validate(minimal); TRUE }, error = function(e) FALSE)),
       "v7 material validates")

bad <- minimal
bad$biological_materials[[1]]$type <- "primary_material"
assert(inherits(try(validate(bad), silent = TRUE), "try-error"),
       "retired material type is refused")

# ------------------------------------------------- variant firewall (step 1) --

assert(identical(ANNOT_VARIANT, "1a"), "default active variant is 1a")
assert(identical(VOCAB_VER, "v1"), "1a vocab version is v1")
assert(identical(GEOMETADB_SNAPSHOT, geometadb_snapshot()),
       "snapshot provenance comes from GEOmetadb metaInfo")
assert(identical(PROMPT_VARIANT, ANNOT_VARIANT), "prompt_variant tracks active variant")
assert(setequal(names(VARIANT_PROMPTS), names(VARIANT_VOCAB_VER)) &&
       setequal(names(VARIANT_ENUMS), names(VARIANT_VOCAB_VER)),
       "variant registry lists agree on variant names")
assert(identical(SYSTEM_PROMPT, SYSTEM_PROMPT_1A) && identical(ENUMS, ENUMS_1A),
       "active prompt/enums bound to the 1a variant")
assert(identical(ANNOT_COLS[length(ANNOT_COLS)], "vocab_ver"),
       "vocab_ver is the last annotation column (ALTER appends)")

# The two version axes are distinct constants, so a vocabulary bump and a shape bump
# can move independently — the whole point of the split.
assert(exists("LABEL_SCHEMA_VER") && exists("VOCAB_VER") &&
       !identical(LABEL_SCHEMA_VER, VOCAB_VER),
       "shape and vocab versions are separate axes")

# MIGRATION: an existing store labelled under the pre-vocab_ver schema must gain the
# column, backfill its rows to the 1a vocabulary, and keep every 1a row TERMINAL — a
# re-label of 227k rows is exactly the mistake this refactor exists to prevent.
local({
  suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
  tmp <- tempfile(fileext = ".sqlite")
  on.exit(unlink(tmp), add = TRUE)
  con <- dbConnect(SQLite(), tmp)
  on.exit(dbDisconnect(con), add = TRUE)

  # The 30-column annotation table exactly as it existed before vocab_ver.
  dbExecute(con, "
    CREATE TABLE annotation (
      gse TEXT PRIMARY KEY, organism TEXT, n_samples INTEGER, series_type TEXT,
      one_sentence_summary TEXT,
      topics_json TEXT, conditions_json TEXT, materials_json TEXT, focal_json TEXT,
      perturbations_json TEXT, comparisons_json TEXT, modalities_json TEXT,
      design_features_json TEXT,
      curation_status TEXT, curation_ambiguous_json TEXT,
      primary_condition TEXT, primary_condition_type TEXT, primary_material TEXT,
      primary_modality TEXT, resolution TEXT, n_perturbations INTEGER,
      raw_json TEXT, model TEXT, schema_ver TEXT, prompt_variant TEXT,
      snapshot TEXT, brief_hash TEXT, status TEXT, error TEXT, annotated_at TEXT)")
  dbExecute(con, "
    INSERT INTO annotation (gse, model, schema_ver, prompt_variant, snapshot, status)
    VALUES ('GSE1', $m, $sv, '1a', $snap, 'ok')",
    params = list(m = ANNOT_MODEL, sv = LABEL_SCHEMA_VER, snap = GEOMETADB_SNAPSHOT))
  dbExecute(con, "
    CREATE TABLE annotation_attempt (
      attempt_id INTEGER PRIMARY KEY AUTOINCREMENT, gse TEXT NOT NULL,
      run_id TEXT NOT NULL, model TEXT NOT NULL, reasoning_effort TEXT NOT NULL,
      schema_ver TEXT NOT NULL, prompt_variant TEXT NOT NULL, snapshot TEXT NOT NULL,
      worker_pid INTEGER NOT NULL, started_at TEXT NOT NULL, finished_at TEXT,
      status TEXT NOT NULL, elapsed_s REAL, error TEXT)")
  dbExecute(con, "
    CREATE INDEX annotation_attempt_provenance_idx
    ON annotation_attempt(gse, model, reasoning_effort, schema_ver,
                          prompt_variant, snapshot, attempt_id)")

  init_store(con)   # runs the additive migration

  cols <- dbGetQuery(con, "PRAGMA table_info(annotation)")$name
  assert(identical(cols, ANNOT_COLS), "migrated table matches ANNOT_COLS (no drop)")
  vv <- dbGetQuery(con, "SELECT vocab_ver FROM annotation WHERE gse='GSE1'")$vocab_ver
  assert(identical(vv, "v1"), "pre-existing 1a row backfilled to vocab_ver v1")
  assert("GSE1" %in% current_annotation_done(con),
         "backfilled 1a row is still terminal (zero re-label)")
  assert("vocab_ver" %in% dbGetQuery(con, "PRAGMA table_info(annotation_attempt)")$name,
         "attempt ledger also gained vocab_ver")
  idx_cols <- dbGetQuery(con,
    "PRAGMA index_info(annotation_attempt_provenance_idx)")$name
  assert(identical(idx_cols,
                   c("gse", "model", "reasoning_effort", "schema_ver", "vocab_ver",
                     "prompt_variant", "snapshot", "attempt_id")),
         "legacy provenance index is rebuilt with vocab_ver")
})

# LABEL mode must cover the complete gse table, including records with study
# metadata but no joinable samples. Reanalysis still refuses these records.
local({
  suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "
    CREATE TABLE gse (
      gse TEXT, title TEXT, summary TEXT, overall_design TEXT, type TEXT,
      pubmed_id TEXT, submission_date TEXT, last_update_date TEXT,
      contributor TEXT)")
  dbExecute(con, "CREATE TABLE gse_gsm (gse TEXT, gsm TEXT)")
  dbExecute(con, "
    CREATE TABLE gsm (
      gsm TEXT, title TEXT, source_name_ch1 TEXT, organism_ch1 TEXT,
      characteristics_ch1 TEXT, molecule_ch1 TEXT, gpl TEXT,
      treatment_protocol_ch1 TEXT)")
  dbExecute(con, "
    INSERT INTO gse VALUES
      ('GSE9','Study-only record','A technical reference series.',
       'No sample records were imported.','Other',NULL,'2024-01-01',NULL,NULL)")

  b <- brief_for(con, "GSE9", mode = "label")
  assert(nrow(b$samples) == 0L, "label brief accepts a sample-less GSE")
  assert(grepl("Organism: unknown", b$brief, fixed = TRUE) &&
         grepl("no joinable sample records", b$brief, fixed = TRUE),
         "sample-less label brief states its metadata boundary")
  assert(inherits(try(brief_for(con, "GSE9", mode = "reanalyse"), silent = TRUE),
                  "try-error"),
         "reanalysis brief still refuses a sample-less GSE")

  store <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(store), add = TRUE)
  init_store(store)
  assert(identical(annotate_one(con, store, "GSE9"), "routing_fail"),
         "runner refuses a list item assigned to the other prompt variant")
  assert(dbGetQuery(store, "SELECT COUNT(*) n FROM annotation")$n[[1]] == 0L,
         "routing refusal cannot overwrite a materialized annotation")
  assert(identical(dbGetQuery(store,
    "SELECT status FROM annotation_attempt")$status[[1]], "routing_fail"),
    "routing refusal remains visible in the durable attempt ledger")
})

cat("all annotation schema tests passed\n")
