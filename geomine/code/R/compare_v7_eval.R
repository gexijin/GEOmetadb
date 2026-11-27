#!/usr/bin/env Rscript

# Compare the same GSEs under label schemas v6 and v7. This is an intentionally
# mechanism-heavy report: prompt judgments can vary between identical runs, while
# retired enum use, JSON shape, and routine assay-input leakage are deterministic.

suppressPackageStartupMessages({ library(DBI); library(RSQLite); library(jsonlite) })

args <- commandArgs(trailingOnly = TRUE)
argv <- function(flag, default) {
  i <- which(args == flag)
  if (length(i) && length(args) > i[1]) args[i[1] + 1] else default
}

V6_DB <- argv("--v6", "data/geomine.sqlite")
V7_DB <- argv("--v7", "data/eval_v7/geomine.sqlite")
MANIFEST <- argv("--manifest", "results/v7_eval_manifest.tsv")
DETAIL <- argv("--detail", "results/v7_eval_comparison.tsv")
SUMMARY <- argv("--summary", "results/v7_eval_summary.md")

read_ann <- function(path) {
  con <- dbConnect(SQLite(), sprintf("file:%s?mode=ro", normalizePath(path)))
  on.exit(dbDisconnect(con), add = TRUE)
  dbGetQuery(con, "SELECT * FROM annotation WHERE status='ok'")
}

parse_array <- function(x) {
  y <- fromJSON(x, simplifyVector = FALSE)
  if (is.null(y) || !length(y)) list() else y
}

object_entries <- function(ann, json_col, version) {
  rows <- list()
  k <- 0L
  for (i in seq_len(nrow(ann))) {
    vals <- parse_array(ann[[json_col]][i])
    if (!length(vals)) next
    for (j in seq_along(vals)) {
      e <- vals[[j]]
      if (!is.list(e)) next
      k <- k + 1L
      rows[[k]] <- data.frame(
        gse = ann$gse[i], version = version, entry_index = j,
        role = as.character(e$role %||% NA),
        type = as.character(e$type %||% NA),
        class = as.character(e$class %||% NA),
        context = as.character(e$context %||% NA),
        term = as.character(e$term %||% NA), stringsAsFactors = FALSE)
    }
  }
  if (!length(rows)) return(data.frame())
  do.call(rbind, rows)
}

`%||%` <- function(a, b) if (is.null(a) || !length(a)) b else a
routine_input <- function(x) {
  grepl("(^|[^a-z])(total rna|genomic dna|cdna|amplified rna|extracted chromatin)([^a-z]|$)",
        tolower(x), perl = TRUE)
}
count_by_gse <- function(entries, predicate) {
  out <- setNames(integer(0), character(0))
  if (!nrow(entries)) return(out)
  z <- entries[predicate, , drop = FALSE]
  if (nrow(z)) out <- table(z$gse)
  out
}
lookup_count <- function(tab, ids) {
  x <- as.integer(tab[ids]); x[is.na(x)] <- 0L; x
}

manifest <- read.delim(MANIFEST, stringsAsFactors = FALSE)
v6 <- read_ann(V6_DB); v7 <- read_ann(V7_DB)
v6 <- v6[v6$gse %in% manifest$gse & v6$schema_ver == "v6", ]
v7 <- v7[v7$gse %in% manifest$gse & v7$schema_ver == "v7", ]
if (nrow(v6) != nrow(manifest) || nrow(v7) != nrow(manifest))
  stop("comparison requires one successful v6 and v7 row per manifest GSE")

m6 <- object_entries(v6, "materials_json", "v6")
m7 <- object_entries(v7, "materials_json", "v7")
c6 <- object_entries(v6, "conditions_json", "v6")
c7 <- object_entries(v7, "conditions_json", "v7")

detail <- merge(manifest,
  v6[, c("gse", "materials_json", "conditions_json", "curation_status")],
  by = "gse", all.x = TRUE)
names(detail)[3:5] <- paste0("v6_", names(detail)[3:5])
detail <- merge(detail,
  v7[, c("gse", "materials_json", "conditions_json", "curation_status")],
  by = "gse", all.x = TRUE)
names(detail)[6:8] <- paste0("v7_", names(detail)[6:8])
detail$v6_material_n <- lookup_count(table(m6$gse), detail$gse)
detail$v7_material_n <- lookup_count(table(m7$gse), detail$gse)
detail$v6_routine_input_n <- lookup_count(
  count_by_gse(m6, routine_input(m6$term)), detail$gse)
detail$v7_routine_input_n <- lookup_count(
  count_by_gse(m7, routine_input(m7$term)), detail$gse)
