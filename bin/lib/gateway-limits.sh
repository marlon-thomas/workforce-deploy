# shellcheck shell=bash
# gateway-limits.sh — Workforce issue 519: the gateway's flood limits (RUNBOOK §7a, "Flood limits at the gateway").
# Sourced by bin/gateway-limits.sh, bin/doctor.sh, bin/install.sh and bin/update.sh, after bin/lib/common.sh. No output
# of its own except what each function says it prints.
#
# Every Caddyfile always has the time limits (headers, body, answer, idle), a header size limit and request size
# limits. The per-address rate limits are the switch: GATEWAY_PER_ADDRESS_LIMITS=on in .env, which only
# bin/gateway-limits.sh writes, and only while the health check's "client addresses" row is OK and the gateway image
# has the rate-limit plugin. The settings in .env:
#   GATEWAY_RATE_LIMITS               auto (or empty): bin/gateway-limits.sh decides; off: per-address limits stay off
#   GATEWAY_PER_ADDRESS_LIMITS        on or off (empty: off), written by bin/gateway-limits.sh alone
#   GATEWAY_LIMIT_SIGN_IN_PER_MINUTE  requests to the sign-in routes from one address in any minute, 20 to 1000 (60)
#   GATEWAY_LIMIT_PUBLIC_PER_MINUTE   requests to the application's public pages, the same way, 10 to 1000 (30)
#   GATEWAY_LIMIT_OTHER_PER_10S       everything else from one address in any 10 seconds, 50 to 2000 (300)
# The upper bounds keep the gateway's memory small: it keeps one timestamp per allowed request for each address.

GATEWAY_LIMIT_DEFAULTS="60 30 300"

# gateway_limit_number <value> <low> <high> — a whole number in the range (empty is fine: the default).
gateway_limit_number() {
  local v="${1// /}"
  [ -z "$v" ] && return 0
  [[ "$v" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$v))" -ge "$2" ] && [ "$((10#$v))" -le "$3" ]
}

# gateway_limits_problem — why the settings above can't be used, or nothing. install.sh and update.sh refuse them before
# anything changes; doctor.sh's "gateway limits" row fails on them (the gateway would refuse its configuration).
gateway_limits_problem() {
  case "${GATEWAY_RATE_LIMITS:-auto}" in
    auto|off) ;;
    *) echo "GATEWAY_RATE_LIMITS must be auto or off (it is '${GATEWAY_RATE_LIMITS}')"; return 0 ;;
  esac
  case "${GATEWAY_PER_ADDRESS_LIMITS:-off}" in
    on|off) ;;
    *) echo "GATEWAY_PER_ADDRESS_LIMITS must be on or off (it is '${GATEWAY_PER_ADDRESS_LIMITS}'): remove the line, ./bin/gateway-limits.sh sets it"; return 0 ;;
  esac
  gateway_limit_number "${GATEWAY_LIMIT_SIGN_IN_PER_MINUTE:-}" 20 1000 \
    || { echo "GATEWAY_LIMIT_SIGN_IN_PER_MINUTE must be a whole number from 20 to 1000 (it is '${GATEWAY_LIMIT_SIGN_IN_PER_MINUTE}')"; return 0; }
  gateway_limit_number "${GATEWAY_LIMIT_PUBLIC_PER_MINUTE:-}" 10 1000 \
    || { echo "GATEWAY_LIMIT_PUBLIC_PER_MINUTE must be a whole number from 10 to 1000 (it is '${GATEWAY_LIMIT_PUBLIC_PER_MINUTE}')"; return 0; }
  gateway_limit_number "${GATEWAY_LIMIT_OTHER_PER_10S:-}" 50 2000 \
    || { echo "GATEWAY_LIMIT_OTHER_PER_10S must be a whole number from 50 to 2000 (it is '${GATEWAY_LIMIT_OTHER_PER_10S}')"; return 0; }
}

# gateway_limits_words — the per-address limits in a few words.
gateway_limits_words() {
  local s p o
  read -r s p o <<< "$GATEWAY_LIMIT_DEFAULTS"
  printf 'sign-in %s a minute, public pages %s a minute, everything else %s in 10 seconds, from each address\n' \
    "${GATEWAY_LIMIT_SIGN_IN_PER_MINUTE:-$s}" "${GATEWAY_LIMIT_PUBLIC_PER_MINUTE:-$p}" "${GATEWAY_LIMIT_OTHER_PER_10S:-$o}"
}

# gateway_limits_want <client addresses: OK|WARN|FAIL|SKIP|…> <plugin: yes|no> — what the switch should be: "on", or
# "off <why>". The settings must have passed gateway_limits_problem.
gateway_limits_want() {
  if [ "${GATEWAY_RATE_LIMITS:-auto}" = off ]; then
    echo "off switched off in .env (GATEWAY_RATE_LIMITS=off)"
  elif [ "$1" != OK ]; then
    echo "off the health check's \"client addresses\" row is ${1:-not there}, not OK: where every visitor reaches the gateway as one internal address, per-address limits would throttle them all together (RUNBOOK §7a)"
  elif [ -z "$2" ]; then
    echo "off the gateway couldn't be asked whether it has the rate-limit plugin (is it running? docker compose ps gateway)"
  elif [ "$2" != yes ]; then
    echo "off the gateway image has no rate-limit plugin: Workforce's own gateway image, which has it, comes with ./bin/update.sh once the bundle pins it (bin/lib/common.sh, GATEWAY_OWN_IMAGE)"
  else
    echo on
  fi
}

# gateway_limits_env <on|off> — GATEWAY_PER_ADDRESS_LIMITS in .env set to that (the line replaced, or added).
gateway_limits_env() {
  case "$1" in on|off) ;; *) return 1 ;; esac
  if grep -q '^GATEWAY_PER_ADDRESS_LIMITS=' .env; then
    sed -i "s|^GATEWAY_PER_ADDRESS_LIMITS=.*|GATEWAY_PER_ADDRESS_LIMITS=$1|" .env
  else
    [ -z "$(tail -c 1 .env)" ] || echo >> .env
    printf 'GATEWAY_PER_ADDRESS_LIMITS=%s\n' "$1" >> .env
  fi
}
