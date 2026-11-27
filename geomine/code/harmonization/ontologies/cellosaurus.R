#!/usr/bin/env Rscript

# Adapter for the Cellosaurus flat-file format. Preparation is intentionally not
# enabled in material routing v1, but the parser exposes the common concept/alias
# contract needed by the later cell-line route.
if (!exists("mh_normalize", inherits = TRUE)) source("harmonization/core/common.R")

parse_cellosaurus <- function(path, bundle_ver) {
  records <- strsplit(paste(readLines(path, warn = FALSE, encoding = "UTF-8"), collapse = "\n"),
                      "\n//\n", fixed = TRUE)[[1]]
  concepts <- list(); aliases <- list(); ci <- 0L; ai <- 0L
  field <- function(lines, code) trimws(sub(paste0("^", code, "\\s+"), "",
    lines[grepl(paste0("^", code, "\\s+"), lines)]))
  for (record in records) {
    lines <- strsplit(record, "\n", fixed = TRUE)[[1]]
    id <- field(lines, "AC"); label <- field(lines, "ID")
    if (!length(id) || !length(label)) next
    id <- paste0("Cellosaurus:", id[[1]])
    synonyms <- unlist(strsplit(paste(field(lines, "SY"), collapse = ";"), ";", fixed = TRUE))
    synonyms <- trimws(synonyms[nzchar(trimws(synonyms))])
    taxon <- field(lines, "OX")
    ci <- ci + 1L
    concepts[[ci]] <- data.frame(bundle_ver=bundle_ver,concept_id=id,
      preferred_label=label[[1]],label_norm=mh_normalize(label[[1]]),active=1L,definition="",
      parents_json="[]",xrefs_json=mh_canonical_json(mh_json_array(field(lines,"DR"))),
      replaced_by_json="[]",consider_json="[]",taxon_json=mh_canonical_json(mh_json_array(taxon)),
      stringsAsFactors=FALSE)
    for (alias in unique(c(label[[1]], synonyms))) {
      ai <- ai + 1L
      aliases[[ai]] <- data.frame(bundle_ver=bundle_ver,alias_id=ai,concept_id=id,alias=alias,
        alias_norm=mh_normalize(alias),scope=if(alias==label[[1]])"label" else "exact",
        active_concept=1L,stringsAsFactors=FALSE)
    }
  }
  list(concepts=if(length(concepts))do.call(rbind,concepts)else data.frame(),
       aliases=if(length(aliases))do.call(rbind,aliases)else data.frame())
}