detail$v6_primary_material_n <- lookup_count(
  count_by_gse(m6, m6$type == "primary_material"), detail$gse)
detail$v7_primary_material_n <- lookup_count(
  count_by_gse(m7, m7$type == "primary_material"), detail$gse)
detail$materials_identical <- detail$v6_materials_json == detail$v7_materials_json

strata <- do.call(rbind, lapply(split(detail, detail$stratum), function(x)
  data.frame(
    stratum = x$stratum[1], n = nrow(x),
    v6_materials = sum(x$v6_material_n), v7_materials = sum(x$v7_material_n),
    v6_routine_inputs = sum(x$v6_routine_input_n),
    v7_routine_inputs = sum(x$v7_routine_input_n),
    v6_primary_material = sum(x$v6_primary_material_n),
    v7_primary_material = sum(x$v7_primary_material_n))))
strata <- strata[order(strata$stratum), ]
strata_lines <- sprintf("| %s | %d | %d | %d | %d | %d | %d | %d |",
  strata$stratum, strata$n, strata$v6_materials, strata$v7_materials,
  strata$v6_routine_inputs, strata$v7_routine_inputs,
  strata$v6_primary_material, strata$v7_primary_material)

dir.create(dirname(DETAIL), recursive = TRUE, showWarnings = FALSE)
write.table(detail, DETAIL, sep = "\t", quote = FALSE, row.names = FALSE,
            na = "")

type_counts <- function(x) sort(table(x$type), decreasing = TRUE)
t6 <- type_counts(m6); t7 <- type_counts(m7)
types <- sort(union(names(t6), names(t7)))
type_n <- function(tab, keys) {
  x <- as.integer(tab[keys]); x[is.na(x)] <- 0L; x
}
type_lines <- sprintf("| %s | %d | %d |", types,
                      type_n(t6, types), type_n(t7, types))

# Same normalized term in the same GSE, but a different condition type.
norm <- function(x) tolower(trimws(iconv(x, to = "ASCII//TRANSLIT")))
c6$key <- paste(c6$gse, norm(c6$term), sep = "\r")
c7$key <- paste(c7$gse, norm(c7$term), sep = "\r")
ct <- merge(c6[, c("key", "gse", "term", "type")],
            c7[, c("key", "term", "type")], by = "key", suffixes = c("_v6", "_v7"))
ct <- ct[ct$type_v6 != ct$type_v7, ]

lines <- c(
  "# Stage-1 label schema v7 evaluation",
  "",
  sprintf("Compared %d stratified GSEs with successful annotations under both v6 and v7.", nrow(manifest)),
  "",
  "## Mechanical outcomes",
  "",
  sprintf("- `primary_material`: %d v6 entries -> %d v7 entries.", sum(m6$type == "primary_material"), sum(m7$type == "primary_material")),
  sprintf("- Routine nucleic-acid-like material terms: %d -> %d.", sum(routine_input(m6$term)), sum(routine_input(m7$term))),
  sprintf("- Biological-material entries: %d -> %d; all %d records retained at least one material.", nrow(m6), nrow(m7), sum(table(m7$gse) > 0)),
  sprintf("- Singleton-capable `topics_json` shape: %d/%d stored as arrays.", sum(startsWith(trimws(v7$topics_json), "[")), nrow(v7)),
  "",
  "The remaining v7 nucleic-acid terms should be inspected: the prompt permits them only when the molecular reference or purified substrate is itself the experimental system.",
  "",
  "## Material type counts",
  "",
  "| type | v6 | v7 |",
  "|---|---:|---:|",
  type_lines,
  "",
  "## Outcomes by selection stratum",
  "",
  "| stratum | n | v6 materials | v7 materials | v6 routine inputs | v7 routine inputs | v6 primary_material | v7 primary_material |",
  "|---|---:|---:|---:|---:|---:|---:|---:|",
  strata_lines,
  "",
  "## Condition-type changes for otherwise identical terms",
  "",
  sprintf("%d matched condition terms changed type. These are judgment-sensitive and require record review rather than interpreting a single-run delta mechanically.", nrow(ct)),
  if (nrow(ct)) "" else NULL,
  if (nrow(ct)) "| GSE | term | v6 | v7 |" else NULL,
  if (nrow(ct)) "|---|---|---|---|" else NULL,
  if (nrow(ct)) sprintf("| %s | %s | %s | %s |", ct$gse, ct$term_v7, ct$type_v6, ct$type_v7) else NULL,
  "",
  sprintf("Detailed record-level comparison: `%s`.", DETAIL)
)
dir.create(dirname(SUMMARY), recursive = TRUE, showWarnings = FALSE)
writeLines(lines, SUMMARY)
cat(paste(lines, collapse = "\n"), "\n")
