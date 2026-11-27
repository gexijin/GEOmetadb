#!/usr/bin/env Rscript

# stage2b_common.R -- isolated Stage-2b microarray design/execution contract.
# This began as a copy of stage2_common.R so Stage 2a can remain frozen while its
# production sweep is running. It has no LLM dependency and never reads Stage
# 1's annotation table or Stage 2a's SQLite store.

suppressPackageStartupMessages({
  library(DBI)
  library(RSQLite)
  library(jsonlite)
  library(digest)
  library(filelock)
})
source("R/geomine_common.R")

STAGE2_MODEL       <- Sys.getenv("GEOMINE_STAGE2B_MODEL", "gpt-5.6-sol")
STAGE2_EFFORT      <- Sys.getenv("GEOMINE_STAGE2B_EFFORT", "low")
DESIGN_SRC         <- "declarative_r_microarray_v2_units"
EXECUTION_SRC      <- "limma_ashr_v4_units"
NORMALIZATION_SRC  <- "affymetrix_value_scale_v1"
# Updated with the prompt text. Codegen asserts the computed value equals this;
# the executor can therefore verify current prompt provenance without sourcing
# the model client or duplicating the prompt.
CURRENT_STAGE2_PROMPT_HASH <- "c260f5f4b63d838526de2cd8afe29ec20ef94f9dd225cc34b6f6b8c8bc603789"
GEOMETADB_SNAPSHOT <- geometadb_snapshot()
STAGE2_DB          <- Sys.getenv("GEOMINE_STAGE2B_DB", "data/geomine_stage2b.sqlite")
STAGE2_RESULTS     <- Sys.getenv("GEOMINE_STAGE2B_RESULTS", "results/limma")
STAGE2A_DB         <- Sys.getenv("GEOMINE_STAGE2A_DB", "data/geomine_stage2.sqlite")
STAGE2A_RESULTS    <- Sys.getenv("GEOMINE_STAGE2A_RESULTS", "results/deseq2")
STAGE2_MIN_N       <- 4L
STAGE2_MIN_REP     <- 2L
STAGE2_RUN_ID      <- Sys.getenv("GEOMINE_RUN_ID", format(Sys.time(), "%Y%m%d-%H%M%S"))
if (identical(normalizePath(STAGE2_DB,mustWork=FALSE),
              normalizePath(STORE_DB,mustWork=FALSE)))
  stop("GEOMINE_STAGE2B_DB must differ from the Stage-1 GEOMINE_STORE_DB",call.=FALSE)
if (identical(normalizePath(STAGE2_DB,mustWork=FALSE),
              normalizePath(STAGE2A_DB,mustWork=FALSE)))
  stop("GEOMINE_STAGE2B_DB must differ from the Stage-2a production store",call.=FALSE)
if (identical(normalizePath(STAGE2_RESULTS,mustWork=FALSE),
              normalizePath(STAGE2A_RESULTS,mustWork=FALSE)))
  stop("GEOMINE_STAGE2B_RESULTS must differ from Stage-2a results",call.=FALSE)

# Explicit map: GEOmetadb's gpl table is incomplete (notably GPL570), so Stage
# 2b never discovers supported arrays through a gpl-table join. Platform is part
# of analysis_id because one GSE may occur in more than one matrix.
STAGE2B_PLATFORM_MAP <- data.frame(
  gpl = c("GPL570", "GPL96", "GPL571", "GPL6244", "GPL1261", "GPL6246"),
  platform = c("affymetrix_gpl570", "affymetrix_gpl96", "affymetrix_gpl571",
               "affymetrix_gpl6244", "affymetrix_gpl1261", "affymetrix_gpl6246"),
  organism = c("human", "human", "human", "human", "mouse", "mouse"),
  array = c("HG-U133 Plus 2.0", "HG-U133A", "HG-U133A 2.0", "HuGene 1.0 ST",
            "Mouse430 2.0", "MoGene 1.0 ST"),
  stringsAsFactors = FALSE)
STAGE2B_PLATFORM_MAP$h5file <- file.path(
  "data/external/ARCHS4", paste0(STAGE2B_PLATFORM_MAP$gpl, "_expression.h5"))
STAGE2B_H5 <- setNames(STAGE2B_PLATFORM_MAP$h5file, STAGE2B_PLATFORM_MAP$platform)

stage2b_platform <- function(platform) {
  hit <- STAGE2B_PLATFORM_MAP[STAGE2B_PLATFORM_MAP$platform == platform, , drop = FALSE]
  if (nrow(hit) != 1L) stop("unsupported Stage-2b platform: ", platform, call. = FALSE)
  hit
}

codegen_lock_path <- function(store_db = STAGE2_DB) {
  Sys.getenv("CODEGEN_RUN_LOCK", paste0(store_db, ".codegen.lock"))
}

acquire_codegen_lock <- function(store_db = STAGE2_DB) {
  path <- codegen_lock_path(store_db)
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  lock <- filelock::lock(path, timeout = 0)
  if (is.null(lock))
    stop("another Stage-2 codegen run already holds the store lock: ", path,
         call. = FALSE)
  lock
}

stage2_now <- function() format(Sys.time(), "%Y-%m-%d %H:%M:%S")
stage2_json <- function(x, pretty = FALSE)
  as.character(toJSON(x, auto_unbox = TRUE, null = "null", na = "null",
                      digits = NA, pretty = pretty))
stage2_hash <- function(x) digest(x, algo = "sha256", serialize = FALSE)
stage2_id <- function(prefix = "attempt") paste0(
  prefix, "_", substr(stage2_hash(paste(Sys.time(), Sys.getpid(), runif(1))), 1, 20))

# WAL permits concurrent readers but SQLite still has one writer. At rollout
# concurrency (100-180 PSOCK workers), relying on independent busy handlers left
# a rare `database is locked` between an attempt update and terminal promotion.
# Serialize only the millisecond-scale write transactions; model calls and all
# metadata reads remain fully parallel.
stage2_store_write <- function(con, code, timeout_ms = 180000) {
  info <- dbGetInfo(con)
  dbname <- as.character(info$dbname %||% "")
  if (!nzchar(dbname) || identical(dbname, ":memory:")) return(force(code))
  lk <- filelock::lock(paste0(dbname, ".write.lock"), timeout = timeout_ms)
  if (is.null(lk)) stop("timed out acquiring Stage-2 SQLite write lock", call. = FALSE)
  on.exit(filelock::unlock(lk))
  force(code)
}

analysis_id_for <- function(gse, platform, organism)
  paste(toupper(gse), platform, tolower(organism), sep = "__")

parse_analysis_id <- function(x) {
  p <- strsplit(x, "__", fixed = TRUE)[[1]]
  if (length(p) != 3L) stop("invalid analysis_id: ", x, call. = FALSE)
  list(gse = p[[1]], platform = p[[2]], organism = p[[3]])
}

# A cheap, stable fingerprint of the exact unit membership. Codegen depends only
# on WHICH GSMs are in the unit, never on expression values, so the fingerprint
# is membership plus file identity. It deliberately excludes file size and mtime:
# the platform HDF5 files may be periodically re-synced, and a byte-identical
# touch or a same-membership re-processing must NOT invalidate ~74k stored
# designs and force re-paying codegen. True content drift is caught downstream by
# matrix_hash, a sha256 of the actually-loaded unit expression matrix and
# output-affecting probe metadata recorded at execution; result reuse is gated on that hash, so a
# stale fingerprint cannot leak old matrix content.
MATRIX_FINGERPRINT_PREFIX <- "membership_v2:"
matrix_membership_fingerprint <- function(file_identity, gsms)
  paste0(MATRIX_FINGERPRINT_PREFIX,stage2_hash(paste(file_identity,
    paste(sort(unique(gsms)),collapse="\n"),sep="\n")))

matrix_fingerprint <- function(h5file, gsms) {
  fi <- file.info(h5file)
  if (!nrow(fi) || is.na(fi$size)) stop("microarray matrix missing: ", h5file, call. = FALSE)
  matrix_membership_fingerprint(normalizePath(h5file),gsms)
}

