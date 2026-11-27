#!/usr/bin/env Rscript

# fetch_gse.R — retrieve a GEO series as uniformly-processed counts plus a
# single metadata brief.
#
# Writes two files:
#   <GSE>_counts.csv   raw ARCHS4 gene counts, Ensembl gene IDs x samples
#   <GSE>.md           every dataset- and sample-level fact, written to be
#                      handed to an LLM that will write the analysis code
#
# Counts come from the local ARCHS4 HDF5 rather than from GEO's supplementary
# files: ARCHS4 reprocesses raw reads through one pipeline, so samples are
# comparable across series. GEO supplies the metadata. The two sources are
# joined on GSM accession, which is a primary key — never on sample title.
#
# Usage:
#   Rscript R/fetch_gse.R <GSE_ID> [organism] [output_dir]
#
#   GSE_ID      GEO series accession, e.g. GSE98386
#   organism    human | mouse   (default: human)
#   output_dir  default: GSE/<GSE_ID>

suppressPackageStartupMessages({
  library(rhdf5)
  library(GEOquery)
  library(Biobase)
})

# ------------------------------------------------------------------ config --

ARCHS4_DIR <- "/Users/ge/Documents/research/auto_research/data/external/ARCHS4"

H5_FILES <- c(
  human = "human_gene_v2.latest.h5",
  mouse = "mouse_gene_v2.latest.h5"
)

# Sample-level HDF5 fields to read. Deliberately minimal: every other field
# ARCHS4 carries (title, characteristics, instrument, library_*) is also in the
# GEO series matrix, which is authoritative and already parsed into clean
# key/value columns. Each field here costs a full read of a ~1M-element vector
# out of a 50 GB file, so reading one to then prefer GEO's copy is pure waste.
#
#   geo_accession         — the key the two sources are joined on
#   singlecellprobability — ARCHS4-only; nothing in GEO reports it
ARCHS4_SAMPLE_FIELDS <- c("geo_accession", "singlecellprobability")

# GEO pData columns treated as candidate technical covariates. Sequencing
# instrument or platform can vary within a series and confound a contrast, so
# they are triaged alongside the biological characteristics rather than assumed
# constant.
GEO_TECH_COLS <- c(
  "source_name_ch1", "organism_ch1", "molecule_ch1", "instrument_model",
  "platform_id", "library_strategy", "library_selection", "library_source"
)

# Above this many factor pairs, the brief reports only the pairs that constrain
# the model rather than every cross-tab.
MAX_PAIR_TABLES <- 10

# Field names that denote a unit measured more than once. When GEO states one
# outright there is no need to infer it from titles — but it still has to be
# called out, because it reads as just another factor otherwise and gets left
# out of the model, silently discarding the pairing.
BLOCK_NAME_HINTS <- c(
  "subject", "donor", "patient", "individual", "participant", "replicate",
  "litter", "animal", "volunteer", "twin", "pair"
)

# ----------------------------------------------------------------- helpers --

msg <- function(...) message(sprintf(...))

# Make a value safe to use as an R name / column header.
#
# Deliberately does not de-duplicate. make.unique() here would turn a genuine
# collision into "x" / "x_1", which reads like two real titles and hides that
# the submitter reused one; the caller checks for duplicates and falls back to
# GSM accessions, which are unique by construction and obviously identifiers.
clean_names <- function(x) {
  x <- tolower(trimws(as.character(x)))
  x <- gsub("[^a-z0-9]+", "_", x)
  x <- gsub("^_+|_+$", "", x)
  x[is.na(x) | x == ""] <- "sample"
  x
}

# Normalise a characteristic key into a tag: "receptivity time-point" -> a bare
# identifier. Keys arrive with arbitrary punctuation and casing.
norm_tag <- function(x) {
  x <- tolower(trimws(as.character(x)))
  x <- gsub(" ", "_", x)
  gsub("[^a-z0-9_]", "", x)
}

