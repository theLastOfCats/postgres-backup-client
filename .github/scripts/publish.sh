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

# Check every artifact before pushing anything. The metadata is generated when
# the scanner saves the exact image that passed the smoke test.
for major in 15 16 17 18; do
  for arch in amd64 arm64; do
    dir="artifacts/image-$major-$arch"
    expected=$(awk -F= '$1 == "archive_sha256" {print $2}' "$dir/metadata.txt")
    [[ $expected =~ ^[0-9a-f]{64}$ ]]
    printf '%s  %s\n' "$expected" "$dir/image.tar" | sha256sum --check --status
  done
done

# All architecture-specific tags and immutable multiarch manifests precede
# promotion, so a failed matrix or incomplete manifest cannot advance a tag.
for major in 15 16 17 18; do
  for arch in amd64 arm64; do
    dir="artifacts/image-$major-$arch"
    source=$(jq -r '.[0].Id // .[0].ID' "$dir/image-inspect.json")
    [[ $source =~ ^sha256:[0-9a-f]{64}$ ]]
    destination="$IMAGE:$major-$suffix-$arch"
    docker load --input "$dir/image.tar"
    docker tag "$source" "$destination"
    docker push "$destination"
    digest=$(docker buildx imagetools inspect "$destination" --format '{{.Manifest.Digest}}')
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
    printf '%s %s\n' "$destination" "$digest" | tee -a "$report"
  done
done

declare -A manifests
for major in 15 16 17 18; do
  immutable="$IMAGE:$major-$suffix"
  docker buildx imagetools create --tag "$immutable" \
    "$IMAGE:$major-$suffix-amd64" "$IMAGE:$major-$suffix-arm64"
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
