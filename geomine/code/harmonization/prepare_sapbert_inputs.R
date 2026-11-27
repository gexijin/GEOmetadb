#!/usr/bin/env Rscript

source("harmonization/common.R")
source("harmonization/export_terms.R")
source("harmonization/ontology.R")
source("harmonization/retrieval.R")
source("harmonization/sapbert_inputs.R")
con<-open_harmonization_store();on.exit(dbDisconnect(con),add=TRUE)
init_harmonization_store(con);ingest_disease_terms(con);prepare_mondo(con)
print(prepare_sapbert_inputs(con))