# Strip everything but alphanumerics. Used to compare a factor's value against
# a sample title, where submitters compress "LH+2" to "lh2".
#
# Kept in step with geomine_common.R's copy (this script is standalone by design):
# a +/- BETWEEN alphanumerics is a separator and is dropped, so "LH+2" still folds
# to "lh2", but one at a token boundary names the level ("Wnt+" vs "Wnt-") and is
# spelled out instead of collapsing both arms onto "wnt". Diacritics fold to ASCII.
squash <- function(x) {
  x <- as.character(x)
  ascii <- iconv(x, to = "ASCII//TRANSLIT")
  x <- ifelse(is.na(ascii), x, ascii)
  x <- tolower(x)
  x <- gsub("(?<![a-z0-9])\\+|\\+(?![a-z0-9])", "plus", x, perl = TRUE)
  x <- gsub("(?<![a-z0-9])-|-(?![a-z0-9])", "minus", x, perl = TRUE)
  gsub("[^a-z0-9]", "", x)
}

# Values are emitted into a tab-separated block, so any embedded tab or newline
# would silently shift columns.
flatten_ws <- function(x) {
  x <- gsub("[\t\r\n]+", " ", as.character(x))
  trimws(gsub(" {2,}", " ", x))
}

`%||%` <- function(a, b) if (is.null(a) || length(a) == 0 || is.na(a[1])) b else a

# --------------------------------------------------------- ARCHS4 counts ----

# Locate a series' samples in the HDF5. series_id is a comma-joined list of
# every series a sample belongs to, so match on word boundaries: a bare grepl
# for GSE9838 would also match GSE98386.
archs4_sample_index <- function(h5file, gse_id) {
  series <- as.character(h5read(h5file, "meta/samples/series_id"))
  idx <- grep(paste0("\\b", gse_id, "\\b"), series, ignore.case = TRUE)
  if (length(idx) == 0) {
    stop("No samples found for ", gse_id, " in ", basename(h5file),
         ". Wrong organism, or the series is not in ARCHS4.", call. = FALSE)
  }
  idx
}

archs4_fetch <- function(h5file, gse_id) {
  idx <- archs4_sample_index(h5file, gse_id)
  msg("  %d samples in ARCHS4", length(idx))

  meta <- list()
  for (f in ARCHS4_SAMPLE_FIELDS) {
    meta[[f]] <- tryCatch(
      as.character(h5read(h5file, paste0("meta/samples/", f)))[idx],
      error = function(e) {
        warning("Could not read meta/samples/", f, call. = FALSE)
        rep(NA_character_, length(idx))
      }
    )
  }
  meta <- as.data.frame(meta, stringsAsFactors = FALSE)

  genes <- as.character(h5read(h5file, "meta/genes/ensembl_gene"))

  # data/expression is stored samples x genes; read only the rows we need,
  # then transpose to the genes x samples orientation every DE tool expects.
  expr <- h5read(h5file, "data/expression", index = list(idx, NULL))
  expr <- t(expr)
  rownames(expr) <- genes
  colnames(expr) <- meta$geo_accession

  # A handful of Ensembl IDs appear on more than one row; sum them so the
  # matrix has unique row names.
  if (anyDuplicated(rownames(expr))) {
    n_before <- nrow(expr)
    expr <- rowsum(expr, group = rownames(expr), reorder = FALSE)
    msg("  aggregated %d duplicate gene rows", n_before - nrow(expr))
  }

  H5close()
  list(counts = expr, meta = meta)
}

# ------------------------------------------------------------ GEO metadata --

