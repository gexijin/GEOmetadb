#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/materials/exports.R")

if (sys.nframe() == 0L) {
  con <- open_material_store(readonly = TRUE); on.exit(dbDisconnect(con), add = TRUE)
  export_material_harmonization(con)
}

