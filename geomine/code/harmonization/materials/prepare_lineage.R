#!/usr/bin/env Rscript

source("harmonization/materials/config.R")

split_organism_names <- function(x) {
  values <- unlist(strsplit(as.character(x %||% ""), "[,;|]", perl = TRUE),
                   use.names = FALSE)
  trimws(values[nzchar(trimws(values))])
}

prepare_material_lineage <- function(
    annotations_path = "results/annotations.csv",
    archive_path = NCBI_TAXONOMY_ZIP,
    output_path = MATERIAL_LINEAGE_TABLE,
    download = TRUE) {
  if (!file.exists(annotations_path))
    stop("missing raw annotation catalogue: ", annotations_path, call. = FALSE)
  if (!file.exists(archive_path)) {
    if (!download) stop("missing frozen NCBI taxonomy archive: ", archive_path, call. = FALSE)
    dir.create(dirname(archive_path), recursive = TRUE, showWarnings = FALSE)
    download.file(NCBI_TAXONOMY_URL, archive_path, mode = "wb", quiet = FALSE)
  }
  actual <- mh_sha256_file(archive_path)
  if (!identical(actual, NCBI_TAXONOMY_SHA256))
    stop("NCBI taxonomy checksum mismatch: expected ", NCBI_TAXONOMY_SHA256,
         ", got ", actual, call. = FALSE)
  header <- names(read.csv(annotations_path, nrows = 0L, check.names = FALSE))
  if (!"organism" %in% header) stop("raw catalogue has no organism column", call. = FALSE)
  classes <- rep("NULL", length(header)); classes[match("organism", header)] <- "character"
  organism <- read.csv(annotations_path, colClasses = classes, stringsAsFactors = FALSE,
                       check.names = FALSE)$organism
  names <- sort(unique(unlist(lapply(organism, split_organism_names), use.names = FALSE)))
  dir.create(MATERIAL_HARMONIZATION_CACHE_DIR, recursive = TRUE, showWarnings = FALSE)
  names_path <- file.path(MATERIAL_HARMONIZATION_CACHE_DIR, "observed_organisms.txt")
  mh_atomic_write_lines(names, names_path)
  manifest_path <- paste0(output_path, ".manifest.json")
  python <- Sys.getenv("MATERIAL_LINEAGE_PYTHON", "python3")
  args <- c("harmonization/materials/build_lineage_table.py",
    "--archive", archive_path, "--names", names_path, "--output", output_path,
    "--manifest", manifest_path, "--release", NCBI_TAXONOMY_RELEASE,
    "--sha256", NCBI_TAXONOMY_SHA256)
  status <- system2(python, args)
  if (!identical(status, 0L)) stop("lineage-table builder failed", call. = FALSE)
  table <- read.delim(output_path, stringsAsFactors = FALSE, check.names = FALSE,
                      colClasses = "character", quote = "")
  parity <- vapply(seq_len(nrow(table)), function(i) {
    raw <- fromJSON(table$raw_names_json[[i]], simplifyVector = TRUE)
    all(mh_normalize(raw) == table$normalized_name[[i]])
  }, logical(1))
  if (!all(parity)) stop("Python/R lineage normalization mismatch", call. = FALSE)
  invisible(fromJSON(manifest_path, simplifyVector = TRUE))
}

if (sys.nframe() == 0L) print(prepare_material_lineage())