# getGEO(GSEMatrix = TRUE) queries GEO to enumerate a series' matrix files
# before it ever consults destdir, so a populated cache does not spare the
# network. Parsing cached files by name is the only fully offline path; it
# returns a bare ExpressionSet, so wrap it to match the list shape that
# GSEMatrix = TRUE produces.
geo_fetch <- function(gse_id, cache_dir) {
  if (!dir.exists(cache_dir)) dir.create(cache_dir, recursive = TRUE)

  # Anchored to the accession so a shared cache cannot pull in another series;
  # a glob because multi-platform series cache one matrix per platform.
  cached <- sort(list.files(
    cache_dir,
    pattern = paste0("^", gse_id, ".*_series_matrix.*\\.txt\\.gz$"),
    full.names = TRUE
  ))

  if (length(cached) > 0) {
    msg("  using cached series matrix (offline): %s",
        paste(basename(cached), collapse = ", "))
    gse <- lapply(cached, function(f) getGEO(filename = f, getGPL = FALSE))
    names(gse) <- basename(cached)
  } else {
    msg("  downloading series matrix to %s", cache_dir)
    gse <- getGEO(gse_id, GSEMatrix = TRUE, getGPL = FALSE, destdir = cache_dir)
  }

  # Study-level fields are series-wide and identical across platforms, so the
  # first ExpressionSet is fine. Sample-level pData is not: taking only gse[[1]]
  # would silently drop every sample assayed on platforms 2..N.
  eset <- gse[[1]]
  ed <- experimentData(eset)

  pd_list <- lapply(gse, Biobase::pData)
  all_cols <- unique(unlist(lapply(pd_list, colnames)))
  pd_list <- lapply(pd_list, function(df) {
    for (cc in setdiff(all_cols, colnames(df))) df[[cc]] <- NA
    df[, all_cols, drop = FALSE]
  })
  pdata <- do.call(rbind, pd_list)
  rownames(pdata) <- pdata$geo_accession
  if (length(gse) > 1) msg("  merged pData across %d platforms", length(gse))

  other <- ed@other
  study <- list(
    title           = ed@title,
    summary         = ed@abstract,
    overall_design  = other$overall_design %||% NA,
    type            = other$type %||% NA,
    # Multi-publication series return several IDs, sometimes newline-separated
    # inside a single string; collapse so they cannot break a markdown bullet.
    pubmed_id       = flatten_ws(paste(ed@pubMedIds, collapse = ", ")),
    submission_date = other$submission_date %||% NA,
    last_update     = other$last_update_date %||% NA,
    platform_id     = paste(vapply(gse, annotation, character(1)), collapse = ", "),
    supseries       = other$relation %||% NA
  )
  list(study = study, pdata = pdata, n_platforms = length(gse))
}

# ------------------------------------------------- sample attribute mining --

# Collect every per-sample key/value pair.
#
# GEO spreads a series' N characteristics across characteristics_ch1,
# characteristics_ch1.1, ... .N-1 — reading only the first keeps whichever field
# the submitter happened to list first and silently drops the rest, typically
# including the experimental variable. GEOquery's parseCharacteristics splits
# those into clean "<key>:ch1" columns, so prefer them and fall back to parsing
# the raw columns for keys it could not parse. Built per sample rather than per
# column, because submitters sometimes vary which keys they supply.
sample_attrs <- function(pdata) {
  parsed_cols <- grep(":ch1$", colnames(pdata), value = TRUE)
  raw_cols <- grep("^characteristics_ch1", colnames(pdata), value = TRUE)
  tech_cols <- intersect(GEO_TECH_COLS, colnames(pdata))

  lapply(seq_len(nrow(pdata)), function(i) {
    kv <- list()
    for (cc in parsed_cols) {
      v <- flatten_ws(pdata[[cc]][i])
      if (!is.na(v) && nzchar(v)) kv[[norm_tag(sub(":ch1$", "", cc))]] <- v
    }
    for (cc in raw_cols) {
      raw <- as.character(pdata[[cc]][i])
      if (is.na(raw) || !nzchar(raw)) next
      for (part in unlist(strsplit(raw, "\n|;"))) {
        part <- trimws(part)
        if (!nzchar(part) || !grepl(":", part)) next
        k <- norm_tag(sub(":.*$", "", part))
        v <- flatten_ws(sub("^[^:]*:", "", part))
        if (nzchar(k) && nzchar(v) && is.null(kv[[k]])) kv[[k]] <- v
      }
    }
    for (cc in tech_cols) {
      v <- flatten_ws(pdata[[cc]][i])
      if (!is.na(v) && nzchar(v)) {
        k <- norm_tag(sub("_ch1$", "", cc))
        if (is.null(kv[[k]])) kv[[k]] <- v
      }
    }
    kv
  })
}

# Label for a characteristic a sample simply does not carry. Submitters
# routinely annotate only the treated arm and leave controls blank, so the
# *absence* of a key is itself a level — dropping those samples as NA would
# collapse a real two-group design into a single constant and lose it entirely.
# A sentinel string also keeps the emitted colData usable: DESeq2 will not
# accept a real NA in a design factor. Rendered as "NA" so it reads as missing
# rather than a genuine category (matches geomine_common.R's ABSENT).
ABSENT <- "NA"

