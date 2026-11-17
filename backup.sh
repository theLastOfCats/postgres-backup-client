#!/usr/bin/env bash
# Run every backup through this wrapper so health reflects its completed result.
umask 077
state=/tmp/pgbackup-state
if [ ! -e "$state" ] && [ ! -L "$state" ]; then
  mkdir "$state" 2>/dev/null || {
    echo "Cannot create backup state directory: $state" >&2
    exit 1
  }
fi
if [ -L "$state" ] || [ ! -d "$state" ] || [ ! -w "$state" ] || [ ! -x "$state" ]; then
  echo "Backup state directory is not a writable private directory: $state" >&2
  exit 1
fi
owner=$(stat -c %u "$state") || exit 1
mode=$(stat -c %a "$state") || exit 1
if [ "$owner" != "$(id -u)" ] || (( (8#$mode & 077) != 0 )); then
  echo "Backup state directory must be owned by the current user and private: $state" >&2
  exit 1
fi

/backup-core.sh
status=$?
tmp=$(mktemp "$state/.last-exit.XXXXXXXX") || {
  echo "Cannot create backup status file" >&2
  exit 1
}
trap 'rm -f -- "$tmp"' EXIT
if ! printf '%s\n' "$status" > "$tmp" || ! mv -fT -- "$tmp" "$state/last-exit"; then
  echo "Cannot write backup status file" >&2
  exit 1
fi
exit "$status"
