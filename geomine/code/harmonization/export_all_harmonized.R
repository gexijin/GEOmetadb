#!/usr/bin/env Rscript

# Combined catalogue owner. Both harmonization stores are opened read-only; the
# raw catalogue CSV is the row/column authority. Disease-v1 code is not sourced.
source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/materials/exports.R")

dh_normalize_for_adapter <- function(x) {
  x <- ifelse(is.na(x), "", enc2utf8(as.character(x)))
  greek <- c("α"=" alpha ","β"=" beta ","γ"=" gamma ","δ"=" delta ",
    "ε"=" epsilon ","κ"=" kappa ","λ"=" lambda ","μ"=" mu ","τ"=" tau ","ω"=" omega ",
    "Α"=" alpha ","Β"=" beta ","Γ"=" gamma ","Δ"=" delta ","Ε"=" epsilon ",
    "Κ"=" kappa ","Λ"=" lambda ","Μ"=" mu ","Τ"=" tau ","Ω"=" omega ")
  for(g in names(greek))x<-gsub(g,greek[[g]],x,fixed=TRUE)
  x<-stri_trans_nfkc(x);x<-stri_trans_general(x,"Latin-ASCII");x<-tolower(x)
  replacements <- c("tumours"="tumors", "tumour"="tumor", "leukaemias"="leukemias",
    "leukaemia"="leukemia", "lymphomata"="lymphomas", "oesophageal"="esophageal",
    "oesophagus"="esophagus", "paediatric"="pediatric", "foetal"="fetal",
    "haemorrhagic"="hemorrhagic", "haemorrhage"="hemorrhage", "haemoglobin"="hemoglobin",
    "haematologic"="hematologic", "haematological"="hematological",
    "haematopoietic"="hematopoietic", "diarrhoea"="diarrhea", "oedema"="edema",
    "anaemia"="anemia")
  for (from in names(replacements)) x <- gsub(paste0("\\b", from, "\\b"),
    replacements[[from]], x, perl = TRUE)
  x<-gsub("[[:punct:]]+"," ",x,perl=TRUE)
  gsub("\\s+"," ",trimws(x),perl=TRUE)
}

dh_key_for_adapter <- function(term, organism, context = "") {
  identity <- list(source = "conditions", type = "disease", term = dh_normalize_for_adapter(term),
    organism_context = paste(dh_normalize_for_adapter(organism),
                             dh_normalize_for_adapter(context), sep = "|"))
  paste0("dh_", substr(mh_sha256_text(mh_canonical_json(identity)), 1, 24))
}

