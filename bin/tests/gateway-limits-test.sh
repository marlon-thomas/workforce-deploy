#!/usr/bin/env bash
# gateway-limits-test.sh — hermetic self-test of bin/gateway-limits.sh and bin/lib/gateway-limits.sh (Workforce issue
# 519): the real decision code runs against a simulated gateway and health check (the docker and doctor.sh seams are
# stubs). Also guards the wiring: compose hands the gateway the switch and the settings, every Caddyfile reads them, and
# every deploy path runs the script. No Docker, no network. Run by bin/ci-validate.sh.
#   ./bin/tests/gateway-limits-test.sh      exit 0 = all pass
# Variables are read by the sourced script, stubs are called indirectly:
# shellcheck disable=SC2034,SC2317
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# shellcheck source=../lib/client-address.sh
. "$HERE/../lib/client-address.sh"
# shellcheck source=../lib/gateway-limits.sh
. "$HERE/../lib/gateway-limits.sh"
# shellcheck source=../gateway-limits.sh
. "$HERE/../gateway-limits.sh"
set +e   # the tests check exit codes themselves

PASS=0; FAILN=0
ok()  { PASS=$((PASS+1)); }
bad() { FAILN=$((FAILN+1)); printf 'FAIL: %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3] got [$2]"; fi; }
contains() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$3] not in output: $2" ;; esac; }

mkdir -p "$WORK/bundle"; cd "$WORK/bundle" || exit 1

# --- the simulated server: the health check's row, the gateway's plugin, the switch it runs with, whether it comes up
reset() {
  unset GATEWAY_RATE_LIMITS GATEWAY_PER_ADDRESS_LIMITS GATEWAY_LIMIT_SIGN_IN_PER_20S GATEWAY_LIMIT_PUBLIC_PER_20S \
    GATEWAY_LIMIT_OTHER_PER_5S GATEWAY_LIMIT_EXEMPT CLIENT_ADDRESSES_CONFIRMED
  printf 'APP_HOSTNAME=app.example.test\n' > .env
  S_CA=OK; S_PLUGIN=yes; S_RUNNING=off; S_RUNNING_EXEMPT=192.0.2.255/32; S_UP_ON=1; S_UP_OFF=1; S_RECREATES=0
}
gl_client_addresses() { printf '%s\n' "$S_CA"; }
gl_plugin() { printf '%s\n' "$S_PLUGIN"; }
gl_running_switch() { printf '%s\n' "$S_RUNNING"; }
gl_running_exempt() { printf '%s\n' "$S_RUNNING_EXEMPT"; }
# Recreated, the gateway runs with what .env says (compose's defaults when a line is missing).
gl_recreate() {
  S_RECREATES=$((S_RECREATES + 1))
  S_RUNNING="$(sed -n 's/^GATEWAY_PER_ADDRESS_LIMITS=//p' .env)"
  S_RUNNING_EXEMPT="$(sed -n "s/^GATEWAY_LIMIT_EXEMPT=//p" .env | tr -d "'")"
  S_RUNNING_EXEMPT="${S_RUNNING_EXEMPT:-192.0.2.255/32}"
}
gl_loaded() { if [ "$S_RUNNING" = on ]; then [ "$S_UP_ON" = 1 ]; else [ "$S_UP_OFF" = 1 ]; fi; }
pause() { :; }
# decide [--show] — gateway_limits_decide in this shell (the stubs keep their counts): sets rc and out.
decide() { gateway_limits_decide "$@" > "$WORK/out" 2>&1; rc=$?; out="$(cat "$WORK/out")"; }
env_switch() { sed -n 's/^GATEWAY_PER_ADDRESS_LIMITS=//p' .env | tr '\n' ' ' | sed 's/ $//'; }
env_exempt() { sed -n 's/^GATEWAY_LIMIT_EXEMPT=//p' .env | tr '\n' ' ' | sed 's/ $//'; }

