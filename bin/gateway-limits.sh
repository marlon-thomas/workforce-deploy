#!/usr/bin/env bash
# gateway-limits.sh — Workforce issue 519: the gateway's per-address rate limits on where each visitor's own address
# reaches the gateway, and off where it doesn't (RUNBOOK §7a, "Flood limits at the gateway").
#
# Every Caddyfile always limits how long a request may take and how large it may be. The per-address limits (429 Too
# Many Requests over a limit) are switched on only while both hold:
#   1. the health check's "client addresses" row is OK (./bin/doctor.sh): on a server where every visitor reaches the
#      gateway as one internal address, a per-address limit would throttle them all together;
#   2. the running gateway has the rate-limit plugin (Workforce's own gateway image, pinned in bin/lib/common.sh).
# GATEWAY_RATE_LIMITS=off in .env keeps them off whatever. The answer goes into .env as GATEWAY_PER_ADDRESS_LIMITS, with
# GATEWAY_LIMIT_EXEMPT, the operator's own offices that are never counted (the narrow entries of
# CLIENT_ADDRESSES_CONFIRMED: bin/lib/gateway-limits.sh), which nothing else writes. When the gateway runs with another
# switch, or with the limits on and other offices, it is recreated (a second or two without the gateway); if it doesn't
# come back with the limits on, the switch goes back to off. install.sh and update.sh run this after their address
# check, and so does a converge that changes no version (bin/deploylib.py).
#
#   ./bin/gateway-limits.sh          exit 0 = the gateway runs with the switch as it should be (the last line says which)
#                                    exit 1 = it doesn't, or the settings are wrong (the last lines say why, and what to do)
#   ./bin/gateway-limits.sh --show   say what it would do, and change nothing
set -euo pipefail

gl_say()  { printf '==> %s\n' "$*"; }
gl_fail() { printf 'XX  %s\n' "$*"; }

