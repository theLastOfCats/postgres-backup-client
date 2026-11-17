#!/usr/bin/env bash
# Adapted from postgres-backup-local, Copyright (c) 2023 Pau Rodriguez-Estivill
# and Johannes Schickling. See LICENSE for the MIT permission notice.
set -Eeo pipefail

HOOKS_DIR=/hooks
partial=""
on_error() {
  if [ -n "$partial" ]; then
    rm -rf -- "$partial"
  fi
  if [ -d "$HOOKS_DIR" ]; then
    run-parts -a error "$HOOKS_DIR"
  fi
}
trap on_error ERR

source "$(dirname "$0")/env.sh"
if [ -d "$HOOKS_DIR" ]; then
  run-parts -a pre-backup --exit-on-error "$HOOKS_DIR"
fi
mkdir -p "${BACKUP_DIR}/last/" "${BACKUP_DIR}/daily/" "${BACKUP_DIR}/weekly/" "${BACKUP_DIR}/monthly/"

for DB in ${POSTGRES_DBS}; do
  LAST_FILENAME="${DB}-$(date +%Y%m%d-%H%M%S)${BACKUP_SUFFIX}"
  DAILY_FILENAME="${DB}-$(date +%Y%m%d)${BACKUP_SUFFIX}"
  WEEKLY_FILENAME="${DB}-$(date +%G%V)${BACKUP_SUFFIX}"
  MONTHLY_FILENAME="${DB}-$(date +%Y%m)${BACKUP_SUFFIX}"
  FILE="${BACKUP_DIR}/last/${LAST_FILENAME}"
  DFILE="${BACKUP_DIR}/daily/${DAILY_FILENAME}"
  WFILE="${BACKUP_DIR}/weekly/${WEEKLY_FILENAME}"
  MFILE="${BACKUP_DIR}/monthly/${MONTHLY_FILENAME}"

  # Publish only completed dumps, preserving an earlier same-second backup on failure.
  partial="${FILE}.partial.$$"
  if [ "${POSTGRES_CLUSTER}" = "TRUE" ]; then
    echo "Creating cluster dump of ${DB} database from ${POSTGRES_HOST}..."
    pg_dumpall -l "${DB}" ${POSTGRES_EXTRA_OPTS} | gzip > "$partial"
  else
    echo "Creating dump of ${DB} database from ${POSTGRES_HOST}..."
    pg_dump -d "${DB}" -f "$partial" ${POSTGRES_EXTRA_OPTS}
  fi
  if [ -d "$FILE" ] && [ ! -L "$FILE" ]; then
    rm -rf -- "$FILE"
  fi
  mv -fT -- "$partial" "$FILE"
  partial=""

  if [ -d "$FILE" ]; then
    # Directory-format dumps contain multiple files; retain hardlinks to each.
    for category in "$DFILE" "$WFILE" "$MFILE"; do
      new="${category}-new"
      rm -rf -- "$new"
      cp -al -- "$FILE" "$new"
      rm -rf -- "$category"
      mv -T -- "$new" "$category"
    done
  else
    ln -vfT -- "$FILE" "$DFILE"
    ln -vfT -- "$FILE" "$WFILE"
    ln -vfT -- "$FILE" "$MFILE"
  fi

  if [ "${BACKUP_LATEST_TYPE}" = symlink ] || [ "${BACKUP_LATEST_TYPE}" = hardlink ]; then
    for category in last daily weekly monthly; do
      case "$category" in
        last) filename=$LAST_FILENAME ;;
        daily) filename=$DAILY_FILENAME ;;
        weekly) filename=$WEEKLY_FILENAME ;;
        monthly) filename=$MONTHLY_FILENAME ;;
      esac
      dir="${BACKUP_DIR}/${category}"
      latest="${dir}/${DB}-latest${BACKUP_SUFFIX}"
      # A previous directory-format hardlink tree cannot be replaced by ln -f.
      if [ -d "$latest" ] && [ ! -L "$latest" ]; then
        rm -rf -- "$latest"
      fi
      if [ "${BACKUP_LATEST_TYPE}" = symlink ]; then
        ln -sfnT -- "$filename" "$latest"
      elif [ -d "${dir}/${filename}" ]; then
        # Directories cannot be hardlinked; make a tree of hardlinked files.
        rm -f -- "$latest"
        cp -al -- "${dir}/${filename}" "$latest"
      else
        ln -fT -- "${dir}/${filename}" "$latest"
      fi
    done
  else
    echo "Not updating latest backup."
  fi

  echo "Cleaning older files for ${DB} database from ${POSTGRES_HOST}..."
  find "${BACKUP_DIR}/last" -maxdepth 1 -mmin "+${KEEP_MINS}" -name "${DB}-*${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
  find "${BACKUP_DIR}/daily" -maxdepth 1 -mtime "+${KEEP_DAYS}" -name "${DB}-*${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
  find "${BACKUP_DIR}/weekly" -maxdepth 1 -mtime "+${KEEP_WEEKS}" -name "${DB}-*${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
  find "${BACKUP_DIR}/monthly" -maxdepth 1 -mtime "+${KEEP_MONTHS}" -name "${DB}-*${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
done

echo "SQL backup created successfully"
if [ -d "$HOOKS_DIR" ]; then
  run-parts -a post-backup --reverse --exit-on-error "$HOOKS_DIR"
fi
