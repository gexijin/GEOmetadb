\name{updateGEOmetadb}
\alias{updateGEOmetadb}
\title{Update a local GEOmetadb database with new GEO series}
\description{
  One-call orchestrator that brings a local GEOmetadb SQLite snapshot up to date
  with current NCBI GEO. It (1) discovers GSE series present in GEO but missing
  from the database (via \code{\link{discoverNewGSE}}), (2) harvests them from
  the GEO FTP mirror in parallel batches, and (3) loads them into a
  \emph{working copy} of the database (via \code{\link{loadHarvest}}), and
  (4) by default enriches it with \code{\link{enrichGSE}}: BioProject and SRA
  study accessions, PubMed IDs merged from NCBI for \emph{all} series (so papers
  linked after a series was first harvested are picked up), and the papers'
  title, abstract and MeSH terms. After enriching it (5) runs
  \code{\link{repairGSE}}, which brings the sample links of series already in
  the database in line with GEO's current sample counts.

  The operation is additive, resumable, and idempotent: the source database is
  never modified (it is copied to \code{db_out} on first run), and because
  \code{loadHarvest} skips series already present, a killed run is safe to
  simply re-run -- the database itself is the resume state.
}
\usage{
updateGEOmetadb(target = Inf,
                db_out = file.path("data", "GEOmetadb_update.sqlite"),
                db_src = file.path("data", "GEOmetadb.sqlite"),
                batch = 150L, cores = 8L, skip = 500L,
                source = c("ftp", "cgi"), discover = TRUE, worklist = NULL,
                scratch = Sys.getenv("SCRATCH_DIR", unset = tempdir()),
                api_key = Sys.getenv("NCBI_API_KEY"), enrich = TRUE,
                repair = TRUE, verbose = TRUE)
}
\arguments{
  \item{target}{Number of series to load before stopping. Default \code{Inf}
    loads all available new series.}
  \item{db_out}{Working copy that receives new records. Created by copying
    \code{db_src} on first run; never the source itself.}
  \item{db_src}{Source snapshot, copied to \code{db_out} if that does not exist.}
  \item{batch}{Series fetched per database commit (default 150).}
  \item{cores}{Parallel FTP fetches (default 8). Ignored for \code{source="cgi"},
    which fetches serially to be gentle on the throttled CGI service.}
  \item{skip}{Newest N accessions to hold back, avoiding the FTP frontier that
    may not be mirrored yet (default 500). Use \code{skip=0} for a final frontier
    sweep once GEO has mirrored the newest series.}
  \item{source}{\code{"ftp"} (bulk, primary) or \code{"cgi"} (gentle backup pass
    that reads the live database and recovers accessions FTP could not serve).}
  \item{discover}{If \code{TRUE} (and \code{worklist} is not given), refresh the
    new-GSE worklist with \code{\link{discoverNewGSE}} before harvesting.}
  \item{worklist}{Optional path to an explicit accession list (one per line),
    overriding discovery -- e.g. a \code{failed.txt} from a previous run.}
  \item{scratch}{Directory for the worklist, per-run checkpoint
    (\code{harvested_done.txt}), and log. Defaults to \code{$SCRATCH_DIR} or a
    temporary directory.}
  \item{api_key}{NCBI API key (used only by discovery; FTP harvest ignores it).
    Defaults to the \code{NCBI_API_KEY} environment variable.}
  \item{enrich}{If \code{TRUE} (default), run
    \code{enrichGSE(db_out, refresh_pubmed_id = TRUE)} after loading, even when
    no new series were found. On a full database this adds about 40 minutes
    (an \code{esummary} request for every series); a second run the same day
    is incremental because the fetch cache (\code{enrich_cache.sqlite} next to
    \code{db_out}) is still fresh. A failure is logged and does not affect the
    loaded series; rerun \code{inst/scripts/run_update.R --steps=enrich,finalize} to resume. Use
    \code{FALSE} for quick test runs.}
  \item{repair}{If \code{TRUE} (default), run \code{\link{repairGSE}} after
    enriching: series already in the database with no \code{gse_gsm} rows,
    \code{gse_gsm} rows pointing at samples missing from \code{gsm}, or a link
    count different from GEO's sample count (cached by \code{enrichGSE}) are
    re-harvested; missing rows are inserted and links to samples GEO no longer
    lists under the series are removed. \code{loadHarvest} skips
    series already present, so without this a series loaded without its samples
    would never be completed. Series GEO lists with zero samples are re-checked
    on every run (a few hundred small FTP files, a minute or two).}
  \item{verbose}{If \code{TRUE}, progress is printed as well as logged.}
}
\details{
  Harvesting uses the batch (\code{mclapply}) path deliberately. On macOS the
  \code{mclapply} workers fork, and forks crash in objc/CoreFoundation during
  libcurl initialization unless \code{OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES} is
  present in the environment \emph{before R starts}. When that variable is
  missing on macOS and \code{cores > 1}, this function warns and falls back to
  serial fetching so it never hits the crash; for full parallelism, start R with
  the variable set, or use the \code{inst/scripts/run_update.R} wrapper, which
  sets it and re-execs automatically.

  If the working database lives under a Spotlight-indexed directory on macOS,
  exclude it once with \code{touch <db_dir>/.metadata_never_index}; otherwise the
  indexer can thrash the disk re-indexing the large file on every commit.
}
\value{
  Invisibly, a list with \code{added_series}, \code{added_samples},
  \code{total_series} (count in \code{db_out} after the run), \code{db},
  \code{repair} (the value of \code{\link{repairGSE}}, or \code{NULL}), and
  \code{enrich} (the value of \code{\link{enrichGSE}}, or \code{NULL} if it
  was skipped or failed).
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{discoverNewGSE}}, \code{\link{harvestGSE}},
  \code{\link{loadHarvest}}, \code{\link{repairGSE}}, \code{\link{enrichGSE}},
  \code{\link{finalizeGEOmetadb}}}
\examples{
\dontrun{
## On macOS, set this in the environment BEFORE starting R:
##   OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
Sys.setenv(NCBI_API_KEY = "your_key")   # speeds up discovery only

## Discover and harvest all new series into the working copy:
updateGEOmetadb(target = Inf)

## Gentle backup pass over accessions FTP could not serve:
updateGEOmetadb(worklist = "failed.txt", source = "cgi", cores = 1,
                discover = FALSE)

## Quick test run without the (slow, all-series) enrichment step:
updateGEOmetadb(target = 2, enrich = FALSE)
}
}