# Fingerprints written before membership_v2 included file size and mtime. Merely
# changing the algorithm would make every stored design look stale and re-pay the
# entire codegen pass. Migrate only the materialized artifacts: attempt rows are
# an immutable provenance ledger and deliberately retain their original value.
# Execution reuse remains safe because it always reloads the unit and checks the
# stronger matrix_hash before accepting a prior result.
migrate_stage2_matrix_fingerprints <- function(con, files = STAGE2B_H5) {
  if (!dbExistsTable(con,"de_script")) return(invisible(0L))
  needed <- c("analysis_id","platform","gsms_json","matrix_fingerprint")
  if (!all(needed %in% stage2_table_columns(con,"de_script"))) return(invisible(0L))
  rows <- dbGetQuery(con,"SELECT analysis_id,platform,gsms_json,matrix_fingerprint FROM de_script")
  legacy <- !is.na(rows$matrix_fingerprint) &
    grepl("^[[:xdigit:]]{64}$",rows$matrix_fingerprint)
  if (!any(legacy)) return(invisible(0L))
  identities <- lapply(files,function(h5)
    if (length(h5)==1L && file.exists(h5)) normalizePath(h5) else NULL)
  update_execution <- vapply(c("de_study","de_result"),function(table)
    dbExistsTable(con,table) &&
      all(c("analysis_id","matrix_fingerprint") %in% stage2_table_columns(con,table)),
    logical(1))
  migrated <- 0L
  dbWithTransaction(con,{
    for (i in which(legacy)) {
      identity <- identities[[as.character(rows$platform[[i]])]]
      if (is.null(identity)) next
      gsms <- tryCatch(as.character(fromJSON(rows$gsms_json[[i]])),error=function(e)NULL)
      if (is.null(gsms)) next
      old <- rows$matrix_fingerprint[[i]]
      new <- matrix_membership_fingerprint(identity,gsms)
      n <- dbExecute(con,"UPDATE de_script SET matrix_fingerprint=?
        WHERE analysis_id=? AND matrix_fingerprint=?",
        params=list(new,rows$analysis_id[[i]],old))
      for (table in names(update_execution)[update_execution])
          dbExecute(con,paste0("UPDATE ",table," SET matrix_fingerprint=?
            WHERE analysis_id=? AND matrix_fingerprint=?"),
            params=list(new,rows$analysis_id[[i]],old))
      migrated <- migrated + n
    }
  })
  invisible(migrated)
}

# Read only embedded sample metadata. Codegen calls this, never data/expression.
microarray_unit_membership <- function(h5file, platform, organism, gses = NULL) {
  series <- as.character(rhdf5::h5read(h5file, "meta/samples/series_id"))
  gsms <- as.character(rhdf5::h5read(h5file, "meta/samples/geo_accession"))
  if (!is.null(gses) && length(gses) <= 500L) {
    wanted <- paste(toupper(gses),collapse="|")
    hit <- grepl(paste0("(^|[^A-Za-z0-9])(?:",wanted,
                        ")([^A-Za-z0-9]|$)"),series,ignore.case=TRUE,perl=TRUE)
    series<-series[hit];gsms<-gsms[hit]
  }
  # Avoid constructing one data.frame per million-sample matrix row. Flatten
  # token lists once, retaining the source-row index for the GSM join.
  toks <- strsplit(toupper(series), "[^A-Z0-9]+")
  lens <- lengths(toks)
  flat <- unlist(toks,use.names=FALSE)
  source_i <- rep.int(seq_along(toks),lens)
  keep <- grepl("^GSE[0-9]+$",flat)
  if (!is.null(gses)) keep <- keep & flat %in% toupper(gses)
  if (!any(keep))
    return(data.frame(gse = character(), platform = character(), organism = character(),
                      n_matrix = integer(),
                      stringsAsFactors = FALSE))
  pairs <- unique(data.frame(gse=flat[keep],gsm=gsms[source_i[keep]],
                             stringsAsFactors=FALSE))
  split_gsm <- split(pairs$gsm, pairs$gse)
  data.frame(
    gse = names(split_gsm), platform = platform, organism = organism,
    n_matrix = vapply(split_gsm, length, integer(1)),
    gsms_json = vapply(split_gsm, stage2_json, character(1)),
    stringsAsFactors = FALSE)
}

enumerate_analysis_units <- function(geo_con = NULL, gses = NULL,
                                     files = STAGE2B_H5, min_n = STAGE2_MIN_N,
                                     memberships = NULL) {
  if (is.null(memberships)) {
    have <- files[file.exists(files)]
    if (!length(have)) stop("no Stage-2b microarray matrices found", call. = FALSE)
    memberships <- do.call(rbind, lapply(names(have), function(platform) {
      cfg <- stage2b_platform(platform)
      microarray_unit_membership(have[[platform]], platform, cfg$organism[[1]], gses)
    }))
  }
  if (!nrow(memberships)) return(memberships)
  memberships <- memberships[memberships$n_matrix >= min_n, , drop = FALSE]
  if (!is.null(gses)) memberships <- memberships[
    memberships$gse %in% toupper(gses), , drop = FALSE]
  if (!is.null(geo_con) && nrow(memberships)) {
    # Count samples that join on GSM, not merely matrix-side membership. Batch
    # queries stay under SQLite's parameter limit and avoid point queries.
    geo_gsms<-list();ug<-unique(memberships$gse)
    chunks<-split(ug,ceiling(seq_along(ug)/400L))
    for(ch in chunks){
      q<-paste(rep("?",length(ch)),collapse=",")
      # A few recent gse_gsm rows point at GSM accessions absent from the local
      # gsm snapshot. Joining here keeps enumeration and prepare_analysis_unit()
      # on the same definition of GEO-joinable membership, so a bulk worker is
      # never dispatched a unit that deterministically has zero sample rows.
      z<-dbGetQuery(geo_con,paste0("SELECT m.gse,m.gsm FROM gse_gsm m ",
                    "JOIN gsm s ON s.gsm=m.gsm WHERE m.gse IN (",q,")"),
                    params=as.list(ch))
      if(nrow(z))geo_gsms<-c(geo_gsms,split(z$gsm,z$gse))
    }
    joined<-lapply(seq_len(nrow(memberships)),function(i){
      matrix_gsms<-as.character(fromJSON(memberships$gsms_json[[i]]))
      intersect(matrix_gsms,geo_gsms[[memberships$gse[[i]]]]%||%character())
    })
    memberships$n_matrix<-vapply(joined,length,integer(1))
    memberships$gsms_json<-vapply(joined,function(x)stage2_json(as.list(x)),character(1))
    memberships<-memberships[memberships$n_matrix>=min_n,,drop=FALSE]
  }
  if (!nrow(memberships)) return(memberships)
  memberships$analysis_id <- mapply(analysis_id_for, memberships$gse,
                                    memberships$platform, memberships$organism,
                                    USE.NAMES = FALSE)
  memberships <- memberships[order(memberships$analysis_id), , drop = FALSE]
  rownames(memberships) <- NULL
  memberships
}

unit_h5 <- function(unit, files = STAGE2B_H5) {
  f <- unname(files[[as.character(unit$platform[[1]])]])
  if (is.null(f) || !file.exists(f)) stop("matrix unavailable for ", unit$platform,
                                         call. = FALSE)
  f
}

stage2b_unit_hints <- function(samples, attrs, tri, blocking=NULL) {
  hints<-character()
  if(!is.null(blocking))
    hints<-c(hints,sprintf("mechanical title residue suggests %d groups of %d repeated samples",
                           blocking$n_groups,blocking$k))
  for(k in named_blocks(tri$varying)){
    z<-attr_column(attrs,k);z<-z[z!=ABSENT]
    if(length(z)&&anyDuplicated(z))
      hints<-c(hints,paste0("repeated values in likely unit field `",k,"`"))
  }
  titles<-flatten_ws(samples$title)
  token<-sub("\\s.*$","",titles)
  has_suffix<-grepl("^[A-Za-z]+[0-9]+[A-Za-z]$",token)
  token_base<-paste0(".__unique__",seq_along(token))
  token_base[has_suffix]<-sub("[A-Za-z]$","",token[has_suffix])
  if(sum(table(token_base)>=2L)>=2L)
    hints<-c(hints,"repeated alphanumeric title prefixes with terminal letter suffixes")
  unique(hints)
}

build_stage2b_brief <- function(gse, study, samples, attrs, tri, blocking, unit_hints,
                                n_total, cfg) {
  brief <- build_brief(gse, study, samples, attrs, tri, blocking, archs4 = NULL,
                       mode = "reanalyse")
  marker <- paste0("- Samples: ", nrow(samples))
  availability <- paste0(
    marker, "\n- Platform: ", cfg$gpl[[1]], " (", cfg$array[[1]], ")",
    "\n- Matrix-backed samples: ", nrow(samples), " of ", n_total,
    "; every sample listed below is present in this platform-specific matrix.")
  brief <- sub(marker, availability, brief, fixed = TRUE)
  hint_text<-if(length(unit_hints))paste0(
    "\n- Deterministic repeated-unit warning(s): ",paste(unit_hints,collapse="; "),
    ". `geomine_independent_gsms()` will be rejected for this unit.\n") else ""
  paste0(brief,
    "\n\n## Experimental-unit requirement\n\n",
    "Replication is the number of independently obtained biological units, not the number of GSM arrays. ",
    "Inspect study prose, titles, and characteristics for repeated donors, subjects, animals, cultures, ",
    "cell lines, tissues, time points, aliquots, or technical replicates. The mechanical blocking section ",
    "is only a heuristic: ‘no repeated structure detected’ does not establish that GSMs are independent.\n",
    hint_text)
}

prepare_analysis_unit <- function(geo_con, unit, files = STAGE2B_H5) {
  gse <- as.character(unit$gse[[1]])
  platform <- as.character(unit$platform[[1]])
  cfg <- stage2b_platform(platform)
  org <- as.character(unit$organism[[1]])
  if (!identical(org, cfg$organism[[1]]))
    stop("analysis unit organism disagrees with explicit platform map", call. = FALSE)
  gsms <- if ("gsms_json" %in% names(unit))
    as.character(fromJSON(unit$gsms_json[[1]])) else {
      m <- microarray_unit_membership(unit_h5(unit, files), platform, org, gse)
      if (!nrow(m)) character() else as.character(fromJSON(m$gsms_json[[1]]))
    }
  study <- get_study(geo_con, gse)
  all_samples <- get_samples(geo_con, gse)
  samples <- all_samples[all_samples$gsm %in% gsms & all_samples$gpl == cfg$gpl[[1]],
                         , drop = FALSE]
  samples <- samples[match(gsms[gsms %in% samples$gsm], samples$gsm), , drop = FALSE]
  if (nrow(samples) < STAGE2_MIN_N)
    stop(sprintf("%s has only %d joinable %s samples", gse, nrow(samples), platform),
         call. = FALSE)
  attrs <- sample_attrs(samples)
  tri <- triage_attrs(attrs, nrow(samples))
  blocking <- tryCatch(infer_blocking(samples$title, attrs, tri$varying),
                       error = function(e) NULL)
  unit_hints <- stage2b_unit_hints(samples,attrs,tri,blocking)
  brief <- build_stage2b_brief(gse, study, samples, attrs, tri, blocking,unit_hints,
                               nrow(all_samples), cfg)
  h5 <- unit_h5(unit, files)
  list(analysis_id = as.character(unit$analysis_id[[1]]), gse = gse,
       platform = platform, gpl = cfg$gpl[[1]], organism = org, h5file = h5, study = study,
       samples = samples, attrs = attrs, brief = brief,
       independence_flags=unit_hints,
       brief_hash = stage2_hash(brief),
       matrix_fingerprint = matrix_fingerprint(h5, samples$gsm))
}

# ---------------------------------------------------------------- schema --

stage2_table_columns <- function(con, table) {
  if (!dbExistsTable(con, table)) character() else dbGetQuery(
    con, paste0("PRAGMA table_info(", dbQuoteIdentifier(con, table), ")"))$name
}

migrate_stage2_legacy <- function(con, table, required, forbidden = character()) {
  cols <- stage2_table_columns(con, table)
  if (!length(cols) || (all(required %in% cols) && !any(forbidden %in% cols)))
    return(invisible(FALSE))
  base <- paste0(table, "_legacy_v1")
  dest <- base; i <- 1L
  while (dbExistsTable(con, dest)) { i <- i + 1L; dest <- paste0(base, "_", i) }
  dbExecute(con, paste("ALTER TABLE", dbQuoteIdentifier(con, table), "RENAME TO",
                       dbQuoteIdentifier(con, dest)))
  invisible(TRUE)
}

init_codegen_store <- function(con) {
  migrate_stage2_legacy(con, "de_script", c("analysis_id", "run_id", "code_hash"))
  migrate_stage2_legacy(con, "de_codegen_attempt",
                        c("attempt_id", "run_id", "analysis_id", "brief_hash",
                          "matrix_fingerprint"), forbidden = "gse")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_codegen_run (
      run_id TEXT PRIMARY KEY, model TEXT NOT NULL, effort TEXT NOT NULL,
      design_src TEXT NOT NULL, prompt_hash TEXT NOT NULL, prompt_text TEXT,
      snapshot TEXT NOT NULL, code_revision TEXT, started_at TEXT NOT NULL,
      finished_at TEXT)")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_script (
      analysis_id TEXT PRIMARY KEY, gse TEXT NOT NULL, platform TEXT NOT NULL,
      organism TEXT NOT NULL, n_samples INTEGER, gsms_json TEXT, script TEXT, status TEXT NOT NULL,
      n_contrasts INTEGER NOT NULL DEFAULT 0, run_id TEXT NOT NULL,
      brief_hash TEXT, code_hash TEXT, canonical_hash TEXT,
      matrix_fingerprint TEXT, error TEXT, run_at TEXT NOT NULL)")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_codegen_attempt (
      attempt_id TEXT PRIMARY KEY, run_id TEXT NOT NULL, analysis_id TEXT NOT NULL,
      brief_hash TEXT NOT NULL, matrix_fingerprint TEXT NOT NULL,
      repair_of TEXT, worker_pid INTEGER,
      started_at TEXT, finished_at TEXT, elapsed_s REAL, status TEXT, error TEXT,
      response TEXT)")
  dbExecute(con, "CREATE INDEX IF NOT EXISTS de_codegen_attempt_unit ON de_codegen_attempt(analysis_id)")
  migrate_stage2_matrix_fingerprints(con)
  invisible(con)
}

