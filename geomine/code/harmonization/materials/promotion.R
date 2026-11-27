#!/usr/bin/env Rscript

if (!exists("MATERIAL_PROMOTION_POLICY_VER", inherits = TRUE)) source("harmonization/materials/config.R")
if (!exists("apply_promotion_decisions", inherits = TRUE)) source("harmonization/core/promotion_runtime.R")

# Gold and blind review are intentionally not complete. The pending policy emits
# an exhaustive audit but promotes nothing, including deterministic matches.
material_promotion_eligible <- function(row, calibrated = FALSE) {
  if (!isTRUE(calibrated)) return(FALSE)
  identical(row$outcome, "exact") && identical(row$confidence, "high") &&
    identical(row$exactness_check, "pass")
}

promote_material_mappings <- function(con, promotion_run_id,
                                      calibrated = identical(Sys.getenv(
                                        "MATERIAL_HARMONIZATION_CALIBRATED"), "yes")) {
  if (calibrated)
    stop("no calibrated material promotion policy has been approved yet", call. = FALSE)
  rows <- dbGetQuery(con, "SELECT m.* FROM material_mapping m JOIN material_term t USING(mapping_key)
    WHERE t.active=1 ORDER BY m.mapping_key")
  decisions <- lapply(seq_len(nrow(rows)), function(i) list(
    mapping_key = rows$mapping_key[[i]], source_run_id = rows$run_id[[i]],
    source_model = rows$model[[i]], outcome = if (is.na(rows$outcome[[i]])) "none" else rows$outcome[[i]],
    confidence = rows$confidence[[i]], selected_json = rows$selected_json[[i]],
    indexable = FALSE, reason = "pending gold review and blind audit"))
  profiles <- sort(unique(dbGetQuery(con, "SELECT resolver_profile FROM material_term
    WHERE active=1")$resolver_profile))
  bundle_hash <- mh_sha256_text(mh_canonical_json(lapply(profiles, function(profile)
    material_bundle_manifest(profile)$hash)))
  apply_promotion_decisions(con, promotion_run_id, MATERIAL_PROMOTION_POLICY_VER,
    bundle_hash, decisions)
}
