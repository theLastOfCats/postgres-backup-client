#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE:?}"
: "${GITHUB_RUN_ID:?}"
: "${GITHUB_RUN_ATTEMPT:?}"
: "${GITHUB_SHA:?}"
: "${GITHUB_STEP_SUMMARY:?}"

short_sha=${GITHUB_SHA:0:12}
suffix="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$short_sha"
report=artifacts/published-digests.txt
mkdir -p artifacts
: > "$report"

# verify pushed each tested image (tagged by its local image ID, after smoke
# and scan passed) under a run-scoped tag only this run can write. Publish
# needs no artifact handoff: refs are predictable from the run identity, and
# digests are read back from the registry as the source of truth.
declare -A refs
declare -A manifest_digests
for major in 15 16 17 18 19; do
  for arch in amd64 arm64; do
    ref="$IMAGE:$major-$suffix-$arch"
    manifest_digest=$(docker buildx imagetools inspect "$ref" --format '{{.Manifest.Digest}}')
    [[ $manifest_digest =~ ^sha256:[0-9a-f]{64}$ ]]
    config_digest=$(docker buildx imagetools inspect "$ref" --raw | jq -r '.config.digest')
    [[ $config_digest =~ ^sha256:[0-9a-f]{64}$ ]]
    refs["$major-$arch"]=$ref
    manifest_digests["$major-$arch"]=$manifest_digest
    printf '%s %s\n' "$ref" "$manifest_digest" | tee -a "$report"
  done
done

# All immutable multiarch manifests precede promotion, so a failed matrix or
# incomplete manifest cannot advance a tag.
declare -A manifests
for major in 15 16 17 18 19; do
  immutable="$IMAGE:$major-$suffix"
  docker buildx imagetools create --tag "$immutable" \
    "$IMAGE@${manifest_digests[$major-amd64]}" "$IMAGE@${manifest_digests[$major-arm64]}"
  digest=$(docker buildx imagetools inspect "$immutable" --format '{{.Manifest.Digest}}')
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
  docker buildx imagetools inspect "$immutable" --raw |
    jq -e '[.manifests[].platform | select(.os == "linux") | .architecture] | sort == ["amd64", "arm64"]'
  manifests[$major]=$digest
  printf '%s %s\n' "$immutable" "$digest" | tee -a "$report"
done

for major in 15 16 17 18 19; do
  immutable="$IMAGE:$major-$suffix"
  moving="$IMAGE:$major"
  docker buildx imagetools create --tag "$moving" "$IMAGE@${manifests[$major]}"
  digest=$(docker buildx imagetools inspect "$moving" --format '{{.Manifest.Digest}}')
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
  [[ $digest == "${manifests[$major]}" ]]
  printf '%s %s\n' "$moving" "$digest" | tee -a "$report"
done

{
  echo '## Published image digests'
  echo '```'
  cat "$report"
  echo '```'
} >> "$GITHUB_STEP_SUMMARY"
