#!/usr/bin/env Rscript

# Dependency-light primitives shared by new harmonization profiles.  Disease-v1
# deliberately keeps its own copy; parity/deduplication is a separate project.
suppressPackageStartupMessages({
  library(DBI)
  library(RSQLite)
  library(jsonlite)
  library(digest)
  library(stringi)
  library(filelock)
})

`%||%` <- function(x, y) if (is.null(x) || !length(x)) y else x

mh_sha256_text <- function(x) digest(enc2utf8(paste0(x, collapse = "")),
  algo = "sha256", serialize = FALSE)
mh_sha256_file <- function(path) digest(path, algo = "sha256", file = TRUE,
  serialize = FALSE)

mh_canonicalize <- function(x) {
  if (is.data.frame(x)) x <- lapply(x, identity)
  if (!is.list(x)) return(x)
  if (!is.null(names(x)) && any(nzchar(names(x)))) {
    x <- x[order(names(x))]
    return(lapply(x, mh_canonicalize))
  }
  lapply(x, mh_canonicalize)
}

mh_canonical_json <- function(x) as.character(toJSON(
  mh_canonicalize(x), auto_unbox = TRUE, null = "null", na = "null",
  digits = NA, POSIXt = "ISO8601"))

mh_json_array <- function(x) I(unname(if (is.null(x)) character() else x))

mh_atomic_write_lines <- function(lines, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("material-harmonization-", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  writeLines(enc2utf8(lines), tmp, useBytes = TRUE)
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

mh_atomic_write_csv <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  tmp <- tempfile("material-harmonization-", tmpdir = dirname(path), fileext = ".csv")
  on.exit(unlink(tmp), add = TRUE)
  write.csv(x, tmp, row.names = FALSE, na = "")
  if (!file.rename(tmp, path)) stop("could not replace ", path, call. = FALSE)
  invisible(path)
}

mh_normalize <- function(x) {
  x <- ifelse(is.na(x), "", enc2utf8(as.character(x)))
  greek <- c("α"=" alpha ", "β"=" beta ", "γ"=" gamma ", "δ"=" delta ",
             "ε"=" epsilon ", "κ"=" kappa ", "λ"=" lambda ", "μ"=" mu ",
             "τ"=" tau ", "ω"=" omega ", "Α"=" alpha ", "Β"=" beta ",
             "Γ"=" gamma ", "Δ"=" delta ", "Ε"=" epsilon ", "Κ"=" kappa ",
             "Λ"=" lambda ", "Μ"=" mu ", "Τ"=" tau ", "Ω"=" omega ")
  for (g in names(greek)) x <- gsub(g, greek[[g]], x, fixed = TRUE)
  x <- stri_trans_general(stri_trans_nfkc(x), "Latin-ASCII")
  x <- tolower(x)
  # A trailing +/- is part of many biological entity names (CD4+, Wnt-,
  # dox+). Preserve it at a token boundary before punctuation folding so
  # positive and negative populations cannot silently share a mapping key.
  x <- gsub("([[:alnum:]])\\+(?=$|[^[:alnum:]])", "\\1zzplussignzz ", x, perl = TRUE)
  x <- gsub("([[:alnum:]])-(?=$|[^[:alnum:]])", "\\1zzminussignzz ", x, perl = TRUE)
  x <- gsub("[[:punct:]]+", " ", x, perl = TRUE)
  x <- gsub("zzplussignzz", "+", x, fixed = TRUE)
  x <- gsub("zzminussignzz", "-", x, fixed = TRUE)
  gsub("\\s+", " ", trimws(x), perl = TRUE)
}

mh_token_set <- function(...) {
  z <- mh_normalize(paste(..., collapse = " "))
  unique(strsplit(z, " ", fixed = TRUE)[[1]][nzchar(strsplit(z, " ", fixed = TRUE)[[1]])])
}

mh_jaccard_distance <- function(a, b) {
  u <- union(a, b)
  if (!length(u)) return(0)
  1 - length(intersect(a, b)) / length(u)
}

mh_select_diverse_contexts <- function(contexts, limit = 8L) {
  if (!length(contexts)) return(list())
  by_gse <- split(contexts, vapply(contexts, `[[`, character(1), "gse"))
  # A key can occur more than once in one GSE (for example as both source and
  # assayed). Environment iteration order is not a reproducible tie-breaker;
  # choose the lexicographically smallest canonical context for that GSE.
  contexts <- lapply(sort(names(by_gse)), function(g) {
    values <- by_gse[[g]]
    canonical <- vapply(values, mh_canonical_json, character(1))
    values[[order(canonical, method = "radix")[[1]]]]
  })
  feats <- lapply(contexts, function(z) mh_token_set(
    z$summary %||% "", z$organism %||% "", z$role %||% "",
    paste(z$associated_materials %||% character(), collapse = " "),
    paste(z$conditions %||% character(), collapse = " "),
    paste(z$modalities %||% character(), collapse = " ")))
  info <- lengths(feats)
  first <- order(-info, vapply(contexts, `[[`, character(1), "gse"))[1]
  chosen <- first
  while (length(chosen) < min(as.integer(limit), length(contexts))) {
    left <- setdiff(seq_along(contexts), chosen)
    score <- vapply(left, function(i) min(vapply(chosen, function(j)
      mh_jaccard_distance(feats[[i]], feats[[j]]), numeric(1))), numeric(1))
    pick <- left[order(-score, -info[left],
      vapply(contexts[left], `[[`, character(1), "gse"))[1]]
    chosen <- c(chosen, pick)
  }
  contexts[chosen]
}

mh_now <- function() format(Sys.time(), "%Y-%m-%d %H:%M:%S")
