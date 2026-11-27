\name{finalizeGEOmetadb}
\alias{finalizeGEOmetadb}
\title{Optimize and sanity-check an updated GEOmetadb database for distribution}
\description{
  Prepares a freshly-updated working copy of the GEOmetadb SQLite database for
  release. It flushes the write-ahead log, ensures the
  \code{geoConvert_from_idx} index on \code{geoConvert(from_acc, to_type)} exists
  (the upstream schema has none, so \code{\link{geoConvert}} would otherwise
  scan the whole table), runs \code{VACUUM} (rebuilds the file
  to reclaim free pages and defragment tables and indexes), runs \code{ANALYZE}
  (refreshes query-planner statistics so plans stay correct after the row counts
  grew), and runs an integrity check, then reports table counts and file size.
  It can optionally gzip the file; \code{\link{publishGEOmetadb}} publishes it.

  Before \code{VACUUM} it also checks completeness: it counts series whose
  sample links disagree with GEO (no links, links to absent samples, fewer or
  more links than GEO's sample count), series with samples but no platform
  link, and samples that belong to no series. The counts are printed, written
  to \code{metaInfo} (rows named \code{"completeness: ..."} plus
  \code{"completeness check date"}), and a warning is raised if any of the
  first five is non-zero; run \code{\link{repairGSE}} before distributing.
}
\usage{
finalizeGEOmetadb(db = file.path("data", "GEOmetadb_update.sqlite"),
                  vacuum = TRUE, analyze = TRUE, gzip = FALSE,
                  cache = file.path(dirname(db), "enrich_cache.sqlite"),
                  verbose = TRUE)
}
\arguments{
  \item{db}{Path to the working copy to finalize.}
  \item{vacuum}{If \code{TRUE}, run \code{VACUUM}. This rewrites the entire file,
    so it needs free scratch space of roughly the database size and is
    I/O-heavy (a few minutes on a ~20GB database).}
  \item{analyze}{If \code{TRUE}, run \code{ANALYZE} to refresh
    \code{sqlite_stat1} statistics. Cheap.}
  \item{gzip}{If \code{TRUE}, also write \code{<db>.gz} (with \code{pigz} when
    installed, else \code{gzip}; verified, then renamed into place).
    \code{\link{publishGEOmetadb}} compresses straight into the web directory
    instead.}
  \item{cache}{The \code{\link{enrichGSE}} cache holding GEO's sample count per
    series. Without it, series GEO lists with no samples cannot be told apart
    from real gaps, and link counts are not compared with GEO.}
  \item{verbose}{If \code{TRUE}, print progress, the integrity-check result,
    counts and size.}
}
\details{
  Publishing is a separate step, \code{\link{publishGEOmetadb}}, which checks
  the result against the last publish first. Indexed lookups remain sub-millisecond
  after finalizing; only full-table scans take longer, in proportion to the added
  rows.
}
\value{
  Invisibly, a list with \code{integrity} (the \code{PRAGMA integrity_check}
  result, \code{"ok"} when healthy), \code{gse}, \code{gsm}, \code{gpl} counts,
  \code{size_bytes}, \code{gzip} (path written, or \code{NA}), and
  \code{completeness} (the named counts).
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{updateGEOmetadb}}, \code{\link{repairGSE}},
  \code{\link{publishGEOmetadb}},
  \code{\link{getSQLiteFile}}}
\examples{
\dontrun{
## After updateGEOmetadb() has closed the delta:
finalizeGEOmetadb()                 # VACUUM + ANALYZE + integrity check
finalizeGEOmetadb(gzip = TRUE)      # also produce the hostable .gz
}
}