attr_column <- function(attrs, key) {
  v <- vapply(attrs, function(kv) kv[[key]] %||% NA_character_, character(1))
  v[is.na(v) | !nzchar(v)] <- ABSENT
  v
}

# Split attributes by whether they can serve as a model term. A constant field
# cannot be one; a field unique to every sample is an identifier, not a factor.
triage_attrs <- function(attrs, n) {
  keys <- unique(unlist(lapply(attrs, names)))
  out <- list(varying = character(), constant = character(), ident = character())
  for (k in keys) {
    lv <- unique(attr_column(attrs, k))
    if (length(lv) <= 1) {
      out$constant <- c(out$constant, k)
    } else if (length(lv) == n && n > 2) {
      out$ident <- c(out$ident, k)
    } else {
      out$varying <- c(out$varying, k)
    }
  }
  out
}

# ------------------------------------------------------ design diagnostics --

# Classify how two factors relate. The question an analyst needs answered is
# "can both enter the model?", which the shape of the cross-tab decides.
#
# ALIASED and NESTED are mathematically the same situation — one field's value
# is determined by the other's — and no arithmetic can tell a redundant relabel
# (`source_name` restating `treatment`, which GEO does constantly) from a real
# confound (batch tracking condition). Only the field names carry that meaning,
# so the verdicts are worded to make the reader supply it rather than implying a
# broken design where there is only a duplicate column.
classify_pair <- function(a, b) {
  tab <- table(a, b)
  row_uni <- all(rowSums(tab > 0) == 1)
  col_uni <- all(colSums(tab > 0) == 1)

  if (row_uni && col_uni) {
    return(list(verdict = "ALIASED", tab = tab, note = paste(
      "these split the samples identically — the same grouping under two names.",
      "Include only one. If they are genuinely different concepts, their effects",
      "cannot be separated and this is a real confound.")))
  }
  if (row_uni || col_uni) {
    return(list(verdict = "NESTED", tab = tab, note = paste(
      "one is a refinement of the other, so their effects cannot be separated.",
      "The finer factor absorbs the coarser one; do not fit both.")))
  }
  expected <- outer(rowSums(tab), colSums(tab)) / sum(tab)
  if (all(abs(tab - expected) < 1e-8)) {
    return(list(verdict = "orthogonal", tab = tab,
                note = "perfectly balanced; both effects estimable independently."))
  }
  if (all(tab > 0)) {
    return(list(verdict = "crossed", tab = tab, note = paste(
      "every combination observed but unbalanced; both effects estimable,",
      "though the design is not orthogonal.")))
  }
  list(verdict = "incomplete", tab = tab, note = paste(
    "some combinations are unobserved; main effects may still be estimable but",
    "the interaction is not."))
}

# Varying factors whose *name* announces a repeated unit. Cheap, and it catches
# what the title heuristic below cannot: a blocking field with unequal group
# sizes, which is common once a submitter drops a failed sample.
named_blocks <- function(varying) {
  varying[vapply(varying, function(k) {
    any(vapply(BLOCK_NAME_HINTS, function(h) grepl(h, k, fixed = TRUE), logical(1)))
  }, logical(1))]
}

# Infer a blocking variable (subject / donor / patient) from sample titles.
#
# This is a heuristic, and deliberately labelled as one in the brief. It exists
# because pairing is frequently encoded nowhere in GEO's characteristics — only
# in the titles — and an analyst who misses it fits a strictly weaker model.
# Strategy: strip each factor's value from the title and group by what is left.
infer_blocking <- function(titles, attrs, varying) {
  resid <- squash(titles)
  for (k in varying) {
    vals <- attr_column(attrs, k)
    for (i in seq_along(resid)) {
      if (identical(vals[i], ABSENT)) next
      tok <- squash(vals[i])
      # Short tokens are dangerous: stripping the batch value "1" would gut
      # "not1210". Require >= 2 characters and an actual match.
      if (!is.na(tok) && nchar(tok) >= 2 && grepl(tok, resid[i], fixed = TRUE)) {
        resid[i] <- sub(tok, "", resid[i], fixed = TRUE)
      }
    }
  }
  if (all(nchar(resid) == 0)) return(NULL)

  sizes <- table(resid)
  n_groups <- length(sizes)
  if (n_groups < 2 || n_groups == length(titles)) return(NULL)
  if (length(unique(as.integer(sizes))) != 1) return(NULL)
  k_rep <- unique(as.integer(sizes))
  if (k_rep < 2) return(NULL)

  # Evidence that this is a blocking variable and not an artefact: within each
  # group the varying factors should take different levels, which is what a
  # paired or repeated-measures design looks like.
  crossing <- vapply(varying, function(kk) {
    vals <- attr_column(attrs, kk)
    all(vapply(split(vals, resid), function(v) length(unique(v)) == length(v), logical(1)))
  }, logical(1))

  list(block = resid, n_groups = n_groups, k = k_rep,
       crosses = varying[crossing])
}

