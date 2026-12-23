#!/usr/bin/env bash
# Refresh CLOUDFLARE_IP_LIST in .env from Cloudflare's published ranges.
#
# That one variable feeds both forwardedheaders.trustedips (docker-compose.yml)
# and the cloudflare-only allow list (dynamic/cloudflare-only.yml). trustedips is
# static configuration, so Traefik is recreated when the list changes. If the
# new Traefik does not answer /ping, the old .env is restored and Traefik is
# recreated again.
#
# Usage: update-cloudflare-ips.sh [--dry-run] [--no-restart]
#   --dry-run     print what would change, write nothing
#   --no-restart  update .env but do not recreate Traefik
#
# Environment overrides (used by the tests):
#   CF_IPS_V4_URL, CF_IPS_V6_URL, ENV_FILE, DOCKER_ENV_FILE, COMPOSE_DIR,
#   PING_URL
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="${COMPOSE_DIR:-$(dirname "$SCRIPT_DIR")}"
ENV_FILE="${ENV_FILE:-$COMPOSE_DIR/.env}"
DOCKER_ENV_FILE="${DOCKER_ENV_FILE:-$COMPOSE_DIR/docker.env}"
CF_IPS_V4_URL="${CF_IPS_V4_URL:-https://www.cloudflare.com/ips-v4}"
CF_IPS_V6_URL="${CF_IPS_V6_URL:-https://www.cloudflare.com/ips-v6}"
PING_URL="${PING_URL:-http://127.0.0.1:8080/ping}"
VAR=CLOUDFLARE_IP_LIST

# Cloudflare currently publishes 15 IPv4 and 7 IPv6 ranges. Refuse anything
# far below that, it is more likely a broken download than a real change.
MIN_V4=5
MIN_V6=2

dry_run=0
restart=1
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=1 ;;
    --no-restart) restart=0 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

log() { echo "update-cloudflare-ips: $*"; }
die() { echo "update-cloudflare-ips: ERROR: $*" >&2; exit 1; }

fetch() {
  curl --fail --silent --show-error --location \
    --max-time 30 --retry 3 --retry-delay 5 "$1"
}

valid_v4() {
  local cidr="$1" ip prefix o
  [[ "$cidr" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || return 1
  ip="${cidr%/*}"; prefix="${cidr#*/}"
  (( prefix <= 32 )) || return 1
  local IFS=.
  for o in $ip; do (( 10#$o <= 255 )) || return 1; done
}

valid_v6() {
  local cidr="$1" prefix
  [[ "$cidr" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]] || return 1
  [[ "${cidr%/*}" == *:* ]] || return 1
  prefix="${cidr#*/}"
  (( prefix <= 128 ))
}

# Print validated ranges, one per line, or fail. $1 = family (4|6), $2 = body.
validate() {
  local family="$1" body="$2" line count=0
  while IFS= read -r line; do
    line="${line//[$'\r ']/}"
    [[ -z "$line" ]] && continue
    if [[ "$family" == 4 ]]; then valid_v4 "$line"; else valid_v6 "$line"; fi \
      || die "invalid IPv$family range from Cloudflare: '$line'"
    echo "$line"
    count=$((count + 1))
  done <<< "$body"
  local min=$MIN_V4; [[ "$family" == 6 ]] && min=$MIN_V6
  (( count >= min )) || die "only $count IPv$family ranges returned, expected at least $min"
}

current_value() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  local line
  line="$(grep -E "^${VAR}=" "$file" | tail -n1 || true)"
  line="${line#*=}"
  line="${line%\"}"; line="${line#\"}"
  line="${line%\'}"; line="${line#\'}"
  printf '%s' "$line"
}

# Replace or append VAR=value in file, keeping its permissions. $3 = "add" to
# append when the variable is missing, anything else to only replace.
write_value() {
  local file="$1" value="$2" mode="$3" tmp
  if ! grep -qE "^${VAR}=" "$file" 2>/dev/null; then
    [[ "$mode" == add ]] || return 0
  fi
  tmp="$(mktemp "${file}.XXXXXX")"
  if [[ -f "$file" ]]; then
    chmod --reference="$file" "$tmp"
    # Keep the owner when run as root (the timer), so md can still edit .env.
    chown --reference="$file" "$tmp" 2>/dev/null || true
    awk -v var="$VAR" -v val="$value" '
      BEGIN { done = 0 }
      $0 ~ "^" var "=" { if (!done) { print var "=" val; done = 1 } ; next }
      { print }
      END { if (!done) print var "=" val }
    ' "$file" > "$tmp"
  else
    chmod 600 "$tmp"
    printf '%s=%s\n' "$VAR" "$value" > "$tmp"
  fi
  mv "$tmp" "$file"
}

normalize() { tr ',' '\n' | sed '/^$/d' | sort -u; }

v4_body="$(fetch "$CF_IPS_V4_URL")" || die "could not download $CF_IPS_V4_URL"
v6_body="$(fetch "$CF_IPS_V6_URL")" || die "could not download $CF_IPS_V6_URL"

v4_list="$(validate 4 "$v4_body")"
v6_list="$(validate 6 "$v6_body")"
new_value="$(printf '%s\n%s\n' "$v4_list" "$v6_list" | paste -sd, -)"
old_value="$(current_value "$ENV_FILE")"

if [[ "$(printf '%s' "$old_value" | normalize)" == "$(printf '%s' "$new_value" | normalize)" ]]; then
  log "Cloudflare ranges unchanged, nothing to do"
  exit 0
fi

log "Cloudflare ranges changed"
log "  old: ${old_value:-<unset>}"
log "  new: $new_value"
if (( dry_run )); then
  log "dry run, not writing anything"
  exit 0
fi

old_env_backup="$(mktemp)"
old_docker_env_backup=""
cleanup() { rm -f "$old_env_backup" "$old_docker_env_backup"; }
trap cleanup EXIT

[[ -f "$ENV_FILE" ]] && cp -p "$ENV_FILE" "$old_env_backup" || : > "$old_env_backup"
write_value "$ENV_FILE" "$new_value" add

# docker.env may also carry the list (older README versions said so). Keep it in
# step, but only if the variable is already there.
if [[ -f "$DOCKER_ENV_FILE" ]] && grep -qE "^${VAR}=" "$DOCKER_ENV_FILE"; then
  old_docker_env_backup="$(mktemp)"
  cp -p "$DOCKER_ENV_FILE" "$old_docker_env_backup"
  write_value "$DOCKER_ENV_FILE" "$new_value" replace
fi
log "updated $ENV_FILE"

if (( ! restart )); then
  log "--no-restart given, run 'docker compose up -d traefik' to apply"
  exit 0
fi

rollback() {
  log "rolling back to the previous list"
  cp -p "$old_env_backup" "$ENV_FILE"
  [[ -n "$old_docker_env_backup" ]] && cp -p "$old_docker_env_backup" "$DOCKER_ENV_FILE"
  docker compose --project-directory "$COMPOSE_DIR" up -d traefik || true
}

log "recreating traefik"
if ! docker compose --project-directory "$COMPOSE_DIR" up -d traefik; then
  rollback
  die "docker compose up failed"
fi

for _ in $(seq 1 30); do
  if curl --fail --silent --max-time 3 -o /dev/null "$PING_URL"; then
    log "traefik is healthy with the new list"
    exit 0
  fi
  sleep 2
done

rollback
die "traefik did not answer $PING_URL after the update"
