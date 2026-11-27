#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/ontology.R")

args <- commandArgs(trailingOnly=TRUE)
force <- "--force" %in% args
con <- open_harmonization_store()
on.exit(dbDisconnect(con), add=TRUE)
row <- prepare_mondo(con, force=force)
print(row, row.names=FALSE)

