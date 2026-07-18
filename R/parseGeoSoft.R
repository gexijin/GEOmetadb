#################################################################################
## parseGeoSoft: parse NCBI GEO SOFT text (form=text&view=brief) into rows that
## match the GEOmetadb schema exactly.
##
## Storage conventions reverse-engineered from the existing database:
##   * Repeated "!Key = value" lines are joined with ";\t" (semicolon + TAB).
##     This is universal (title/type/summary/characteristics/contributor/
##     supplementary_file/...), with two exceptions below.
##   * submission_date / last_update_date are normalised to ISO "YYYY-MM-DD"
##     (SOFT gives "Dec 12 2023"); "status" keeps its raw "Public on ..." text.
##   * A sample's series_id (multiple series) is joined with a plain comma.
##   * "contact" is a composite: each "!<prefix>_contact_<suffix> = v" becomes
##     "Ucfirst(suffix): v", joined with ";\t". Personal names (contact_name,
##     contributor) are stored VERBATIM from SOFT; GEO's own name formatting has
##     drifted over time (mixed "First Last" / "First,,Last"), so old snapshot
##     values are not reproducible and are compared drift-tolerantly in tests.
##
## These helpers are internal (dot-prefixed so exportPattern does not export
## them); parseGeoSoft() is the public entry point returning raw entities.
#################################################################################

.SEP <- "\t"                                   # the ";\t" join separator's tail
.JOIN <- paste0(";", "\t")

## Split SOFT text into an ordered list of entities. Each entity is
## list(type=<"SERIES"|"SAMPLE"|"PLATFORM">, accession=, keys=chr, values=chr)
## where keys/values are parallel vectors preserving line order (repeats kept).
.soft_entities <- function(text) {
    lines <- strsplit(text, "\n", fixed = TRUE)[[1]]
    lines <- sub("\r$", "", lines)
    ents <- list()
    cur <- NULL
    flush <- function() if (!is.null(cur)) ents[[length(ents) + 1L]] <<- cur
    for (ln in lines) {
        if (startsWith(ln, "^")) {
            flush()
            hd <- sub("^\\^", "", ln)
            type <- sub("[[:space:]]*=.*$", "", hd)
            acc  <- sub("^[^=]*=[[:space:]]*", "", hd)
            cur <- list(type = toupper(type), accession = acc,
                        keys = character(0), values = character(0))
        } else if (startsWith(ln, "!") && !is.null(cur)) {
            kv <- sub("^!", "", ln)
            ## split on the FIRST " = " (space-eq-space)
            pos <- regexpr(" = ", kv, fixed = TRUE)
            if (pos > 0) {
                k <- substr(kv, 1, pos - 1L)
                v <- substr(kv, pos + 3L, nchar(kv))
            } else { k <- kv; v <- "" }
            ## drop SOFT table markers, e.g. "sample_table_begin"
            if (grepl("_table_(begin|end)$", k)) next
            cur$keys   <- c(cur$keys, k)
            cur$values <- c(cur$values, v)
        }
    }
    flush()
    ents
}

## all values (in order) for a given exact key within an entity
.vals <- function(ent, key) ent$values[ent$keys == key]

## join repeated values with ";\t"; NA when absent
.join <- function(vals) if (length(vals) == 0) NA_character_ else paste(vals, collapse = .JOIN)

## "Dec 12 2023" -> "2023-12-12"; passes through anything it can't parse
.MONTHS <- c(Jan="01",Feb="02",Mar="03",Apr="04",May="05",Jun="06",
             Jul="07",Aug="08",Sep="09",Oct="10",Nov="11",Dec="12")
.iso_date <- function(vals) {
    if (length(vals) == 0) return(NA_character_)
    s <- vals[1]
    m <- regmatches(s, regexec("^([A-Z][a-z]{2}) +([0-9]{1,2}) +([0-9]{4})$", s))[[1]]
    if (length(m) == 4L && !is.na(.MONTHS[m[2]]))
        return(sprintf("%s-%s-%02d", m[4], .MONTHS[m[2]], as.integer(m[3])))
    s
}

## build the composite "contact" field from !<prefix>_contact_<suffix> lines
.contact <- function(ent, prefix) {
    pat <- paste0("^", prefix, "_contact_")
    idx <- grep(pat, ent$keys)
    if (!length(idx)) return(NA_character_)
    parts <- vapply(idx, function(i) {
        suffix <- sub(pat, "", ent$keys[i])
        label  <- paste0(toupper(substr(suffix, 1, 1)), substr(suffix, 2, nchar(suffix)))
        val    <- ent$values[i]                      # stored verbatim (see NOTE)
        paste0(label, ": ", val)
    }, character(1))
    paste(parts, collapse = .JOIN)
}

## ---- public: parse SOFT text into a list of raw entities -------------------
parseGeoSoft <- function(text) .soft_entities(text)
