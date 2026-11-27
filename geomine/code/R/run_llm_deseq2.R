#!/usr/bin/env Rscript

# Compatibility entry point. Stage 2 now performs code generation only; execute
# validated stored designs separately with R/execute_deseq2.R.
source("R/codegen_deseq2.R")

if (sys.nframe()==0L) codegen_main(commandArgs(trailingOnly=TRUE))
