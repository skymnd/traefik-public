#!/usr/bin/env bash
# Post a weekly CrowdSec summary to ntfy. Needs docker, curl and jq.
#
# Usage: crowdsec-digest.sh [--dry-run] [--days N]
#   --dry-run  print the digest instead of sending it
#   --days N   look back N days (default 7)
#
# Configuration comes from the environment, or from digest.env next to
# docker-compose.yml (systemd loads it for the timer):
#   NTFY_URL    full topic URL, e.g. https://ntfy.example.com/crowdsec-digest
#   NTFY_TOKEN  access token of a user with write-only access to that topic
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="$(dirname "$SCRIPT_DIR")"
CONTAINER="${CONTAINER:-crowdsec}"

dry_run=0
days=7
while (( $# )); do
  case "$1" in
    --dry-run) dry_run=1 ;;
    --days) days="${2:?--days needs a number}"; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[[ "$days" =~ ^[0-9]+$ ]] && (( days > 0 )) || { echo "--days must be a positive integer" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required (sudo apt install jq)" >&2; exit 1; }

if [[ -f "$COMPOSE_DIR/digest.env" && -z "${NTFY_URL:-}" ]]; then
  set -a; . "$COMPOSE_DIR/digest.env"; set +a
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [[ -n "${ALERTS_JSON:-}" ]]; then
  # Test hook: use canned data instead of asking the CrowdSec container.
  cp "$ALERTS_JSON" "$tmp/alerts.json"
  if [[ -n "${DECISIONS_JSON:-}" ]]; then cp "$DECISIONS_JSON" "$tmp/decisions.json"; else echo '[]' > "$tmp/decisions.json"; fi
else
  # --limit 0 lifts the default cap of 50 alerts.
  docker exec "$CONTAINER" cscli alerts list --since "$((days * 24))h" --limit 0 -o json > "$tmp/alerts.json"
  # Active local bans are nice to have, do not fail the digest without them.
  docker exec "$CONTAINER" cscli decisions list --origin crowdsec -o json > "$tmp/decisions.json" 2>/dev/null \
    || echo '[]' > "$tmp/decisions.json"
fi

# cscli prints "null" when there is nothing to list, and a failed run can leave
# an empty file. Treat both as "no data".
for f in "$tmp/alerts.json" "$tmp/decisions.json"; do
  [[ -s "$f" ]] || echo null > "$f"
done

active="$(jq '(. // []) | length' "$tmp/decisions.json")"

body="$(jq -r --argjson days "$days" --argjson active "$active" '
  # "name (count)" for the five most frequent values of f, ties alphabetical.
  def top(f):
    group_by(f) | map({k: (.[0] | f), n: length})
    | sort_by(-.n, .k) | .[:5]
    | map("\(.k) (\(.n))") | join(", ");
  def ip: .source.ip // .source.value // "unknown";

  (. // []) as $alerts
  | (if ($alerts | length) == 0 then
      "No alerts in the last \($days) days."
    else
      ([$alerts[] | ip] | unique | length) as $ips
      | ([$alerts[] | (.decisions // [])[] | select(.type == "ban")] | length) as $bans
      | ([$alerts[] | (.scenario // "") | select(startswith("crowdsecurity/vpatch") or startswith("crowdsecurity/appsec"))] | length) as $appsec
      | "\($alerts | length) alerts from \($ips) IPs in the last \($days) days.",
        "Bans issued: \($bans). AppSec alerts: \($appsec).",
        "Top scenarios: \($alerts | top(.scenario // "unknown"))",
        "Top sources: \($alerts | top(ip))",
        "Top countries: \($alerts | top(.source.cn // "??"))"
    end),
  "Active local bans right now: \($active)."
' "$tmp/alerts.json")"

if (( dry_run )); then
  printf 'Title: CrowdSec weekly digest\n\n%s\n' "$body"
  exit 0
fi

: "${NTFY_URL:?NTFY_URL is not set, see digest.env.template}"
: "${NTFY_TOKEN:?NTFY_TOKEN is not set, see digest.env.template}"

# Low priority: a digest should never wake anyone up.
curl --fail --silent --show-error --max-time 30 \
  -H "Authorization: Bearer $NTFY_TOKEN" \
  -H "Title: CrowdSec weekly digest" \
  -H "Priority: low" \
  -H "Tags: shield" \
  --data-binary "$body" \
  "$NTFY_URL" > /dev/null
echo "crowdsec-digest: sent"
