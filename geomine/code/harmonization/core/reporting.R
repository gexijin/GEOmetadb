#!/usr/bin/env Rscript

if(!exists("mh_canonical_json",inherits=TRUE))source("harmonization/core/common.R")

mh_frame_records<-function(x)lapply(seq_len(nrow(x)),function(i)as.list(x[i,,drop=FALSE]))

mh_write_manifest<-function(manifest,path){
  mh_atomic_write_lines(mh_canonical_json(manifest),path)
  invisible(c(manifest,list(manifest_sha256=mh_sha256_file(path))))
}

