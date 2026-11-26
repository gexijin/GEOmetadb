# GEOmetadb weekly-update image.
#
# Contains R + the GEOmetadb package (with its harvest/enrich/finalize pipeline)
# and the job scripts. NO data and NO secrets: the database, enrich cache, logs
# and the web directory are bind-mounted at run time (/data, /www) and the
# NCBI API key comes from --env-file. See docker/README.md.
#
# Build from the REPOSITORY ROOT (the package source is the build context):
#   docker build -f docker/Dockerfile -t geometadb-update:latest .
# (docker/Dockerfile.dockerignore keeps data/, .git, etc. out of the context.)

ARG R_VERSION=4.6.1
FROM rocker/r-ver:${R_VERSION}

# System libraries for the R packages (curl, xml2) + job tooling:
#   pigz    parallel gzip for the ~27 GB database (output is plain .gz)
#   sqlite3 CLI for debugging inside the container
#   util-linux provides flock (already in the base, listed for clarity)
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        libcurl4-openssl-dev libxml2-dev libssl-dev zlib1g-dev \
        pigz sqlite3 util-linux ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/*

# R dependencies first (cached layer; rocker pins CRAN to a dated snapshot for
# this R version, so rebuilds are reproducible).
RUN install2.r --error --skipinstalled --ncpus -1 \
        RSQLite R.utils curl xml2 jsonlite \
 && rm -rf /tmp/downloaded_packages

# The package itself, from the source tree in the build context.
COPY . /tmp/GEOmetadb-src
RUN R CMD INSTALL --no-docs --no-multiarch /tmp/GEOmetadb-src \
 && Rscript -e 'library(GEOmetadb); stopifnot(exists("updateGEOmetadb"), exists("finalizeGEOmetadb"))' \
 && rm -rf /tmp/GEOmetadb-src

COPY docker/entrypoint.sh docker/publish.sh docker/update.R /opt/geometadb/
RUN chmod 0755 /opt/geometadb/entrypoint.sh /opt/geometadb/publish.sh

# Defaults; override in geometadb.env. SQLITE_TMPDIR/TMPDIR keep VACUUM's
# full-size temporary copy on the big /data volume, not the container layer.
ENV DATA_DIR=/data \
    WWW_DIR=/www \
    SQLITE_TMPDIR=/data/tmp \
    TMPDIR=/data/tmp \
    TZ=UTC \
    HOME=/tmp

LABEL org.opencontainers.image.title="geometadb-update" \
      org.opencontainers.image.description="Weekly GEOmetadb SQLite update from NCBI GEO"

ENTRYPOINT ["/opt/geometadb/entrypoint.sh"]
