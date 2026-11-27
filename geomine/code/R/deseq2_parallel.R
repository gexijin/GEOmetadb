#!/usr/bin/env Rscript

# Compatibility entry point: this legacy name now performs codegen only.
# Execute stored validated designs separately with R/execute_parallel.R.
source("R/codegen_parallel.R")
if(sys.nframe()==0L)codegen_parallel_main(commandArgs(trailingOnly=TRUE))