# --- the settings
reset
check "nothing set: fine" "$(gateway_limits_problem)" ""
GATEWAY_RATE_LIMITS=sometimes; contains "GATEWAY_RATE_LIMITS: auto or off" "$(gateway_limits_problem)" "auto or off"
reset; GATEWAY_PER_ADDRESS_LIMITS=yes; contains "GATEWAY_PER_ADDRESS_LIMITS: on or off" "$(gateway_limits_problem)" "on or off"
reset; GATEWAY_LIMIT_SIGN_IN_PER_20S=9; contains "sign-in below 10" "$(gateway_limits_problem)" "10 to 200"
reset; GATEWAY_LIMIT_SIGN_IN_PER_20S='20; rm -rf /'; contains "sign-in not a number" "$(gateway_limits_problem)" "10 to 200"
reset; GATEWAY_LIMIT_PUBLIC_PER_20S=201; contains "public above 200" "$(gateway_limits_problem)" "5 to 200"
reset; GATEWAY_LIMIT_OTHER_PER_5S=501; contains "other above 500 (the gateway's memory)" "$(gateway_limits_problem)" "50 to 500"
reset; GATEWAY_LIMIT_EXEMPT='203.0.113.7/32 } respond 200'; contains "offices: addresses only" "$(gateway_limits_problem)" "something other than addresses"
reset; GATEWAY_LIMIT_SIGN_IN_PER_20S=200; GATEWAY_LIMIT_PUBLIC_PER_20S=5; GATEWAY_LIMIT_OTHER_PER_5S=500
GATEWAY_LIMIT_EXEMPT='203.0.113.7/32 2001:0db8:0001:0002:0000:0000:0000:0000/64'
check "in range: fine" "$(gateway_limits_problem)" ""
check "the words name the settings and the offices" "$(gateway_limits_words)" "sign-in 200 in 20 seconds, public pages 5 in 20 seconds, everything else 500 in 5 seconds, from each address; 2 office address(es) from CLIENT_ADDRESSES_CONFIRMED not counted"
reset; check "the words name the defaults" "$(gateway_limits_words)" "sign-in 20 in 20 seconds, public pages 10 in 20 seconds, everything else 150 in 5 seconds, from each address"

# --- the offices never counted: the narrow entries of CLIENT_ADDRESSES_CONFIRMED, as the gateway reads them
reset; check "no offices: TEST-NET-1 only" "$(gateway_limits_exempt)" "192.0.2.255/32"
CLIENT_ADDRESSES_CONFIRMED='203.0.113.7, 198.51.100.0/24 203.0.113.07 [2001:DB8:1:2::/64] 2001:db8::5 100.64.0.0/10 2001:db8:9::/48 198.51.0.0/16'
check "narrow entries only, written out, each once" "$(gateway_limits_exempt)" \
  "203.0.113.7/32 198.51.100.0/24 2001:0db8:0001:0002:0000:0000:0000:0000/64 2001:0db8:0000:0000:0000:0000:0000:0005/128"
CLIENT_ADDRESSES_CONFIRMED='100.64.0.0/10'; check "the TEST tailnet (wide): not an office" "$(gateway_limits_exempt)" "192.0.2.255/32"
CLIENT_ADDRESSES_CONFIRMED='nonsense 203.0.113.300'; check "unreadable entries: skipped" "$(gateway_limits_exempt)" "192.0.2.255/32"

# --- what the switch should be
reset
check "client addresses OK, the plugin: on" "$(gateway_limits_want OK yes)" on
for row in WARN FAIL SKIP ""; do
  contains "client addresses ${row:-missing}: off" "$(gateway_limits_want "$row" yes)" "off the health check's \"client addresses\" row is"
done
contains "no plugin: off" "$(gateway_limits_want OK no)" "off the gateway image has no rate-limit plugin"
contains "the gateway can't be asked: off" "$(gateway_limits_want OK "")" "off the gateway couldn't be asked"
GATEWAY_RATE_LIMITS=off; contains "GATEWAY_RATE_LIMITS=off: off whatever" "$(gateway_limits_want OK yes)" "off switched off in .env"

