# geomine/ — the `label` step (GEOmine Stage-1 LLM curation)

Not part of the R package (excluded by `.Rbuildignore`). Run by the separate
curation command `inst/scripts/run_label.R` (container: `.devcontainer/run.sh
label`), or optionally at the end of an update (`run_update.R --label`); off by
default. The operations guide is `.devcontainer/README.md` ("Curation").

| file | role |
|---|---|
| `code/` | GEOmine's Stage-1 code (`R/`, `config/`, `harmonization/`, `run_stage1_update.sh`) at ONE commit, byte-identical to it. Do not edit here; change GEOmine and re-vendor |
| `VENDORED` | the vendored commit (recorded as `GEOMINE_CODE_REVISION` in every label attempt) |
| `vendor.sh` | `geomine/vendor.sh /path/to/GEOmine [commit]` re-vendors via `git archive` |
| `label.sh` | the step: working copy + overlay → gates → `run_stage1_update.sh` → publish `annotations.csv` |
| `register_partition.R` | the registration gates for a new snapshot's 1a/1b partition |
| `partition_overlay.R` | appended to the working copy's `R/label_routing.R`: merges the auto-registry |
| `run_info.R` | writes `results/label_run.json` (published as `annotations.info.json`) |

Test: `bash tests/test_label_gates.sh` (in the container; hermetic).
