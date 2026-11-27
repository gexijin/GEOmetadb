#!/usr/bin/env bash
# test_label_gates.sh -- hermetic test of the label step's registration gates
# (geomine/register_partition.R) and registry overlay (geomine/partition_overlay.R)
# against the vendored GEOmine code. Builds small synthetic GEOmetadb files whose
# partitions sit just above/below the largest hand-registered snapshot; no real
# data, no network, no key. Needs R (DBI, RSQLite) and sqlite3: run it in the
# container, e.g. `.devcontainer/run.sh test` or `bash tests/test_label_gates.sh`.
set -uo pipefail
GM="$(cd "$(dirname "$0")/../geomine" && pwd)"
T=$(mktemp -d)
# A working copy of the vendored code with the overlay, as geomine/label.sh makes it.
mkdir -p "$T/work" && cp -R "$GM/code/." "$T/work/" \
  && cat "$GM/partition_overlay.R" >> "$T/work/R/label_routing.R" || { echo "FAIL - setup"; exit 1; }
cd "$T/work"
fails=0
ok()   { echo "ok - $*"; }
bad()  { echo "FAIL - $*"; fails=$((fails + 1)); }

# Baseline: the largest snapshot in GEOmine's hand-curated registry.
read -r B_TOT B_1A B_1B < <(Rscript -e 'source("R/label_routing.R");
  p <- KNOWN_LABEL_PARTITIONS[[which.max(vapply(KNOWN_LABEL_PARTITIONS, `[[`, 1L, "total"))]];
  cat(p[["total"]], p[["1a"]], p[["1b"]])' 2>/dev/null)
B_TS=$(Rscript -e 'source("R/label_routing.R");
  cat(names(KNOWN_LABEL_PARTITIONS)[which.max(vapply(KNOWN_LABEL_PARTITIONS, `[[`, 1L, "total"))])' 2>/dev/null)
[ -n "${B_TOT:-}" ] || { echo "FAIL - could not read KNOWN_LABEL_PARTITIONS"; exit 1; }
echo "# baseline '$B_TS': total=$B_TOT 1a=$B_1A 1b=$B_1B"

# make_db NAME TIMESTAMP N1A N1B -> $T/NAME.sqlite (GSE1..N1A human, the rest plant)
make_db() {
  sqlite3 "$T/$1.sqlite" <<SQL
CREATE TABLE metaInfo(name TEXT, value TEXT);
INSERT INTO metaInfo VALUES ('creation timestamp', '$2');
CREATE TABLE gse(gse TEXT);
CREATE TABLE gsm(gsm TEXT, organism_ch1 TEXT);
CREATE TABLE gse_gsm(gse TEXT, gsm TEXT);
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < $3 + $4)
  INSERT INTO gse SELECT 'GSE' || i FROM c;
INSERT INTO gsm SELECT 'GSM' || substr(gse, 4),
  CASE WHEN CAST(substr(gse, 4) AS INTEGER) <= $3 THEN 'Homo sapiens' ELSE 'Arabidopsis thaliana' END
  FROM gse;
INSERT INTO gse_gsm SELECT gse, 'GSM' || substr(gse, 4) FROM gse;
SQL
}
# reg DB REGISTRY [args] -> exit status of register_partition.R
reg() {
  local db=$1 r=$2; shift 2
  GEOMINE_GEOMETADB="$T/$db.sqlite" GEOMINE_LABEL_PARTITIONS="$r" \
    Rscript "$GM/register_partition.R" "$@" > "$T/$db.out" 2>&1
}
expect() {  # expect WANT_STATUS LABEL DB REGISTRY [args]
  local want=$1 label=$2; shift 2
  reg "$@"; local got=$?
  if [ "$got" -eq "$want" ]; then ok "$label (exit $got)"; else bad "$label: exit $got, wanted $want"; sed 's/^/    /' "$T/$1.out"; fi
}
rows() { [ -s "$1" ] && echo $(( $(wc -l < "$1") - 1 )) || echo 0; }

R="$T/registry.tsv"
make_db grow    "2099-01-01 00:00:00" $((B_1A + 2500)) $((B_1B + 500))
make_db inplace "2099-01-01 00:00:00" $((B_1A + 2600)) $((B_1B + 500))
make_db shrink  "2099-02-01 00:00:00" $((B_1A - 10))   "$B_1B"
make_db huge    "2099-03-01 00:00:00" $((B_1A + 30000)) "$B_1B"
make_db drop1b  "2099-04-01 00:00:00" $((B_1A + 6000)) $((B_1B - 2500))
make_db dry     "2099-05-01 00:00:00" $((B_1A + 3000)) $((B_1B + 600))
make_db known   "$B_TS"               "$B_1A" "$B_1B"
make_db same    "2099-06-01 00:00:00" "$B_1A" "$B_1B"

expect 0 "hand-registered snapshot is accepted as already registered" known "$R"
[ "$(rows "$R")" = 0 ] && ok "...and nothing is written" || bad "registry written for a known snapshot"

expect 0 "additive snapshot within bounds is auto-registered" grow "$R"
[ "$(rows "$R")" = 1 ] && grep -q $'\tauto\t' "$R" && ok "...one 'auto' row" || bad "registry row missing"
expect 0 "re-running on the same snapshot is a no-op" grow "$R"
[ "$(rows "$R")" = 1 ] && ok "...still one row" || bad "duplicate registry row"

expect 3 "same timestamp, different triple (in-place change) is refused" inplace "$R"
expect 3 "shrinking total is refused" shrink "$R"
expect 0 "unchanged total under a new timestamp (enrich/repair run) is accepted" same "$T/registry_same.tsv"
expect 3 "more than LABEL_MAX_NEW new series is refused" huge "$R"
LABEL_MAX_NEW=50000 expect 0 "...unless LABEL_MAX_NEW is raised" huge "$T/registry_huge.tsv"
expect 3 "1b dropping by more than LABEL_MAX_DROP is refused" drop1b "$R"
expect 0 "dry run of a passing snapshot" dry "$R" --dry-run
grep -q "2099-05-01" "$R" && bad "dry run wrote the registry" || ok "...and writes nothing"
[ "$(rows "$R")" = 1 ] && ok "refused snapshots wrote nothing" || bad "a refused snapshot was registered"

cp "$R" "$T/registry_force.tsv"
expect 0 "--force registers a refused snapshot" shrink "$T/registry_force.tsv" --force
grep -q $'\tforced\t' "$T/registry_force.tsv" && ok "...marked 'forced'" || bad "forced row not marked"

# Overlay: the image's R/label_routing.R merges the registry, and GEOmine's own
# routing test (monotonic registry) still passes with it.
GEOMINE_LABEL_PARTITIONS="$R" WANT=$((B_TOT + 3000)) Rscript -e 'source("R/label_routing.R");
  stopifnot(identical(KNOWN_LABEL_PARTITIONS[["2099-01-01 00:00:00"]][["total"]],
                      as.integer(Sys.getenv("WANT"))))' >/dev/null 2>&1 \
  && ok "overlay merges the auto-registered snapshot" || bad "overlay did not merge the registry"
GEOMINE_LABEL_PARTITIONS="$R" Rscript R/test_label_routing.R > "$T/routing.out" 2>&1 \
  && ok "GEOmine test_label_routing.R passes with the overlay" \
  || { bad "test_label_routing.R fails with the overlay"; tail -5 "$T/routing.out"; }
printf 'timestamp\ttotal\tn_1a\tn_1b\n%s\t1\t1\t0\n' "$B_TS" > "$T/conflict.tsv"
GEOMINE_LABEL_PARTITIONS="$T/conflict.tsv" Rscript -e 'source("R/label_routing.R")' >/dev/null 2>&1 \
  && bad "overlay accepted a registry contradicting KNOWN_LABEL_PARTITIONS" \
  || ok "overlay refuses a registry contradicting KNOWN_LABEL_PARTITIONS"
GEOMINE_LABEL_PARTITIONS="" Rscript -e 'source("R/label_routing.R")' >/dev/null 2>&1 \
  && ok "no registry: label_routing.R behaves as in GEOmine" || bad "overlay breaks without a registry"

rm -rf "$T"
if [ "$fails" -gt 0 ]; then echo "SELFTEST FAILED: $fails"; exit 1; fi
echo "SELFTEST OK"