# --- .env
reset
gateway_limits_env on; check ".env: added" "$(env_switch)" on
gateway_limits_env off; check ".env: replaced, one line" "$(env_switch)" off
printf 'APP_HOSTNAME=x' > .env; gateway_limits_env on
check ".env without a last newline: a line of its own" "$(tail -n 1 .env)" "GATEWAY_PER_ADDRESS_LIMITS=on"
gateway_limits_env maybe; check ".env: nothing but on or off" "$?" 1
gateway_limits_env on "203.0.113.7/32 198.51.100.0/24"; check ".env: several offices, quoted" "$(env_exempt)" "'203.0.113.7/32 198.51.100.0/24'"
gateway_limits_env on "192.0.2.255/32"; check ".env: one, replaced" "$(env_exempt)" "192.0.2.255/32"
gateway_limits_env on '1.2.3.4/32|x'; check ".env: offices are addresses only" "$? $(env_exempt)" "1 192.0.2.255/32"

# --- deciding and applying
reset
decide
check "OK + plugin: switched on" "$rc $(env_switch) $S_RECREATES" "0 on 1"
contains "OK + plugin: says so, with the numbers" "$out" "per-address limits on (sign-in 20 in 20 seconds"
reset; GATEWAY_PER_ADDRESS_LIMITS=on; S_RUNNING=on; printf 'GATEWAY_PER_ADDRESS_LIMITS=on\n' >> .env
decide
check "already on: nothing restarts" "$rc $S_RECREATES" "0 0"
reset; S_CA=SKIP
decide
check "not checked yet, already off: nothing restarts" "$rc $S_RECREATES $(env_switch)" "0 0 "
contains "not checked yet: says why it's off" "$out" "per-address limits off: the health check's \"client addresses\" row is SKIP"
reset; S_CA=FAIL; GATEWAY_PER_ADDRESS_LIMITS=on; S_RUNNING=on; printf 'GATEWAY_PER_ADDRESS_LIMITS=on\n' >> .env
decide
check "on, then client addresses FAIL: switched off" "$rc $(env_switch) $S_RUNNING" "0 off off"
reset; GATEWAY_RATE_LIMITS=off; GATEWAY_PER_ADDRESS_LIMITS=on; S_RUNNING=on; printf 'GATEWAY_PER_ADDRESS_LIMITS=on\n' >> .env
decide
check "GATEWAY_RATE_LIMITS=off: switched off" "$rc $(env_switch)" "0 off"
reset; S_PLUGIN=no
decide
check "no plugin: stays off, nothing restarts" "$rc $S_RECREATES" "0 0"
contains "no plugin: says so" "$out" "no rate-limit plugin"
# A gateway on, without the plugin, doesn't start: it can't be asked, so the switch goes off and it comes back.
reset; S_PLUGIN=""; S_RUNNING=""; GATEWAY_PER_ADDRESS_LIMITS=on; printf 'GATEWAY_PER_ADDRESS_LIMITS=on\n' >> .env
decide
check "a gateway that can't be asked, on: switched off and recreated" "$rc $(env_switch) $S_RECREATES" "0 off 1"
reset; S_RUNNING=on; printf 'GATEWAY_PER_ADDRESS_LIMITS=off\n' >> .env
decide
check "the gateway runs on, .env says off, all OK: .env says on" "$rc $(env_switch) $S_RECREATES" "0 on 1"
reset; S_UP_ON=0
decide
check "on doesn't come up: back to off, exit 1" "$rc $(env_switch) $S_RUNNING $S_RECREATES" "1 off off 2"
contains "on doesn't come up: says it runs" "$out" "so they are off again and it runs"
reset; S_UP_ON=0; S_UP_OFF=0
decide
check "nothing comes up: exit 1" "$rc" 1
contains "nothing comes up: may be down" "$out" "it may be down"
reset; GATEWAY_LIMIT_OTHER_PER_5S=9
decide
check "bad settings: refused, nothing changed" "$rc $S_RECREATES $(env_switch)" "1 0 "
reset
decide --show
check "--show: changes nothing" "$rc $S_RECREATES $(env_switch)" "0 0 "
contains "--show: says what it would do" "$out" "would switch per-address limits on"

# --- the offices: an office confirmed while the limits are on reaches the running gateway; while off, only .env
reset; GATEWAY_PER_ADDRESS_LIMITS=on; S_RUNNING=on; printf 'GATEWAY_PER_ADDRESS_LIMITS=on\n' >> .env
CLIENT_ADDRESSES_CONFIRMED='203.0.113.7'
decide
check "on, an office newly confirmed: the gateway recreated with it" "$rc $S_RECREATES $S_RUNNING_EXEMPT $(env_exempt)" \
  "0 1 203.0.113.7/32 203.0.113.7/32"
