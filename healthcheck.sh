#!/usr/bin/env bash
set -euo pipefail
status=/tmp/pgbackup-state/last-exit
[[ -f "$status" && -r "$status" && ! -L "$status" ]] || exit 1
# cmp, unlike command substitution, does not hide malformed trailing newlines.
cmp -s "$status" <(printf '0\n')