disease_lookup_readonly <- function(con) {
  x <- dbGetQuery(con, "SELECT t.mapping_key,m.status,m.outcome,m.operator,m.indexable,
      m.assertion_role,m.qualifier_coverage_json,m.exactness_check,m.selected_json
    FROM disease_term t LEFT JOIN disease_mapping m USING(mapping_key)")
  concepts <- dbGetQuery(con, "SELECT concept_id,preferred_label FROM ontology_concept")
  labels <- setNames(concepts$preferred_label, concepts$concept_id)
  x$selected_concepts_json <- vapply(x$selected_json, function(raw) {
    z <- tryCatch(fromJSON(raw, simplifyVector = FALSE), error = function(e) list())
    mh_canonical_json(lapply(z, function(a) list(id = a$id, relation = a$relation,
      label = labels[[a$id]] %||% NA_character_)))
  }, character(1))
  x$strict_group_key <- vapply(seq_len(nrow(x)), function(i) {
    if (is.na(x$indexable[[i]]) || x$indexable[[i]] != 1L) return(NA_character_)
    z <- fromJSON(x$selected_json[[i]], simplifyVector = FALSE)
    ids <- sort(vapply(z, `[[`, character(1), "id"))
    if (length(ids) == 1L) ids else paste(x$operator[[i]], paste(ids, collapse = "+"), sep = ":")
  }, character(1))
  setNames(lapply(seq_len(nrow(x)), function(i) as.list(x[i, , drop = FALSE])), x$mapping_key)
}

disease_provenance_readonly <- function(con) {
  mappings <- dbGetQuery(con, "SELECT DISTINCT disease_schema_ver,ontology_bundle_ver,
      retrieval_ver,selector_prompt_ver FROM disease_mapping
    ORDER BY disease_schema_ver,ontology_bundle_ver,retrieval_ver,selector_prompt_ver")
  releases <- dbGetQuery(con, "SELECT bundle_ver,release_id,sha256 FROM ontology_release
    ORDER BY bundle_ver")
  promotions <- dbGetQuery(con, "SELECT DISTINCT policy_ver FROM mapping_promotion_run
    WHERE status='completed' ORDER BY policy_ver")
  list(mapping_versions = lapply(seq_len(nrow(mappings)), function(i)
      as.list(mappings[i, , drop = FALSE])),
    ontology_releases = lapply(seq_len(nrow(releases)), function(i)
      as.list(releases[i, , drop = FALSE])),
    completed_promotion_policy_versions = unname(as.list(promotions$policy_ver)))
}

disease_annotation_json_readonly <- function(row, lookup) {
  gse <- as.character(row$gse %||% "<unknown GSE>")
  conditions <- tryCatch(fromJSON(row$conditions_json, simplifyVector = FALSE), error = function(e)
    stop(gse, " has invalid conditions_json: ", conditionMessage(e), call. = FALSE))
  if (!is.list(conditions) || (!is.null(names(conditions)) && any(nzchar(names(conditions)))))
    stop(gse, " conditions_json must be an array", call. = FALSE)
  parse <- function(x) if (is.null(x) || length(x) != 1L || is.na(x) || !nzchar(x)) list()
    else tryCatch(fromJSON(x, simplifyVector = FALSE), error = function(e) list())
  out <- list()
  for (z in conditions) {
    if (!is.list(z)) stop(gse, " contains a malformed condition object", call. = FALSE)
    if (!identical(as.character(z$type %||% ""), "disease") || !nzchar(as.character(z$term %||% ""))) next
    key <- dh_key_for_adapter(z$term, row$organism, z$context %||% ""); m <- lookup[[key]]
    out[[length(out) + 1L]] <- list(raw_term = z$term, condition_context = z$context %||% NULL,
      mapping_key = key, status = m$status %||% "unmapped", outcome = m$outcome %||% NULL,
      operator = m$operator %||% NULL, indexable = isTRUE(as.integer(m$indexable %||% 0L) == 1L),
      assertion_role = m$assertion_role %||% NULL,
      qualifier_coverage = parse(m$qualifier_coverage_json),
      exactness_check = m$exactness_check %||% NULL,
      selected = parse(m$selected_concepts_json), strict_group_key = m$strict_group_key %||% NULL)
  }
  mh_canonical_json(out)
}

export_all_harmonized <- function(
  annotations_path = "results/annotations.csv",
  disease_db = Sys.getenv("GEOMINE_HARMONIZATION_DB", "data/geomine_harmonization.sqlite"),
  material_db = MATERIAL_HARMONIZATION_DB,
  output_path = "results/harmonization/annotations_harmonized.csv") {
  if (!file.exists(annotations_path)) stop("missing raw catalogue: ", annotations_path, call. = FALSE)
  raw <- read.csv(annotations_path, stringsAsFactors = FALSE, check.names = FALSE)
  dcon <- dbConnect(SQLite(), disease_db, flags = SQLITE_RO); on.exit(dbDisconnect(dcon), add = TRUE)
  mcon <- open_material_store(material_db, readonly = TRUE); on.exit(dbDisconnect(mcon), add = TRUE)
  dlookup <- disease_lookup_readonly(dcon)
  disease_provenance <- disease_provenance_readonly(dcon)
  mappings <- material_mapping_export_frame(mcon)
  mlookup <- setNames(lapply(seq_len(nrow(mappings)), function(i) as.list(mappings[i, , drop = FALSE])),
                      mappings$mapping_key)
  disease_json <- vapply(seq_len(nrow(raw)), function(i)
    disease_annotation_json_readonly(as.list(raw[i, , drop = FALSE]), dlookup), character(1))
  material_json <- vapply(seq_len(nrow(raw)), function(i)
    material_annotation_json(as.list(raw[i, , drop = FALSE]), mlookup), character(1))
  out <- raw; out$disease_mapping_json <- disease_json; out$material_mapping_json <- material_json
  mh_atomic_write_csv(out, output_path)
  manifest <- list(raw_catalogue_sha256 = mh_sha256_file(annotations_path),
    combined_catalogue_sha256 = mh_sha256_file(output_path),
    disease_store_sha256 = mh_sha256_file(disease_db), material_store_sha256 = mh_sha256_file(material_db),
    material_schema_ver = MATERIAL_SCHEMA_VER, normalization_ver = MATERIAL_NORMALIZATION_VER,
    routing_ver = MATERIAL_ROUTING_VER, retrieval_ver = MATERIAL_RETRIEVAL_VER,
    selector_prompt_ver = MATERIAL_SELECTOR_PROMPT_VER,
    disease_provenance = disease_provenance,
    ncbi_taxonomy_release = NCBI_TAXONOMY_RELEASE,
    ncbi_taxonomy_sha256 = NCBI_TAXONOMY_SHA256,
    lineage_table_sha256 = if (file.exists(MATERIAL_LINEAGE_TABLE))
      mh_sha256_file(MATERIAL_LINEAGE_TABLE) else NULL,
    disease_mapping_rows = length(dlookup), material_mapping_rows = nrow(mappings),
    raw_columns = mh_json_array(names(raw)), appended_columns = mh_json_array(c(
      "disease_mapping_json", "material_mapping_json")))
  mh_atomic_write_lines(mh_canonical_json(manifest),
    file.path(dirname(output_path), "combined_provenance_manifest.json"))
  invisible(manifest)
}

if (sys.nframe() == 0L) export_all_harmonized()
