#!/usr/bin/env Rscript
source("harmonization/common.R");source("harmonization/retrieval.R");source("harmonization/gold.R")
con<-open_harmonization_store(readonly=TRUE);on.exit(dbDisconnect(con),add=TRUE)
print(generate_review_sets(con))

