#!/usr/bin/env bash
# vendor.sh -- (re)vendor GEOmine's Stage-1 code into geomine/code/.
#
#   geomine/vendor.sh /path/to/GEOmine [commit-ish]     (default: HEAD)
#
# Copies R/, config/, harmonization/ and run_stage1_update.sh of ONE commit via
# `git archive` (no data, no uncommitted edits) and records the commit in
# geomine/VENDORED. geomine/code/ stays byte-identical to that commit; the
# partition overlay is applied to a working copy at run time (geomine/label.sh),
# never here. Review `git diff --stat geomine/code` and commit the result.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC=${1:?usage: geomine/vendor.sh /path/to/GEOmine [commit-ish]}
REV=$(git -C "$SRC" rev-parse --verify "${2:-HEAD}^{commit}")
if [ -z "${2:-}" ] && [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no)" ]; then
  echo "note: $SRC has uncommitted changes; they are NOT vendored (using $REV)" >&2
fi
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
git -C "$SRC" archive "$REV" R config harmonization run_stage1_update.sh | tar -x -C "$TMP"
rm -rf "$HERE/code"; mv "$TMP" "$HERE/code"; trap - EXIT
chmod 0755 "$HERE/code"
{ echo "commit=$REV"
  echo "subject=$(git -C "$SRC" log -1 --format=%s "$REV")"
  echo "committed=$(git -C "$SRC" log -1 --format=%cI "$REV")"
  echo "vendored=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$HERE/VENDORED"
echo "vendored GEOmine $REV into $HERE/code ($(find "$HERE/code" -type f | wc -l | tr -d ' ') files)"
