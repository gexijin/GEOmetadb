#!/usr/bin/env Rscript
# run_update.R -- thin CLI wrapper around updateGEOmetadb() for detached runs.
# All logic lives in the package function (R/updateGEOmetadb.R); this just wires
# command-line args to it and sources the pipeline files for a non-installed
# checkout.
#
#   Rscript inst/scripts/run_update.R [TARGET] [BATCH] [CORES] [SKIP] [SOURCE] [ENRICH] [REPAIR]
#     TARGET  series to LOAD before stopping   (default Inf = all available)
#     BATCH   series per DB commit             (default 150)
#     CORES   parallel FTP fetches             (default 8)
#     SKIP    newest N held back (FTP frontier)(default 500)
#     SOURCE  ftp | cgi                        (default ftp)
#     ENRICH  TRUE | FALSE: run enrichGSE() after loading -- SRA/BioProject,
#             PubMed IDs refreshed for ALL series, PubMed text (default TRUE)
#     REPAIR  TRUE | FALSE: run repairGSE() after loading -- completes series
#             already in the DB that lack (some of) their samples (default TRUE)
#
# Set SCRATCH_DIR (persistent) and NCBI_API_KEY (from your login shell) first.
# Launch long runs detached so a foreground tool/SSH timeout can't kill them:
#   nohup Rscript inst/scripts/run_update.R > "$SCRATCH_DIR/run.log" 2>&1 < /dev/null & disown
# NB the `< /dev/null` matters -- without it the launcher can hang on the
# inherited stdin pipe and get SIGTERM'd (taking the run's process group with it).

# macOS: OBJC_DISABLE_INITIALIZE_FORK_SAFETY must be in the environment BEFORE R
# initializes objc, or mclapply forks crash. If it is missing, set it and re-exec
# this script (the child then starts with it already in the environment). Assumes
# cwd is the repo root, like the source() calls below.
if (Sys.info()[["sysname"]] == "Darwin" &&
    Sys.getenv("OBJC_DISABLE_INITIALIZE_FORK_SAFETY") != "YES") {
    Sys.setenv(OBJC_DISABLE_INITIALIZE_FORK_SAFETY = "YES")
    st <- system2(file.path(R.home("bin"), "Rscript"),
                  c("inst/scripts/run_update.R", commandArgs(trailingOnly = TRUE)))
    quit(save = "no", status = st)
}

suppressPackageStartupMessages(library(RSQLite))
for (f in c("parseGeoSoft.R", "fetchSoft.R", "harvestGSE.R", "harvestGPL.R",
            "loadHarvest.R", "repairGSE.R", "discoverNewGSE.R", "enrichGSE.R",
            "updateGEOmetadb.R"))
    source(file.path("R", f))

a      <- commandArgs(trailingOnly = TRUE)
target <- if (length(a) >= 1) as.numeric(a[1]) else Inf      # "Inf" or a number
batch  <- if (length(a) >= 2) as.integer(a[2]) else 150L
cores  <- if (length(a) >= 3) as.integer(a[3]) else 8L
skip   <- if (length(a) >= 4) as.integer(a[4]) else 500L
source <- if (length(a) >= 5) a[5] else "ftp"
enrich <- length(a) < 6 || toupper(a[6]) %in% c("TRUE", "T", "1", "YES")
repair <- length(a) < 7 || toupper(a[7]) %in% c("TRUE", "T", "1", "YES")

updateGEOmetadb(target = target, batch = batch, cores = cores,
                skip = skip, source = source, enrich = enrich, repair = repair)
