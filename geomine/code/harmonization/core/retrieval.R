#!/usr/bin/env Rscript

if (!exists("mh_canonical_json", inherits = TRUE)) source("harmonization/core/common.R")

mh_char_ngrams <- function(x) {
  x <- paste0(" ", mh_normalize(x), " ")
  unique(unlist(lapply(3:5, function(n) if (nchar(x) < n) character() else
    substring(x, seq_len(nchar(x) - n + 1L), seq_len(nchar(x) - n + 1L) + n - 1L))))
}

mh_word_ngrams <- function(x) {
  w <- strsplit(mh_normalize(x), " ", fixed = TRUE)[[1]]
  w <- w[nzchar(w)]
  unique(c(w, if (length(w) > 1L) paste(w[-length(w)], w[-1L]) else character()))
}

mh_build_tfidf_index <- function(docs, feature_fun) {
  ids <- sort(names(docs)); feats <- lapply(ids, function(id)
    unique(unlist(lapply(docs[[id]], feature_fun), use.names = FALSE)))
  vocab <- sort(unique(unlist(feats, use.names = FALSE)))
  if (!length(vocab)) return(list(concept_ids = ids, vocabulary = character(),
    matrix = matrix(0, nrow = length(ids), ncol = 0), idf = numeric()))
  m <- matrix(0, nrow = length(ids), ncol = length(vocab),
              dimnames = list(ids, vocab))
  for (i in seq_along(feats)) m[i, match(feats[[i]], vocab)] <- 1
  idf <- log((1 + nrow(m)) / (1 + colSums(m > 0))) + 1
  m <- sweep(m, 2, idf, "*")
  norms <- sqrt(rowSums(m^2)); norms[norms == 0] <- 1
  list(concept_ids = ids, vocabulary = vocab, matrix = m / norms, idf = idf)
}

mh_tfidf_query <- function(index, query, feature_fun, top_n = 100L) {
  f <- feature_fun(query); j <- match(f, index$vocabulary); j <- j[!is.na(j)]
  if (!length(j)) return(data.frame(concept_id = character(), score = numeric(), rank = integer()))
  w <- index$idf[j]; norm <- sqrt(sum(w^2)); if (!is.finite(norm) || norm == 0) norm <- 1
  score <- as.numeric(index$matrix[, j, drop = FALSE] %*% (w / norm))
  take <- head(order(score, decreasing = TRUE, method = "radix"), as.integer(top_n))
  take <- take[score[take] > 0]
  data.frame(concept_id = index$concept_ids[take], score = score[take],
    rank = seq_along(take), stringsAsFactors = FALSE)
}

mh_method_rows <- function(x, method) {
  if (!nrow(x)) return(data.frame())
  x$method <- method
  x[, c("concept_id", "score", "rank", "method")]
}

mh_fuse_candidates <- function(methods, limit = 50L, k = 60) {
  methods <- methods[vapply(methods, nrow, integer(1)) > 0L]
  if (!length(methods)) return(data.frame())
  all <- do.call(rbind, methods); all$rrf <- 1 / (k + all$rank)
  groups <- split(seq_len(nrow(all)), factor(all$concept_id,
    levels = sort(unique(all$concept_id))))
  scores <- vapply(groups, function(i) sum(all$rrf[i]), numeric(1))
  chosen <- head(order(-scores, names(groups)), as.integer(limit))
  method_json <- vapply(chosen, function(g) {
    z <- all[groups[[g]], , drop = FALSE]
    details <- lapply(order(z$method, z$rank), function(i)
      list(method = z$method[[i]], rank = as.integer(z$rank[[i]]), score = z$score[[i]]))
    mh_canonical_json(details)
  }, character(1))
  data.frame(concept_id = names(groups)[chosen], fused_score = unname(scores[chosen]),
    methods_json = method_json, fused_rank = seq_along(chosen), stringsAsFactors = FALSE)
}

mh_read_semantic_hits <- function(path) {
  if (!file.exists(path)) return(list())
  x <- lapply(readLines(path, warn = FALSE, encoding = "UTF-8"), function(line)
    if (nzchar(line)) fromJSON(line, simplifyDataFrame = TRUE) else NULL)
  x <- Filter(Negate(is.null), x)
  keys <- vapply(x, `[[`, character(1), "query_key")
  if (anyDuplicated(keys)) stop("semantic hit file contains duplicate query keys", call. = FALSE)
  setNames(x, keys)
}

mh_semantic_methods <- function(entry) {
  if (is.null(entry) || is.null(entry$hits)) return(list())
  hits <- entry$hits
  if (is.list(hits) && !is.data.frame(hits)) hits <- as.data.frame(hits)
  if (!nrow(hits)) return(list())
  lapply(split(hits, hits$query_index), function(z) {
    z <- z[order(z$rank, z$concept_id), , drop = FALSE]
    z <- z[!duplicated(z$concept_id), , drop = FALSE]
    z$rank <- seq_len(nrow(z)); mh_method_rows(z, paste0("sapbert_q", z$query_index[[1]]))
  })
}

mh_retrieve_one <- function(query, char_index, word_index, semantic = NULL) {
  methods <- list(
    mh_method_rows(mh_tfidf_query(char_index, query, mh_char_ngrams), "char_q1"),
    mh_method_rows(mh_tfidf_query(word_index, query, mh_word_ngrams), "word_q1"))
  mh_fuse_candidates(c(methods, mh_semantic_methods(semantic)), limit = 50L)
}

mh_candidate_hash <- function(x) mh_sha256_text(mh_canonical_json(lapply(seq_len(nrow(x)),
  function(i) list(id = x$concept_id[[i]], rank = x$fused_rank[[i]],
    score = x$fused_score[[i]], methods = fromJSON(x$methods_json[[i]], simplifyVector = FALSE)))))
