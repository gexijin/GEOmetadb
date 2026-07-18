\name{discoverNewGSE}
\alias{discoverNewGSE}
\title{Discover GSE accessions missing from a local GEOmetadb snapshot}
\description{
  Finds GSE series accessions that currently exist in NCBI GEO but are absent
  from a local GEOmetadb SQLite database, producing the list of new series to
  harvest when updating the database.

  All current GSE UIDs are enumerated with the NCBI E-utilities
  \code{esearch} service (\code{db=gds}, \code{GSE[ETYP]}), converted to
  accessions arithmetically (\code{GSE<n>} where \code{n = UID - 200000000}),
  and set-differenced against the accessions already stored locally. The
  set-difference is exact and independent of publication-date boundary
  effects. Because \code{db=gds} does not index modification dates, only
  genuinely new series are discovered; edits to pre-existing records are not
  detected.
}
\usage{
discoverNewGSE(db_file = "data/GEOmetadb.sqlite", out_file = NULL,
               api_key = Sys.getenv("NCBI_API_KEY"), verbose = TRUE)
}
\arguments{
  \item{db_file}{Path to the local GEOmetadb SQLite database to compare against.}
  \item{out_file}{Optional path; if supplied, the sorted accession list is
    written there, one accession per line.}
  \item{api_key}{Optional NCBI API key. When set, the E-utilities rate limit
    is raised from 3 to 10 requests per second. Defaults to the
    \code{NCBI_API_KEY} environment variable.}
  \item{verbose}{If \code{TRUE}, progress messages are printed.}
}
\value{
  A character vector (returned invisibly) of GSE accessions present in GEO but
  absent from \code{db_file}, sorted by numeric accession.
}
\author{Jack Zhu and Sean Davis}
\examples{
\dontrun{
new_gse <- discoverNewGSE("data/GEOmetadb.sqlite", out_file = "new_gse.txt")
length(new_gse)
}
}
