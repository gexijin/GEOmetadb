\name{publishGEOmetadb}
\alias{publishGEOmetadb}
\title{Publish a finalized GEOmetadb database as the public download}
\description{
  Checks a finalized working copy against the last publish and, if it passes,
  compresses it into a web directory and swaps it in as
  \code{GEOmetadb.sqlite.gz} by an atomic rename, so a download in progress
  never sees a half-written file. Also writes \code{<name>.md5} and
  \code{GEOmetadb.info.json} (counts, completeness, date), keeps the replaced
  download in \code{previous/}, and records the published counts as the
  baseline for the next publish. The database itself is only read.
}
\usage{
publishGEOmetadb(db = file.path("data", "GEOmetadb_update.sqlite"), dest_dir,
                 name = "GEOmetadb.sqlite.gz",
                 state = file.path(dirname(db), "state", "last_published.json"),
                 integrity = NULL, tolerance = 50L, force = FALSE,
                 keep_previous = 1L, cores = 4L, extra = list(),
                 verbose = TRUE)
}
\arguments{
  \item{db}{The finalized working copy (see \code{\link{finalizeGEOmetadb}}).}
  \item{dest_dir}{Existing directory to publish into (e.g. a web root). The
    compressed file is written there under a temporary name first, so the
    final rename stays on one filesystem.}
  \item{name}{File name of the download.}
  \item{state}{JSON file holding the last publish (the gates' baseline);
    written after a successful publish.}
  \item{integrity}{The \code{integrity} result of \code{\link{finalizeGEOmetadb}}.
    If \code{NULL}, \code{PRAGMA quick_check} is run.}
  \item{tolerance}{Allowed increase in completeness gaps (series whose sample
    links disagree with GEO, from the \code{metaInfo} rows written by
    \code{\link{finalizeGEOmetadb}}) over the last publish.}
  \item{force}{Publish even if the count or completeness gates fail. Never
    overrides a failed integrity check.}
  \item{keep_previous}{Number of replaced downloads kept in
    \code{dest_dir/previous}.}
  \item{cores}{Threads for \code{pigz} (used when installed; otherwise
    \code{gzip}).}
  \item{extra}{Named list of additional fields for \code{GEOmetadb.info.json}.}
  \item{verbose}{If \code{TRUE}, print progress.}
}
\details{
  The gates are: integrity is \code{"ok"}; the \code{gse}, \code{gsm} and
  \code{gpl} counts did not shrink since the last publish; and the
  completeness gaps grew by at most \code{tolerance}. On the first publish
  (no \code{state} file yet) only integrity and the presence of completeness
  counts are checked; the current counts and gaps become the baseline. The scheduled job
  (\code{.devcontainer/run.sh}, which runs \code{inst/scripts/run_update.R}) calls this
  after \code{\link{finalizeGEOmetadb}}.
}
\value{
  Invisibly, a list with \code{status} (\code{"published"} or
  \code{"gates_failed"}), \code{failures} (gate messages), \code{info} (the
  published metadata) and \code{file} (the download's path, or \code{NA}).
}
\author{Jack Zhu and Sean Davis}
\seealso{\code{\link{finalizeGEOmetadb}}, \code{\link{updateGEOmetadb}},
  \code{\link{getSQLiteFile}}}
\examples{
\dontrun{
finalizeGEOmetadb()
publishGEOmetadb(dest_dir = "/var/www/html/geo")
}
}
