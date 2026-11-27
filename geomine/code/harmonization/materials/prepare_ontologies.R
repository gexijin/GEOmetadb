#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/ontologies/obo_graph.R")
source("harmonization/core/ontology_store.R")

prepare_material_uberon <- function(con, path = UBERON_OBO, download = TRUE, force = FALSE) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  if (!file.exists(path)) {
    if (!download) stop("frozen UBERON file is missing: ", path, call. = FALSE)
    download.file(UBERON_URL, path, mode = "wb", quiet = FALSE)
  }
  actual <- mh_sha256_file(path)
  if (!identical(actual, UBERON_SHA256))
    stop("UBERON checksum mismatch: expected ", UBERON_SHA256, ", got ", actual, call. = FALSE)
  message("parsing frozen UBERON OBO")
  parsed <- parse_obo_graph(path, UBERON_BUNDLE_VER, "^UBERON:[0-9]{7}$")
  prepare_obo_bundle(con, parsed, "material_uberon", UBERON_RELEASE, path, UBERON_URL,
    UBERON_SHA256, UBERON_BUNDLE_VER, UBERON_APPROVED_BIOFLUID_ROOTS, force,
    UBERON_ADAPTER_VER, UBERON_EXCLUDED_BIOFLUID_CONCEPTS)
}

if (sys.nframe() == 0L) {
  con <- open_material_store(); on.exit(dbDisconnect(con), add = TRUE)
  release <- prepare_material_uberon(con)
  print(release)
}
