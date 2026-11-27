#!/usr/bin/env Rscript

# Parallel limma execution of validated Stage-2b designs. Keep worker counts
# conservative: each worker can hold a full platform probe matrix for one unit.

suppressPackageStartupMessages(library(parallel))
source("R/execute_limma.R")

execute_parallel_main<-function(args=commandArgs(trailingOnly=TRUE)){
  workers<-if(length(args)&&grepl("^[0-9]+$",args[[1]]))as.integer(args[[1]])else 6L
  limit<-if("--limit"%in%args)as.integer(args[match("--limit",args)+1L])else Inf
  con<-dbConnect(SQLite(),STAGE2_DB);init_execution_store(con)
  ids<-dbGetQuery(con,"SELECT s.analysis_id FROM de_script s
    JOIN de_codegen_run r ON r.run_id=s.run_id WHERE s.status='validated'
    AND r.design_src=? AND r.model=? AND r.effort=? AND r.prompt_hash=? AND r.snapshot=?",
    params=list(DESIGN_SRC,STAGE2_MODEL,STAGE2_EFFORT,CURRENT_STAGE2_PROMPT_HASH,
                GEOMETADB_SNAPSHOT))$analysis_id
  dbDisconnect(con);if(length(ids)>limit)ids<-ids[seq_len(limit)]
  msg("=== parallel Stage-3b limma execution: %d units, %d workers ===",length(ids),workers)
  worker<-function(id){
    geo<-open_geometadb();con<-dbConnect(SQLite(),STAGE2_DB);dbExecute(con,"PRAGMA busy_timeout=180000")
    on.exit({dbDisconnect(geo);dbDisconnect(con)},add=TRUE)
    tryCatch({
      x<-execute_one(con,geo,id)
      if(isTRUE(x$reused))"reused" else x$status%||%"unknown"
    },error=function(e)paste0("error: ",conditionMessage(e)))
  }
  res<-mclapply(ids,worker,mc.cores=workers,mc.preschedule=FALSE)
  bad<-vapply(res,function(x)grepl("^error:",x),logical(1))
  if(any(bad))for(i in which(bad))msg("%s: %s",ids[i],res[[i]])
  invisible(res)
}

if(sys.nframe()==0L)execute_parallel_main()
