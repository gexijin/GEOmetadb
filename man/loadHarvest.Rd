\name{loadHarvest}
\alias{loadHarvest}
\title{Load harvested GEO records into a GEOmetadb database}
\description{
  Writes a batch of harvested records (from \code{\link{harvestGSE}}) into an
  open GEOmetadb SQLite connection -- the \code{gse}, \code{gsm}, \code{gpl},
  \code{gse_gsm}, \code{gse_gpl} and \code{geoConvert} tables -- in a single
  transaction. Idempotent at the series grain: series already present are
  skipped, so re-running a batch is a no-op and an interrupted run is safe to
  resume. Samples and platforms are inserted only when new; integer \code{ID}
  columns continue the existing row serials. All six \code{geoConvert} directed
  edge types are generated: GSE<->GSM, GSE<->GPL and GPL<->GSM.
}
\usage{
loadHarvest(con, records, gpl_rows = list(), verbose = TRUE)
}
\arguments{
  \item{con}{An open \code{RSQLite} connection to the target database.}
  \item{records}{A list of harvested records as returned by
    \code{\link{harvestGSE}}.}
  \item{gpl_rows}{Optional list of platform rows to insert (deduplicated
    against existing platforms). With FTP harvesting these are available inline
    as \code{records[[i]]$gpl}.}
  \item{verbose}{If \code{TRUE}, a per-batch summary is printed.}
}
\value{
  The number of series inserted (invisibly).
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{harvestGSE}}, \code{\link{discoverNewGSE}}}
\examples{
\dontrun{
library(RSQLite)
con <- dbConnect(SQLite(), "GEOmetadb_update.sqlite")
recs <- harvestGSE(c("GSE250000"))
gpls <- unlist(lapply(recs, `[[`, "gpl"), recursive = FALSE)
loadHarvest(con, recs, gpls)
dbDisconnect(con)
}
}
