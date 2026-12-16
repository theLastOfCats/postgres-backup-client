#!/usr/bin/env bash
set -euo pipefail

engine=${CONTAINER_ENGINE:-docker}
image=${BACKUP_IMAGE:?BACKUP_IMAGE must identify the image to scan}
compare=${COMPARE_IMAGE:-}
output=${SCAN_OUTPUT_DIR:-artifacts/scans}

case "$(basename "$engine")" in
  podman) engine_kind=podman ;;
  docker) engine_kind=docker ;;
  *) echo "CONTAINER_ENGINE must be docker or podman" >&2; exit 2 ;;
esac

mkdir -p "$output"
output=$(cd "$output" && pwd -P)
cache=$(mktemp -d "${TMPDIR:-/tmp}/postgres-backup-trivy.XXXXXXXX")
cache=$(cd "$cache" && pwd -P)
trap 'rm -rf -- "$cache"' EXIT

# Inspect once and use the immutable local image ID for both export and metadata.
resolve_image() {
  local ref=$1 inspect=$2
  if ! "$engine" image inspect "$ref" > "$inspect" 2>/dev/null; then
    "$engine" pull "$ref" >&2
    "$engine" image inspect "$ref" > "$inspect"
  fi
  jq -er '.[0].Id // .[0].ID' "$inspect"
}
save_image() {
  local id=$1 path=$2
  if [[ $engine_kind == podman ]]; then
    "$engine" save --format docker-archive -o "$path" "$id"
  else
    "$engine" save -o "$path" "$id"
  fi
}

image_id=$(resolve_image "$image" "$output/image-inspect.json")
save_image "$image_id" "$output/image.tar"
if [[ -n $compare ]]; then
  compare_id=$(resolve_image "$compare" "$output/compare-image-inspect.json")
  save_image "$compare_id" "$output/compare-image.tar"
fi

# Pull the official scanner exactly once, then use its resolved registry digest
# for every invocation. The scanner sees only archives and its private cache.
scanner_tag=docker.io/aquasec/trivy:latest
"$engine" pull "$scanner_tag" >&2
"$engine" image inspect "$scanner_tag" > "$output/trivy-inspect.json"
scanner_digest=$(jq -er '[.[0].RepoDigests[]? | select(test("(^|/)aquasec/trivy@sha256:[0-9a-f]{64}$")) | split("@")[1]][0] // empty' "$output/trivy-inspect.json")
scanner="docker.io/aquasec/trivy@$scanner_digest"
scanner_user=(--user "$(id -u):$(id -g)")
if [[ $engine_kind == podman ]]; then
  scanner_user+=(--userns=keep-id)
fi
trivy_opts=rw
scan_opts=ro
if [[ $engine_kind == podman ]]; then
  # SELinux enforcing (Fedora/RHEL + podman) needs a private label, else EACCES.
  trivy_opts+=',Z'
  scan_opts+=',Z'
fi
trivy() {
  "$engine" run --rm "${scanner_user[@]}" \
    -v "$cache:/trivy-cache:$trivy_opts" -v "$output:/scan-input:$scan_opts" \
    "$scanner" "$@"
}
trivy --version > "$output/trivy-version.txt"
trivy image --cache-dir /trivy-cache --download-db-only

{
  printf 'Image reference: %s\nImage ID/config digest: %s\n' "$image" "$image_id"
  printf 'archive_sha256=%s\n' "$(sha256sum "$output/image.tar" | awk '{print $1}')"
  printf 'Supercronic version: '
  "$engine" run --rm --entrypoint cat "$image_id" /usr/share/postgres-backup-client/supercronic.version
  printf 'Supercronic buildinfo:\n'
  "$engine" run --rm --entrypoint cat "$image_id" /usr/share/postgres-backup-client/supercronic.buildinfo
  printf 'PostgreSQL client: '
  "$engine" run --rm --entrypoint pg_dump "$image_id" --version
  if [[ -n $compare ]]; then
    printf 'Comparison image reference: %s\nComparison image ID/config digest: %s\n' "$compare" "$compare_id"
    printf 'Comparison archive SHA256: %s\n' "$(sha256sum "$output/compare-image.tar" | awk '{print $1}')"
  fi
  printf 'Trivy reference: %s\nTrivy registry digest: %s\n' "$scanner_tag" "$scanner_digest"
  printf 'Trivy version:\n'
  cat "$output/trivy-version.txt"
  printf 'Trivy vulnerability DB metadata:\n'
  cat "$cache/db/metadata.json"
  printf '\nTrivy vulnerability DB SHA256: %s\n' "$(sha256sum "$cache/db/trivy.db" | awk '{print $1}')"
  printf 'Trivy vulnerability DB metadata SHA256: %s\n' "$(sha256sum "$cache/db/metadata.json" | awk '{print $1}')"
} > "$output/metadata.txt"
cp "$cache/db/metadata.json" "$output/trivy-db-metadata.json"

scan() {
  local archive=$1 report=$2
  shift 2
  trivy image --cache-dir /trivy-cache --skip-db-update --offline-scan \
    --scanners vuln --pkg-types os,library --format json \
    --input "/scan-input/$archive" "$@" > "$output/$report"
}

# Complete both unrestricted reports before running the possibly failing gate.
scan image.tar report.json
if [[ -n $compare ]]; then
  scan compare-image.tar comparison-report.json
fi

# Count findings by severity, fix availability, and package without suppressing
# anything; keep the full JSON reports for inspection of individual CVEs.
summary='[.Results[]?.Vulnerabilities[]? | {severity: (.Severity // "UNKNOWN"), fix: (if (.FixedVersion // "") == "" then "unfixed" else "fixed" end), package: (.PkgName // "unknown")}] | sort_by(.severity, .fix, .package) | group_by([.severity, .fix, .package]) | .[] | "\(.[0].severity)\t\(.[0].fix)\t\(.[0].package)\t\(length)"'
{
  printf 'Image\tSeverity\tFix availability\tPackage\tFindings\n'
  jq -r "$summary" "$output/report.json" | awk '{print "new\t" $0}'
  if [[ -n $compare ]]; then
    jq -r "$summary" "$output/comparison-report.json" | awk '{print "comparison\t" $0}'
  fi
} > "$output/comparison.txt"

set +e
scan image.tar gate.json --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1
gate_status=$?
set -e
if (( gate_status != 0 )); then
  echo "Trivy gate failed (exit $gate_status); reports and archives are in $output" >&2
fi
exit "$gate_status"
