#!/usr/bin/env Rscript

# make_report.R — summarise the curation + DESeq2 run into human-readable
# artifacts under results/:
#   results/SUMMARY.md        overview: counts, breakdowns, highlights
#   results/annotations.csv   one row per GSE (the searchable catalogue)
#   results/de_summary.csv    one row per contrast (DE outcomes)
#
# Pure reporting: reads the independent Stage-1 and Stage-2 stores, writes files.
# No LLM and no expression-count reads.

suppressPackageStartupMessages({ library(RSQLite); library(jsonlite) })
stage1_db <- Sys.getenv("GEOMINE_STORE_DB", "data/geomine.sqlite")
stage2_db <- Sys.getenv("GEOMINE_STAGE2_DB", "data/geomine_stage2.sqlite")
report_args <- commandArgs(trailingOnly = TRUE)
materials_only <- "--materials-only" %in% report_args
unknown_report_args <- setdiff(report_args, "--materials-only")
if (length(unknown_report_args)) stop("unknown make_report option: ", unknown_report_args[[1]], call. = FALSE)
con <- dbConnect(SQLite(), stage1_db, flags=SQLITE_RO)
ann <- dbGetQuery(con, "SELECT * FROM annotation")
if (materials_only) {
  source("harmonization/materials/export_terms.R")
  material_export <- export_material_terms(ann)
  dbDisconnect(con)
  cat(sprintf("wrote %s (%d material keys / %d mentions)\n",
              material_export$path, material_export$keys, material_export$mentions))
  quit(save = "no", status = 0L)
}
source("R/stage2_common.R")
source("harmonization/export_terms.R")
de_con <- if(file.exists(stage2_db)) dbConnect(SQLite(),stage2_db,flags=SQLITE_RO) else NULL
de_query <- function(sql,params=NULL) if(is.null(de_con)) data.frame() else
  tryCatch(dbGetQuery(de_con,sql,params=params),error=function(e)data.frame())