init_execution_store <- function(con) {
  init_codegen_store(con)
  migrate_stage2_legacy(con, "de_study", c("analysis_id", "canonical_hash"))
  migrate_stage2_legacy(con, "de_result", c("contrast_id", "canonical_hash"))
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_contrast (
      contrast_id TEXT PRIMARY KEY, analysis_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
      contrast_type TEXT NOT NULL, factor TEXT NOT NULL, numerator TEXT NOT NULL,
      denominator TEXT NOT NULL, modifier_factor TEXT, modifier_numerator TEXT,
      modifier_denominator TEXT, interaction_setup_confidence TEXT,
      interaction_question_confidence TEXT, interaction_rationale TEXT,
      strata_json TEXT NOT NULL, adjusters_json TEXT NOT NULL,
      included_gsms_json TEXT NOT NULL, arm_counts_json TEXT NOT NULL,
      arm_sample_counts_json TEXT, experimental_unit_json TEXT,
      dependence_mode TEXT, unit_cells_json TEXT,
      raw_execution_json TEXT NOT NULL, biological_annotation_json TEXT NOT NULL,
      estimand TEXT NOT NULL, canonical_hash TEXT NOT NULL,
      UNIQUE(analysis_id, ordinal))")
  for(spec in c("interaction_setup_confidence TEXT",
                "interaction_question_confidence TEXT","interaction_rationale TEXT",
                "arm_sample_counts_json TEXT","experimental_unit_json TEXT",
                "dependence_mode TEXT","unit_cells_json TEXT")){
    nm<-strsplit(spec," ",fixed=TRUE)[[1]][1]
    if(!nm%in%stage2_table_columns(con,"de_contrast"))
      dbExecute(con,paste("ALTER TABLE de_contrast ADD COLUMN",spec))
  }
  dbExecute(con, "CREATE INDEX IF NOT EXISTS de_contrast_unit ON de_contrast(analysis_id)")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_execution_attempt (
      attempt_id TEXT PRIMARY KEY, run_id TEXT, analysis_id TEXT NOT NULL,
      platform TEXT, organism TEXT, design_src TEXT, execution_src TEXT, snapshot TEXT,
      normalization_src TEXT, scale_class TEXT, normalization_method TEXT,
      normalization_diagnostics_json TEXT,
      canonical_hash TEXT, code_hash TEXT, brief_hash TEXT, matrix_fingerprint TEXT,
      matrix_hash TEXT, worker_pid INTEGER, started_at TEXT, finished_at TEXT,
      elapsed_s REAL, status TEXT, stdout TEXT, stderr TEXT, error TEXT)")
  for (spec in c("platform TEXT","organism TEXT","design_src TEXT",
                 "execution_src TEXT","snapshot TEXT","normalization_src TEXT",
                 "scale_class TEXT","normalization_method TEXT",
                 "normalization_diagnostics_json TEXT")) {
    nm<-strsplit(spec," ",fixed=TRUE)[[1]][1]
    if(!nm%in%stage2_table_columns(con,"de_execution_attempt"))
      dbExecute(con,paste("ALTER TABLE de_execution_attempt ADD COLUMN",spec))
  }
  dbExecute(con, "CREATE INDEX IF NOT EXISTS de_execution_attempt_unit ON de_execution_attempt(analysis_id)")
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_study (
      analysis_id TEXT PRIMARY KEY, gse TEXT NOT NULL, platform TEXT NOT NULL,
      organism TEXT NOT NULL, status TEXT NOT NULL, n_samples INTEGER,
      n_units INTEGER,
      n_contrasts_planned INTEGER NOT NULL, n_contrasts_ok INTEGER NOT NULL,
      canonical_hash TEXT NOT NULL, code_hash TEXT NOT NULL, brief_hash TEXT NOT NULL,
      matrix_fingerprint TEXT NOT NULL, matrix_hash TEXT, execution_src TEXT,
      normalization_src TEXT, scale_class TEXT, normalization_method TEXT,
      normalization_diagnostics_json TEXT,
      output TEXT, error TEXT,
      run_at TEXT NOT NULL)")
  for (spec in c("n_units INTEGER","execution_src TEXT","normalization_src TEXT","scale_class TEXT",
                 "normalization_method TEXT","normalization_diagnostics_json TEXT")) {
    nm<-strsplit(spec," ",fixed=TRUE)[[1]][1]
    if(!nm%in%stage2_table_columns(con,"de_study"))
      dbExecute(con,paste("ALTER TABLE de_study ADD COLUMN",spec))
  }
  dbExecute(con, "
    CREATE TABLE IF NOT EXISTS de_result (
      contrast_id TEXT PRIMARY KEY, analysis_id TEXT NOT NULL, gse TEXT NOT NULL,
      status TEXT NOT NULL, contrast_type TEXT, factor TEXT, numerator TEXT,
      denominator TEXT, n_samples INTEGER, n_units INTEGER, dependence_mode TEXT,
      n_genes INTEGER, n_deg INTEGER,
      n_up INTEGER, n_down INTEGER, top_gene TEXT, top_padj REAL, result_path TEXT,
      canonical_hash TEXT NOT NULL, matrix_fingerprint TEXT NOT NULL,
      matrix_hash TEXT, execution_src TEXT, normalization_src TEXT,
      scale_class TEXT, normalization_method TEXT, error TEXT, run_at TEXT NOT NULL)")
  for (spec in c("n_units INTEGER","dependence_mode TEXT","execution_src TEXT","normalization_src TEXT","scale_class TEXT",
                 "normalization_method TEXT")) {
    nm<-strsplit(spec," ",fixed=TRUE)[[1]][1]
    if(!nm%in%stage2_table_columns(con,"de_result"))
      dbExecute(con,paste("ALTER TABLE de_result ADD COLUMN",spec))
  }
  dbExecute(con, "CREATE INDEX IF NOT EXISTS de_result_unit ON de_result(analysis_id)")
  invisible(con)
}

# Compatibility name for tests and callers that need the complete codegen plus
# execution schema. Production codegen calls init_codegen_store() and therefore
# does not create or populate execution-only tables.
init_stage2_store <- init_execution_store

CODEGEN_TERMINAL <- c("validated", "abstained", "superseries_skipped")

record_codegen_run <- function(con, prompt_hash, prompt_text = NA_character_) {
  revision <- Sys.getenv("GEOMINE_CODE_REVISION", "")
  dbExecute(con, "INSERT OR IGNORE INTO de_codegen_run
    (run_id,model,effort,design_src,prompt_hash,prompt_text,snapshot,code_revision,started_at)
    VALUES (?,?,?,?,?,?,?,?,?)", params=list(STAGE2_RUN_ID,STAGE2_MODEL,STAGE2_EFFORT,
      DESIGN_SRC,prompt_hash,prompt_text,GEOMETADB_SNAPSHOT,revision,stage2_now()))
  stored<-dbGetQuery(con,"SELECT model,effort,design_src,prompt_hash,snapshot,code_revision
    FROM de_codegen_run WHERE run_id=?",params=list(STAGE2_RUN_ID))
  expected<-c(STAGE2_MODEL,STAGE2_EFFORT,DESIGN_SRC,prompt_hash,
              GEOMETADB_SNAPSHOT,revision)
  actual<-vapply(stored[1,],function(x)if(is.na(x))"" else as.character(x),character(1))
  if(!identical(unname(actual),expected))
    stop("GEOMINE_RUN_ID already exists with different Stage-2 provenance: ",
         STAGE2_RUN_ID,call.=FALSE)
  invisible(STAGE2_RUN_ID)
}

finish_codegen_run <- function(con) {
  dbExecute(con,"UPDATE de_codegen_run SET finished_at=? WHERE run_id=?",
            params=list(stage2_now(),STAGE2_RUN_ID))
  invisible(NULL)
}

record_codegen_attempt_start <- function(con, u, prompt_hash, repair_of = NA_character_) {
  id <- stage2_id("codegen")
  stage2_store_write(con, dbWithTransaction(con, {
    dbExecute(con,"UPDATE de_codegen_attempt SET status='stale',finished_at=?,
      error='superseded by a newer attempt' WHERE analysis_id=? AND status='in_progress'",
      params=list(stage2_now(),u$analysis_id))
    dbExecute(con, "INSERT INTO de_codegen_attempt
      (attempt_id,run_id,analysis_id,brief_hash,matrix_fingerprint,repair_of,
       worker_pid,started_at,status) VALUES (?,?,?,?,?,?,?,?,?)",
      params = list(id,STAGE2_RUN_ID,u$analysis_id,u$brief_hash,u$matrix_fingerprint,
                    repair_of,Sys.getpid(),stage2_now(),"in_progress"))
  }))
  list(id = id, started = Sys.time())
}

record_codegen_attempt_finish <- function(con, a, status, response = NA_character_,
                                           error = NA_character_) {
  stage2_store_write(con, dbExecute(con, "UPDATE de_codegen_attempt SET finished_at=?,elapsed_s=?,status=?,error=?,response=?
                  WHERE attempt_id=?", params = list(stage2_now(),
    as.numeric(difftime(Sys.time(), a$started, units = "secs")), status,
    if (is.na(error)) NA else substr(error, 1, 10000), response, a$id)))
}

