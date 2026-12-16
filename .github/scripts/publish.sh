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
: > "$report"

# verify pushed each tested image to GHCR under its run-scoped tag and
# recorded the manifest/config digests. Check every ref against that record
# before assembling anything, so a missing, stale, or tampered leg cannot
# be promoted.
declare -A refs
for major in 15 16 17 18; do
  for arch in amd64 arm64; do
    dir="artifacts/image-$major-$arch"
    ref=$(awk -F= '$1 == "ref" {print $2}' "$dir/digest.txt")
    manifest_digest=$(awk -F= '$1 == "manifest_digest" {print $2}' "$dir/digest.txt")
    config_digest=$(awk -F= '$1 == "config_digest" {print $2}' "$dir/digest.txt")
    [[ $ref == "$IMAGE:$major-$suffix-$arch" ]]
    [[ $manifest_digest =~ ^sha256:[0-9a-f]{64}$ ]]
    [[ $config_digest =~ ^sha256:[0-9a-f]{64}$ ]]
    actual_manifest=$(docker buildx imagetools inspect "$ref" --format '{{.Manifest.Digest}}')
    [[ $actual_manifest == "$manifest_digest" ]]
    actual_config=$(docker buildx imagetools inspect "$ref" --raw | jq -r '.config.digest')
    [[ $actual_config == "$config_digest" ]]
    refs["$major-$arch"]=$ref
    printf '%s %s\n' "$ref" "$manifest_digest" | tee -a "$report"
  done
done

# All immutable multiarch manifests precede promotion, so a failed matrix or
# incomplete manifest cannot advance a tag.
declare -A manifests
for major in 15 16 17 18; do
  immutable="$IMAGE:$major-$suffix"
  docker buildx imagetools create --tag "$immutable" \
    "${refs[$major-amd64]}" "${refs[$major-arm64]}"
  digest=$(docker buildx imagetools inspect "$immutable" --format '{{.Manifest.Digest}}')
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
  docker buildx imagetools inspect "$immutable" --raw |
    jq -e '[.manifests[].platform | select(.os == "linux") | .architecture] | sort == ["amd64", "arm64"]'
  manifests[$major]=$digest
  printf '%s %s\n' "$immutable" "$digest" | tee -a "$report"
done

for major in 15 16 17 18; do
  immutable="$IMAGE:$major-$suffix"
  moving="$IMAGE:$major"
  docker buildx imagetools create --tag "$moving" "$immutable"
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
