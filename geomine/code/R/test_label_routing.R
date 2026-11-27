#!/usr/bin/env Rscript

# Hermetic checks for the exact, exhaustive Stage-1a/1b routing boundary.

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })
source("R/label_routing.R")

assert <- function(ok, label) {
  if (!isTRUE(ok)) stop("FAIL: ", label, call. = FALSE)
  cat("ok -", label, "\n")
}
eq <- function(a, b, label) assert(identical(a, b), label)

eq(label_prompt_variant("Homo sapiens"), "1a", "exact human routes to 1a")
eq(label_prompt_variant("Mus musculus"), "1a", "exact mouse routes to 1a")
eq(label_prompt_variant("Rattus norvegicus"), "1a", "exact rat routes to 1a")
eq(label_prompt_variant("Drosophila melanogaster"), "1b", "other animal routes to 1b")
eq(label_prompt_variant("Arabidopsis thaliana"), "1b", "plant routes to 1b")
eq(label_prompt_variant("Escherichia coli"), "1b", "microbe routes to 1b")
eq(label_prompt_variant("Homo sapiens; Human gammaherpesvirus 4"), "1b",
   "compound organism string does not broaden the frozen exact boundary")
eq(label_prompt_variant(character()), "1b", "sample-less series routes to 1b")

local({
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE gse (gse TEXT)")
  dbExecute(con, "CREATE TABLE gse_gsm (gse TEXT, gsm TEXT)")
  dbExecute(con, "CREATE TABLE gsm (gsm TEXT, organism_ch1 TEXT)")
  dbExecute(con, "INSERT INTO gse VALUES ('GSE1'),('GSE2'),('GSE3'),('GSE4')")
  dbExecute(con, "INSERT INTO gse_gsm VALUES
    ('GSE1','GSM1'),('GSE2','GSM2'),('GSE3','GSM3'),('GSE3','GSM4')")
  dbExecute(con, "INSERT INTO gsm VALUES
    ('GSM1','Homo sapiens'),
    ('GSM2','Homo sapiens; Human gammaherpesvirus 4'),
    ('GSM3','Saccharomyces cerevisiae'),
    ('GSM4','Mus musculus')")

  idx <- build_gse_label_index(con)
  assert(nrow(idx) == 4L && !anyDuplicated(idx$gse),
         "every GSE receives exactly one routing row")
  got <- setNames(idx$prompt_variant, idx$gse)
  eq(unname(got["GSE1"]), "1a", "exact h/m/r sample selects 1a")
  eq(unname(got["GSE2"]), "1b", "compound string remains in 1b")
  eq(unname(got["GSE3"]), "1a", "one exact mouse sample makes the GSE 1a")
  eq(unname(got["GSE4"]), "1b", "sample-less GSE remains in the exhaustive index")
  assert(sum(idx$prompt_variant == "1a") + sum(idx$prompt_variant == "1b") == nrow(idx),
         "1a and 1b partition the complete index")
})

fails <- function(expr, pattern, label) {
  err <- tryCatch({ force(expr); NULL }, error = function(e) conditionMessage(e))
  assert(!is.null(err) && grepl(pattern, err), label)
}

local({
  mk <- function(n1a, n1b) data.frame(
    gse = sprintf("GSE%d", seq_len(n1a + n1b)),
    prompt_variant = c(rep("1a", n1a), rep("1b", n1b)), stringsAsFactors = FALSE)
  assert(length(KNOWN_LABEL_PARTITIONS) >= 2L &&
           all(vapply(KNOWN_LABEL_PARTITIONS, function(p)
             identical(names(p), c("total", "1a", "1b")) && p[["total"]] == p[["1a"]] + p[["1b"]],
             logical(1))),
         "every registered partition is a consistent total/1a/1b triple")
  assert(all(diff(vapply(KNOWN_LABEL_PARTITIONS, `[[`, integer(1), "total")) > 0),
         "registered snapshots grow monotonically (GEOmetadb updates are additive)")
  eq(label_partition_counts(mk(3, 2)), c(total = 5L, "1a" = 3L, "1b" = 2L),
     "label_partition_counts measures the total/1a/1b triple")
})
# The registry is a constant, so exercise the assertion through a scoped copy.
local({
  saved <- KNOWN_LABEL_PARTITIONS
  on.exit(assign("KNOWN_LABEL_PARTITIONS", saved, envir = globalenv()), add = TRUE)
  assign("KNOWN_LABEL_PARTITIONS",
         list("snap-A" = c(total = 5L, "1a" = 3L, "1b" = 2L)), envir = globalenv())
  idx <- data.frame(gse = sprintf("GSE%d", 1:5),
                    prompt_variant = c("1a", "1a", "1a", "1b", "1b"), stringsAsFactors = FALSE)
  eq(unname(assert_label_partition(idx, "snap-A")[["1a"]]), 3L,
     "a registered snapshot whose measured partition matches passes")
  fails(assert_label_partition(idx, "snap-B"), "not registered",
        "an unregistered snapshot is refused with the measured triple")
  fails(assert_label_partition(idx[-1, ], "snap-A"), "unexpected snapshot partition",
        "a registered snapshot with a changed population is refused")
})

eq(label_index_cache_path("data/GEOmetadb/GEOmetadb.sqlite"),
   "data/cache/gse_label_index.rds", "the default snapshot keeps the original cache path")
eq(label_index_cache_path("/x/y/GEOmetadb_update.sqlite"),
   "data/cache/gse_label_index_GEOmetadb_update.rds",
   "another snapshot file gets its own cache so the two do not thrash")

cat("all label-routing tests passed\n")
