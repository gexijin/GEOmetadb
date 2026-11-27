#!/usr/bin/env Rscript

if (!exists("MATERIAL_SELECTOR_PROMPT_VER", inherits = TRUE)) source("harmonization/materials/config.R")
if (!exists("mh_validate_outcome_envelope", inherits = TRUE)) source("harmonization/core/selector_runtime.R")
if (!exists("open_material_store", inherits = TRUE)) source("harmonization/core/store.R")

MATERIAL_QUALIFIER_KINDS <- c("anatomy", "cell_identity", "population_marker", "culture_status",
  "organism", "developmental_state", "disease_or_tumor_state", "model_system",
  "subcellular_location", "mixture_or_composition", "other")
MATERIAL_EVIDENCE_SOURCES <- c("candidate_label", "candidate_alias", "candidate_definition",
  "candidate_parent", "structured_material_type", "organism_context")

MATERIAL_SELECTOR_SYSTEM_PROMPT <- paste0(
  "Harmonize one GEO biological-material term using only supplied ontology candidates. ",
  "Context may disambiguate but disease context cannot invent anatomy. Preserve every material-defining ",
  "qualifier. exact means the complete phrase is covered by candidate evidence, structured material type, ",
  "or allowed organism context. If anatomy, cell identity, marker, tumor state, culture status, model type, ",
  "subcellular location, or mixture composition is lost, use target_broader. Return exactly one JSON object ",
  "with keys outcome,operator,selected,alternatives,confidence,missing_candidate_terms,represented_role,",
  "qualifier_coverage,exactness_check,relation_summary. outcome is exact|target_broader|target_narrower|",
  "composite|ambiguous|none. operator must be null unless outcome is composite; for composite it is all_of|",
  "any_of|unspecified. selected must be a JSON array whose items have exactly id and relation. relation must be ",
  "exact for outcome exact, broader for target_broader, narrower for target_narrower, and exact|component for ",
  "composite; never emit broader_than, target_broader, exact_match, or another synonym. alternatives must be a ",
  "JSON array of supplied candidate-ID strings, never objects or a scalar; use [] when empty. ",
  "missing_candidate_terms must likewise be a JSON array of strings. confidence must be the string low|medium|high. ",
  "represented_role is source|assayed|both|unclear and does not change recorded roles. qualifier_coverage items ",
  "have exactly raw,kind,status,concept_id,evidence_source,evidence. kind is anatomy|cell_identity|population_marker|",
  "culture_status|organism|developmental_state|disease_or_tumor_state|model_system|subcellular_location|",
  "mixture_or_composition|other. status is entailed|not_represented|uncertain. For entailed, cite verbatim evidence ",
  "using candidate_label|candidate_alias|candidate_definition|candidate_parent|structured_material_type|",
  "organism_context. Candidate evidence must cite the selected candidate in concept_id; structured_material_type ",
  "and organism_context evidence must set concept_id to null. For not_represented or uncertain, concept_id, ",
  "evidence_source, and evidence must all be null. ",
  "Each qualifier raw value must be a verbatim span of normalized_term, except that it may exactly equal the ",
  "structured material type. Entailed evidence must itself contain that raw qualifier after case and punctuation ",
  "normalization; semantic paraphrases do not pass an exactness guard. ",
  "exactness_check is pass only for exact and otherwise is fail|not_applicable. Never map HEK293T through CL, ",
  "infer brain from glioblastoma, or ",
  "treat stomach as exactly gastric tumor tissue.")

