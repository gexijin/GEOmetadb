# geomine-label: monthly GEOmine Stage-1 labelling of series new to GEOmetadb.
#
# Contains R, the Stage-1 subset of GEOmine's dependencies, a GEOmine source tree
# at ONE commit (exported with `git archive`, so no data, no uncommitted edits),
# and the job scripts in this directory. NO data and NO secrets: the store, the
# frozen GEOmetadb snapshot and results are bind-mounted by run.sh, and
# OPENAI_API_KEY comes from --env-file. See README.md.
#
# Do not `docker build` this directly: build.sh assembles the context
# (geomine/ = git archive of the GEOmine checkout, label/ = this directory) and
# passes the commit as GEOMINE_CODE_REVISION.

ARG R_VERSION=4.6.1
FROM rocker/r-ver:${R_VERSION}

# curl/ssl for httr2; ICU is bundled by stringi; sqlite3 CLI for status/debugging.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        libcurl4-openssl-dev libssl-dev zlib1g-dev \
        sqlite3 ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/*

# Stage-1 only: no DESeq2/edgeR/rhdf5 (Stage 2/3 never run in this image).
# stringi is loaded by harmonization/common.R, which make_report.R sources.
RUN install2.r --error --skipinstalled --ncpus -1 \
        DBI RSQLite httr2 jsonlite digest filelock stringi \
 && rm -rf /tmp/downloaded_packages \
 && Rscript -e 'for (p in c("DBI","RSQLite","httr2","jsonlite","digest","filelock","stringi")) suppressPackageStartupMessages(library(p, character.only = TRUE))'

COPY geomine/ /opt/geomine/
COPY label/   /opt/geomine-label/

# The ONE change to the GEOmine copy inside the image (the repository is never
# edited): append the partition-registry overlay to R/label_routing.R, so snapshots
# that passed this job's gates (state/label_partitions.tsv) count as registered.
# Every hand-registered entry in KNOWN_LABEL_PARTITIONS is kept and wins.
RUN cat /opt/geomine-label/partition_overlay.R >> /opt/geomine/R/label_routing.R \
 && grep -q 'geomine-label partition overlay' /opt/geomine/R/label_routing.R \
 && chmod 0755 /opt/geomine-label/entrypoint.sh /opt/geomine/run_stage1_update.sh \
 && chmod -R a+rX /opt/geomine /opt/geomine-label

ARG GEOMINE_CODE_REVISION=unknown
ENV GEOMINE_CODE_REVISION=${GEOMINE_CODE_REVISION} \
    GEOMINE_LABEL_PARTITIONS=/label/state/label_partitions.tsv \
    GEOMINE_LABEL_SNAPSHOTS=/label/snapshots \
    TZ=UTC \
    HOME=/tmp

LABEL org.opencontainers.image.title="geomine-label" \
      org.opencontainers.image.description="Monthly GEOmine Stage-1 labelling of new GEOmetadb series" \
      org.opencontainers.image.revision="${GEOMINE_CODE_REVISION}"

WORKDIR /opt/geomine
ENTRYPOINT ["/opt/geomine-label/entrypoint.sh"]
