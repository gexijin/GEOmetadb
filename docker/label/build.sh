#!/usr/bin/env bash
# build.sh -- build the geomine-label image from a GEOmine checkout.
#
#   build.sh                 build from GEOMINE_SRC (label.env) at its HEAD commit
#   build.sh <commit-ish>    build from that commit instead
#
# The GEOmine code goes in via `git archive`, so the image holds exactly one
# commit: no data/, no results/, no uncommitted edits (a dirty tree is reported,
# not included). The commit becomes GEOMINE_CODE_REVISION, which GEOmine records
# in every annotation_attempt row, and an extra image tag geomine-label:<sha12>.
# Nothing in the GEOmine checkout is modified.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE=${GEOMINE_LABEL_ENV:-"$HERE/label.env"}
if [ -r "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi
: "${GEOMINE_SRC:?set GEOMINE_SRC (the GEOmine checkout) in $ENV_FILE}"
IMAGE=${IMAGE:-geomine-label:latest}
REV_SPEC=${1:-HEAD}

git -C "$GEOMINE_SRC" rev-parse --git-dir >/dev/null
REV=$(git -C "$GEOMINE_SRC" rev-parse --verify "$REV_SPEC^{commit}")
if [ "$REV_SPEC" = HEAD ] && [ -n "$(git -C "$GEOMINE_SRC" status --porcelain --untracked-files=no)" ]; then
  echo "note: $GEOMINE_SRC has uncommitted changes; they are NOT in the image (building $REV)" >&2
fi

CTX=$(mktemp -d "${TMPDIR:-/tmp}/geomine-label-build.XXXXXX")
trap 'rm -rf "$CTX"' EXIT
mkdir -p "$CTX/geomine" "$CTX/label"
# Stage 1 needs R/, config/ and harmonization/ (make_report.R) plus the launcher.
git -C "$GEOMINE_SRC" archive "$REV" R config harmonization run_stage1_update.sh \
  | tar -x -C "$CTX/geomine"
for f in Dockerfile entrypoint.sh register_partition.R partition_overlay.R run_info.R selftest.sh; do
  cp "$HERE/$f" "$CTX/label/"
done

platform=(); [ -n "${BUILD_PLATFORM:-}" ] && platform=(--platform "$BUILD_PLATFORM")
docker build ${platform[@]+"${platform[@]}"} \
  --build-arg GEOMINE_CODE_REVISION="$REV" \
  -f "$CTX/label/Dockerfile" -t "$IMAGE" -t "geomine-label:${REV:0:12}" "$CTX"
echo "built $IMAGE (= geomine-label:${REV:0:12}) from GEOmine $REV"
