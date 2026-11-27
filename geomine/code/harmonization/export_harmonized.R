#!/usr/bin/env Rscript
source("harmonization/common.R");source("harmonization/exports.R")
con<-open_harmonization_store();on.exit(dbDisconnect(con),add=TRUE)
init_harmonization_store(con)
print(export_harmonization(con))
