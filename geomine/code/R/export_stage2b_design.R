#!/usr/bin/env Rscript

# Export one validated declarative Stage-2b design on demand. Production codegen
# keeps the DSL in SQLite and creates no per-analysis files.

source("R/stage2b_common.R")

usage <- paste(
  "Usage:",
  "  Rscript R/export_design.R ANALYSIS_ID",
  "  Rscript R/export_design.R ANALYSIS_ID --out path/to/design.R",
  sep="\n")

args <- commandArgs(trailingOnly=TRUE)
if(!length(args) || any(args %in% c("-h","--help"))){cat(usage,"\n");quit(status=0)}
analysis_id <- args[[1]]
out <- if("--out"%in%args) args[match("--out",args)+1L] else NULL
if(!file.exists(STAGE2_DB))stop("Stage-2b store not found: ",STAGE2_DB,call.=FALSE)

con <- dbConnect(SQLite(),STAGE2_DB,flags=SQLITE_RO)
on.exit(dbDisconnect(con),add=TRUE)
row <- dbGetQuery(con,"SELECT status,script FROM de_script WHERE analysis_id=?",
                  params=list(analysis_id))
if(nrow(row)!=1L)stop("analysis_id not found: ",analysis_id,call.=FALSE)
if(row$status[[1]]!="validated" || is.na(row$script[[1]]))
  stop("analysis is not validated: ",analysis_id," (",row$status[[1]],")",call.=FALSE)

script <- row$script[[1]]
if(is.null(out))cat(script,"\n",sep="") else {
  parent <- dirname(out)
  if(!dir.exists(parent))dir.create(parent,recursive=TRUE)
  writeLines(script,out,useBytes=TRUE)
  cat("wrote ",out,"\n",sep="")
}
