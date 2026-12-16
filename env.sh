#!/usr/bin/env bash
# Adapted from postgres-backup-local, Copyright (c) 2023 Pau Rodriguez-Estivill
# and Johannes Schickling. See LICENSE for the MIT permission notice.

# Sourced by backup-core.sh/init.sh only: returning 1 lets the caller's ERR
# trap fire error hooks, whereas a bare exit would skip them silently.
(return 0 2>/dev/null) || { echo 'env.sh must be sourced, not executed' >&2; exit 2; }
if [ "${POSTGRES_DB}" = "**None**" -a "${POSTGRES_DB_FILE}" = "**None**" ]; then
  echo "You need to set the POSTGRES_DB or POSTGRES_DB_FILE environment variable."
  return 1
fi
# Connection-file variants follow the same file-over-environment precedence.
if [ "${POSTGRES_HOST_FILE:-**None**}" != "**None**" ]; then
  if [ ! -r "${POSTGRES_HOST_FILE}" ]; then
    echo "Missing POSTGRES_HOST_FILE file."
    return 1
  fi
  POSTGRES_HOST=$(cat "${POSTGRES_HOST_FILE}")
fi
if [ "${POSTGRES_HOST}" = "**None**" ]; then
  if [ -n "${POSTGRES_PORT_5432_TCP_ADDR}" ]; then
    POSTGRES_HOST=${POSTGRES_PORT_5432_TCP_ADDR}
    POSTGRES_PORT=${POSTGRES_PORT_5432_TCP_PORT}
  else
    echo "You need to set the POSTGRES_HOST environment variable."
    return 1
  fi
fi
if [ "${POSTGRES_PORT_FILE:-**None**}" != "**None**" ]; then
  if [ ! -r "${POSTGRES_PORT_FILE}" ]; then
    echo "Missing POSTGRES_PORT_FILE file."
    return 1
  fi
  POSTGRES_PORT=$(cat "${POSTGRES_PORT_FILE}")
fi
if [ "${POSTGRES_USER}" = "**None**" -a "${POSTGRES_USER_FILE}" = "**None**" ]; then
  echo "You need to set the POSTGRES_USER or POSTGRES_USER_FILE environment variable."
  return 1
fi
if [ "${POSTGRES_PASSWORD}" = "**None**" -a "${POSTGRES_PASSWORD_FILE}" = "**None**" -a "${POSTGRES_PASSFILE_STORE}" = "**None**" ]; then
  echo "You need to set the POSTGRES_PASSWORD or POSTGRES_PASSWORD_FILE or POSTGRES_PASSFILE_STORE environment variable or link to a container named POSTGRES."
  return 1
fi

# Secret files retain upstream precedence over their environment counterparts.
if [ "${POSTGRES_DB_FILE}" = "**None**" ]; then
  POSTGRES_DBS=$(echo "${POSTGRES_DB}" | tr , " ")
elif [ -r "${POSTGRES_DB_FILE}" ]; then
  POSTGRES_DBS=$(tr ',;\n\r\t' '      ' < "${POSTGRES_DB_FILE}")
else
  echo "Missing POSTGRES_DB_FILE file."
  return 1
fi
# An empty or separator-only list would run zero dumps and still report success.
if [[ ! $POSTGRES_DBS =~ [^[:space:]] ]]; then
  echo "POSTGRES_DB / POSTGRES_DB_FILE produced an empty database list."
  return 1
fi
if [ "${POSTGRES_USER_FILE}" = "**None**" ]; then
  export PGUSER="${POSTGRES_USER}"
elif [ -r "${POSTGRES_USER_FILE}" ]; then
  export PGUSER=$(cat "${POSTGRES_USER_FILE}")
else
  echo "Missing POSTGRES_USER_FILE file."
  return 1
fi
if [ "${POSTGRES_PASSWORD_FILE}" = "**None**" -a "${POSTGRES_PASSFILE_STORE}" = "**None**" ]; then
  export PGPASSWORD="${POSTGRES_PASSWORD}"
elif [ -r "${POSTGRES_PASSWORD_FILE}" ]; then
  export PGPASSWORD=$(cat "${POSTGRES_PASSWORD_FILE}")
elif [ -r "${POSTGRES_PASSFILE_STORE}" ]; then
  export PGPASSFILE="${POSTGRES_PASSFILE_STORE}"
else
  echo "Missing POSTGRES_PASSWORD_FILE or POSTGRES_PASSFILE_STORE file."
  return 1
fi
export PGHOST="${POSTGRES_HOST}"
export PGPORT="${POSTGRES_PORT}"
# Fail at startup validation, not on the first scheduled find/dump.
for _var in BACKUP_WAIT_TIMEOUT BACKUP_KEEP_MINS BACKUP_KEEP_DAYS BACKUP_KEEP_WEEKS BACKUP_KEEP_MONTHS; do
  if [[ ! ${!_var} =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "${_var} must be a non-negative integer." >&2
    return 1
  fi
done
if [[ ! $POSTGRES_HOST =~ [^[:space:]] || ! $PGUSER =~ [^[:space:]] ]]; then
  echo "POSTGRES_HOST and POSTGRES_USER must be non-empty after resolving *_FILE values." >&2
  return 1
fi
KEEP_MINS=${BACKUP_KEEP_MINS}
KEEP_DAYS=${BACKUP_KEEP_DAYS}
KEEP_WEEKS=$((BACKUP_KEEP_WEEKS * 7 + 1))
KEEP_MONTHS=$((BACKUP_KEEP_MONTHS * 31 + 1))

if [ ! -d "${BACKUP_DIR}" ] || [ ! -w "${BACKUP_DIR}" ] || [ ! -x "${BACKUP_DIR}" ]; then
  echo "BACKUP_DIR points to a file or folder with insufficient permissions."
  return 1
fi
