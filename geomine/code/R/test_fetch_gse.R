#!/usr/bin/env Rscript

# test_fetch_gse.R — acceptance tests for fetch_gse.R
#
# The contract worth testing is not "the script exited 0" but "the brief it
# wrote is usable": the R block embedded in the markdown must run as-is, and the
# colData it builds must line up with the counts matrix. So the test extracts
# that block from the .md and executes it, which is exactly what a reader of the
# brief would do.
#
# Usage: Rscript R/test_fetch_gse.R <dir> <GSE_ID> [expected_n_samples]

args <- commandArgs(trailingOnly = TRUE)
dir <- args[1]
gse <- args[2]
expect_n <- if (length(args) >= 3) as.integer(args[3]) else NA_integer_

fails <- character()
passes <- 0L

check <- function(cond, what) {
  if (isTRUE(cond)) {
    passes <<- passes + 1L
  } else {
    fails <<- c(fails, what)
    cat("  FAIL: ", what, "\n", sep = "")
  }
}

md_path <- file.path(dir, paste0(gse, ".md"))
counts_path <- file.path(dir, paste0(gse, "_counts.csv"))

check(file.exists(md_path), "brief exists")
check(file.exists(counts_path), "counts exist")
if (length(fails)) {
  cat("ABORT: outputs missing\n"); quit(save = "no", status = 1)
}

md <- readLines(md_path, warn = FALSE)

# --- structure -------------------------------------------------------------
for (sec in c("## Study", "## Counts", "## Design factors", "## Blocking / pairing",
              "## QC", "## Samples")) {
  check(any(md == sec), paste("section present:", sec))
}

# No unrendered NA / NULL leaking into prose.
bad <- grep("\\bNA\\b|\\bNULL\\b|character\\(0\\)", md, value = TRUE)
bad <- bad[!grepl("^\\s*#|NA_character_|not stated|Not stated", bad, ignore.case = TRUE)]
check(length(bad) == 0, paste0("no stray NA/NULL in brief (", length(bad), " lines)"))

# Every bullet must be one line: a value with an embedded newline silently
# breaks the list.
study_start <- which(md == "## Study")
study_end <- which(md == "### Summary")
if (length(study_start) && length(study_end)) {
  block <- md[(study_start + 1):(study_end - 1)]
  block <- block[nzchar(block)]
  check(all(grepl("^- ", block)), "study bullets are one line each")
}

# --- the embedded R block runs --------------------------------------------
starts <- grep("^```r$", md)
ends <- grep("^```$", md)
check(length(starts) == 1, "exactly one R block")

if (length(starts) == 1) {
  end <- ends[ends > starts[1]][1]
  code <- md[(starts[1] + 1):(end - 1)]

  # Run it from the output dir, as a reader of the brief would.
  wd <- setwd(dir)
  ok <- tryCatch({
    env <- new.env()
    eval(parse(text = paste(code, collapse = "\n")), envir = env)
    setwd(wd)
    list(ok = TRUE, env = env)
  }, error = function(e) {
    setwd(wd)
    list(ok = FALSE, msg = conditionMessage(e))
  })

  check(isTRUE(ok$ok), paste0("embedded R block runs",
                              if (!isTRUE(ok$ok)) paste0(" — ", ok$msg) else ""))

  if (isTRUE(ok$ok)) {
    counts <- get("counts", ok$env)
    coldata <- get("coldata", ok$env)

    check(is.matrix(counts), "counts loads as a matrix")
    check(is.numeric(counts), "counts are numeric")
    check(nrow(coldata) == ncol(counts), "coldata rows == counts columns")
    check(identical(colnames(counts), coldata$title), "coldata aligned to counts")
    check(!anyDuplicated(rownames(counts)), "gene IDs unique")
    check(all(counts >= 0), "counts non-negative")
    check(all(counts == floor(counts)), "counts are integers (DESeq2-ready)")
    check(!anyNA(counts), "no NA in counts")
    if (!is.na(expect_n)) {
      check(ncol(counts) == expect_n, paste0("sample count == ", expect_n))
    }
    # The brief claims these dims; make sure it is telling the truth.
    dim_line <- grep("^- Dimensions:", md, value = TRUE)
    check(length(dim_line) == 1 &&
            grepl(paste0(nrow(counts), " genes x ", ncol(counts), " samples"), dim_line),
          "stated dimensions match the actual matrix")
  }
}

cat(sprintf("\n%s: %d passed, %d failed\n", gse, passes, length(fails)))
if (length(fails)) quit(save = "no", status = 1)
