#!/usr/bin/env Rscript

# Adapter for NCBI taxdump nodes.dmp/names.dmp into the common ontology shape.
if (!exists("mh_normalize", inherits = TRUE)) source("harmonization/core/common.R")

parse_ncbi_taxonomy <- function(nodes_path, names_path, bundle_ver) {
  split_dmp <- function(path) strsplit(readLines(path,warn=FALSE), "\\s*\\|\\s*", perl=TRUE)
  nodes <- split_dmp(nodes_path); names <- split_dmp(names_path)
  node_df <- data.frame(taxon=vapply(nodes,`[[`,character(1),1),
    parent=vapply(nodes,`[[`,character(1),2),stringsAsFactors=FALSE)
  name_df <- data.frame(taxon=vapply(names,`[[`,character(1),1),
    name=vapply(names,`[[`,character(1),2),class=vapply(names,`[[`,character(1),4),
    stringsAsFactors=FALSE)
  scientific <- name_df[name_df$class=="scientific name",,drop=FALSE]
  concepts <- data.frame(bundle_ver=bundle_ver,concept_id=paste0("NCBITaxon:",scientific$taxon),
    preferred_label=scientific$name,label_norm=mh_normalize(scientific$name),active=1L,definition="",
    parents_json=vapply(scientific$taxon,function(id)mh_canonical_json(mh_json_array(
      paste0("NCBITaxon:",node_df$parent[match(id,node_df$taxon)]))),character(1)),
    xrefs_json="[]",replaced_by_json="[]",consider_json="[]",taxon_json="[]",
    stringsAsFactors=FALSE)
  keep <- name_df$taxon%in%scientific$taxon & name_df$class%in%c("scientific name","synonym","equivalent name")
  z <- name_df[keep,,drop=FALSE]
  aliases <- data.frame(bundle_ver=bundle_ver,alias_id=seq_len(nrow(z)),
    concept_id=paste0("NCBITaxon:",z$taxon),alias=z$name,alias_norm=mh_normalize(z$name),
    scope=ifelse(z$class=="scientific name","label","exact"),active_concept=1L,
    stringsAsFactors=FALSE)
  list(concepts=concepts,aliases=aliases)
}

