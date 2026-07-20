\name{harvestGSE}
\alias{harvestGSE}
\title{Harvest GEO series metadata into GEOmetadb schema rows}
\description{
  Fetches metadata for a set of GSE series accessions directly from NCBI GEO
  and maps it to rows matching the GEOmetadb schema. Two lightweight SOFT
  requests are made per series (\code{form=text&view=brief}, without data
  tables): \code{targ=self} for the series record and \code{targ=gsm} for all
  of its sample records. Series and sample fields, the \code{gse_gsm} and
  \code{gse_gpl} links are returned; multi-valued fields follow the storage
  conventions of the existing database (see \code{\link{parseGeoSoft}}).

  A truncated \code{targ=gsm} response (which can happen for very large series)
  is detected by comparing the number of parsed samples with the series'
  declared sample count and is retried rather than stored incomplete.
}
\usage{
harvestGSE(accessions, source = c("ftp", "cgi"),
           api_key = Sys.getenv("NCBI_API_KEY"), verbose = TRUE)
}
\arguments{
  \item{accessions}{Character vector of GSE accessions (e.g. from
    \code{\link{discoverNewGSE}}).}
  \item{source}{Where to fetch metadata from: \code{"ftp"} (default) reads the
    bulk \code{family.soft.gz} from the GEO FTP mirror; \code{"cgi"} uses the
    GEO \code{acc.cgi} service (a gentler backup for accessions not yet on the
    FTP mirror).}
  \item{api_key}{Optional NCBI API key; when set, the request rate limit is
    raised from 3 to 10 per second. Defaults to the \code{NCBI_API_KEY}
    environment variable.}
  \item{verbose}{If \code{TRUE}, progress and per-series errors are reported.}
}
\value{
  A list with one element per successfully harvested series, each a list of
  \code{gse} (one row), \code{gsm} (list of rows), \code{gse_gsm} and
  \code{gse_gpl} (character vectors), and \code{accession}. Series that fail to
  harvest are dropped (a message is emitted when \code{verbose}).
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{discoverNewGSE}}, \code{\link{parseGeoSoft}}}
\examples{
\dontrun{
recs <- harvestGSE(c("GSE250000", "GSE260560"))
recs[[1]]$gse$title
}
}