material_candidate_frame <- function(con, mapping_key, expanded = FALSE) {
  dbGetQuery(con, "SELECT c.query_key,c.bundle_ver,c.concept_id,c.fused_rank,c.fused_score,
      c.methods_json,c.candidate_hash,o.preferred_label,o.definition,o.parents_json
    FROM material_term_query tq JOIN candidate c USING(query_key)
    JOIN ontology_concept o ON o.bundle_ver=c.bundle_ver AND o.concept_id=c.concept_id
    WHERE tq.mapping_key=? AND c.expanded=? AND c.retrieval_ver=? AND o.active=1
    ORDER BY c.fused_rank", params = list(mapping_key, as.integer(expanded), MATERIAL_RETRIEVAL_VER))
}

material_selector_task <- function(con, mapping_key, expanded = FALSE) {
  term <- dbGetQuery(con, "SELECT * FROM material_term WHERE mapping_key=? AND active=1",
    params = list(mapping_key))
  if (nrow(term) != 1L) stop("unknown material mapping key: ", mapping_key, call. = FALSE)
  cand <- material_candidate_frame(con, mapping_key, expanded)
  if (!nrow(cand)) stop("no material candidates for ", mapping_key, call. = FALSE)
  hashes <- unique(cand$candidate_hash)
  if (length(hashes) != 1L) stop("candidate rows disagree on candidate hash", call. = FALSE)
  ids <- cand$concept_id
  aliases <- dbGetQuery(con, paste0("SELECT concept_id,alias,scope FROM ontology_alias
    WHERE bundle_ver=? AND active_concept=1 AND concept_id IN (",
    paste(rep("?", length(ids)), collapse = ","), ") ORDER BY concept_id,scope,alias"),
    params = c(list(cand$bundle_ver[[1]]), as.list(ids)))
  parent_lookup <- setNames(lapply(cand$parents_json, function(x)
    unlist(fromJSON(x, simplifyVector = TRUE), use.names = FALSE)), ids)
  graph <- dbGetQuery(con, "SELECT o.concept_id,o.parents_json FROM ontology_concept o
    WHERE o.bundle_ver=? AND o.active=1 AND EXISTS (SELECT 1 FROM ontology_root_member r
      WHERE r.bundle_ver=o.bundle_ver AND r.concept_id=o.concept_id)",
    params = list(cand$bundle_ver[[1]]))
  graph_parents <- setNames(lapply(graph$parents_json, function(x)
    unlist(fromJSON(x, simplifyVector = TRUE), use.names = FALSE)), graph$concept_id)
  ancestors_of <- function(id) {
    found <- character(); frontier <- graph_parents[[id]] %||% character()
    while (length(frontier)) {
      next_id <- frontier[[1]]; frontier <- frontier[-1L]
      if (next_id %in% found) next
      found <- c(found, next_id)
      frontier <- c(frontier, graph_parents[[next_id]] %||% character())
    }
    sort(unique(found))
  }
  ancestor_lookup <- setNames(lapply(ids, ancestors_of), ids)
  parent_ids <- sort(unique(unlist(parent_lookup, use.names = FALSE)))
  parent_rows <- if (length(parent_ids)) dbGetQuery(con, paste0(
    "SELECT concept_id,preferred_label FROM ontology_concept WHERE bundle_ver=? AND concept_id IN (",
    paste(rep("?", length(parent_ids)), collapse = ","), ")"),
    params = c(list(cand$bundle_ver[[1]]), as.list(parent_ids))) else data.frame()
  parent_labels <- setNames(parent_rows$preferred_label, parent_rows$concept_id)
  labels_for_parents <- function(x) {
    labels <- unname(parent_labels[x])
    labels[!is.na(labels) & nzchar(labels)]
  }
  contexts <- fromJSON(term$contexts_json[[1]], simplifyVector = FALSE)
  organism_context <- sort(unique(vapply(contexts, function(x)
    as.character(x$organism %||% ""), character(1))))
  organism_context <- organism_context[nzchar(organism_context)]
  semantics <- setNames(lapply(seq_len(nrow(cand)), function(i) {
    az <- aliases[aliases$concept_id == ids[[i]], , drop = FALSE]
    list(candidate_label = cand$preferred_label[[i]], candidate_alias = head(az$alias, 12L),
      candidate_definition = cand$definition[[i]],
      candidate_parent = labels_for_parents(parent_lookup[[ids[[i]]]]),
      structured_material_type = term$material_type[[1]], organism_context = organism_context)
  }), ids)
  candidates <- lapply(seq_len(nrow(cand)), function(i) list(id = ids[[i]],
    label = cand$preferred_label[[i]], aliases = mh_json_array(
      semantics[[ids[[i]]]]$candidate_alias), definition = cand$definition[[i]],
    parents = mh_json_array(labels_for_parents(parent_lookup[[ids[[i]]]])),
    parent_ids = mh_json_array(parent_lookup[[ids[[i]]]]), rank = cand$fused_rank[[i]],
    score = cand$fused_score[[i]]))
  body <- list(normalized_term = term$normalized_term[[1]],
    surface_forms = fromJSON(term$surface_forms_json[[1]], simplifyVector = FALSE),
    material_type = term$material_type[[1]],
    role_counts = fromJSON(term$role_counts_json[[1]], simplifyVector = FALSE),
    semantic_context = fromJSON(term$semantic_context_json[[1]], simplifyVector = FALSE),
    representative_contexts = fromJSON(term$contexts_json[[1]], simplifyVector = FALSE),
    candidates = candidates)
  list(mapping_key = mapping_key, query_key = cand$query_key[[1]],
    term = as.list(term[1, , drop = FALSE]), candidate_ids = ids,
    candidate_hash = hashes[[1]], raw_term = term$normalized_term[[1]],
    material_type = term$material_type[[1]], candidate_semantics = semantics,
    direct_parents = ancestor_lookup, organism_context = organism_context,
    messages = list(list(role = "system", content = MATERIAL_SELECTOR_SYSTEM_PROMPT),
                    list(role = "user", content = mh_canonical_json(body))))
}

material_required_qualifiers <- function(term, material_type) {
  x <- mh_normalize(term); out <- list(); add <- function(kind, pattern) {
    hits <- regmatches(x, gregexpr(pattern, x, perl = TRUE))[[1]]
    if (length(hits) && !identical(hits, "")) for (hit in unique(hits))
      out[[length(out) + 1L]] <<- list(kind = kind, text = hit)
  }
  add("population_marker", "\\bcd[0-9]+[+-](?=$|\\s)")
  add("population_marker", "\\b(?:cd[0-9]+(?![+-])|[a-z0-9]+ positive|[a-z0-9]+ negative)\\b")
  add("culture_status", "\\b(?:primary|cultured|culture)\\b")
  add("disease_or_tumor_state", "\\b(?:tumou?r|cancer|carcinoma|malignant|diseased)\\b")
  add("model_system", "\\b(?:organoid|xenograft)\\b")
  add("mixture_or_composition", "\\b(?:mixture|mixed|community)\\b")
  if (material_type %in% c("cultured_primary_cells", "organoid", "xenograft"))
    out[[length(out) + 1L]] <- list(kind = if (material_type == "cultured_primary_cells")
      "culture_status" else "model_system", text = material_type)
  out
}

material_uncovered_exact_tokens <- function(task, selected_ids, coverage) {
  raw <- mh_normalize(task$raw_term)
  lexical <- unlist(lapply(selected_ids, function(id) {
    evidence <- task$candidate_semantics[[id]] %||% list()
    c(evidence$candidate_label, evidence$candidate_alias, evidence$candidate_definition,
      evidence$candidate_parent)
  }), use.names = FALSE)
  # An exact label or alias surface is already a complete phrase-level account.
  exact_surfaces <- unlist(lapply(selected_ids, function(id) {
    evidence <- task$candidate_semantics[[id]] %||% list()
    c(evidence$candidate_label, evidence$candidate_alias)
  }), use.names = FALSE)
  if (raw %in% mh_normalize(exact_surfaces)) return(character())
  represented <- mh_token_set(lexical, task$material_type, task$organism_context)
  explicitly_covered <- mh_token_set(unlist(lapply(coverage, function(x)
    if (identical(x$status, "entailed")) x$raw else character()), use.names = FALSE))
  ignorable <- c("a", "an", "and", "assayed", "biological", "from", "material",
    "materials", "of", "or", "sample", "samples", "source", "specimen", "specimens",
    "the")
  raw_tokens <- setdiff(mh_token_set(raw), ignorable)
  setdiff(raw_tokens, union(represented, explicitly_covered))
}

validate_material_selector_result <- function(raw, task) {
  parsed <- tryCatch(fromJSON(mh_strip_json_fence(raw), simplifyVector = FALSE), error = function(e) e)
  if (inherits(parsed, "error")) stop("invalid JSON: ", conditionMessage(parsed), call. = FALSE)
  required <- c("outcome", "operator", "selected", "alternatives", "confidence",
    "missing_candidate_terms", "represented_role", "qualifier_coverage",
    "exactness_check", "relation_summary")
  if (!is.list(parsed) || !setequal(names(parsed), required))
    stop("JSON must contain exactly: ", paste(required, collapse = ", "), call. = FALSE)
  env <- mh_validate_outcome_envelope(parsed, task$candidate_ids, task$direct_parents)
  confidence <- mh_scalar(parsed$confidence, "confidence")
  if (!confidence %in% c("low", "medium", "high")) stop("invalid confidence", call. = FALSE)
  role <- mh_scalar(parsed$represented_role, "represented_role")
  if (!role %in% c("source", "assayed", "both", "unclear")) stop("invalid represented_role", call. = FALSE)
  exactness <- mh_scalar(parsed$exactness_check, "exactness_check")
  if (!exactness %in% c("pass", "fail", "not_applicable")) stop("invalid exactness_check", call. = FALSE)
  summary <- mh_scalar(parsed$relation_summary, "relation_summary")
  if (!nzchar(trimws(summary)) || nchar(summary) > 500L) stop("invalid relation_summary", call. = FALSE)
  missing <- parsed$missing_candidate_terms %||% list()
  if (!is.list(missing)) stop("missing_candidate_terms must be an array", call. = FALSE)
  missing <- unique(mh_normalize(vapply(missing, function(x) mh_scalar(x, "missing term"), character(1))))
  if (length(missing) > 5L) stop("at most five missing candidate terms", call. = FALSE)
  coverage <- parsed$qualifier_coverage %||% list(); selected_ids <- vapply(env$selected, `[[`, character(1), "id")
  coverage <- lapply(coverage, function(z) {
    fields <- c("raw", "kind", "status", "concept_id", "evidence_source", "evidence")
    if (!is.list(z) || !setequal(names(z), fields)) stop("invalid qualifier_coverage shape", call. = FALSE)
    raw_value <- mh_scalar(z$raw, "qualifier.raw"); kind <- mh_scalar(z$kind, "qualifier.kind")
    status <- mh_scalar(z$status, "qualifier.status")
    concept <- mh_scalar(z$concept_id, "qualifier.concept_id", nullable = TRUE)
    source <- mh_scalar(z$evidence_source, "qualifier.evidence_source", nullable = TRUE)
    evidence <- mh_scalar(z$evidence, "qualifier.evidence", nullable = TRUE)
    if (!kind %in% MATERIAL_QUALIFIER_KINDS) stop("invalid qualifier kind", call. = FALSE)
    if (!status %in% c("entailed", "not_represented", "uncertain")) stop("invalid qualifier status", call. = FALSE)
    raw_norm <- mh_normalize(raw_value)
    if (!nzchar(raw_norm)) stop("qualifier raw text must be nonempty", call. = FALSE)
    structured <- identical(raw_norm, mh_normalize(task$material_type))
    if (!structured && !grepl(raw_norm, mh_normalize(task$raw_term), fixed = TRUE))
      stop("qualifier raw text is not in the material term", call. = FALSE)
    if (status == "entailed") {
      if (is.null(source) || !source %in% MATERIAL_EVIDENCE_SOURCES || is.null(evidence) || !nzchar(evidence))
        stop("entailed qualifier requires evidence", call. = FALSE)
      if (source %in% c("structured_material_type", "organism_context")) {
        if (!is.null(concept)) stop("structured/context evidence must not cite a concept", call. = FALSE)
        corpus <- if (source == "structured_material_type") task$material_type else
          task$organism_context
      } else {
        # Candidate-source evidence must name a real candidate concept. It must be a
        # SELECTED concept only when the outcome actually selects one. ambiguous/none
        # legitimately cite per-candidate evidence for the concepts they are torn
        # between WITHOUT selecting any (invariant 1: refuse, don't guess) — requiring
        # selection there is unsatisfiable, because "ambiguous cannot select a concept"
        # forbids the very selection this rule would demand. It silently failed every
        # term naming two fluids (serum + plasma).
        selecting <- env$outcome %in% c("exact", "target_broader", "target_narrower", "composite")
        if (is.null(concept) || !concept %in% task$candidate_ids)
          stop("candidate evidence must cite a candidate concept", call. = FALSE)
        if (selecting && !concept %in% selected_ids)
          stop("candidate evidence must cite a selected concept", call. = FALSE)
        corpus <- task$candidate_semantics[[concept]][[source]] %||% character()
      }
      evidence_in_corpus <- nzchar(trimws(evidence)) && length(corpus) && any(vapply(corpus,
        function(x) grepl(tolower(evidence), tolower(as.character(x)), fixed = TRUE), logical(1)))
      # The cited span must support the qualifier that the response claims it
      # entails. Merely finding both strings somewhere in the permitted corpus
      # lets a response label an entire phrase (for example, "gastric tumor
      # tissue") as covered while citing only "stomach". Requiring the
      # normalized raw qualifier inside the verbatim evidence is deliberately
      # conservative: an uncertain semantic paraphrase is not an exact guard.
      evidence_covers_raw <- grepl(raw_norm, mh_normalize(evidence), fixed = TRUE)
      if (!evidence_in_corpus)
        stop("qualifier evidence is not a verbatim permitted span", call. = FALSE)
      if (!evidence_covers_raw)
        stop("qualifier evidence does not entail the claimed raw qualifier", call. = FALSE)
    } else if (!is.null(concept) || !is.null(source) || !is.null(evidence))
      stop("unrepresented/uncertain evidence fields must be null", call. = FALSE)
    list(raw = raw_value, kind = kind, status = status, concept_id = concept,
      evidence_source = source, evidence = evidence)
  })
  coverage_identity <- vapply(coverage, function(x)
    paste(x$kind, mh_normalize(x$raw), sep = "|"), character(1))
  if (anyDuplicated(coverage_identity)) stop("qualifier coverage contains duplicates", call. = FALSE)
  if (env$outcome == "exact") {
    if (exactness != "pass") stop("exact requires exactness_check=pass", call. = FALSE)
    if (length(coverage) && any(vapply(coverage, `[[`, character(1), "status") != "entailed"))
      stop("exact requires exhaustive entailed qualifier coverage", call. = FALSE)
    cues <- material_required_qualifiers(task$raw_term, task$material_type)
    covered <- vapply(coverage, function(x) mh_normalize(x$raw), character(1))
    for (cue in cues) if (!any(grepl(mh_normalize(cue$text), covered, fixed = TRUE)))
      stop("exact omitted material-defining qualifier: ", cue$text, call. = FALSE)
    uncovered <- material_uncovered_exact_tokens(task, selected_ids, coverage)
    if (length(uncovered)) stop("exact leaves material tokens unsupported: ",
      paste(uncovered, collapse = ", "), call. = FALSE)
  } else if (exactness == "pass") stop("only exact may pass exactness_check", call. = FALSE)
  c(env, list(confidence = confidence, missing_candidate_terms = as.list(missing),
    represented_role = role, qualifier_coverage = coverage, exactness_check = exactness,
    relation_summary = summary))
}
