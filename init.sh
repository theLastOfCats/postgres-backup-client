#!/usr/bin/env bash
set -Eeo pipefail
umask 077
state=/tmp/pgbackup-state
if [[ ! -e "$state" && ! -L "$state" ]]; then
  mkdir -m 700 "$state"
fi
if [[ -L "$state" || ! -d "$state" || ! -O "$state" || ! -w "$state" || ! -x "$state" || $(stat -c %a "$state") != 700 ]]; then
  echo 'State directory must be a private writable directory owned by the current UID: /tmp/pgbackup-state' >&2
  exit 1
fi
if [[ "$VALIDATE_ON_START" == TRUE ]]; then
  source /env.sh
fi
schedule=$SCHEDULE
if [[ "$schedule" =~ [[:cntrl:]] ]]; then
  echo 'SCHEDULE must not contain control characters or newlines' >&2
  exit 1
fi
case "$schedule" in
  @midnight) schedule=@daily ;;
  @yearly|@annually|@monthly|@weekly|@daily|@hourly) ;;
  @*) echo 'SCHEDULE supports calendar descriptors only; @every is not supported' >&2; exit 1 ;;
  *)
    # Only cron punctuation, ASCII names and digits; never shell syntax.
    if [[ ! "$schedule" =~ ^[a-zA-Z0-9*,/[:space:]-]+$ ]]; then
      echo 'SCHEDULE contains invalid cron characters' >&2; exit 1
    fi
    read -r -a fields <<< "$schedule"
    if [[ ${#fields[@]} != 5 ]]; then
      echo 'SCHEDULE must contain exactly five cron fields (no seconds or year)' >&2; exit 1
    fi
    ;;
esac
crontab=$(mktemp "$state/crontab.XXXXXX")
printf '%s /backup.sh\n' "$schedule" > "$crontab"
if ! supercronic -test "$crontab"; then
  rm -f -- "$crontab"
  exit 1
fi
mv -fT "$crontab" "$state/crontab"
status=$(mktemp "$state/last-exit.XXXXXX")
printf '0\n' > "$status"
mv -fT "$status" "$state/last-exit"

# A startup dump is deliberately synchronous. Signals request drain, not an
# orphaned dump or a scheduler started after the container was asked to stop.
stopping=0
trap 'stopping=1' TERM INT
if [[ "$BACKUP_ON_START" == TRUE && "$stopping" == 0 ]]; then
  /backup.sh &
  child=$!
  # A trapped signal interrupts wait; keep waiting until that same child exits.
  while true; do
    wait "$child" || :
    if ! kill -0 "$child" 2>/dev/null; then
      break
    fi
  done
fi
if [[ "$stopping" == 1 ]]; then
  exit 0
fi
exec supercronic -passthrough-logs "$state/crontab"