# ------------------------------------------------------------------ the server (stubbed in bin/tests/gateway-limits-test.sh)
# The health check's "client addresses" row: OK, WARN, FAIL or SKIP; nothing when doctor.sh didn't get that far.
gl_client_addresses() {
  local out
  out="$(./bin/doctor.sh --plain --gate 2>/dev/null || true)"
  printf '%s\n' "$out" | awk -F'\t' '$2 == "client addresses" && !seen {print $1; seen = 1}'
}
# yes when the running gateway has the rate-limit plugin, no when it hasn't, nothing when it can't be asked.
gl_plugin() {
  local mods
  mods="$(docker compose exec -T gateway caddy list-modules 2>/dev/null)" || return 0
  if [ "$(printf '%s\n' "$mods" | grep -cx 'http.handlers.rate_limit' || true)" -gt 0 ]; then echo yes; else echo no; fi
}
# The switch, and the offices never counted, the running gateway was started with (nothing when it can't be asked).
gl_running_switch() { docker compose exec -T gateway printenv GATEWAY_PER_ADDRESS_LIMITS 2>/dev/null || true; }
gl_running_exempt() { docker compose exec -T gateway printenv GATEWAY_LIMIT_EXEMPT 2>/dev/null || true; }
# The gateway loaded its configuration: its admin API, inside the container only, answers.
gl_loaded() { docker compose exec -T gateway wget -qO- http://127.0.0.1:2019/config/ >/dev/null 2>&1; }
# compose.yaml hands the gateway ${GATEWAY_PER_ADDRESS_LIMITS:-off}, so a changed value recreates it.
gl_recreate() { docker compose up -d --no-deps gateway; }
pause() { sleep "$1"; }

# gl_apply <on|off> <exempt> — .env says them, the gateway is recreated with them and has loaded its configuration
# (30 seconds).
gl_apply() {
  local i
  gateway_limits_env "$1" "$2" || return 1
  GATEWAY_PER_ADDRESS_LIMITS="$1"; GATEWAY_LIMIT_EXEMPT="$2"
  export GATEWAY_PER_ADDRESS_LIMITS GATEWAY_LIMIT_EXEMPT   # in case a caller exported old values: compose prefers them
  gl_recreate >/dev/null 2>&1 || return 1
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if [ "$(gl_running_switch)" = "$1" ] && { [ "$1" = off ] || [ "$(gl_running_exempt)" = "$2" ]; } && gl_loaded; then
      return 0
    fi
    [ "$i" -lt 15 ] && pause 2
  done
  return 1
}

# gl_state <on|off> [why] — the closing line: what the gateway runs with.
gl_state() {
  if [ "$1" = on ]; then
    gl_say "Gateway limits: per-address limits on ($(gateway_limits_words)); time and size limits on."
  else
    gl_say "Gateway limits: per-address limits off: ${2:-}. Time and size limits on."
  fi
}

# gateway_limits_decide [--show] — decide, and apply unless --show. 0 = as it should be; 1 = not (said why).
gateway_limits_decide() {
  local problem ca plugin want why running exempt running_exempt have="${GATEWAY_PER_ADDRESS_LIMITS:-off}"
  local have_exempt="${GATEWAY_LIMIT_EXEMPT:-$GATEWAY_LIMIT_EXEMPT_NONE}"
  problem="$(gateway_limits_problem)"
  if [ -n "$problem" ]; then
    gl_fail "Gateway limits: ${problem}. Nothing was changed (RUNBOOK §7a, \"Flood limits at the gateway\")."
    return 1
  fi
  ca="$(gl_client_addresses)"
  plugin="$(gl_plugin)"
  want="$(gateway_limits_want "$ca" "$plugin")"
  why="${want#off }"; want="${want%% *}"
  exempt="$(gateway_limits_exempt)"
  running="$(gl_running_switch)"
  running_exempt=""; [ "$want" = off ] || running_exempt="$(gl_running_exempt)"
  # As it should be: the switch the same in .env and the running gateway and, while on, the offices too. While off,
  # the offices change nothing the gateway does: .env takes them without a restart.
  if [ "$want" = "$have" ] && [ "$running" = "$want" ] \
     && { [ "$want" = off ] || { [ "$exempt" = "$have_exempt" ] && [ "$running_exempt" = "$exempt" ]; }; }; then
    if [ "$exempt" != "$have_exempt" ] && [ "${1:-}" != --show ]; then gateway_limits_env "$want" "$exempt" || true; fi
    gl_state "$want" "$why"; return 0
  fi
  if [ "${1:-}" = --show ]; then
    if [ "$want" = on ] && [ "$have" = on ] && [ "$running" = on ]; then
      gl_say "Gateway limits: would give the gateway the offices never counted (${exempt}; it runs with ${running_exempt:-unknown})."
    elif [ "$want" = on ]; then
      gl_say "Gateway limits: would switch per-address limits on (.env says ${have}, the gateway runs with ${running:-unknown})."
    else
      gl_say "Gateway limits: would switch per-address limits off (.env says ${have}, the gateway runs with ${running:-unknown}): ${why}."
    fi
    return 0
  fi
  if [ "$want" = on ] && [ "$have" = on ] && [ "$running" = on ]; then
    gl_say "Gateway limits: giving the gateway the offices never counted (${exempt}); it restarts (a second or two)…"
  else
    gl_say "Gateway limits: switching per-address limits ${want}; the gateway restarts (a second or two)…"
  fi
  if gl_apply "$want" "$exempt"; then gl_state "$want" "$why"; return 0; fi
  if [ "$want" = on ]; then
    if gl_apply off "$exempt"; then
      gl_fail "Gateway limits: the gateway didn't come back with per-address limits on, so they are off again and it runs. See: docker compose logs --tail 50 gateway"
    else
      gl_fail "Gateway limits: the gateway doesn't come back, with per-address limits on or off: it may be down. See: docker compose logs --tail 50 gateway, then ./bin/gateway-reload.sh"
    fi
    return 1
  fi
  gl_fail "Gateway limits: the gateway didn't come back after switching per-address limits off: it may be down. See: docker compose logs --tail 50 gateway, then ./bin/gateway-reload.sh"
  return 1
}

main() {
  local arg="${1:-}"
  case "$arg" in
    ""|--show) ;;
    -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}"; return 0 ;;
    *) echo "Unknown option: $arg" >&2; sed -n '2,19p' "${BASH_SOURCE[0]}" >&2; return 2 ;;
  esac
  cd "$(dirname "${BASH_SOURCE[0]}")/.." || return 2
  if [ ! -f .env ]; then echo "No .env here — run ./bin/install.sh first." >&2; return 2; fi
  # shellcheck disable=SC1091
  . ./.env
  # shellcheck source=lib/common.sh
  . ./bin/lib/common.sh
  # shellcheck source=lib/client-address.sh
  . ./bin/lib/client-address.sh
  # shellcheck source=lib/gateway-limits.sh
  . ./bin/lib/gateway-limits.sh
  if under_controller; then gl_say "Gateway limits: the appliance controller runs the gateway; nothing to do here."; return 0; fi
  use_docker_socket
  gateway_limits_decide "$arg"
}

# Run when executed; only define the functions when sourced (bin/tests/gateway-limits-test.sh).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@" || exit $?
fi
