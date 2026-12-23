#!/usr/bin/env bash
# Offline tests for update-cloudflare-ips.sh. Uses file:// URLs, a temp dir and
# --no-restart, so it touches neither Docker nor the real .env.
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/update-cloudflare-ips.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=0

V4_OK=$'173.245.48.0/20\n103.21.244.0/22\n103.22.200.0/22\n103.31.4.0/22\n141.101.64.0/18\n108.162.192.0/18'
V6_OK=$'2400:cb00::/32\n2606:4700::/32\n2803:f800::/32'

run() { # run <v4 body> <v6 body> [extra args]; env file is $TMP/.env
  printf '%s' "$1" > "$TMP/v4"; printf '%s' "$2" > "$TMP/v6"; shift 2
  CF_IPS_V4_URL="file://$TMP/v4" CF_IPS_V6_URL="file://$TMP/v6" \
  ENV_FILE="$TMP/.env" DOCKER_ENV_FILE="$TMP/docker.env" COMPOSE_DIR="$TMP" \
    "$SCRIPT" --no-restart "$@" >"$TMP/out" 2>&1
}

check() { # check <name> <condition exit code>
  if [[ "$2" == 0 ]]; then echo "ok   - $1"; else echo "FAIL - $1"; sed 's/^/       /' "$TMP/out"; failures=$((failures + 1)); fi
}

reset_env() { printf 'MD_EMAIL=a@b.c\nCLOUDFLARE_IP_LIST=1.2.3.0/24\nBOUNCER_KEY_TRAEFIK=abc\n' > "$TMP/.env"; chmod 640 "$TMP/.env"; rm -f "$TMP/docker.env"; }

# 1. valid input rewrites only the CLOUDFLARE_IP_LIST line
reset_env
run "$V4_OK" "$V6_OK"; rc=$?
check "valid input exits 0" "$rc"
grep -q '^CLOUDFLARE_IP_LIST=173.245.48.0/20,.*,2803:f800::/32$' "$TMP/.env"; check "list written to .env" $?
grep -q '^MD_EMAIL=a@b.c$' "$TMP/.env" && grep -q '^BOUNCER_KEY_TRAEFIK=abc$' "$TMP/.env"; check "other variables untouched" $?
[[ "$(stat -c %a "$TMP/.env")" == 640 ]]; check "file permissions preserved" $?

# 2. running again with the same data changes nothing
cp "$TMP/.env" "$TMP/before"
run "$V4_OK" "$V6_OK"; rc=$?
check "unchanged input exits 0" "$rc"
cmp -s "$TMP/before" "$TMP/.env"; check "unchanged input leaves .env alone" $?
grep -q 'unchanged' "$TMP/out"; check "reports unchanged" $?

# 3. same ranges in a different order count as unchanged
run "$(printf '%s\n' "$V4_OK" | tac)" "$V6_OK"
cmp -s "$TMP/before" "$TMP/.env"; check "reordered input leaves .env alone" $?

# 4. bad input must fail and leave .env untouched
for case_name in "garbage line|$V4_OK"$'\nnot-an-ip' "bad octet|$V4_OK"$'\n999.1.1.0/24' "bad prefix|$V4_OK"$'\n10.0.0.0/33' \
                 "html error page|<html><body>Error 1015</body></html>" "empty body|" "too few ranges|1.1.1.0/24"; do
  name="${case_name%%|*}"; body="${case_name#*|}"
  reset_env; cp "$TMP/.env" "$TMP/before"
  run "$body" "$V6_OK"; rc=$?
  [[ "$rc" != 0 ]]; check "rejects $name" $?
  cmp -s "$TMP/before" "$TMP/.env"; check "$name leaves .env untouched" $?
done

# 5. bad IPv6 data
reset_env; cp "$TMP/.env" "$TMP/before"
run "$V4_OK" $'2400:cb00::/32\n2606:4700::/129\n2803:f800::/32'; rc=$?
[[ "$rc" != 0 ]]; check "rejects IPv6 prefix over 128" $?
cmp -s "$TMP/before" "$TMP/.env"; check "bad IPv6 leaves .env untouched" $?

# 6. unreachable URL
reset_env; cp "$TMP/.env" "$TMP/before"
CF_IPS_V4_URL="file://$TMP/does-not-exist" CF_IPS_V6_URL="file://$TMP/v6" ENV_FILE="$TMP/.env" \
  DOCKER_ENV_FILE="$TMP/docker.env" COMPOSE_DIR="$TMP" "$SCRIPT" --no-restart >"$TMP/out" 2>&1; rc=$?
[[ "$rc" != 0 ]]; check "fails when download fails" $?
cmp -s "$TMP/before" "$TMP/.env"; check "failed download leaves .env untouched" $?

# 7. variable missing from .env gets appended
printf 'MD_EMAIL=a@b.c\n' > "$TMP/.env"
run "$V4_OK" "$V6_OK"; rc=$?
check "appends when the variable is missing" "$rc"
grep -q '^CLOUDFLARE_IP_LIST=' "$TMP/.env"; check "variable present after append" $?

# 8. dry run writes nothing
reset_env; cp "$TMP/.env" "$TMP/before"
run "$V4_OK" "$V6_OK" --dry-run
cmp -s "$TMP/before" "$TMP/.env"; check "--dry-run leaves .env alone" $?

# 9. docker.env is kept in step only when it already has the variable
reset_env; printf 'DOMAIN=x\nCLOUDFLARE_IP_LIST=old\n' > "$TMP/docker.env"
run "$V4_OK" "$V6_OK"
grep -q '^CLOUDFLARE_IP_LIST=173.245.48.0/20' "$TMP/docker.env"; check "docker.env updated when it has the variable" $?
reset_env; printf 'DOMAIN=x\n' > "$TMP/docker.env"
run "$V4_OK" "$V6_OK"
! grep -q CLOUDFLARE "$TMP/docker.env"; check "docker.env untouched when it lacks the variable" $?

echo
if (( failures )); then echo "$failures test(s) failed"; exit 1; fi
echo "all tests passed"
