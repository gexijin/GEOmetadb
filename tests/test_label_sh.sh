#!/usr/bin/env bash
# test_label_sh.sh -- hermetic test of geomine/label.sh's outcome handling: which
# GEOmine exits count as "unresolved" (publish, exit 2) and which are errors
# (exit 1, pending.env kept so the in-flight batch is resumed). Runs the REAL
# label.sh against stand-in GEOmine scripts; no network, no key, no real data.
# Needs R and sqlite3: run it in the container (`.devcontainer/run.sh test`).
set -uo pipefail
GM="$(cd "$(dirname "$0")/../geomine" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok()  { echo "ok - $*"; }
bad() { echo "FAIL - $*"; fails=$((fails + 1)); }

# A geomine/ dir: the real label.sh + stand-ins for the vendored code and helpers.
F="$T/geomine"; mkdir -p "$F/code/R"
cp "$GM/label.sh" "$F/"
echo 'commit=0000000000000000000000000000000000000000' > "$F/VENDORED"
: > "$F/partition_overlay.R"; : > "$F/code/R/label_routing.R"
echo 'quit(status = as.integer(Sys.getenv("STUB_REG", "0")))' > "$F/register_partition.R"
echo 'writeLines(c("run_id","x"), "results/label_run.json")' > "$F/run_info.R"
echo 'writeLines(c("gse","GSE1"), "results/annotations.csv")' > "$F/code/R/make_report.R"
: > "$F/code/R/llm_cost.R"
# run_stage1_update.sh stand-in. STUB: ok | unresolved (GEOmine's own report) |
# crash_after_retry (1a left a retry list, then 1b failed) | crash
cat > "$F/code/run_stage1_update.sh" <<'EOF'
#!/usr/bin/env bash
case "$STUB" in
  ok)                 Rscript R/make_report.R; exit 0 ;;
  unresolved)         echo GSE9 > results/stage1_update_1a_retry.txt
                      echo "Stage 1 update finished with 1 unresolved GSEs; rerun with the same GEOMINE_RUN_ID" >&2
                      exit 1 ;;
  crash_after_retry)  echo GSE9 > results/stage1_update_1a_retry.txt
                      echo "Error: HTTP 503 polling batch (1b)" >&2; exit 1 ;;
  crash)              echo "Error: something" >&2; exit 1 ;;
esac
EOF
chmod +x "$F/code/run_stage1_update.sh"

DB="$T/db.sqlite"
sqlite3 "$DB" "CREATE TABLE metaInfo(name TEXT, value TEXT);
               INSERT INTO metaInfo VALUES ('creation timestamp', '2099-01-01 00:00:00');"
L="$T/label"; mkdir -p "$L/data"; echo x > "$L/data/geomine.sqlite"   # store must exist
run() {  # run STUB -> exit status of label.sh run
  rm -f "$T/pub/annotations.csv" "$L/state/pending.env"
  STUB=$1 GEOMETADB_DB="$DB" LABEL_DIR="$L" ANNOTATIONS_DIR="$T/pub" OPENAI_API_KEY=dummy \
    bash "$F/label.sh" run > "$T/out" 2>&1
}
expect() {  # expect STUB WANT_EXIT PUBLISHED(yes|no) PENDING(yes|no) LABEL
  run "$1"; local st=$? pub=no pen=no
  [ -s "$T/pub/annotations.csv" ] && pub=yes
  [ -f "$L/state/pending.env" ] && pen=yes
  if [ "$st" = "$2" ] && [ "$pub" = "$3" ] && [ "$pen" = "$4" ]; then ok "$5"
  else bad "$5: exit $st published=$pub pending=$pen (wanted $2/$3/$4)"; sed 's/^/    /' "$T/out"; fi
}

expect ok                0 yes no  "clean run: published, exit 0"
expect unresolved        2 yes no  "GEOmine reports unresolved GSEs: rest published, exit 2"
expect crash_after_retry 1 no  yes "crash after a retry list was written: error, pending kept"
expect crash             1 no  yes "crash: error, pending kept"
STUB_REG=3 expect ok     3 no  no  "gates refuse: exit 3, nothing published"

if [ "$fails" -gt 0 ]; then echo "LABEL.SH TEST FAILED: $fails"; exit 1; fi
echo "LABEL.SH TEST OK"
