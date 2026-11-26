
# ---- geomine-label partition overlay ------------------------------------------
# Appended to R/label_routing.R INSIDE the geomine-label image only (see
# GEOmetadb/docker/label/Dockerfile); the GEOmine repository is not modified.
#
# KNOWN_LABEL_PARTITIONS stays the hand-curated registry. This adds the snapshots
# that the monthly job registered after its gates passed
# (register_partition.R), read from the TSV named by GEOMINE_LABEL_PARTITIONS.
# Rules:
#   - a timestamp already in the hand-curated list is never overridden; if the
#     TSV disagrees with it, sourcing stops (the registry would be ambiguous);
#   - TSV rows are appended in increasing total order, so the registry still
#     grows monotonically (test_label_routing.R checks that);
#   - no file / empty variable = no change (the image behaves like GEOmine).
local({
  path <- Sys.getenv("GEOMINE_LABEL_PARTITIONS", "")
  if (!nzchar(path) || !file.exists(path) || file.info(path)$size == 0) return(invisible())
  reg <- utils::read.delim(path, colClasses = "character", check.names = FALSE)
  need <- c("timestamp", "total", "n_1a", "n_1b")
  if (!all(need %in% names(reg)))
    stop("label partition registry ", path, " lacks columns: ",
         paste(setdiff(need, names(reg)), collapse = ", "), call. = FALSE)
  if (!nrow(reg)) return(invisible())
  if (anyDuplicated(reg$timestamp))
    stop("label partition registry ", path, " repeats a timestamp", call. = FALSE)
  reg <- reg[order(as.numeric(reg$total)), , drop = FALSE]
  parts <- KNOWN_LABEL_PARTITIONS
  for (i in seq_len(nrow(reg))) {
    trip <- c(total = as.integer(reg$total[i]), "1a" = as.integer(reg$n_1a[i]),
              "1b" = as.integer(reg$n_1b[i]))
    if (anyNA(trip) || trip[["total"]] != trip[["1a"]] + trip[["1b"]])
      stop("label partition registry ", path, ": bad triple for ", reg$timestamp[i],
           call. = FALSE)
    have <- parts[[reg$timestamp[i]]]
    if (!is.null(have)) {
      if (!identical(as.integer(have), as.integer(trip)))
        stop(sprintf("label partition registry %s disagrees with KNOWN_LABEL_PARTITIONS for '%s'",
                     path, reg$timestamp[i]), call. = FALSE)
      next
    }
    parts[[reg$timestamp[i]]] <- trip
  }
  KNOWN_LABEL_PARTITIONS <<- parts
})
