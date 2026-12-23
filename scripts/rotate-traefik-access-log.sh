#!/usr/bin/env bash
# Rotate Traefik's access log. Traefik never rotates it by itself: log.maxSize,
# log.maxAge and log.maxBackups only apply to the Traefik log file, and the
# documented way to rotate access.log is an external tool plus a USR1 signal
# (Traefik then closes and reopens the file). Without this it grows forever.
#
# Keeps KEEP compressed generations (access.log.1.gz ... access.log.N.gz). Traefik
# reopens access.log when it receives USR1, and CrowdSec follows the new file.
set -euo pipefail

CONTAINER="${CONTAINER:-traefik}"
LOG_DIR="${LOG_DIR:-/var/log/traefik}"
KEEP="${KEEP:-3}"

docker exec -e "LOG_DIR=$LOG_DIR" -e "KEEP=$KEEP" "$CONTAINER" sh -eu -c '
  cd "$LOG_DIR"
  [ -s access.log ] || { echo "access.log is empty or missing, nothing to rotate"; exit 0; }
  rm -f "access.log.$KEEP.gz"
  i=$((KEEP - 1))
  while [ "$i" -ge 1 ]; do
    [ -f "access.log.$i.gz" ] && mv "access.log.$i.gz" "access.log.$((i + 1)).gz"
    i=$((i - 1))
  done
  mv access.log access.log.1
'

# Traefik now holds the renamed file open. Ask it to create a fresh access.log.
docker kill --signal=USR1 "$CONTAINER" >/dev/null
sleep 2

docker exec -e "LOG_DIR=$LOG_DIR" "$CONTAINER" sh -eu -c '
  cd "$LOG_DIR"
  gzip -f access.log.1
  ls -l access.log access.log.*.gz
'