record_codegen_terminal <- function(con, u, prompt_hash, status, script = NA_character_,
                                    canonical = NULL, error = NA_character_,
                                    clear_attempt_id = NA_character_) {
  code_hash <- if (is.na(script)) NA_character_ else stage2_hash(script)
  canonical_hash <- if (is.null(canonical)) NA_character_ else attr(canonical, "canonical_hash")
  n_contrasts <- if (is.null(canonical)) 0L else length(canonical$contrasts)
  stage2_store_write(con, dbWithTransaction(con, {
    # A transient failure verdict must not destroy a previously validated script,
    # but it must make that artifact non-current. Preserve the script and its
    # provenance while updating status/error: execution and reporting therefore
    # refuse it, and the next codegen pass retries. Terminal verdicts legitimately
    # replace the whole row.
    prior_validated <- !status %in% CODEGEN_TERMINAL &&
      nrow(dbGetQuery(con,"SELECT 1 FROM de_script WHERE analysis_id=?
                          AND script IS NOT NULL AND canonical_hash IS NOT NULL",
                      params=list(u$analysis_id))) == 1L
    if (prior_validated)
      dbExecute(con,"UPDATE de_script SET status=?,error=?,run_at=? WHERE analysis_id=?",
                params=list(status,error,stage2_now(),u$analysis_id))
    else
      dbExecute(con, "INSERT OR REPLACE INTO de_script
        (analysis_id,gse,platform,organism,n_samples,gsms_json,script,status,n_contrasts,
         run_id,brief_hash,code_hash,canonical_hash,matrix_fingerprint,error,run_at)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        params = list(u$analysis_id,u$gse,u$platform,u$organism,nrow(u$samples),
          stage2_json(as.list(u$samples$gsm)),script,status,n_contrasts,STAGE2_RUN_ID,
          u$brief_hash,code_hash,canonical_hash,u$matrix_fingerprint,error,stage2_now()))
    if (!is.na(clear_attempt_id))
      dbExecute(con,"UPDATE de_codegen_attempt SET response=NULL WHERE attempt_id=?",
                params=list(clear_attempt_id))
  }))
  invisible(status)
}

