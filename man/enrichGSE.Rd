\name{enrichGSE}
\alias{enrichGSE}
\title{Add BioProject, SRA study and linked-publication text to the gse table}
\description{
  Adds five \code{TEXT} columns to the \code{gse} table of a GEOmetadb working
  copy and fills them from NCBI E-utilities: \code{bioproject} and
  \code{sra_study} (from \code{esummary db=gds}), and \code{pubmed_title},
  \code{pubmed_abstract} and \code{pubmed_mesh} (from \code{efetch db=pubmed}
  for the papers listed in \code{gse.pubmed_id}). Missing values are
  \code{NULL}, never empty strings. Existing columns are not changed, except
  \code{pubmed_id}, to which IDs NCBI lists are added
  (\code{refresh_pubmed_id}).

  The work is split into a fetch phase, which writes to a separate cache
  database and commits after every request (so the run can be stopped and
  resumed, and a failed request leaves its items uncached for the next run),
  and a materialize phase, which rebuilds the five columns for every series
  from the cache in one transaction. Run it after \code{\link{updateGEOmetadb}}
  and before \code{\link{finalizeGEOmetadb}}.
}
\usage{
enrichGSE(db = "data/GEOmetadb_update.sqlite",
          cache = file.path(dirname(db), "enrich_cache.sqlite"),
          log_dir = dirname(cache), sra = TRUE, pubmed = TRUE,
          refresh_pubmed_id = TRUE, sra_max_age = 1, pubmed_recheck_days = 30,
          sra_batch = 500L, pubmed_batch = 200L,
          api_key = Sys.getenv("NCBI_API_KEY"),
          email = Sys.getenv("NCBI_EMAIL"), verbose = TRUE)
}
\arguments{
  \item{db}{Path to the GEOmetadb working copy to enrich (written in place).}
  \item{cache}{Path to the fetch cache SQLite file (created if absent). Keep it
    between runs: it is what makes later runs incremental. It also keeps GEO's
    current sample count per series (\code{esummary n_samples}), which
    \code{\link{repairGSE}} and \code{\link{finalizeGEOmetadb}} compare with the
    database's sample links.}
  \item{log_dir}{Directory for \code{pubmed_not_found.txt},
    \code{pubmed_id_discrepancies.tsv} (series whose current PubMed IDs at NCBI
    differ from \code{gse.pubmed_id}) and \code{*_failed.txt}.}
  \item{sra}{If \code{TRUE}, run the \code{esummary db=gds} fetch.}
  \item{pubmed}{If \code{TRUE}, run the \code{efetch db=pubmed} fetch.}
  \item{refresh_pubmed_id}{If \code{TRUE} (the default), merge the PubMed IDs NCBI currently
    lists for each series (from the cached \code{esummary} answer) into
    \code{gse.pubmed_id} before the PubMed fetch: existing IDs are kept in
    their order and IDs only NCBI lists are appended, joined by
    \code{";\\t"}; no ID is ever removed. Changed series are logged to
    \code{pubmed_id_refreshed.tsv} in \code{log_dir}. This picks up papers
    linked in GEO after a series was first harvested. Needs \code{sra = TRUE}
    or a fresh cache.}
  \item{sra_max_age}{Series whose cached esummary answer is older than this many
    days are asked again. All series are asked; SRA links appear with a delay,
    so the answer is refreshed on every run rather than cached for good.}
  \item{pubmed_recheck_days}{Cached papers that PubMed has not finished indexing
    (status In-Process, In-Data-Review or Publisher, no MeSH terms) are fetched
    again once their cached answer is older than this many days. Fully indexed
    papers are never refetched.}
  \item{sra_batch}{Series per \code{esummary} request (POST).}
  \item{pubmed_batch}{PMIDs per \code{efetch} request (POST).}
  \item{api_key}{NCBI API key; allows 10 instead of 3 requests per second.}
  \item{email}{Contact e-mail sent with each request (optional).}
  \item{verbose}{If \code{TRUE}, print progress and the final counts.}
}
\details{
  \code{pubmed_abstract} joins the \code{AbstractText} parts with a newline,
  writing structured parts as \code{LABEL: text}. \code{pubmed_mesh} is a
  compact JSON array of \code{\{"ui", "name", "major"\}} objects, one per MeSH
  descriptor (qualifiers are not stored); a heading is major if its descriptor or
  any qualifier is a major topic. For a series with several papers, titles and
  abstracts are joined by a blank line in \code{pubmed_id} order and MeSH terms
  are the union by \code{ui}. Run dates and counts are recorded in
  \code{metaInfo}; column descriptions in \code{geodb_column_desc}.
}
\value{
  Invisibly, a list with \code{counts} (named integer vector), \code{sra_failed}
  and \code{pubmed_failed} (number of items left uncached), \code{not_found}
  (PMIDs PubMed did not return) and \code{changed} (number of \code{gse} rows
  updated) and \code{pubmed_id_refreshed} (number of series whose
  \code{pubmed_id} gained IDs).
}
\seealso{\code{\link{updateGEOmetadb}}, \code{\link{finalizeGEOmetadb}}}
\examples{
\dontrun{
enrichGSE("data/GEOmetadb_update.sqlite")
}
}
\keyword{database}