# ----------------------------------------------------------- markdown brief --

fence <- function(lines, lang = "") c(paste0("```", lang), lines, "```")

write_brief <- function(path, gse_id, organism, study, attrs, tri, blocking,
                        a4, counts, titles, gsms, counts_file) {
  n <- length(gsms)
  L <- character()
  add <- function(...) L <<- c(L, ...)

  add(paste0("# ", gse_id))
  add("")
  add(paste0("*", flatten_ws(study$title), "*"))
  add("")

  # A one-sample series supports no comparison at all. Say so at the top rather
  # than letting a reader work down to an empty factor list and infer it.
  if (n < 2) {
    add(paste0("> **This series has ", n, " sample in ARCHS4.** No differential"))
    add("> expression or grouped comparison is possible. The counts are usable only")
    add("> descriptively, or combined with another series.")
    add("")
  } else if (n < 4) {
    add(paste0("> **Only ", n, " samples.** Any comparison has minimal replication;"))
    add("> dispersion estimates will be unreliable and results should be treated as")
    add("> exploratory.")
    add("")
  }

  # -- study -----------------------------------------------------------------
  add("## Study")
  add("")
  add(paste0("- Organism: ", organism))
  add(paste0("- Samples: ", n))
  add(paste0("- Platform: ", study$platform_id))
  if (!is.na(study$pubmed_id) && nzchar(study$pubmed_id)) {
    add(paste0("- PubMed: ", study$pubmed_id))
  }
  add(paste0("- Submitted: ", flatten_ws(study$submission_date %||% "unknown"),
             " | last updated: ", flatten_ws(study$last_update %||% "unknown")))
  add("")
  add("### Summary")
  add("")
  add(flatten_ws(study$summary))
  add("")
  add("### Overall design")
  add("")
  add(if (!is.na(study$overall_design)) flatten_ws(study$overall_design) else "Not stated.")
  add("")

  # -- data ------------------------------------------------------------------
  add("## Counts")
  add("")
  # basename, not the full path: the brief sits beside the counts, and the
  # loader below reads it relative to that directory.
  add(paste0("- File: `", basename(counts_file), "` (in this directory)"))
  add(paste0("- Dimensions: ", nrow(counts), " genes x ", ncol(counts), " samples"))
  add("- Row names: Ensembl gene IDs. Columns: sample titles, in the order below.")
  add("- **Raw integer counts** from ARCHS4, uniformly reprocessed from raw reads.")
  add("  Not normalised and not filtered — suitable for DESeq2 / edgeR / limma-voom directly.")
  add("- Duplicate gene IDs were summed, so row names are unique.")
  add("")

  # -- design factors --------------------------------------------------------
  add("## Design factors")
  add("")
  add("Candidate model terms, derived from the GEO characteristics. These are")
  add("*candidates*, not conclusions: a field that varies is not automatically a")
  add("variable of interest. Read them against the overall design above.")
  add("")
  if (length(tri$varying) > 0) {
    add("**Varies across samples** — candidate terms:")
    add("")
    has_absent <- FALSE
    for (k in tri$varying) {
      tb <- table(attr_column(attrs, k))
      if (ABSENT %in% names(tb)) has_absent <- TRUE
      add(paste0("- `", k, "`: ",
                 paste0(names(tb), " (n=", as.integer(tb), ")", collapse = ", ")))
    }
    add("")
    if (has_absent) {
      add(paste0("`", ABSENT, "` means GEO carries no value for that sample, not that"))
      add("the value is zero. Submitters often annotate only the treated arm, so a")
      add(paste0("`", ABSENT, "` group is frequently the control — but GEO does not say"))
      add("so. Confirm against the titles and design before treating it as one.")
      add("")
    }
  } else {
    add("**No field varies across samples.** There is no grouping variable in the")
    add("metadata; any comparison must come from the titles or the design prose.")
    add("")
  }
  if (length(tri$constant) > 0) {
    add("**Constant across all samples** — cannot be a model term:")
    add("")
    for (k in tri$constant) {
      add(paste0("- `", k, "`: ", unique(na.omit(attr_column(attrs, k)))[1]))
    }
    add("")
  }
  if (length(tri$ident) > 0) {
    add(paste0("**Unique per sample** — identifiers, not factors: ",
               paste0("`", tri$ident, "`", collapse = ", ")))
    add("")
  }

  # -- confounding -----------------------------------------------------------
  if (length(tri$varying) >= 2) {
    add("## Factor relationships")
    add("")
    add("Whether two factors can both enter the model.")
    add("")
    combos <- utils::combn(tri$varying, 2, simplify = FALSE)
    cls <- lapply(combos, function(p) {
      classify_pair(attr_column(attrs, p[1]), attr_column(attrs, p[2]))
    })

    # k factors give k(k-1)/2 tables, and past a handful the brief stops being
    # readable. Show the most constraining first and cap the rest — but always
    # state what was omitted, since a silently truncated list reads as
    # "nothing else to see".
    severity <- c(ALIASED = 1, NESTED = 2, incomplete = 3, crossed = 4,
                  orthogonal = 5)
    ord <- order(severity[vapply(cls, function(x) x$verdict, character(1))])
    keep <- ord
    if (length(combos) > MAX_PAIR_TABLES) {
      keep <- ord[seq_len(MAX_PAIR_TABLES)]
      omitted <- vapply(cls[ord[-seq_len(MAX_PAIR_TABLES)]],
                        function(x) x$verdict, character(1))
      add(paste0("*", length(combos), " factor pairs. Showing the ",
                 MAX_PAIR_TABLES, " most constraining; ", length(omitted),
                 " omitted (", paste(names(table(omitted)), collapse = ", "),
                 "). Full metadata is in the sample table below.*"))
      add("")
    }

    for (i in keep) {
      p <- combos[[i]]; cl <- cls[[i]]
      add(paste0("**`", p[1], "` x `", p[2], "` — ", cl$verdict, "**: ", cl$note))
      add("")
      tb <- cl$tab
      hdr <- paste0("| ", p[1], " \\ ", p[2], " | ",
                    paste(colnames(tb), collapse = " | "), " |")
      sep <- paste0("|", paste(rep("---", ncol(tb) + 1), collapse = "|"), "|")
      rows <- vapply(seq_len(nrow(tb)), function(j) {
        paste0("| ", rownames(tb)[j], " | ", paste(tb[j, ], collapse = " | "), " |")
      }, character(1))
      add(hdr, sep, rows, "")
    }
    if (length(keep) == 0) {
      add("All pairs are crossed or orthogonal — no factor constrains another.")
      add("")
    }
  }

  # -- blocking --------------------------------------------------------------
  add("## Blocking / pairing")
  add("")
  named <- named_blocks(tri$varying)
  if (length(named) > 0) {
    add(paste0("GEO states a repeated-measures field outright: ",
               paste0("`", named, "`", collapse = ", "), "."))
    add("")
    for (k in named) {
      tb <- table(attr_column(attrs, k))
      add(paste0("- `", k, "`: ", length(tb), " levels, group sizes ",
                 paste(as.integer(tb), collapse = "/")))
    }
    add("")
    add(paste0("Include it as a covariate — `~ ", named[1],
               " + <factor of interest>` — unless the factor relationships above"))
    add("show it aliased with the factor you care about. Leaving it out discards")
    add("the pairing and costs power.")
    add("")
  }
  if (is.null(blocking) && length(named) == 0) {
    add("No repeated structure was detected in the sample titles, and no GEO field")
    add("names one. Treat samples as independent unless the design prose says")
    add("otherwise.")
  } else if (is.null(blocking)) {
    add("No *additional* structure was found in the sample titles beyond the above.")
  } else {
    add(paste0("**Heuristic:** titles collapse into **", blocking$n_groups,
               " groups of ", blocking$k, "** once factor values are stripped,"))
    add("which is the signature of a paired / repeated-measures design. This is")
    add("inferred from title text, *not* from a GEO field — verify against the")
    add("titles below before relying on it.")
    add("")
    if (length(blocking$crosses) > 0) {
      add(paste0("Within every group, these factors take distinct levels: ",
                 paste0("`", blocking$crosses, "`", collapse = ", "),
                 ". That is strong evidence of genuine pairing."))
    } else {
      add("Note: no factor varies cleanly within each group, which weakens the case.")
    }
    add("")
    add(paste0("If it holds, prefer a within-subject model — `~ block + ",
               if (length(blocking$crosses) > 0) blocking$crosses[1] else "<factor>",
               "` — over the unpaired form. It is strictly more powerful."))
  }
  add("")

  # -- QC --------------------------------------------------------------------
  libsize <- colSums(counts)
  detected <- colSums(counts > 0)
  scp <- suppressWarnings(as.numeric(a4$singlecellprobability))

  add("## QC")
  add("")
  add(paste0("- Library size (counts summed per sample): median ",
             format(median(libsize), big.mark = ","), ", range ",
             format(min(libsize), big.mark = ","), " – ",
             format(max(libsize), big.mark = ",")))
  add(paste0("- Genes detected (count > 0): median ", median(detected),
             ", range ", min(detected), " – ", max(detected)))
  low <- names(libsize)[libsize < 0.3 * median(libsize)]
  if (length(low) > 0) {
    add(paste0("- **Low-depth samples** (<30% of median): ",
               paste(low, collapse = ", "), " — consider dropping."))
  }
  if (any(!is.na(scp)) && max(scp, na.rm = TRUE) > 0.5) {
    add(paste0("- **Single-cell warning**: max singlecellprobability = ",
               round(max(scp, na.rm = TRUE), 3),
               ". Some samples look like scRNA-seq, not bulk; bulk DE methods may not apply."))
  } else if (any(!is.na(scp))) {
    add(paste0("- Single-cell probability: max ", round(max(scp, na.rm = TRUE), 3),
               " — consistent with bulk RNA-seq."))
  }
  if (n > 100) {
    add(paste0("- Large series (", n, " samples): downstream steps may be slow."))
  }
  add("")

  # -- samples + loader ------------------------------------------------------
  # The table and the loader are one block, so the design data.frame cannot
  # drift out of sync with the counts columns. The stopifnot is the contract.
  add("## Samples")
  add("")
  add("This block is runnable as-is: it loads the counts and builds a `colData`")
  add("aligned to them. The assertion is the guarantee that the two agree.")
  add("")

  tsv_cols <- list(gsm = gsms, title = titles)
  for (k in tri$varying) tsv_cols[[k]] <- attr_column(attrs, k)
  if (!is.null(blocking)) tsv_cols[["block"]] <- blocking$block
  tsv_cols[["library_size"]] <- as.integer(libsize)
  tsv_cols[["detected_genes"]] <- as.integer(detected)

  tsv_df <- as.data.frame(lapply(tsv_cols, flatten_ws), stringsAsFactors = FALSE)
  tsv <- c(
    paste(colnames(tsv_df), collapse = "\t"),
    apply(tsv_df, 1, paste, collapse = "\t")
  )

  code <- c(
    paste0('counts <- read.csv("', basename(counts_file),
           '", row.names = 1, check.names = FALSE)'),
    'counts <- as.matrix(counts)',
    '',
    'coldata <- read.table(text = "',
    tsv,
    '", header = TRUE, sep = "\t", quote = "", comment.char = "",',
    '                      stringsAsFactors = FALSE, check.names = FALSE)',
    '',
    '# Counts columns and coldata rows are written in the same order.',
    'stopifnot(identical(colnames(counts), coldata$title))'
  )
  add(fence(code, "r"))
  add("")

  writeLines(L, path)
}

