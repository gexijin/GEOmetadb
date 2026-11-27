# The ONE container for this repository: the dev container (devcontainer.json)
# and the scheduled weekly job (.devcontainer/run.sh, cron) both use this image.
# It holds R and the dependencies only -- no code, no data, no secrets. The
# checkout is mounted at /repo and run from there, so `git pull` is the whole
# code update; rebuild only when a dependency changes.
#
#   .devcontainer/run.sh build          (or "Rebuild Container" in the editor)

ARG R_VERSION=4.6.1
FROM rocker/r-ver:${R_VERSION}

# System libraries for the R packages + tooling:
#   libcurl/libxml2/libssl  curl, xml2, httr2
#   pigz       parallel gzip for the ~27 GB database (output is plain .gz)
#   sqlite3    CLI: debugging, and the label step reads metaInfo with it
#   git, less, procps, pandoc   development (vignettes need pandoc)
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        libcurl4-openssl-dev libxml2-dev libssl-dev zlib1g-dev \
        pigz sqlite3 util-linux ca-certificates tzdata \
        git less procps pandoc \
 && rm -rf /var/lib/apt/lists/*

# R packages. rocker pins CRAN to a dated snapshot for this R version, so
# rebuilds are reproducible.
#   pipeline (DESCRIPTION Depends/Imports): RSQLite R.utils curl xml2 jsonlite
#   label step (vendored GEOmine Stage 1, geomine/): DBI httr2 digest filelock stringi
#   package checks/vignettes (DESCRIPTION Suggests): knitr rmarkdown dplyr dbplyr tm wordcloud
RUN install2.r --error --skipinstalled --ncpus -1 \
        RSQLite R.utils curl xml2 jsonlite \
        DBI httr2 digest filelock stringi \
        knitr rmarkdown dplyr dbplyr tm wordcloud \
 && rm -rf /tmp/downloaded_packages \
 && Rscript -e 'for (p in c("RSQLite","R.utils","curl","xml2","jsonlite","DBI","httr2","digest","filelock","stringi")) suppressPackageStartupMessages(library(p, character.only = TRUE))'

# Non-root user for the dev container (devcontainer.json remoteUser; its UID is
# matched to yours on Linux). The scheduled job runs as the data directory's
# owner instead (run.sh --user).
RUN if getent passwd 1000 >/dev/null; then userdel -r "$(getent passwd 1000 | cut -d: -f1)" 2>/dev/null || true; fi \
 && useradd -m -s /bin/bash -u 1000 dev

ENV TZ=UTC

LABEL org.opencontainers.image.title="geometadb" \
      org.opencontainers.image.description="R runtime for GEOmetadb: update, LLM labelling, development (code mounted at /repo)"
