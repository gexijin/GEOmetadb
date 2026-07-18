\name{harvestGPL}
\alias{harvestGPL}
\title{Harvest GEO platform metadata into gpl-table rows}
\description{
  Fetches metadata for a set of GPL platform accessions from NCBI GEO (one
  \code{targ=self} SOFT request each) and maps it to \code{gpl}-table rows. The
  \code{bioc_package} field, a Bioconductor-curated mapping absent from SOFT, is
  left \code{NA}. When series are harvested from FTP via \code{\link{harvestGSE}}
  the referenced platform records are already returned inline, so this function
  is mainly needed for the CGI path or to backfill platforms.
}
\usage{
harvestGPL(accessions, api_key = Sys.getenv("NCBI_API_KEY"), verbose = TRUE)
}
\arguments{
  \item{accessions}{Character vector of GPL accessions.}
  \item{api_key}{Optional NCBI API key (E-utilities only). Defaults to the
    \code{NCBI_API_KEY} environment variable.}
  \item{verbose}{If \code{TRUE}, progress and per-platform errors are reported.}
}
\value{
  A named list of \code{gpl} rows, one per successfully harvested platform.
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{harvestGSE}}, \code{\link{loadHarvest}}}
\examples{
\dontrun{
gpls <- harvestGPL(c("GPL24676", "GPL29480"))
}
}
