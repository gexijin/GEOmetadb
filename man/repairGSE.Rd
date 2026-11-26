\name{repairGSE}
\alias{repairGSE}
\alias{findIncompleteGSE}
\title{Bring sample links of existing series in line with GEO}
\description{
  \code{findIncompleteGSE} lists series that are present in \code{gse} but
  whose sample links disagree with GEO: those with no \code{gse_gsm} rows at all
  (\code{nolink}), those with \code{gse_gsm} rows pointing at a sample accession
  absent from \code{gsm} (\code{dangling}) and, when \code{cache} holds GEO's
  sample counts, those with some links but fewer than GEO lists (\code{short})
  or more than GEO lists (\code{extra}). \code{geo_empty} names the
  \code{nolink} series that GEO itself lists with no samples (expected).

  \code{repairGSE} re-harvests such series from GEO and inserts the rows that
  are missing from \code{gsm}, \code{gpl}, \code{gse_gsm}, \code{gse_gpl} and
  \code{geoConvert}, using the same conventions as \code{\link{loadHarvest}}.
  With \code{prune = TRUE} it also deletes \code{gse_gsm} links (and their
  series-sample \code{geoConvert} edges) to samples GEO no longer lists under
  the series, but only when the re-harvested sample list has exactly GEO's
  current sample count; \code{gsm} rows are never deleted. The \code{gse} row
  itself is never modified. Running it twice changes nothing the second time.
  Series that GEO lists with zero samples (e.g. withdrawn series or
  sample-less reanalyses) harvest to nothing and are left as they are.

  GEO's per-series sample count (\code{esummary} \code{n_samples}) is cached
  by \code{\link{enrichGSE}} in \code{enrich_cache.sqlite}; without it only the
  \code{nolink} and \code{dangling} checks run, and nothing is pruned.

  \code{\link{loadHarvest}} skips any series already present, so a series loaded
  without its samples is never completed by a normal update.
  \code{\link{updateGEOmetadb}} therefore calls \code{repairGSE} on every run.
}
\usage{
findIncompleteGSE(con, cache = NULL)
repairGSE(db = file.path("data", "GEOmetadb_update.sqlite"),
          accessions = NULL,
          cache = file.path(dirname(db), "enrich_cache.sqlite"),
          prune = TRUE, batch = 150L, cores = 8L,
          source = c("ftp", "cgi"), api_key = Sys.getenv("NCBI_API_KEY"),
          log_file = NULL, verbose = TRUE)
}
\arguments{
  \item{con}{An open \code{DBIConnection} to a GEOmetadb database.}
  \item{cache}{Path of the \code{enrichGSE} cache holding GEO's sample count
    per series, or \code{NULL}.}
  \item{db}{Path of the working-copy SQLite database to repair.}
  \item{accessions}{Series to repair. \code{NULL} (default) uses every series
    reported by \code{findIncompleteGSE}.}
  \item{prune}{Delete links to samples GEO no longer lists under a series
    (default \code{TRUE}); pruned pairs are written to \code{repair_pruned.tsv}
    next to \code{log_file}.}
  \item{batch}{Series fetched per database commit.}
  \item{cores}{Parallel FTP fetches (macOS: needs
    \code{OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES} set before R starts, or it
    falls back to 1).}
  \item{source}{\code{"ftp"} (default) or \code{"cgi"}; as in
    \code{\link{updateGEOmetadb}}.}
  \item{api_key}{NCBI API key (used only by the CGI path).}
  \item{log_file}{Optional file that progress lines are appended to.}
  \item{verbose}{If \code{TRUE}, print progress.}
}
\value{
  \code{findIncompleteGSE}: a list of character vectors \code{nolink} and
  \code{dangling}, plus \code{short}, \code{extra} and \code{geo_empty} when
  \code{cache} has GEO's sample counts.

  \code{repairGSE}: invisibly, a list with \code{tried} (accessions),
  \code{repaired} (number of series GEO returned samples for), \code{failed}
  (accessions whose fetch failed), \code{empty} (accessions GEO lists with no
  samples), \code{inserted} (row counts per table, plus \code{pruned} links) and \code{remaining}
  (\code{findIncompleteGSE} after the repair).
}
\seealso{\code{\link{updateGEOmetadb}}, \code{\link{loadHarvest}},
  \code{\link{harvestGSE}}}
\examples{
\dontrun{
library(RSQLite)
con <- dbConnect(SQLite(), "data/GEOmetadb_update.sqlite")
str(findIncompleteGSE(con, "data/enrich_cache.sqlite"))
dbDisconnect(con)
repairGSE("data/GEOmetadb_update.sqlite")
}
}
\keyword{database}
