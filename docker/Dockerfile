# geometadb-update: the RUNTIME for updating GEOmetadb data -- R and the
# packages the pipeline needs, nothing else. The code is NOT in the image: the
# repository checkout is mounted at /repo and run from there, so `git pull`
# is the whole code update. Rebuild only when the R dependencies change.
#
#   docker build -t geometadb-update docker/       (context = this folder only)
#
# Used by docker/run.sh; see docker/README.md.

ARG R_VERSION=4.6.1
FROM rocker/r-ver:${R_VERSION}

# System libraries for the R packages (curl, xml2) + job tooling:
#   pigz    parallel gzip for the ~27 GB database (output is plain .gz)
#   sqlite3 CLI for debugging inside the container
#   util-linux (flock, misc tools)
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        libcurl4-openssl-dev libxml2-dev libssl-dev zlib1g-dev \
        pigz sqlite3 util-linux ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/*

# The pipeline's R dependencies (DESCRIPTION Depends/Imports). rocker pins CRAN
# to a dated snapshot for this R version, so rebuilds are reproducible.
RUN install2.r --error --skipinstalled --ncpus -1 \
        RSQLite R.utils curl xml2 jsonlite \
 && rm -rf /tmp/downloaded_packages

# Defaults; docker/run.sh passes the rest from docker/geometadb.env.
# SQLITE_TMPDIR/TMPDIR keep VACUUM's full-size temporary copy on the big /data
# volume, not the container layer.
ENV DATA_DIR=/data \
    SQLITE_TMPDIR=/data/tmp \
    TMPDIR=/data/tmp \
    TZ=UTC \
    HOME=/tmp

LABEL org.opencontainers.image.title="geometadb-update" \
      org.opencontainers.image.description="R runtime for updating GEOmetadb from NCBI GEO (code mounted at /repo)"

ENTRYPOINT ["/repo/docker/entrypoint.sh"]
