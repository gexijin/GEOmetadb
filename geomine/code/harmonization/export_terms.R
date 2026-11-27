#!/usr/bin/env Rscript

# Pure Stage-1 hand-off.  This file receives annotation rows from make_report.R;
# it does not open or query the Stage-1 store itself.

if (!exists("DISEASE_SCHEMA_VER", inherits = TRUE))
  source("harmonization/common.R")

parse_array <- function(x) {
  if (is.na(x) || !nzchar(x)) return(list())
  tryCatch(fromJSON(x, simplifyVector = FALSE), error = function(e) list())
}

scalar_chr <- function(x) {
  if (is.null(x) || !length(x) || is.na(x[[1]])) "" else as.character(x[[1]])
}

export_disease_terms <- function(annotation_rows,
                                 path = DISEASE_TERMS_JSONL,
                                 max_contexts = 8L) {
  needed <- c("gse", "status", "organism", "one_sentence_summary",
              "conditions_json", "materials_json", "snapshot", "schema_ver",
              "vocab_ver")
  missing <- setdiff(needed, names(annotation_rows))
  if (length(missing)) stop("annotation export missing: ", paste(missing, collapse=", "),
                            call. = FALSE)
  rows <- annotation_rows[annotation_rows$status == "ok", , drop = FALSE]
  # Most GEO series have no disease condition.  A literal prefilter avoids
  # decoding their condition and material JSON while preserving the pure
  # data-frame-in/data-frame-out boundary.
  has_disease <- grepl('"type":"disease"', rows$conditions_json, fixed = TRUE)
  rows <- rows[!is.na(has_disease) & has_disease, , drop = FALSE]
  mentions <- list()
  n <- 0L
  for (i in seq_len(nrow(rows))) {
    conditions <- parse_array(rows$conditions_json[[i]])
    disease_i <- which(vapply(conditions, function(z)
      identical(scalar_chr(z$type), "disease") && nzchar(scalar_chr(z$term)), logical(1)))
    if (!length(disease_i)) next
    materials <- parse_array(rows$materials_json[[i]])
    material_terms <- unique(vapply(materials, function(z) scalar_chr(z$term), character(1)))
    material_terms <- material_terms[nzchar(material_terms)]
    all_condition_terms <- unique(vapply(conditions, function(z) scalar_chr(z$term), character(1)))
    all_condition_terms <- all_condition_terms[nzchar(all_condition_terms)]
    for (j in disease_i) {
      z <- conditions[[j]]
      term <- scalar_chr(z$term)
      ctx <- scalar_chr(z$context)
      key <- disease_mapping_key(term, rows$organism[[i]], ctx)
      n <- n + 1L
      mentions[[n]] <- list(
        mapping_key = key, term = term,
        normalized_term = normalize_disease_term(term),
        organism_context = paste(rows$organism[[i]] %||% "", ctx, sep = "|"),
        organism_context_norm = normalize_context(rows$organism[[i]], ctx),
        gse = rows$gse[[i]], summary = rows$one_sentence_summary[[i]] %||% "",
        materials = material_terms,
        associated_conditions = setdiff(all_condition_terms, term),
        snapshot = rows$snapshot[[i]] %||% "",
        label_schema = rows$schema_ver[[i]] %||% "",
        vocab_version = rows$vocab_ver[[i]] %||% "")
    }
  }
  if (!length(mentions)) {
    atomic_write_lines(character(), path)
    return(invisible(list(path = path, keys = 0L, mentions = 0L,
                          sha256 = sha256_file(path))))
  }
  groups <- split(mentions, vapply(mentions, `[[`, character(1), "mapping_key"))
  payloads <- lapply(sort(names(groups)), function(key) {
    g <- groups[[key]]
    surfaces <- sort(table(vapply(g, `[[`, character(1), "term")), decreasing = TRUE)
    surface_rows <- lapply(order(-as.integer(surfaces), names(surfaces)), function(k)
      list(term = names(surfaces)[[k]], count = unname(as.integer(surfaces[[k]]))))
    contexts <- lapply(g, function(z) list(
      gse = z$gse, summary = z$summary, materials = json_array(z$materials),
      associated_conditions = json_array(z$associated_conditions)))
    contexts <- select_diverse_contexts(contexts, max_contexts)
    payload <- list(
      mapping_key = key,
      normalized_term = g[[1]]$normalized_term,
      organism_context = g[[1]]$organism_context,
      organism_context_norm = g[[1]]$organism_context_norm,
      surface_forms = surface_rows,
      mention_count = length(g), contexts = contexts,
      snapshots = json_array(sort(unique(vapply(g, `[[`, character(1), "snapshot")))),
      label_schemas = json_array(sort(unique(vapply(g, `[[`, character(1), "label_schema")))),
      vocab_versions = json_array(sort(unique(vapply(g, `[[`, character(1), "vocab_version")))),
      disease_schema_ver = DISEASE_SCHEMA_VER)
    payload$input_hash <- sha256_text(canonical_json(payload))
    payload
  })
  lines <- vapply(payloads, canonical_json, character(1))
  atomic_write_lines(lines, path)
  invisible(list(path = path, keys = length(payloads), mentions = length(mentions),
                 sha256 = sha256_file(path)))
}

ingest_disease_terms <- function(con, path = DISEASE_TERMS_JSONL) {
  if (!file.exists(path)) stop("missing disease term export: ", path, call. = FALSE)
  init_harmonization_store(con)
  lines <- readLines(path, warn = FALSE, encoding = "UTF-8")
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  dbWithTransaction(con, {
    for (line in lines[nzchar(lines)]) {
      z <- fromJSON(line, simplifyVector = FALSE)
      dbExecute(con, "INSERT INTO disease_term
        (mapping_key,normalized_term,organism_context,organism_context_norm,
         surface_forms_json,mention_count,contexts_json,snapshots_json,
         label_schemas_json,vocab_versions_json,input_hash,disease_schema_ver,ingested_at)
        VALUES ($key,$term,$ctx,$ctxn,$surfaces,$n,$contexts,$snap,$schema,$vocab,
                $hash,$dsv,$now)
        ON CONFLICT(mapping_key) DO UPDATE SET
          normalized_term=excluded.normalized_term,
          organism_context=excluded.organism_context,
          organism_context_norm=excluded.organism_context_norm,
          surface_forms_json=excluded.surface_forms_json,
          mention_count=excluded.mention_count,contexts_json=excluded.contexts_json,
          snapshots_json=excluded.snapshots_json,
          label_schemas_json=excluded.label_schemas_json,
          vocab_versions_json=excluded.vocab_versions_json,
          input_hash=excluded.input_hash,disease_schema_ver=excluded.disease_schema_ver,
          ingested_at=excluded.ingested_at",
        params = list(key=z$mapping_key, term=z$normalized_term,
          ctx=z$organism_context, ctxn=z$organism_context_norm,
          surfaces=canonical_json(z$surface_forms), n=as.integer(z$mention_count),
          contexts=canonical_json(z$contexts), snap=canonical_json(z$snapshots),
          schema=canonical_json(z$label_schemas), vocab=canonical_json(z$vocab_versions),
          hash=z$input_hash, dsv=z$disease_schema_ver, now=now))
    }
  })
  invisible(length(lines))
}
