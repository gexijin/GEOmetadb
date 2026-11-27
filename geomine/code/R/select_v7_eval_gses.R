#!/usr/bin/env Rscript

# Select a deterministic, non-overlapping v6->v7 comparison set from completed
# production annotations. The strata target the semantics changed by label schema
# v7 rather than estimating the marginal distribution of the human sweep.

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })

args <- commandArgs(trailingOnly = TRUE)
argv <- function(flag, default) {
  i <- which(args == flag)
  if (length(i) && length(args) > i[1]) args[i[1] + 1] else default
}

STORE <- argv("--store", "data/geomine.sqlite")
OUT <- argv("--out", "data/v7_eval_gses.txt")
MANIFEST <- argv("--manifest", "results/v7_eval_manifest.tsv")
PER_STRATUM <- as.integer(argv("--per-stratum", "15"))
SEED <- as.integer(argv("--seed", "20260720"))
if (is.na(PER_STRATUM) || PER_STRATUM < 1L) stop("invalid --per-stratum")

con <- dbConnect(SQLite(), sprintf("file:%s?mode=ro", normalizePath(STORE)))
on.exit(dbDisconnect(con), add = TRUE)

base <- "a.status='ok' AND a.schema_ver='v6' AND a.prompt_variant='1a'"
queries <- c(
  routine_nucleic_acid = sprintf("SELECT DISTINCT a.gse FROM annotation a, json_each(a.materials_json) j WHERE %s AND lower(json_extract(j.value,'$.term')) IN ('genomic dna','total rna','cdna','chromatin')", base),
  primary_material = sprintf("SELECT DISTINCT a.gse FROM annotation a, json_each(a.materials_json) j WHERE %s AND json_extract(j.value,'$.type')='primary_material'", base),
  solid_tumor_material = sprintf("SELECT DISTINCT a.gse FROM annotation a, json_each(a.materials_json) j WHERE %s AND (lower(json_extract(j.value,'$.term')) LIKE '%%tumor%%' OR lower(json_extract(j.value,'$.term')) LIKE '%%tumour%%' OR lower(json_extract(j.value,'$.term')) LIKE '%%carcinoma%%')", base),
  blood_derived_cells = sprintf("SELECT DISTINCT a.gse FROM annotation a WHERE %s AND EXISTS (SELECT 1 FROM json_each(a.materials_json) s WHERE json_extract(s.value,'$.role')='source' AND json_extract(s.value,'$.type')='biofluid') AND EXISTS (SELECT 1 FROM json_each(a.materials_json) m WHERE json_extract(m.value,'$.role')='assayed' AND json_extract(m.value,'$.type') IN ('cell_type_or_population','cultured_primary_cells'))", base),
  cell_line = sprintf("SELECT DISTINCT a.gse FROM annotation a, json_each(a.materials_json) j WHERE %s AND json_extract(j.value,'$.type')='cell_line'", base),
  cultured_primary_cells = sprintf("SELECT DISTINCT a.gse FROM annotation a, json_each(a.materials_json) j WHERE %s AND json_extract(j.value,'$.type')='cultured_primary_cells'", base),
  condition_boundary = sprintf("SELECT DISTINCT a.gse FROM annotation a, json_each(a.conditions_json) j WHERE %s AND json_extract(j.value,'$.type') IN ('phenotype','physiological_state','developmental_or_age_state','treatment_response','injury')", base),
  mixed_organism = sprintf("SELECT DISTINCT a.gse FROM annotation a WHERE %s AND instr(a.organism, ',') > 0", base),
  superseries = sprintf("SELECT DISTINCT a.gse FROM annotation a WHERE %s AND a.series_type='superseries'", base),
  general = sprintf("SELECT DISTINCT a.gse FROM annotation a WHERE %s", base)
)

set.seed(SEED)
selected <- character()
manifest <- data.frame(gse = character(), stratum = character(),
                       stringsAsFactors = FALSE)
for (stratum in names(queries)) {
  pool <- sort(dbGetQuery(con, queries[[stratum]])$gse)
  pool <- setdiff(pool, selected)
  take <- min(PER_STRATUM, length(pool))
  if (take) {
    chosen <- sample(pool, take)
    selected <- c(selected, chosen)
    manifest <- rbind(manifest, data.frame(gse = chosen, stratum = stratum))
  }
  message(sprintf("%-24s %3d selected from %d remaining candidates",
                  stratum, take, length(pool)))
}

dir.create(dirname(OUT), recursive = TRUE, showWarnings = FALSE)
dir.create(dirname(MANIFEST), recursive = TRUE, showWarnings = FALSE)
writeLines(sort(selected), OUT)
write.table(manifest[order(manifest$stratum, manifest$gse), ], MANIFEST,
            sep = "\t", quote = FALSE, row.names = FALSE)
message(sprintf("wrote %d unique GSEs to %s", length(selected), OUT))
message(sprintf("wrote manifest to %s", MANIFEST))
