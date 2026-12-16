#!/usr/bin/env bash
# Adapted from postgres-backup-local, Copyright (c) 2023 Pau Rodriguez-Estivill
# and Johannes Schickling. See LICENSE for the MIT permission notice.
set -Eeo pipefail

HOOKS_DIR=/hooks
partial=""
newdir=""
cleanup_partial() {
  if [ -n "$partial" ]; then
    rm -rf -- "$partial"
  fi
  if [ -n "$newdir" ]; then
    rm -rf -- "$newdir"
  fi
}
on_error() {
  cleanup_partial
  if [ -d "$HOOKS_DIR" ]; then
    run-parts -a error "$HOOKS_DIR"
  fi
}
trap on_error ERR
# EXIT too: a signal-killed manual run must not strand *.partial.* files.
trap cleanup_partial EXIT

wait_for_database() {
  local database="" seconds=$BACKUP_WAIT_TIMEOUT
  if [[ ! $seconds =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo 'BACKUP_WAIT_TIMEOUT must be a non-negative integer in seconds.' >&2
    return 1
  fi
  if [[ $seconds == 0 ]]; then
    return 0
  fi
  if [[ $POSTGRES_DBS =~ [^[:space:]]+ ]]; then
    database=${BASH_REMATCH[0]}
  fi
  # Limit the whole loop, including DNS and sleep, not just each probe.
  if timeout --kill-after=1s "${seconds}s" bash -c '
    until pg_isready --quiet --timeout=2 --dbname="$1"; do
      if [[ $? == 3 ]]; then exit 3; fi
      if [[ -z $waiting ]]; then
        echo "Waiting for PostgreSQL to accept connections..." >&2
        waiting=1
      fi
      sleep 1
    done
  ' _ "$database"; then
    return 0
  else
    case $? in
      124|137) echo "PostgreSQL did not become ready within ${seconds}s; backup aborted before dump creation." >&2 ;;
      *) echo 'PostgreSQL readiness probe could not run; backup aborted before dump creation.' >&2 ;;
    esac
    return 1
  fi
}

source "$(dirname "$0")/env.sh"
if [ -d "$HOOKS_DIR" ]; then
  run-parts -a pre-backup --exit-on-error "$HOOKS_DIR"
fi
wait_for_database
mkdir -p "${BACKUP_DIR}/last/" "${BACKUP_DIR}/daily/" "${BACKUP_DIR}/weekly/" "${BACKUP_DIR}/monthly/"

for DB in ${POSTGRES_DBS}; do
  # One timestamp for all four names, so a boundary crossing cannot split them.
  read -r ts_last ts_daily ts_weekly ts_monthly < <(date '+%Y%m%d-%H%M%S %Y%m%d %G%V %Y%m')
  LAST_FILENAME="${DB}-${ts_last}${BACKUP_SUFFIX}"
  DAILY_FILENAME="${DB}-${ts_daily}${BACKUP_SUFFIX}"
  WEEKLY_FILENAME="${DB}-${ts_weekly}${BACKUP_SUFFIX}"
  MONTHLY_FILENAME="${DB}-${ts_monthly}${BACKUP_SUFFIX}"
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
      newdir=$new
      rm -rf -- "$new"
      cp -al -- "$FILE" "$new"
      rm -rf -- "$category"
      mv -T -- "$new" "$category"
      newdir=""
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
      if [ "${BACKUP_LATEST_TYPE}" = symlink ]; then
        # ln cannot replace an existing directory (e.g. from a hardlink run).
        if [ -d "$latest" ] && [ ! -L "$latest" ]; then
          rm -rf -- "$latest"
        fi
        ln -sfnT -- "$filename" "$latest"
      elif [ -d "${dir}/${filename}" ]; then
        # Directories cannot be hardlinked; make a tree of hardlinked files.
        # Build beside $latest first so a failed cp -al cannot delete it.
        newlatest="${latest}.new.$$"
        newdir=$newlatest
        rm -rf -- "$newlatest"
        cp -al -- "${dir}/${filename}" "$newlatest"
        # Replace whatever was there (tree, plain file, or symlink).
        if [ -e "$latest" ] || [ -L "$latest" ]; then
          rm -rf -- "$latest"
        fi
        mv -T -- "$newlatest" "$latest"
        newdir=""
      else
        # ln -f cannot replace an existing directory either.
        if [ -d "$latest" ] && [ ! -L "$latest" ]; then
          rm -rf -- "$latest"
        fi
        ln -fT -- "${dir}/${filename}" "$latest"
      fi
    done
  else
    echo "Not updating latest backup."
  fi

  echo "Cleaning older files for ${DB} database from ${POSTGRES_HOST}..."
  # Date-shaped names scope rotation to this database: "${DB}-*" would also
  # match longer names (app vs app-analytics) and *-latest* pointers.
  find "${BACKUP_DIR}/last" -maxdepth 1 -mmin "+${KEEP_MINS}" -name "${DB}-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
  find "${BACKUP_DIR}/daily" -maxdepth 1 -mtime "+${KEEP_DAYS}" -name "${DB}-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
  find "${BACKUP_DIR}/weekly" -maxdepth 1 -mtime "+${KEEP_WEEKS}" -name "${DB}-[0-9][0-9][0-9][0-9][0-9][0-9]${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
  find "${BACKUP_DIR}/monthly" -maxdepth 1 -mtime "+${KEEP_MONTHS}" -name "${DB}-[0-9][0-9][0-9][0-9][0-9][0-9]${BACKUP_SUFFIX}" -exec rm -rvf '{}' ';'
done

echo "SQL backup created successfully"
if [ -d "$HOOKS_DIR" ]; then
  run-parts -a post-backup --reverse --exit-on-error "$HOOKS_DIR"
fi
