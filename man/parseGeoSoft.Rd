\name{parseGeoSoft}
\alias{parseGeoSoft}
\title{Parse NCBI GEO SOFT text into entities}
\description{
  Parses GEO SOFT text (as returned by the GEO \code{acc.cgi} service with
  \code{form=text}) into an ordered list of entities. Each \code{^SERIES},
  \code{^SAMPLE} or \code{^PLATFORM} block becomes an entity holding parallel
  \code{keys}/\code{values} vectors for its \code{!Key = value} lines, with
  line order and repeats preserved. Data-table markers are skipped.

  This is the low-level parser used by \code{\link{harvestGSE}}. The mapping
  from SOFT keys to database columns applies these conventions: repeated keys
  join with \code{";\t"}; \code{submission_date}/\code{last_update_date} are
  normalised to ISO \code{YYYY-MM-DD} while \code{status} keeps its raw text; a
  sample's \code{series_id} joins with a plain comma; \code{contact} is a
  composite of the \code{contact_*} lines; a \code{supplementary_file} of
  \code{"NONE"} becomes an empty string; personal names are stored verbatim.
}
\usage{
parseGeoSoft(text)
}
\arguments{
  \item{text}{A single character string of GEO SOFT text.}
}
\value{
  A list of entities, each a list with \code{type}, \code{accession},
  \code{keys} and \code{values}.
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{harvestGSE}}}
\examples{
\dontrun{
txt <- paste(readLines(url(paste0(
  "https://www.ncbi.nlm.nih.gov/geo/query/acc.cgi",
  "?acc=GSE1&targ=self&form=text&view=brief"))), collapse = "\n")
ents <- parseGeoSoft(txt)
ents[[1]]$type
}
}
