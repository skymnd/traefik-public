#!/usr/bin/env bash
# Offline test for crowdsec-digest.sh: canned cscli output, --dry-run, no Docker.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/../crowdsec-digest.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=0

check() { if [[ "$2" == 0 ]]; then echo "ok   - $1"; else echo "FAIL - $1"; sed 's/^/       /' "$TMP/out"; failures=$((failures + 1)); fi; }

ALERTS_JSON="$DIR/fixtures/alerts.json" DECISIONS_JSON="$DIR/fixtures/decisions.json" "$SCRIPT" --dry-run > "$TMP/out" 2>&1
check "dry run exits 0" $?
grep -q '^5 alerts from 3 IPs in the last 7 days\.$' "$TMP/out"; check "alert and IP totals" $?
grep -q 'Bans issued: 3\. AppSec alerts: 2\.' "$TMP/out"; check "ban and AppSec counts" $?
grep -q 'crowdsecurity/http-probing (2)' "$TMP/out"; check "top scenario counted" $?
grep -q '203.0.113.5 (2)' "$TMP/out" && grep -q '198.51.100.7 (2)' "$TMP/out"; check "top sources counted" $?
grep -q 'US (2)' "$TMP/out" && grep -q '?? (1)' "$TMP/out"; check "countries, missing country shown as ??" $?
grep -q 'Active local bans right now: 2\.' "$TMP/out"; check "active decisions counted" $?

# cscli prints "null" when there is nothing to list
echo null > "$TMP/null.json"
ALERTS_JSON="$TMP/null.json" "$SCRIPT" --dry-run --days 3 > "$TMP/out" 2>&1
check "null alert list exits 0" $?
grep -q 'No alerts in the last 3 days\.' "$TMP/out"; check "quiet week message" $?

"$SCRIPT" --days abc > "$TMP/out" 2>&1; [[ $? == 2 ]]; check "rejects a non-numeric --days" $?

echo
if (( failures )); then echo "$failures test(s) failed"; exit 1; fi
echo "all tests passed"
