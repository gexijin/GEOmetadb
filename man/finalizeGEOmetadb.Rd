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
  It can optionally gzip the file for hosting.
}
\usage{
finalizeGEOmetadb(db = file.path("data", "GEOmetadb_update.sqlite"),
                  vacuum = TRUE, analyze = TRUE, gzip = FALSE, verbose = TRUE)
}
\arguments{
  \item{db}{Path to the working copy to finalize.}
  \item{vacuum}{If \code{TRUE}, run \code{VACUUM}. This rewrites the entire file,
    so it needs free scratch space of roughly the database size and is
    I/O-heavy (a few minutes on a ~20GB database).}
  \item{analyze}{If \code{TRUE}, run \code{ANALYZE} to refresh
    \code{sqlite_stat1} statistics. Cheap.}
  \item{gzip}{If \code{TRUE}, also write \code{<db>.gz} (streamed via the system
    \code{gzip}) for hosting. Slow on a large file.}
  \item{verbose}{If \code{TRUE}, print progress, the integrity-check result,
    counts, size, and the manual swap/host steps.}
}
\details{
  The final swap into place and hosting are intentionally not automated, because
  they change the public download served by \code{\link{getSQLiteFile}}; the
  function prints those steps instead. Indexed lookups remain sub-millisecond
  after finalizing; only full-table scans take longer, in proportion to the added
  rows.
}
\value{
  Invisibly, a list with \code{integrity} (the \code{PRAGMA integrity_check}
  result, \code{"ok"} when healthy), \code{gse}, \code{gsm}, \code{gpl} counts,
  \code{size_bytes}, and \code{gzip} (path written, or \code{NA}).
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{updateGEOmetadb}}, \code{\link{getSQLiteFile}}}
\examples{
\dontrun{
## After updateGEOmetadb() has closed the delta:
finalizeGEOmetadb()                 # VACUUM + ANALYZE + integrity check
finalizeGEOmetadb(gzip = TRUE)      # also produce the hostable .gz
}
}
