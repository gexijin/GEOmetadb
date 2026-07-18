#################################################################################
## harvestGPL: fetch GEO platform (GPL) metadata into gpl-table rows.
##
## One request per platform (targ=self&form=text&view=brief) -- avoids targ=all,
## which would enumerate every sample ever run on the platform. bioc_package is a
## Bioconductor-curated mapping absent from SOFT and is left NA for new platforms.
#################################################################################

harvestGPL <- function(accessions, api_key = Sys.getenv("NCBI_API_KEY"),
                       verbose = TRUE) {
    accessions <- unique(accessions)
    out <- vector("list", length(accessions))
    names(out) <- accessions
    for (i in seq_along(accessions)) {
        acc <- accessions[i]
        out[[i]] <- tryCatch({
            ## targ=self lists EVERY sample/series ever run on the platform -- 100k+
            ## lines for common platforms (e.g. GPL17021 ~= 326k), which we do not
            ## store and which would choke parseGeoSoft. Drop those cross-refs and
            ## keep only the platform header.
            lines <- strsplit(.geo_get(acc, "self"), "\n", fixed = TRUE)[[1]]
            lines <- lines[!startsWith(lines, "!Platform_sample_id") &
                           !startsWith(lines, "!Platform_series_id")]
            ent <- Filter(function(e) e$type == "PLATFORM",
                          parseGeoSoft(paste(lines, collapse = "\n")))
            if (!length(ent)) stop("no PLATFORM record")
            .soft_to_gpl(ent[[1]])
        }, error = function(e) {
            if (verbose) message("  ! ", acc, ": ", conditionMessage(e)); NULL
        })
        if (verbose && (i %% 50 == 0 || i == length(accessions)))
            message(sprintf("  harvested %d / %d platforms", i, length(accessions)))
        Sys.sleep(.EUTILS_PAUSE(api_key))
    }
    Filter(Negate(is.null), out)
}
