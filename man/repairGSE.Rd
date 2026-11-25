\name{repairGSE}
\alias{repairGSE}
\alias{findIncompleteGSE}
\title{Complete series that are in the database without their samples}
\description{
  \code{findIncompleteGSE} lists series that are present in \code{gse} but
  incomplete: those with no \code{gse_gsm} rows at all (\code{nolink}), and
  those with \code{gse_gsm} rows pointing at a sample accession absent from
  \code{gsm} (\code{dangling}).

  \code{repairGSE} re-harvests such series from GEO and inserts only the rows
  that are missing from \code{gsm}, \code{gpl}, \code{gse_gsm}, \code{gse_gpl}
  and \code{geoConvert}, using the same conventions as \code{\link{loadHarvest}}.
  The \code{gse} row itself is never modified. It is additive and idempotent:
  running it twice inserts nothing the second time. Series that GEO lists with
  zero samples (e.g. withdrawn series or sample-less reanalyses) harvest to
  nothing and are left as they are.

  \code{\link{loadHarvest}} skips any series already present, so a series loaded
  without its samples is never completed by a normal update.
  \code{\link{updateGEOmetadb}} therefore calls \code{repairGSE} on every run.
}
\usage{
findIncompleteGSE(con)
repairGSE(db = file.path("data", "GEOmetadb_update.sqlite"),
          accessions = NULL, batch = 150L, cores = 8L,
          source = c("ftp", "cgi"), api_key = Sys.getenv("NCBI_API_KEY"),
          log_file = NULL, verbose = TRUE)
}
\arguments{
  \item{con}{An open \code{DBIConnection} to a GEOmetadb database.}
  \item{db}{Path of the working-copy SQLite database to repair.}
  \item{accessions}{Series to repair. \code{NULL} (default) uses every series
    reported by \code{findIncompleteGSE}.}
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
  \code{findIncompleteGSE}: a list with character vectors \code{nolink} and
  \code{dangling}.

  \code{repairGSE}: invisibly, a list with \code{tried} (accessions),
  \code{repaired} (number of series GEO returned samples for), \code{failed}
  (accessions whose fetch failed), \code{empty} (accessions GEO lists with no
  samples), \code{inserted} (row counts per table) and \code{remaining}
  (\code{findIncompleteGSE} after the repair).
}
\seealso{\code{\link{updateGEOmetadb}}, \code{\link{loadHarvest}},
  \code{\link{harvestGSE}}}
\examples{
\dontrun{
library(RSQLite)
con <- dbConnect(SQLite(), "data/GEOmetadb_update.sqlite")
str(findIncompleteGSE(con))
dbDisconnect(con)
repairGSE("data/GEOmetadb_update.sqlite")
}
}
\keyword{database}