# Stage 3 materializes the queryable execution plan only after reparsing the
# authoritative DSL and checking its canonical hash. Stage 2 never writes these
# duplicated contrast documents.
materialize_execution_plan <- function(con, canonical) {
  canonical_hash <- attr(canonical,"canonical_hash")
  planned_ids <- vapply(canonical$contrasts,function(x)x$contrast_id,character(1))
  existing <- dbGetQuery(con,"SELECT contrast_id,canonical_hash FROM de_contrast
    WHERE analysis_id=?",params=list(canonical$analysis_id))
  if(nrow(existing)==length(planned_ids) &&
     setequal(existing$contrast_id,planned_ids) &&
     all(existing$canonical_hash==canonical_hash))return(invisible(canonical))
  dbWithTransaction(con, {
    dbExecute(con,"DELETE FROM de_contrast WHERE analysis_id=?",
              params=list(canonical$analysis_id))
    for (i in seq_along(canonical$contrasts)) {
      x <- canonical$contrasts[[i]]
      dbExecute(con, "INSERT INTO de_contrast
        (contrast_id,analysis_id,ordinal,contrast_type,factor,numerator,denominator,
         modifier_factor,modifier_numerator,modifier_denominator,
         interaction_setup_confidence,interaction_question_confidence,interaction_rationale,
         strata_json,adjusters_json,included_gsms_json,arm_counts_json,
         arm_sample_counts_json,experimental_unit_json,dependence_mode,unit_cells_json,
         raw_execution_json,biological_annotation_json,estimand,canonical_hash)
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        params = list(x$contrast_id,canonical$analysis_id,i,x$type,x$factor,x$numerator,
          x$denominator,x$modifier_factor %||% NA,x$modifier_numerator %||% NA,
          x$modifier_denominator %||% NA,x$setup_confidence %||% NA,
          x$question_confidence %||% NA,x$interaction_rationale %||% NA,
          stage2_json(x$strata),stage2_json(x$adjusters),
          stage2_json(x$included_gsms),stage2_json(x$arm_counts),
          stage2_json(x$arm_sample_counts),stage2_json(canonical$experimental_unit),
          x$dependence_mode,stage2_json(x$raw_execution$unit_cells),
          stage2_json(x$raw_execution),stage2_json(x$annotation),
          x$annotation$estimand,canonical_hash))
    }
  })
  invisible(canonical)
}

# ----------------------------------------------------------- DSL syntax --

geomine_map <- function(raw, level) structure(list(raw=raw,level=level), class="geomine_map")
geomine_factor <- function(name, source_kind, source_field, map, reference, role,
                           factor_type) structure(list(name=name,source_kind=source_kind,
  source_field=source_field,map=map,reference=reference,role=role,
  factor_type=factor_type), class="geomine_factor")
geomine_unit <- function(name, source_kind, source_field, map) structure(list(
  name=name,source_kind=source_kind,source_field=source_field,map=map),
  class="geomine_unit")
geomine_independent_gsms <- function() structure(list(type="independent_gsms"),
                                                  class="geomine_unit")
geomine_stratum <- function(factor, level) structure(list(factor=factor,level=level),
                                                     class="geomine_stratum")
geomine_context <- function(tissue="", cell="", model="", treatment="", dose="",
                            time="") list(tissue=tissue,cell=cell,model=model,
                                           treatment=treatment,dose=dose,time=time)
geomine_evidence <- function(claims, field, value) structure(list(claims=claims,field=field,value=value),
                                                     class="geomine_evidence")
geomine_annotation <- function(focal_entity, entity_class, action,
                               numerator_description, denominator_description,
                               context, evidence, held_fixed=NULL,
                               nuisance_adjusters=NULL, estimand=NULL) structure(list(focal_entity=focal_entity,
  entity_class=entity_class,action=action,numerator_description=numerator_description,
  denominator_description=denominator_description,held_fixed=held_fixed,
  nuisance_adjusters=nuisance_adjusters,context=context,estimand=estimand,
  evidence=evidence), class="geomine_annotation")
geomine_main_contrast <- function(factor,numerator,denominator,strata=list(),annotation)
  structure(list(type="main",factor=factor,numerator=numerator,denominator=denominator,
                 strata=strata,annotation=annotation), class="geomine_contrast")
geomine_interaction_contrast <- function(factor,numerator,denominator,modifier_factor,
                                         modifier_numerator,modifier_denominator,
                                         setup_confidence,question_confidence,
                                         interaction_rationale,strata=list(),annotation) structure(list(
  type="interaction",factor=factor,numerator=numerator,denominator=denominator,
  modifier_factor=modifier_factor,modifier_numerator=modifier_numerator,
  modifier_denominator=modifier_denominator,setup_confidence=setup_confidence,
  question_confidence=question_confidence,interaction_rationale=interaction_rationale,
  strata=strata,annotation=annotation),
  class="geomine_contrast")
geomine_design <- function(factors, experimental_unit, contrasts, note="")
  structure(list(factors=factors,experimental_unit=experimental_unit,
                 contrasts=contrasts,note=note), class="geomine_design")

DSL_FORMALS <- list(
  geomine_design=c("factors","experimental_unit","contrasts","note"),
  geomine_factor=c("name","source_kind","source_field","map","reference","role","factor_type"),
  geomine_unit=c("name","source_kind","source_field","map"),
  geomine_independent_gsms=character(),
  geomine_map=c("raw","level"), geomine_stratum=c("factor","level"),
  geomine_context=c("tissue","cell","model","treatment","dose","time"),
  geomine_evidence=c("claims","field","value"),
  geomine_annotation=c("focal_entity","entity_class","action","numerator_description",
    "denominator_description","held_fixed","nuisance_adjusters","context","estimand","evidence"),
  geomine_main_contrast=c("factor","numerator","denominator","strata","annotation"),
  geomine_interaction_contrast=c("factor","numerator","denominator","modifier_factor",
    "modifier_numerator","modifier_denominator","setup_confidence","question_confidence",
    "interaction_rationale","strata","annotation"),
  list=NULL,c=NULL)

validate_dsl_ast <- function(node, path="root") {
  if (is.call(node)) {
    head <- node[[1]]
    if (!is.symbol(head) || !as.character(head) %in% names(DSL_FORMALS))
      stop(path, ": forbidden call `", deparse(head), "`", call. = FALSE)
    fun <- as.character(head); args <- as.list(node)[-1]
    tags <- names(args) %||% rep("", length(args))
    if (fun != "list" && fun != "c") {
      if (any(!nzchar(tags))) stop(path, ": all constructor arguments must be named", call.=FALSE)
      if (anyDuplicated(tags)) stop(path, ": duplicate argument", call.=FALSE)
      if (!all(tags %in% DSL_FORMALS[[fun]]))
        stop(path, ": unknown argument(s): ", paste(setdiff(tags,DSL_FORMALS[[fun]]),collapse=", "),
             call.=FALSE)
    }
    for (i in seq_along(args)) validate_dsl_ast(args[[i]], paste0(path,"/",fun,"[",i,"]"))
  } else if (is.expression(node)) {
    if (length(node) != 1L) stop("DSL must contain exactly one expression", call.=FALSE)
    validate_dsl_ast(node[[1]], path)
  } else if (is.symbol(node)) {
    if (!as.character(node) %in% c("NULL","TRUE","FALSE"))
      stop(path, ": symbols are forbidden", call.=FALSE)
  } else if (!is.atomic(node) || length(node) > 1L) {
    stop(path, ": only scalar literals are allowed", call.=FALSE)
  }
  invisible(TRUE)
}

parse_design_dsl <- function(code) {
  ex <- tryCatch(parse(text=code, keep.source=FALSE), error=function(e)
    stop("DSL parse failed: ", conditionMessage(e), call.=FALSE))
  if (length(ex) != 1L) stop("DSL must contain exactly one expression", call.=FALSE)
  validate_dsl_ast(ex)
  env <- new.env(parent=emptyenv())
  for (nm in setdiff(names(DSL_FORMALS),c("list","c")))
    assign(nm,get(nm,envir=.GlobalEnv),envir=env)
  assign("list",base::list,envir=env); assign("c",base::c,envir=env)
  assign("NULL",NULL,envir=env); assign("TRUE",TRUE,envir=env); assign("FALSE",FALSE,envir=env)
  out <- tryCatch(eval(ex[[1]], envir=env), error=function(e)
    stop("DSL construction failed: ",conditionMessage(e),call.=FALSE))
  if (!inherits(out,"geomine_design")) stop("top-level call must be geomine_design",call.=FALSE)
  out
}

scalar_chr <- function(x, field, allow_empty=FALSE) {
  if (!is.character(x) || length(x)!=1L || is.na(x) || (!allow_empty && !nzchar(trimws(x))))
    stop(field," must be one non-empty string",call.=FALSE)
  x
}
as_obj_list <- function(x) if (is.null(x)) list() else if (is.list(x)) x else as.list(x)

factor_source_values <- function(f, samples, attrs) {
  k <- f$source_kind; field <- f$source_field
  if (k == "characteristic") return(attr_column(attrs, field))
  if (k == "title") return(flatten_ws(samples$title))
  if (k == "source_name") return(flatten_ws(samples$source_name_ch1))
  if (k == "treatment_protocol") return(flatten_ws(samples$treatment_protocol_ch1))
  if (k == "sample_column") {
    allowed <- c("organism_ch1","molecule_ch1","gpl")
    if (!field %in% allowed) stop("sample_column source not allowed: ",field,call.=FALSE)
    return(flatten_ws(samples[[field]]))
  }
  stop("unknown source_kind: ",k,call.=FALSE)
}

materialize_factor <- function(f, samples, attrs) {
  raw <- factor_source_values(f,samples,attrs)
  maps <- as_obj_list(f$map)
  map_raw <- vapply(maps,function(x) scalar_chr(x$raw,"map.raw",TRUE),character(1))
  map_level <- vapply(maps,function(x) scalar_chr(x$level,"map.level"),character(1))
  if (anyDuplicated(map_raw)) stop("factor ",f$name," maps a raw value more than once",call.=FALSE)
  missing <- setdiff(unique(raw),map_raw)
  extra <- setdiff(map_raw,unique(raw))
  if (length(missing)) stop("factor ",f$name," has unmapped raw value(s): ",
                            paste(missing,collapse=" | "),call.=FALSE)
  if (length(extra)) stop("factor ",f$name," cites absent raw value(s): ",
                          paste(extra,collapse=" | "),call.=FALSE)
  if (any(map_raw == ABSENT & map_level != ABSENT))
    stop("factor ",f$name," turns missing metadata into a biological level; use an exact title/source map",
         call.=FALSE)
  unname(map_level[match(raw,map_raw)])
}

materialize_experimental_unit <- function(x, samples, attrs, unit=list()) {
  if (!inherits(x,"geomine_unit"))
    stop("experimental_unit must use geomine_unit or geomine_independent_gsms",call.=FALSE)
  if (identical(x$type %||% "","independent_gsms")) {
    flags<-as.character(unit$independence_flags %||% character())
    if(length(flags))stop("geomine_independent_gsms is inconsistent with detected repeated-unit structure: ",
                          paste(flags,collapse="; "),call.=FALSE)
    values <- as.character(samples$gsm)
    return(list(values=values,document=list(type="independent_gsms",name="gsm")))
  }
  name <- scalar_chr(x$name,"experimental_unit.name")
  if (!grepl("^[A-Za-z][A-Za-z0-9_]*$",name))
    stop("experimental_unit.name must be a safe R name",call.=FALSE)
  scalar_chr(x$source_kind,"experimental_unit.source_kind")
  scalar_chr(x$source_field,"experimental_unit.source_field",TRUE)
  values <- materialize_factor(x,samples,attrs)
  if (any(values==ABSENT))
    stop("experimental unit identity is missing for one or more samples; abstain",call.=FALSE)
  levels <- unique(values)
  if (anyDuplicated(make.names(levels)))
    stop("experimental unit levels collide after R make.names()",call.=FALSE)
  list(values=values,document=list(type="mapped",name=name,
    source_kind=x$source_kind,source_field=x$source_field,
    map=lapply(as_obj_list(x$map),unclass),levels=as.list(levels)))
}

unit_cells_for <- function(cd, factor_names) {
  keys <- vapply(seq_len(nrow(cd)),function(i)stage2_hash(stage2_json(list(
    unit=as.character(cd$.unit[[i]]),
    factors=as.list(vapply(factor_names,function(nm)as.character(cd[[nm]][[i]]),
                           character(1)))))),character(1))
  first <- match(unique(keys),keys)
  cell_ids <- paste0("cell_",substr(keys[first],1L,20L))
  exec_cd <- cd[first,,drop=FALSE]
  exec_cd$.gsm <- cell_ids
  exec_cd$.unit <- droplevels(exec_cd$.unit)
  rownames(exec_cd) <- cell_ids
  groups <- lapply(seq_along(first),function(i){
    ii <- which(keys==keys[first[[i]]])
    list(cell_id=cell_ids[[i]],unit=as.character(cd$.unit[[first[[i]]]]),
         gsms=as.list(as.character(cd$.gsm[ii])))
  })
  list(coldata=exec_cd,cells=groups,
       had_technical=any(vapply(groups,function(g)length(g$gsms)>1L,logical(1))))
}

contrast_dependence_mode <- function(cd, fac, num, den, is_interaction=FALSE,
                                     mod=NULL, mn=NULL, md=NULL, had_technical=FALSE) {
  repeats <- table(cd$.unit)
  if (all(repeats<=1L))
    return(if(had_technical)"technical_replicates" else "independent")
  if (is_interaction) {
    target <- cd[[fac]]%in%c(num,den) & cd[[mod]]%in%c(mn,md)
    cells <- paste(as.character(cd[[fac]][target]),as.character(cd[[mod]][target]),sep=".")
    by_unit <- split(cells,as.character(cd$.unit[target]))
    observed <- lapply(by_unit,unique)
    wanted <- c(paste(num,mn,sep="."),paste(den,mn,sep="."),
                paste(num,md,sep="."),paste(den,md,sep="."))
    if (length(observed) && all(vapply(observed,function(z)setequal(z,wanted),logical(1))))
      return("paired_fixed")
    if (length(observed) && all(lengths(observed)==1L)) return("repeated_correlation")
    stop("interaction has partial or irregular repeated experimental units",call.=FALSE)
  }
  target <- cd[[fac]]%in%c(num,den)
  by_unit <- split(as.character(cd[[fac]][target]),as.character(cd$.unit[target]))
  observed <- lapply(by_unit,unique)
  if (length(observed) && all(vapply(observed,function(z)setequal(z,c(num,den)),logical(1))))
    return("paired_fixed")
  if (length(observed) && all(lengths(observed)==1L)) return("repeated_correlation")
  stop("contrast has partial or irregular pairing across experimental units",call.=FALSE)
}

counts_by_unit <- function(cd, fac, levels, mod=NULL, modifier_levels=NULL) {
  if (is.null(mod)) {
    out <- vapply(levels,function(z)length(unique(as.character(cd$.unit[cd[[fac]]==z]))),integer(1))
    names(out) <- levels
    return(out)
  }
  grid<-expand.grid(primary=levels,modifier=modifier_levels,
                    KEEP.OUT.ATTRS=FALSE,stringsAsFactors=FALSE)
  wanted<-paste(grid$primary,grid$modifier,sep=".")
  out <- vapply(seq_len(nrow(grid)),function(i)
    length(unique(as.character(cd$.unit[
      cd[[fac]]==grid$primary[[i]] & cd[[mod]]==grid$modifier[[i]]]))),integer(1))
  names(out)<-wanted
  out
}

canonicalize_design <- function(design, unit) {
  factors <- as_obj_list(design$factors); contrasts <- as_obj_list(design$contrasts)
  if (!length(factors)) stop("design has no factors",call.=FALSE)
  if (!length(contrasts)) stop("design has no contrasts; use #ABSTAIN instead",call.=FALSE)
  fn <- vapply(factors,function(f) scalar_chr(f$name,"factor.name"),character(1))
  if (anyDuplicated(fn)) stop("factor names must be unique",call.=FALSE)
  if (any(!grepl("^[A-Za-z][A-Za-z0-9_]*$",fn))) stop("factor names must be safe R names",call.=FALSE)
  names(factors) <- fn
  cd <- data.frame(.gsm=unit$samples$gsm,stringsAsFactors=FALSE)
  unit_info <- materialize_experimental_unit(design$experimental_unit,
                                             unit$samples,unit$attrs,unit=unit)
  cd$.unit <- factor(unit_info$values,levels=unique(unit_info$values))
  factor_docs <- vector("list",length(factors)); names(factor_docs)<-fn
  for (nm in fn) {
    f <- factors[[nm]]
    if (!inherits(f,"geomine_factor")) stop(nm," is not geomine_factor",call.=FALSE)
    scalar_chr(f$source_kind,paste0(nm,".source_kind")); scalar_chr(f$source_field,paste0(nm,".source_field"),TRUE)
    ref <- scalar_chr(f$reference,paste0(nm,".reference"))
    role <- scalar_chr(f$role,paste0(nm,".role"))
    if (!role %in% c("primary","adjuster")) stop(nm," has invalid role",call.=FALSE)
    ft <- scalar_chr(f$factor_type,paste0(nm,".factor_type"))
    allowed_ft <- c("treatment","genotype","disease_status","time","dose","cell_type",
                    "tissue","biological_state","environmental_exposure","sex","age",
                    "donor","subject","batch","other")
    if (!ft %in% allowed_ft) stop(nm," has invalid factor_type",call.=FALSE)
    vals <- materialize_factor(f,unit$samples,unit$attrs)
    lev <- unique(vapply(as_obj_list(f$map),function(x)x$level,character(1)))
    if (anyDuplicated(make.names(lev)))
      stop(nm," has factor levels that collide after R make.names(); use distinct alphanumeric level names",
           call.=FALSE)
    if (!ref %in% lev) stop(nm," reference is not mapped",call.=FALSE)
    cd[[nm]] <- factor(vals,levels=c(ref,setdiff(lev,ref)))
    factor_docs[[nm]] <- list(name=nm,source_kind=f$source_kind,
      source_field=f$source_field,map=lapply(as_obj_list(f$map),unclass),reference=ref,
      role=role,factor_type=ft,levels=levels(cd[[nm]]))
  }
  adjusters <- fn[vapply(factor_docs,function(f)f$role=="adjuster",logical(1))]
  primary <- setdiff(fn,adjusters)
  outc <- vector("list",length(contrasts)); ids <- character()
  for (i in seq_along(contrasts)) {
    x <- contrasts[[i]]
    if (!inherits(x,"geomine_contrast")) stop("contrast ",i," has wrong constructor",call.=FALSE)
    fac <- scalar_chr(x$factor,paste0("contrast ",i," factor"))
    if (!fac %in% primary) stop("contrast factor must have primary role: ",fac,call.=FALSE)
    num <- scalar_chr(x$numerator,"numerator"); den <- scalar_chr(x$denominator,"denominator")
    if (ABSENT %in% c(num,den)) stop("NA may not be a contrast side",call.=FALSE)
    if (!all(c(num,den)%in%levels(cd[[fac]]))) stop("contrast level is unreachable",call.=FALSE)
    if (den != factor_docs[[fac]]$reference)
      stop("contrast denominator must equal the factor reference",call.=FALSE)
    strata <- lapply(as_obj_list(x$strata),function(s){
      if (!inherits(s,"geomine_stratum")) stop("invalid stratum",call.=FALSE)
      if (!s$factor %in% primary || s$factor==fac) stop("strata must name another primary factor",call.=FALSE)
      if (!s$level %in% levels(cd[[s$factor]])) stop("unreachable stratum",call.=FALSE)
      list(factor=s$factor,level=s$level)
    })
    sf <- vapply(strata,function(s)s$factor,character(1))
    if (anyDuplicated(sf)) stop("duplicate stratum factor",call.=FALSE)
    is_interaction <- identical(x$type,"interaction")
    mod <- NULL
    if (is_interaction) {
      mod <- scalar_chr(x$modifier_factor,"modifier_factor")
      if (!mod %in% primary || mod==fac) stop("modifier must be another primary factor",call.=FALSE)
      mn <- scalar_chr(x$modifier_numerator,"modifier_numerator")
      md <- scalar_chr(x$modifier_denominator,"modifier_denominator")
      if (ABSENT %in% c(mn,md) || !all(c(mn,md)%in%levels(cd[[mod]])))
        stop("invalid interaction modifier levels",call.=FALSE)
      if (md != factor_docs[[mod]]$reference)
        stop("interaction modifier denominator must equal its reference",call.=FALSE)
      setup_confidence<-scalar_chr(x$setup_confidence,"interaction setup_confidence")
      question_confidence<-scalar_chr(x$question_confidence,"interaction question_confidence")
      rationale<-scalar_chr(x$interaction_rationale,"interaction_rationale")
      if(setup_confidence!="high"||question_confidence!="high")
        stop("interaction requires high confidence in both setup and biological question; use regular contrasts otherwise",
             call.=FALSE)
      if(length(gregexpr("[.!?]",rationale)[[1]])!=1L)
        stop("interaction_rationale must be one sentence",call.=FALSE)
    }
    required_fixed <- setdiff(primary,c(fac,if(is_interaction)mod else character()))
    if (!setequal(sf,required_fixed)) stop("every other primary factor must be held fixed exactly once",call.=FALSE)
    keep <- rep(TRUE,nrow(cd)); for(s in strata) keep <- keep & as.character(cd[[s$factor]])==s$level
    subcd <- droplevels(cd[keep,,drop=FALSE])
    contrast_adjusters<-adjusters[vapply(adjusters,function(a)
      nlevels(droplevels(subcd[[a]]))>1L,logical(1))]
    used_factors<-unique(c(fac,if(is_interaction)mod else character(),sf,contrast_adjusters))
    unit_cells<-unit_cells_for(subcd,used_factors)
    exec_cd<-unit_cells$coldata
    dependence_mode<-contrast_dependence_mode(exec_cd,fac,num,den,is_interaction,
      mod,if(is_interaction)mn else NULL,if(is_interaction)md else NULL,
      unit_cells$had_technical)
    if (dependence_mode=="paired_fixed") {
      # Unit fixed effects already absorb covariates that are constant within
      # each unit. Keeping such columns would make the paired model aliased.
      contrast_adjusters<-contrast_adjusters[vapply(contrast_adjusters,function(a)
        any(vapply(split(as.character(subcd[[a]]),as.character(subcd$.unit)),
                   function(z)length(unique(z))>1L,logical(1))),logical(1))]
    }
    used_factors<-unique(c(fac,if(is_interaction)mod else character(),sf,contrast_adjusters))
    if (is_interaction) {
      if (nlevels(exec_cd[[fac]])!=2L || nlevels(exec_cd[[mod]])!=2L)
        stop("interaction support is restricted to an exact 2x2",call.=FALSE)
      cell <- base::interaction(as.character(subcd[[fac]]),as.character(subcd[[mod]]),drop=TRUE)
      wanted <- c(paste(num,mn,sep="."),paste(den,mn,sep="."),
                  paste(num,md,sep="."),paste(den,md,sep="."))
      sample_counts <- as.integer(table(cell)[wanted]); sample_counts[is.na(sample_counts)]<-0L
      names(sample_counts)<-wanted
      counts <- counts_by_unit(exec_cd,fac,c(num,den),mod,c(mn,md))[wanted]
      if (any(counts < STAGE2_MIN_REP))
        stop("interaction requires >=2 independent experimental units in all four cells",call.=FALSE)
      terms <- c(contrast_adjusters,paste0(fac,"*",mod))
    } else {
      tb <- table(subcd[[fac]])
      sample_counts <- c(numerator=unname(tb[num]),denominator=unname(tb[den]))
      sample_counts[is.na(sample_counts)]<-0L
      uc <- counts_by_unit(exec_cd,fac,c(num,den))
      counts <- c(numerator=unname(uc[num]),denominator=unname(uc[den]))
      if (any(counts < STAGE2_MIN_REP))
        stop("main contrast requires >=2 independent experimental units per arm",call.=FALSE)
      terms <- c(contrast_adjusters,fac)
    }
    if (dependence_mode=="paired_fixed") terms<-c(".unit",terms)
    formula <- as.formula(paste("~",paste(terms,collapse=" + ")))
    mm <- tryCatch(model.matrix(formula,exec_cd),error=function(e)stop("model matrix: ",conditionMessage(e),call.=FALSE))
    if (qr(mm)$rank < ncol(mm)) stop("formula is rank deficient (aliased design)",call.=FALSE)
    ann <- validate_contrast_annotation(x$annotation,unit,factor_docs,fac,num,den,
                                        if(is_interaction)mod else NULL,
                                        if(is_interaction)mn else NULL,
                                        if(is_interaction)md else NULL,strata,contrast_adjusters,
                                        if(is_interaction)rationale else NULL)
    spec <- list(analysis_id=unit$analysis_id,type=x$type,factor=fac,numerator=num,
      denominator=den,modifier_factor=if(is_interaction)mod else NULL,
      modifier_numerator=if(is_interaction)mn else NULL,
      modifier_denominator=if(is_interaction)md else NULL,strata=strata,adjusters=as.list(contrast_adjusters))
    if(is_interaction){
      spec$setup_confidence<-setup_confidence
      spec$question_confidence<-question_confidence
      spec$interaction_rationale<-rationale
    }
    raw_exec <- list(factors=unname(factor_docs[used_factors]),
      experimental_unit=unit_info$document,dependence_mode=dependence_mode,
      unit_cells=unit_cells$cells,
      block=if(dependence_mode=="repeated_correlation")".unit" else NULL,
      formula=paste(deparse(formula),collapse=" "))
    identity<-c(spec,list(included_gsms=as.list(subcd$.gsm),raw_execution=raw_exec))
    cid <- paste0("ctr_",substr(stage2_hash(stage2_json(identity)),1,24))
    if (cid %in% ids) stop("duplicate contrast identity",call.=FALSE); ids<-c(ids,cid)
    outc[[i]] <- c(spec,list(contrast_id=cid,included_gsms=as.list(subcd$.gsm),
                             arm_counts=as.list(counts),
                             arm_sample_counts=as.list(sample_counts),
                             n_units=length(unique(as.character(exec_cd$.unit))),
                             dependence_mode=dependence_mode,
                             raw_execution=raw_exec,annotation=ann))
  }
  # Within every main-effect stratum, all replicated non-reference levels are
  # planned. This makes multi-group contrast loss a validation error rather than
  # an apparently successful but incomplete study.
  main_i<-which(vapply(outc,function(x)x$type=="main",logical(1)))
  if(length(main_i)){
    keys<-vapply(outc[main_i],function(x)paste(x$factor,stage2_json(x$strata),sep="|"),character(1))
    for(k in unique(keys)){
      ix<-main_i[keys==k];first<-outc[[ix[[1]]]]
      keep<-rep(TRUE,nrow(cd));for(s in first$strata)keep<-keep&as.character(cd[[s$factor]])==s$level
      zcd<-cd[keep,,drop=FALSE]
      lev<-levels(zcd[[first$factor]])
      unit_n<-counts_by_unit(zcd,first$factor,lev)
      expected<-setdiff(names(unit_n)[unit_n>=STAGE2_MIN_REP],
                        c(factor_docs[[first$factor]]$reference,ABSENT))
      actual<-vapply(outc[ix],function(x)x$numerator,character(1))
      if(!setequal(expected,actual))stop("multi-group design must plan every replicated non-reference level",call.=FALSE)
    }
  }
  canonical <- list(schema=DESIGN_SRC,analysis_id=unit$analysis_id,gse=unit$gse,
    platform=unit$platform,organism=unit$organism,
    experimental_unit=unit_info$document,
    n_units=length(unique(unit_info$values)),factors=unname(factor_docs),
    contrasts=outc,note=as.character(design$note %||% ""))
  cj <- stage2_json(canonical)
  attr(canonical,"canonical_json") <- cj
  attr(canonical,"canonical_hash") <- stage2_hash(cj)
  canonical
}

validate_contrast_annotation <- function(a,unit,fdocs,fac,num,den,mod,mn,md,strata,adjusters,
                                         interaction_rationale=NULL) {
  if (!inherits(a,"geomine_annotation")) stop("contrast annotation is required",call.=FALSE)
  one <- function(n,empty=FALSE) scalar_chr(a[[n]],paste0("annotation.",n),empty)
  entity <- one("focal_entity"); cls <- one("entity_class"); action <- one("action")
  allowed_cls <- c("gene","compound","disease","environmental_exposure","biological_state","other")
  allowed_action <- c("knockout","knockdown","overexpression","inhibition","activation",
                      "exposure","treatment","case","recovery","time_change","dose_change","other")
  if (!cls%in%allowed_cls) stop("invalid entity_class",call.=FALSE)
  if (!action%in%allowed_action) stop("invalid action",call.=FALSE)
  nd <- one("numerator_description"); dd <- one("denominator_description")
  sf <- vapply(strata,function(s)s$factor,character(1))
  supplied_held <- as.character(unlist(a$held_fixed,use.names=FALSE))
  supplied_nuis <- as.character(unlist(a$nuisance_adjusters,use.names=FALSE))
  if (!is.null(a$held_fixed) && !setequal(supplied_held,sf))
    stop("annotation held_fixed must equal executable strata",call.=FALSE)
  if (!is.null(a$nuisance_adjusters) && !setequal(supplied_nuis,adjusters))
    stop("annotation nuisance_adjusters must equal executable adjusters",call.=FALSE)
  # These are properties of the executable contrast, not model judgements.
  held <- sf; nuis <- adjusters
  ctx <- a$context
  if (!is.list(ctx) || !setequal(names(ctx),c("tissue","cell","model","treatment","dose","time")))
    stop("annotation context is invalid",call.=FALSE)
  ctx <- lapply(ctx,function(x)scalar_chr(x,"context value",TRUE))
  ev <- lapply(as_obj_list(a$evidence),function(e){
    if (!inherits(e,"geomine_evidence")) stop("evidence must use geomine_evidence",call.=FALSE)
    claims<-as.character(unlist(e$claims,use.names=FALSE))
    allowed_claims<-c("factor_type","focal_entity","entity_class","action",
      "numerator_description","denominator_description",paste0("context.",names(ctx)))
    if(!is.null(mod))allowed_claims<-c(allowed_claims,"interaction_setup",
                                      "interaction_question","interaction_rationale")
    if(!length(claims)||any(!claims%in%allowed_claims))
      stop("evidence has missing or invalid claim links",call.=FALSE)
    field <- scalar_chr(e$field,"evidence.field"); value <- scalar_chr(e$value,"evidence.value")
    study_fields <- c(study.title="title",study.summary="summary",
                      study.overall_design="overall_design")
    sample_fields <- c(sample.title="title",sample.source_name="source_name_ch1",
      sample.treatment_protocol="treatment_protocol_ch1",
      sample.organism="organism_ch1",sample.gpl="gpl")
    grounded <- if (field %in% names(study_fields)) {
      grepl(value,flatten_ws(unit$study[[study_fields[[field]]]]),fixed=TRUE)
    } else if (field %in% names(sample_fields)) {
      any(flatten_ws(unit$samples[[sample_fields[[field]]]])==value)
    } else if (startsWith(field,"characteristic.")) {
      key <- sub("^characteristic\\.","",field)
      attr_keys <- unique(unlist(lapply(unit$attrs,names),use.names=FALSE))
      if (!nzchar(key) || !key %in% attr_keys)
        stop("unknown evidence field identifier: ",field,call.=FALSE)
      any(attr_column(unit$attrs,key)==value)
    } else {
      stop("unknown evidence field identifier: ",field,call.=FALSE)
    }
    if (!grounded) stop("evidence field/value is not verbatim in its cited metadata: ",
                        field," = ",value,call.=FALSE)
    list(claims=as.list(claims),field=field,value=value)
  })
  if (!length(ev)) stop("at least one grounded evidence item is required",call.=FALSE)
  required_claims<-c("factor_type","focal_entity","entity_class","action",
                     "numerator_description","denominator_description")
  if(!is.null(mod))required_claims<-c(required_claims,"interaction_setup",
    "interaction_question","interaction_rationale")
  nonempty_context<-names(ctx)[vapply(ctx,nzchar,logical(1))]
  if(length(nonempty_context))
    required_claims<-c(required_claims,paste0("context.",nonempty_context))
  covered_claims<-unique(unlist(lapply(ev,function(e)e$claims),use.names=FALSE))
  if(!all(required_claims%in%covered_claims))
    stop("normalized claim(s) lack linked verbatim evidence: ",
         paste(setdiff(required_claims,covered_claims),collapse=", "),call.=FALSE)
  if(!is.null(interaction_rationale) &&
     !any(vapply(ev,function(e)"interaction_rationale"%in%unlist(e$claims),logical(1))))
    stop("interaction rationale lacks linked verbatim evidence",call.=FALSE)
  semantics <- if (is.null(mod))
    paste0(num," minus ",den) else
    paste0("(",num," - ",den," under ",mn,") - (",num," - ",den," under ",md,")")
  expected_est <- if (is.null(mod)) paste0(
    "Compare ",nd," [",num,"] against ",dd," [",den,
    "]; positive log2FC means higher expression in ",nd,".") else paste0(
    "Estimate (",nd," [",num,"] minus ",dd," [",den,"] under ",mn,
    ") minus (",nd," [",num,"] minus ",dd," [",den,"] under ",md,
    "); positive log2FC means the primary effect is larger under ",mn," than ",md,".")
  if (!is.null(a$estimand) && !identical(a$estimand,expected_est))
    stop("estimand does not exactly match the mechanically directed template; expected: ",
         expected_est,call.=FALSE)
  est <- expected_est
  list(factor_type=fdocs[[fac]]$factor_type,focal_entity=entity,entity_class=cls,
       action=action,numerator_description=nd,denominator_description=dd,
       held_fixed=as.list(held),nuisance_adjusters=as.list(nuis),organism=unit$organism,
       context=ctx,estimand=est,evidence=ev,interaction_semantics=if(is.null(mod))NULL else semantics,
       interaction_rationale=interaction_rationale,
       positive_log2fc=paste0("Higher expression in ",nd," than ",dd))
}

validate_stored_design <- function(code,unit) canonicalize_design(parse_design_dsl(code),unit)

ABSTAIN_RE <- "^\\s*#\\s*ABSTAIN\\s*:"
is_stage2_abstention <- function(x) grepl(ABSTAIN_RE,x)
stage2_abstain_reason <- function(x) trimws(sub(ABSTAIN_RE,"",strsplit(x,"\n",fixed=TRUE)[[1]][1]))
strip_code_fences <- function(x) trimws(gsub("```[rR]?|```","",x))
