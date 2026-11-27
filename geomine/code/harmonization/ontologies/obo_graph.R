#!/usr/bin/env Rscript

if (!exists("mh_normalize", inherits = TRUE)) source("harmonization/core/common.R")

obo_unquote <- function(x) {
  m <- regexec('^"((?:[^"\\\\]|\\\\.)*)"', x, perl = TRUE)
  hit <- regmatches(x, m)[[1]]
  if (length(hit) < 2L) return("")
  gsub('\\\\"', '"', gsub('\\\\\\\\', '\\\\', hit[[2]], fixed = TRUE), fixed = TRUE)
}

parse_obo_graph <- function(path, bundle_ver, id_pattern = "^[A-Za-z][A-Za-z0-9_]*:[0-9]+$") {
  lines <- readLines(path, warn = FALSE, encoding = "UTF-8")
  stanza_starts <- which(grepl("^\\[[^]]+\\]$", lines))
  starts <- stanza_starts[lines[stanza_starts] == "[Term]"]
  ends <- vapply(starts, function(start) {
    next_stanza <- stanza_starts[stanza_starts > start]
    if (length(next_stanza)) next_stanza[[1]] - 1L else length(lines)
  }, integer(1))
  concepts <- list(); aliases <- list(); ci <- 0L; ai <- 0L
  for (k in seq_along(starts)) {
    if (ends[[k]] < starts[[k]] + 1L) next
    z <- lines[(starts[[k]] + 1L):ends[[k]]]
    value <- function(prefix) sub(prefix, "", z[startsWith(z, prefix)], fixed = TRUE)
    id <- value("id: ")
    if (length(id) != 1L || !grepl(id_pattern, id)) next
    name <- value("name: "); name <- if (length(name)) name[[1]] else ""
    def <- value("def: "); def <- if (length(def)) obo_unquote(def[[1]]) else ""
    active <- !any(value("is_obsolete: ") == "true")
    # OBO clauses may carry either a `! label` comment, a qualifier block,
    # or both after the parent identifier.  Keeping a qualifier attached to
    # the ID silently severs the ancestry edge (for example CSF ->
    # transudate in UBERON).  The first whitespace-delimited token is the ID.
    parents <- sort(unique(sub("[[:space:]].*$", "", value("is_a: "))))
    xrefs <- sort(unique(sub(" !.*$", "", value("xref: "))))
    replaced <- sort(unique(value("replaced_by: ")))
    consider <- sort(unique(value("consider: ")))
    ci <- ci + 1L
    concepts[[ci]] <- data.frame(bundle_ver = bundle_ver, concept_id = id,
      preferred_label = if (nzchar(name)) name else NA_character_, label_norm = mh_normalize(name),
      active = as.integer(active), definition = def,
      parents_json = mh_canonical_json(mh_json_array(parents)),
      xrefs_json = mh_canonical_json(mh_json_array(xrefs)),
      replaced_by_json = mh_canonical_json(mh_json_array(replaced)),
      consider_json = mh_canonical_json(mh_json_array(consider)),
      taxon_json = "[]", stringsAsFactors = FALSE)
    if (nzchar(name)) {
      ai <- ai + 1L
      aliases[[ai]] <- data.frame(bundle_ver = bundle_ver, alias_id = ai, concept_id = id,
        alias = name, alias_norm = mh_normalize(name), scope = "label",
        active_concept = as.integer(active), stringsAsFactors = FALSE)
    }
    syn <- value("synonym: ")
    for (s in syn) {
      text <- obo_unquote(s)
      if (!nzchar(text)) next
      scope <- tolower(sub('^"(?:[^"\\\\]|\\\\.)*"\\s+(EXACT|BROAD|NARROW|RELATED).*$','\\1',s,perl=TRUE))
      if (!scope %in% c("exact", "broad", "narrow", "related")) scope <- "related"
      ai <- ai + 1L
      aliases[[ai]] <- data.frame(bundle_ver = bundle_ver, alias_id = ai, concept_id = id,
        alias = text, alias_norm = mh_normalize(text), scope = scope,
        active_concept = as.integer(active), stringsAsFactors = FALSE)
    }
  }
  list(concepts = if (length(concepts)) do.call(rbind, concepts) else data.frame(),
       aliases = if (length(aliases)) do.call(rbind, aliases) else data.frame())
}

obo_descendants <- function(concepts, roots) {
  parent_map <- setNames(lapply(concepts$parents_json, function(x)
    unlist(fromJSON(x, simplifyVector = TRUE), use.names = FALSE)), concepts$concept_id)
  selected <- intersect(roots, concepts$concept_id)
  repeat {
    add <- names(Filter(function(p) length(intersect(p, selected)), parent_map))
    next_set <- union(selected, add)
    if (length(next_set) == length(selected)) break
    selected <- next_set
  }
  sort(selected)
}
