#!/usr/bin/env Rscript

source("harmonization/materials/config.R")
source("harmonization/core/store.R")
source("harmonization/core/promotion_runtime.R")
source("harmonization/materials/promotion.R")

if (sys.nframe() == 0L) {
  con <- open_material_store(); on.exit(dbDisconnect(con), add = TRUE)
  run_id <- Sys.getenv("GEOMINE_RUN_ID", paste0("material-promotion-", format(Sys.Date(), "%Y%m%d")))
  print(promote_material_mappings(con, run_id))
}

