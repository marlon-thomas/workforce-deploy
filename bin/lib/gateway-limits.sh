# shellcheck shell=bash
# gateway-limits.sh — Workforce issue 519: the gateway's flood limits (RUNBOOK §7a, "Flood limits at the gateway").
# Sourced by bin/gateway-limits.sh, bin/doctor.sh, bin/install.sh and bin/update.sh, after bin/lib/common.sh and
# bin/lib/client-address.sh. No output of its own except what each function says it prints.
#
# Every Caddyfile always has the time limits (headers, body, answer, idle), a header size limit and request size
# limits. The per-address rate limits are the switch: GATEWAY_PER_ADDRESS_LIMITS=on in .env, which only
# bin/gateway-limits.sh writes, and only while the health check's "client addresses" row is OK and the gateway image
# has the rate-limit plugin. The settings in .env:
#   GATEWAY_RATE_LIMITS            auto (or empty): bin/gateway-limits.sh decides; off: per-address limits stay off
#   GATEWAY_PER_ADDRESS_LIMITS     on or off (empty: off), written by bin/gateway-limits.sh alone
#   GATEWAY_LIMIT_EXEMPT           the operator's own offices, never counted (gateway_limits_exempt), written by
#                                  bin/gateway-limits.sh alone from CLIENT_ADDRESSES_CONFIRMED
#   GATEWAY_LIMIT_SIGN_IN_PER_20S  requests to the sign-in routes from one address in any 20 seconds, 10 to 200 (20)
#   GATEWAY_LIMIT_PUBLIC_PER_20S   requests to the application's public pages, the same way, 5 to 200 (10)
#   GATEWAY_LIMIT_OTHER_PER_5S     everything else from one address in any 5 seconds, 50 to 500 (150)
# The upper bounds keep the gateway's memory small: for each address it has seen, the plugin keeps room for every
# request a limit allows (about 5 KB an address at the defaults, 22 KB at the highest settings).

GATEWAY_LIMIT_DEFAULTS="20 10 150"
# GATEWAY_LIMIT_EXEMPT when no office is confirmed: TEST-NET-1, never a real client (the gateway needs a range there).
GATEWAY_LIMIT_EXEMPT_NONE="192.0.2.255/32"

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
  # Read into the gateway's configuration as it stands: addresses and ranges only, nothing that could be anything else.
  [[ "${GATEWAY_LIMIT_EXEMPT:-}" =~ ^[0-9a-f.:/\ ]*$ ]] \
    || { echo "GATEWAY_LIMIT_EXEMPT holds something other than addresses (it is '${GATEWAY_LIMIT_EXEMPT}'): remove the line, ./bin/gateway-limits.sh sets it from CLIENT_ADDRESSES_CONFIRMED"; return 0; }
  gateway_limit_number "${GATEWAY_LIMIT_SIGN_IN_PER_20S:-}" 10 200 \
    || { echo "GATEWAY_LIMIT_SIGN_IN_PER_20S must be a whole number from 10 to 200 (it is '${GATEWAY_LIMIT_SIGN_IN_PER_20S}')"; return 0; }
  gateway_limit_number "${GATEWAY_LIMIT_PUBLIC_PER_20S:-}" 5 200 \
    || { echo "GATEWAY_LIMIT_PUBLIC_PER_20S must be a whole number from 5 to 200 (it is '${GATEWAY_LIMIT_PUBLIC_PER_20S}')"; return 0; }
  gateway_limit_number "${GATEWAY_LIMIT_OTHER_PER_5S:-}" 50 500 \
    || { echo "GATEWAY_LIMIT_OTHER_PER_5S must be a whole number from 50 to 500 (it is '${GATEWAY_LIMIT_OTHER_PER_5S}')"; return 0; }
}