de_script <- de_query("SELECT * FROM de_script")
de_study <- de_query("SELECT st.* FROM de_study st JOIN de_script s
  ON s.analysis_id=st.analysis_id AND s.status='validated'
  AND s.canonical_hash=st.canonical_hash
  AND s.matrix_fingerprint=st.matrix_fingerprint
  WHERE st.execution_src=?",list(EXECUTION_SRC))
de_res <- de_query("SELECT dr.* FROM de_result dr JOIN de_script s
  ON s.analysis_id=dr.analysis_id AND s.status='validated'
  AND s.canonical_hash=dr.canonical_hash
  AND s.matrix_fingerprint=dr.matrix_fingerprint
  WHERE dr.execution_src=?",list(EXECUTION_SRC))
de_contrast <- de_query("SELECT dc.contrast_id,dc.estimand FROM de_contrast dc
  JOIN de_script s ON s.analysis_id=dc.analysis_id AND s.status='validated'
  AND s.canonical_hash=dc.canonical_hash")

pct <- function(x, n) sprintf("%d (%.0f%%)", x, 100 * x / max(n, 1))
tabmd <- function(tb) {
  tb <- sort(tb, decreasing = TRUE)
  paste0("| ", names(tb), " | ", as.integer(tb), " |", collapse = "\n")
}

L <- character(); add <- function(...) L <<- c(L, ...)
add("# GEOmine — curation + reanalysis run", "",
    paste0("_Generated ", format(Sys.time(), "%Y-%m-%d %H:%M"),
           " · model: ", ann$model[1] %||% "NA", " · GEOmetadb snapshot: ",
           ann$snapshot[1] %||% "NA", "_"), "")

# -- annotation ------------------------------------------------------------
n_ok <- sum(ann$status == "ok")
add("## 1. Curation", "",
    paste0("- Studies curated: **", n_ok, "** of ", nrow(ann), " attempted"),
    paste0("- Failures: ", nrow(ann) - n_ok,
           " (", paste(names(table(ann$status[ann$status != "ok"])), collapse = ", ") %||% "none", ")"),
    "")
ok <- ann[ann$status == "ok", ]
# The label stage no longer reports on analysability or design shape — it does not
# decide either. Whether a study yielded contrasts is a reanalysis outcome, and is
# reported in section 2 from de_script/de_study.
# Modality replaces the old single `assay` label: the schema records what was
# MEASURED, and a multi-modal series has several. These tables count the FIRST
# modality per series (the stored scalar), so a CUT&RUN-plus-RNA-seq study appears
# once, not twice — read them as "what a series leads with", not as modality
# prevalence across GEO.
add("**GEO record type**", "", "| type | n |", "|---|---|",
    tabmd(table(ok$series_type, useNA = "ifany")), "")
add("**Primary data modality**", "", "| modality | n |", "|---|---|",
    tabmd(table(ok$primary_modality, useNA = "ifany")), "")
add("**Resolution**", "", "| resolution | n |", "|---|---|",
    tabmd(table(ok$resolution, useNA = "ifany")), "")
add("**Primary condition type**", "", "| type | n |", "|---|---|",
    tabmd(table(ok$primary_condition_type, useNA = "ifany")), "")
# Curation status is the model's own confidence. A rising 'insufficient_metadata'
# share is a corpus property (thin GEO records), not a prompt regression — check a
# few briefs before treating it as one.
add("**Curation status**", "", "| status | n |", "|---|---|",
    tabmd(table(ok$curation_status, useNA = "ifany")), "")
# Perturbation COUNT, not class: class is per-entry now and a factorial study has
# several, so a single class column would have to pick one arbitrarily.
add("**Perturbations per study**", "", "| n_perturbations | n |", "|---|---|",
    tabmd(table(ok$n_perturbations)), "")

# -- reanalysis ------------------------------------------------------------
add("## 2. DESeq2 reanalysis", "")
# Abstentions are a first-class outcome now: the reanalysis stage refuses studies
# it cannot design a contrast for, so a run with many 'abstained' rows is working
# as intended, not failing.
if (nrow(de_script)) {
  add("**Codegen outcome**", "", "| status | n |", "|---|---|",
      tabmd(table(de_script$status)), "")
  ab <- de_script$error[de_script$status == "abstained" & !is.na(de_script$error)]
  if (length(ab))
    add("**Why studies were declined**", "", "| reason | n |", "|---|---|",
        tabmd(table(ab)), "")
}
if (nrow(de_study)) {
  add(paste0("- Studies attempted: **", nrow(de_study), "**"),
      paste0("- Succeeded: **", pct(sum(de_study$status == "ok"), nrow(de_study)), "**"),
      "", "**Outcome by status**", "", "| status | n |", "|---|---|",
      tabmd(table(de_study$status)), "")
  ok_res <- de_res[de_res$status == "ok", ]
  if (nrow(ok_res)) {
    add(paste0("- Contrasts computed: **", nrow(ok_res), "**"),
        paste0("- Median DEG per contrast (padj<0.05): **", median(ok_res$n_deg, na.rm = TRUE), "**"),
        paste0("- Total significant gene-level calls: **",
               format(sum(ok_res$n_deg, na.rm = TRUE), big.mark = ","), "**"), "")
    top <- ok_res[order(-ok_res$n_deg), ][seq_len(min(10, nrow(ok_res))), ]
    add("**Largest responses (most DEG)**", "",
        "| GSE | contrast | n samples | DEG | up | down |", "|---|---|---|---|---|---|")
    labels <- if ("contrast_id" %in% names(top)) top$contrast_id else top$contrast_label
    if (nrow(de_contrast) && "contrast_id" %in% names(top)) {
      est <- de_contrast$estimand[match(top$contrast_id,de_contrast$contrast_id)]
      labels <- ifelse(is.na(est),labels,est)
    }
    for (i in seq_len(nrow(top)))
      add(sprintf("| %s | %s | %s | %s | %s | %s |", top$gse[i], labels[i],
                  top$n_samples[i], top$n_deg[i], top$n_up[i], top$n_down[i]))
    add("")
  }
} else add("- No DESeq2 results found.", "")

# -- catalogue sample ------------------------------------------------------
add("## 3. Catalogue (sample)", "",
    "First 15 curated studies — the searchable summary layer:", "",
    "| GSE | modality | condition | one-sentence summary |", "|---|---|---|---|")
for (i in seq_len(min(15, nrow(ok)))) {
  s <- gsub("\\|", "/", ok$one_sentence_summary[i] %||% "")
  add(sprintf("| %s | %s | %s | %s |", ok$gse[i],
              ok$primary_modality[i] %||% "", ok$primary_condition[i] %||% "",
              substr(s, 1, 140)))
}
add("", "---", paste0("_Full catalogue: results/annotations.csv · DE outcomes: results/de_summary.csv · per-contrast stats: results/deseq2/<analysis_id>/<contrast_id>.csv_"))

writeLines(L, "results/SUMMARY.md")

# -- CSV exports -----------------------------------------------------------
# The catalogue carries the JSON arrays verbatim rather than flattening them: this
# file IS the search index, and a consumer that needs every condition or material
# must not be limited to the first one the derived scalars happen to name.
acat <- ann[, c("gse","status","prompt_variant","series_type","organism","n_samples",
                "primary_modality","resolution","primary_condition",
                "primary_condition_type","primary_material","n_perturbations",
                "curation_status","topics_json","conditions_json","materials_json",
                "focal_json","perturbations_json","comparisons_json",
                "modalities_json","design_features_json",
                "one_sentence_summary")]
write.csv(acat, "results/annotations.csv", row.names = FALSE)
# Disease harmonization is an additive search-index refinement.  Pass the rows
# into its pure exporter here so no harmonization script ever queries annotation.
disease_export <- export_disease_terms(ann)
if (nrow(de_res)) write.csv(de_res, "results/de_summary.csv", row.names = FALSE)

dbDisconnect(con)
if(!is.null(de_con))dbDisconnect(de_con)
cat(sprintf(
  "wrote results/SUMMARY.md, results/annotations.csv, results/de_summary.csv, %s (%d disease keys)\n",
  disease_export$path, disease_export$keys))