# --------------------------------------------------------------------- main --

main <- function(args) {
  if (length(args) == 0) {
    cat("\nUsage: Rscript R/fetch_gse.R <GSE_ID> [human|mouse] [output_dir]\n\n")
    quit(save = "no", status = 0)
  }

  gse_id <- toupper(args[1])
  organism <- if (length(args) >= 2) tolower(args[2]) else "human"
  out_dir <- if (length(args) >= 3) args[3] else file.path("GSE", gse_id)

  if (!grepl("^GSE[0-9]+$", gse_id)) {
    stop("Not a GEO series accession: ", gse_id,
         " (expected GSE followed by digits)", call. = FALSE)
  }
  if (!organism %in% names(H5_FILES)) {
    stop("organism must be 'human' or 'mouse', got: ", organism, call. = FALSE)
  }

  h5file <- file.path(ARCHS4_DIR, H5_FILES[[organism]])
  if (!file.exists(h5file)) stop("ARCHS4 file not found: ", h5file, call. = FALSE)
  if (!dir.exists(out_dir)) dir.create(out_dir, recursive = TRUE)

  msg("=== %s (%s) ===", gse_id, organism)

  # -- counts ---------------------------------------------------------------
  a4 <- archs4_fetch(h5file, gse_id)
  counts <- a4$counts

  # -- metadata -------------------------------------------------------------
  geo <- geo_fetch(gse_id, out_dir)
  pdata <- geo$pdata

  # Join on GSM accession. Matching on cleaned titles instead would fail
  # silently: a partial match yields a subset that still looks like a success,
  # and the metadata would no longer line up with the counts columns.
  gsms <- colnames(counts)
  hit <- match(gsms, pdata$geo_accession)
  if (anyNA(hit)) {
    stop(sum(is.na(hit)), " of ", length(gsms),
         " ARCHS4 samples are absent from the GEO series matrix (",
         paste(head(gsms[is.na(hit)], 5), collapse = ", "),
         "). Refusing to emit a misaligned design table.", call. = FALSE)
  }
  pdata <- pdata[hit, , drop = FALSE]
  stopifnot(identical(as.character(pdata$geo_accession), gsms))

  if (!is.na(geo$study$supseries[1]) &&
      any(grepl("SuperSeries", geo$study$supseries, ignore.case = TRUE))) {
    msg("  NOTE: %s is a SuperSeries; samples may span sub-series", gse_id)
  }

  # -- name columns ---------------------------------------------------------
  # Titles are friendlier than GSM accessions downstream, but only if they
  # survive cleaning as unique values; fall back to accessions if not.
  titles <- clean_names(pdata$title)
  if (anyDuplicated(titles) || any(is.na(pdata$title))) {
    msg("  titles are not unique after cleaning; using GSM accessions as columns")
    titles <- gsms
  }
  colnames(counts) <- titles

  # -- design ---------------------------------------------------------------
  attrs <- sample_attrs(pdata)
  tri <- triage_attrs(attrs, length(gsms))
  # Blocking inference is a heuristic over free text, so it is allowed to fail
  # without taking the run down — but not silently: a swallowed error is
  # indistinguishable from "no pairing found", which is a real conclusion.
  blocking <- tryCatch(infer_blocking(titles, attrs, tri$varying),
                       error = function(e) {
                         warning("blocking inference failed: ", conditionMessage(e),
                                 call. = FALSE)
                         NULL
                       })

  msg("  %d genes x %d samples | %d varying factor(s): %s",
      nrow(counts), ncol(counts), length(tri$varying),
      if (length(tri$varying)) paste(tri$varying, collapse = ", ") else "none")
  if (!is.null(blocking)) {
    msg("  blocking candidate: %d groups of %d", blocking$n_groups, blocking$k)
  }

  # -- write ----------------------------------------------------------------
  counts_file <- file.path(out_dir, paste0(gse_id, "_counts.csv"))
  write.csv(counts, counts_file, quote = FALSE)
  msg("  wrote %s", counts_file)

  brief <- file.path(out_dir, paste0(gse_id, ".md"))
  write_brief(brief, gse_id, organism, geo$study, attrs, tri, blocking,
              a4$meta, counts, titles, gsms, counts_file)
  msg("  wrote %s", brief)

  invisible(TRUE)
}

if (sys.nframe() == 0 || identical(environment(), globalenv())) {
  main(commandArgs(trailingOnly = TRUE))
}