# gateway_limits_exempt — the operator's own offices, which the per-address limits never count: the narrow entries of
# CLIENT_ADDRESSES_CONFIRMED, the ones the sign-in server makes workplace connections (an IPv4 address or range of a
# /24 or narrower, an IPv6 address or range of a /64 or narrower; confirmed_limit_counts), written out as the gateway
# reads them, separated by spaces; GATEWAY_LIMIT_EXEMPT_NONE when there are none. Wider entries (the TEST appliance's
# tailnet, 100.64.0.0/10) confirm the readiness check only: a provider's whole range would otherwise go uncounted. An
# office of staff behind one address would otherwise count as one visitor (RUNBOOK §7a, "Your offices").
gateway_limits_exempt() {
  local c s a b h out="" list="${CLIENT_ADDRESSES_CONFIRMED:-}" o1 o2 o3 o4
  for c in ${list//,/ }; do
    c="${c#[}"; c="${c/]/}"
    case "$c" in
      *:*) s="$(cidr6_split "$c")" || continue
           h="${s% *}"; b="${s#* }"
           [ "$b" -ge 64 ] || continue
           a="${h:0:4}:${h:4:4}:${h:8:4}:${h:12:4}:${h:16:4}:${h:20:4}:${h:24:4}:${h:28:4}/$b" ;;
      *)   s="$(cidr4_split "$c")" || continue
           b="${s#* }"
           [ "$b" -ge 24 ] || continue
           IFS=. read -r o1 o2 o3 o4 <<< "${s% *}"
           a="$((10#$o1)).$((10#$o2)).$((10#$o3)).$((10#$o4))/$b" ;;
    esac
    case " $out " in *" $a "*) ;; *) out="${out:+$out }$a" ;; esac
  done
  echo "${out:-$GATEWAY_LIMIT_EXEMPT_NONE}"
}

# gateway_limits_words — the per-address limits in a few words.
gateway_limits_words() {
  local s p o n exempt
  read -r s p o <<< "$GATEWAY_LIMIT_DEFAULTS"
  printf 'sign-in %s in 20 seconds, public pages %s in 20 seconds, everything else %s in 5 seconds, from each address' \
    "${GATEWAY_LIMIT_SIGN_IN_PER_20S:-$s}" "${GATEWAY_LIMIT_PUBLIC_PER_20S:-$p}" "${GATEWAY_LIMIT_OTHER_PER_5S:-$o}"
  exempt="${GATEWAY_LIMIT_EXEMPT:-$GATEWAY_LIMIT_EXEMPT_NONE}"
  if [ "$exempt" != "$GATEWAY_LIMIT_EXEMPT_NONE" ]; then
    n="$(wc -w <<< "$exempt" | tr -d ' ')"
    printf '; %s office address(es) from CLIENT_ADDRESSES_CONFIRMED not counted' "$n"
  fi
  printf '\n'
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

# gateway_limits_env_set <name> <value> — that line in .env replaced, or added. The value must be checked already.
gateway_limits_env_set() {
  if grep -q "^$1=" .env; then
    sed -i "s|^$1=.*|$1=$2|" .env
  else
    [ -z "$(tail -c 1 .env)" ] || echo >> .env
    printf '%s=%s\n' "$1" "$2" >> .env
  fi
}

# gateway_limits_env <on|off> [exempt] — GATEWAY_PER_ADDRESS_LIMITS in .env set to that and, when given,
# GATEWAY_LIMIT_EXEMPT to the exempt list (addresses and ranges only; in single quotes when there are several, as
# .env needs a value with spaces).
gateway_limits_env() {
  case "$1" in on|off) ;; *) return 1 ;; esac
  if [ $# -ge 2 ]; then
    [[ "$2" =~ ^[0-9a-f.:/\ ]+$ ]] || return 1
    case "$2" in
      *" "*) gateway_limits_env_set GATEWAY_LIMIT_EXEMPT "'$2'" ;;
      *) gateway_limits_env_set GATEWAY_LIMIT_EXEMPT "$2" ;;
    esac
  fi
  gateway_limits_env_set GATEWAY_PER_ADDRESS_LIMITS "$1"
}