contains "on, an office newly confirmed: says so" "$out" "giving the gateway the offices never counted (203.0.113.7/32)"
decide
check "on, the same office again: nothing restarts" "$rc $S_RECREATES" "0 1"
reset; CLIENT_ADDRESSES_CONFIRMED='203.0.113.7'; S_CA=FAIL
decide
check "off, an office confirmed: .env takes it, nothing restarts" "$rc $S_RECREATES $(env_exempt) $(env_switch)" "0 0 203.0.113.7/32 off"
reset; CLIENT_ADDRESSES_CONFIRMED='203.0.113.7'; GATEWAY_PER_ADDRESS_LIMITS=on; S_RUNNING=on
printf 'GATEWAY_PER_ADDRESS_LIMITS=on\n' >> .env
decide --show
check "--show, an office to add: changes nothing" "$rc $S_RECREATES $(env_exempt)" "0 0 "
contains "--show, an office to add: says so" "$out" "would give the gateway the offices never counted (203.0.113.7/32"

# --- the wiring
cd "$ROOT" || exit 1
for v in GATEWAY_PER_ADDRESS_LIMITS GATEWAY_LIMIT_EXEMPT GATEWAY_LIMIT_SIGN_IN_PER_20S GATEWAY_LIMIT_PUBLIC_PER_20S GATEWAY_LIMIT_OTHER_PER_5S; do
  check "compose.yaml hands the gateway $v" "$(awk '$0 == "  gateway:" {on=1} on && /^  [a-z]/ && $0 != "  gateway:" {on=0} on' compose.yaml | grep -c "^      $v: \${$v:-")" 1
done
check "compose.yaml: the switch's default is off" "$(grep -c 'GATEWAY_PER_ADDRESS_LIMITS: ${GATEWAY_PER_ADDRESS_LIMITS:-off}' compose.yaml)" 1
check "compose.yaml: no office by default" "$(grep -c "GATEWAY_LIMIT_EXEMPT: \${GATEWAY_LIMIT_EXEMPT:-${GATEWAY_LIMIT_EXEMPT_NONE}}" compose.yaml)" 1
read -r d_s d_p d_o <<< "$GATEWAY_LIMIT_DEFAULTS"
for f in gateway/Caddyfile*; do
  check "$f: the sign-in default is compose's" "$(grep -c "events {\$GATEWAY_LIMIT_SIGN_IN_PER_20S:${d_s}}" "$f")" 1
  check "$f: the public default is compose's" "$(grep -c "events {\$GATEWAY_LIMIT_PUBLIC_PER_20S:${d_p}}" "$f")" 1
  check "$f: the other default is compose's" "$(grep -c "events {\$GATEWAY_LIMIT_OTHER_PER_5S:${d_o}}" "$f")" 1
  check "$f: every zone skips the offices, as compose's default" "$(grep -c "not client_ip private_ranges {\$GATEWAY_LIMIT_EXEMPT:${GATEWAY_LIMIT_EXEMPT_NONE}}" "$f")" 3
done
check "compose.yaml: the same defaults" "$(grep -c -e "GATEWAY_LIMIT_SIGN_IN_PER_20S:-${d_s}}" -e "GATEWAY_LIMIT_PUBLIC_PER_20S:-${d_p}}" -e "GATEWAY_LIMIT_OTHER_PER_5S:-${d_o}}" compose.yaml)" 3
check "install.sh runs it after the address check" "$(grep -cE '^ *\./bin/gateway-limits\.sh' bin/install.sh)" 1
check "update.sh runs it after the address check" "$(grep -cE '^ *\./bin/gateway-limits\.sh' bin/update.sh)" 1
check "a converge with no new version runs it" "$(grep -c 'bin/gateway-limits\.sh' bin/deploylib.py)" 1
check "doctor.sh shows it" "$(grep -c 'row "gateway limits"' bin/doctor.sh | awk '{print ($1 > 0)}')" 1

printf 'gateway-limits self-test: %d passed, %d failed\n' "$PASS" "$FAILN"
[ "$FAILN" -eq 0 ]
