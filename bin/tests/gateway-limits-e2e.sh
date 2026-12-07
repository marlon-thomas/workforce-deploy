#!/usr/bin/env bash
# gateway-limits-e2e.sh — Workforce issue 519: the gateway's flood limits, on the gateway image this bundle builds
# (gateway/Dockerfile, built here unless GATEWAY_LIMITS_IMAGE names one), with an echo service standing in for the
# application, the sign-in server and webmail:
#   - every gateway file starts with GATEWAY_PER_ADDRESS_LIMITS=on, and carries the server time limits and the
#     header size limit (read back from `caddy adapt`), on port 80 too;
#   - port 80: a sender dribbling its headers is cut off after 10 seconds, and a whole request is sent to HTTPS;
#   - an upload slower than the old 30-second limit (40 KB/s for 37 seconds, over HTTP/2) reaches the application whole;
#   - request size limits, switch on or off: 413, with words, above 256 KiB on /api/public/* and the sign-in routes,
#     above 13 MiB on the application, above 26 MiB on webmail (PHP's own 25 MiB is below it);
#   - per-address limits, on: the sign-in routes, /api/public/* and everything else each have their own count, and
#     over one comes 429 with Retry-After and words; another address isn't held; a private address is never counted,
#     nor an office in GATEWAY_LIMIT_EXEMPT; IPv6 addresses count by their /64;
#   - from a proxy named in GATEWAY_TRUSTED_PROXIES the address counted is the one it saw: a forged left-hand
#     X-Forwarded-For entry can't choose its bucket or make it private;
#   - off (the default): no per-address limit at all.
# The client's network is 198.18.0.0/24 (the benchmarking range, not private), so its address is counted.
# Small limits (GATEWAY_LIMIT_*), so it runs in about two minutes. Needs Docker. Every container and network it makes is removed
# at the end. Exit 0 = all pass.
#   ./bin/tests/gateway-limits-e2e.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
pin() { awk -v s="  $1:" '$0 == s {on=1} on && /image:/ {print $2; exit}' "$REPO/compose.yaml"; }
ECHO_IMAGE="$(pin authentik-server)"     # any pinned image with python3
CURL_IMAGE="$(pin discovery-gate)"
P="wf-gw-limits-$$"
WORK="$(mktemp -d)"
BUILT=""
cleanup() {
  docker rm -f "$P-gw" "$P-echo" "$P-client" >/dev/null 2>&1 || true
  docker network rm "$P-net" >/dev/null 2>&1 || true
  [ -z "$BUILT" ] || docker rmi "$BUILT" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }

IMAGE="${GATEWAY_LIMITS_IMAGE:-}"
if [ -z "$IMAGE" ]; then
  BUILT="wf-gateway-limits-e2e:$$"
  # The build's own output on a failure (Workforce issue 519): docker build -q says only "did not complete
  # successfully", not which module or package it was.
  BUILDKIT_PROGRESS=plain docker build -t "$BUILT" "$REPO/gateway" >"$WORK/build.log" 2>&1 || {
    echo "FAIL: gateway/Dockerfile doesn't build; the end of its output:"; tail -n 120 "$WORK/build.log"; exit 1; }
  IMAGE="$BUILT"
fi
check "the image has the rate-limit plugin" "$(docker run --rm "$IMAGE" caddy list-modules 2>/dev/null | grep -cx 'http.handlers.rate_limit')" 1

mkdir -p "$WORK/gateway" "$WORK/tls"
cp "$REPO"/gateway/Caddyfile* "$WORK/gateway/"
# Host names under .localhost and a local certificate: no public CA is ever asked.
sed -i '/acme_dns duckdns/d' "$WORK/gateway/Caddyfile.duckdns"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=auth.localhost \
  -addext "subjectAltName=DNS:auth.localhost,DNS:app.localhost,DNS:webmail.localhost,DNS:testmail.localhost" \
  -keyout "$WORK/tls/tls.key" -out "$WORK/tls/tls.crt" >/dev/null 2>&1 || { echo "no test certificate"; exit 1; }
cat > "$WORK/echo.py" <<'PY'
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    # Answers with how many body bytes arrived.
    def answer(self):
        n = int(self.headers.get("Content-Length") or 0)
        got = 0
        while got < n:
            b = self.rfile.read(min(n - got, 65536))
            if not b:
                break
            got += len(b)
        body = str(got).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    do_GET = answer
    do_POST = answer
    def log_message(self, *a):
        pass
for port in (8080, 9000, 80, 8025):
    s = ThreadingHTTPServer(("0.0.0.0", port), H)
    threading.Thread(target=s.serve_forever, daemon=True).start()
threading.Event().wait()
PY
chmod -R a+rX "$WORK"
docker network create --subnet 198.18.0.0/24 "$P-net" >/dev/null || exit 1
docker run -d --name "$P-echo" --network "$P-net" --network-alias api --network-alias authentik-server \
  --network-alias webmail --network-alias mailpit -v "$WORK/echo.py:/echo.py:ro" --user 0 --entrypoint python \
  "$ECHO_IMAGE" /echo.py >/dev/null || exit 1
docker run -d --name "$P-client" --network "$P-net" --entrypoint sleep "$CURL_IMAGE" 3600 >/dev/null || exit 1
CLIENT="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$P-net\").IPAddress}}" "$P-client")"

gw_ip() { docker inspect -f "{{(index .NetworkSettings.Networks \"$P-net\").IPAddress}}" "$P-gw"; }
# codes <host> <path> <n> [curl args…] — the status of n requests in a row, one per line
codes() {
  local host="$1" path="$2" n="$3" gw; shift 3
  gw="$(gw_ip)"
  docker exec "$P-client" sh -c 'h="$1"; p="$2"; n="$3"; gw="$4"; shift 4
    i=0; while [ "$i" -lt "$n" ]; do
      curl -sk --max-time 10 -o /dev/null -w "%{http_code}\n" --resolve "$h:443:$gw" "$@" "https://$h$p"; i=$((i+1))
    done' sh "$host" "$path" "$n" "$gw" "$@"
}
count() { printf '%s\n' "$1" | grep -c "^$2$"; }
# burst <host> <path> <n> — the status of n requests sent at once (one curl, in parallel), one per line
burst() {
  local host="$1" path="$2" n="$3" gw
  gw="$(gw_ip)"
  docker exec "$P-client" sh -c 'h="$1"; p="$2"; n="$3"; gw="$4"; set --; i=0
    while [ "$i" -lt "$n" ]; do set -- "$@" -o /dev/null "https://$h$p"; i=$((i+1)); done
    curl -skZ --parallel-max 20 --max-time 10 -w "%{http_code}\n" --resolve "$h:443:$gw" "$@"' sh "$host" "$path" "$n" "$gw"
}
# post <host> <path> <bytes> — the status of one POST of that many bytes
post() { # post <host> <path> <bytes> [curl args…]
  local h="$1" p="$2" n="$3" gw; shift 3
  gw="$(gw_ip)"
  docker exec "$P-client" sh -c 'h="$1"; p="$2"; n="$3"; gw="$4"; shift 4
    head -c "$n" /dev/zero | curl -sk --max-time 60 -o /dev/null -w "%{http_code}" --resolve "$h:443:$gw" \
      -H "Content-Type: application/octet-stream" --data-binary @- "$@" "https://$h$p"' sh "$h" "$p" "$n" "$gw" "$@"
}
# The test inbox's password: a hash made for this test only (caddy hash-password), of the word below.
INBOX_HASH='$2a$14$LHF866xc8WgWPAFrbc4HYuVNGYIF8Luj.hlYYilGf8cTAEhlSHDeO'
start_gw() { # start_gw <file> <limits: on|off|unset> <GATEWAY_TRUSTED_PROXIES> [GATEWAY_LIMIT_EXEMPT]
  local switch=(-e "GATEWAY_PER_ADDRESS_LIMITS=$2") exempt=()
  [ "$2" != unset ] || switch=()
  [ -z "${4:-}" ] || exempt=(-e "GATEWAY_LIMIT_EXEMPT=$4")
  docker rm -f "$P-gw" >/dev/null 2>&1 || true
  docker run -d --name "$P-gw" --network "$P-net" -e APP_HOSTNAME=app.localhost -e AUTH_HOSTNAME=auth.localhost \
    -e WEBMAIL_HOSTNAME=webmail.localhost -e TEST_INBOX_HOSTNAME=testmail.localhost -e ACME_EMAIL=e2e@example.org \
    -e TEST_INBOX_HASH="$INBOX_HASH" -e GATEWAY_TRUSTED_PROXIES="$3" "${switch[@]}" "${exempt[@]}" \
    -e GATEWAY_LIMIT_SIGN_IN_PER_20S=12 -e GATEWAY_LIMIT_PUBLIC_PER_20S=8 -e GATEWAY_LIMIT_OTHER_PER_5S=50 \
    -v "$WORK/gateway:/etc/caddy/gateway:ro" -v "$WORK/tls:/etc/caddy/tls:ro" "$IMAGE" \
    caddy run --config "/etc/caddy/gateway/$1" --adapter caddyfile >/dev/null || return 1
  for _ in $(seq 1 30); do
    # The application's own echo: never a sign-in or public route, so it counts only in "everything else".
    [ "$(docker exec "$P-client" curl -sk --max-time 5 -o /dev/null -w '%{http_code}' --resolve "app.localhost:443:$(gw_ip)" \
      https://app.localhost/x 2>/dev/null)" = 200 ] && return 0
    sleep 1
  done
  docker logs "$P-gw" 2>&1 | tail -5
  return 1
}

# --- every file: starts with the limits on, and has the time and header limits
for f in Caddyfile Caddyfile.duckdns Caddyfile.localca Caddyfile.owncert; do
  start_gw "$f" on 192.0.2.255/32 || { FAILN=$((FAILN+1)); echo "FAIL: $f: the gateway didn't start with the limits on"; continue; }
  got="$(docker exec "$P-gw" caddy adapt --config "/etc/caddy/gateway/$f" --adapter caddyfile 2>/dev/null | python3 -c '
import json, sys
c = json.load(sys.stdin)
for s in c["apps"]["http"]["servers"].values():
    print(s.get("read_header_timeout"), s.get("read_timeout"), s.get("write_timeout"), s.get("idle_timeout"), s.get("max_header_bytes"))
print("port 80:", sum(":80" in s.get("listen", []) for s in c["apps"]["http"]["servers"].values()))
' | sort -u)"
  check "$f: read_header 10s, read_body 10m, write 20m, idle 2m, headers 32 KB, a server of its own on port 80" "$got" \
    "10000000000 600000000000 1200000000000 120000000000 32000
port 80: 1"
  # A request that says it is too large (Content-Length) is refused with 413 before the per-address limits, and before
  # the application is asked at all (Caddy 2.11's request_body), so it isn't counted: the limit then lets all 12 and 8
  # through, and only the next one gets 429.
  check "$f: public page, 300 KB: 413" "$(post app.localhost /api/public/hr/form/t/submit 300000)" 413
  check "$f: sign-in route, 300 KB: 413" "$(post auth.localhost /application/o/token/ 300000)" 413
  check "$f: sign-in route, over the limit: 429" "$(count "$(codes auth.localhost /application/o/token/ 13)" 429)" 1
  check "$f: public page, over the limit: 429" "$(count "$(codes app.localhost /api/public/x 9)" 429)" 1
  if [ "$f" = Caddyfile.localca ]; then
    check "$f: the test inbox, 2 MB: 413" "$(post testmail.localhost /x 2000000 -u test:e2e-inbox)" 413
    check "$f: the test inbox, 100 KB: through" "$(post testmail.localhost /x 100000 -u test:e2e-inbox)" 200
  fi
done

# --- Caddyfile, limits on, in detail
start_gw Caddyfile on 192.0.2.255/32 || { echo "FAIL: Caddyfile didn't start"; exit 1; }
got="$(codes auth.localhost /api/v3/flows/executor/default-authentication-flow/ 14)"
check "sign-in: 12 pass" "$(count "$got" 200)" 12
check "sign-in: then 429" "$(count "$got" 429)" 2
gw="$(gw_ip)"
ra="$(docker exec "$P-client" curl -sk -o /dev/null -D - --resolve "auth.localhost:443:$gw" https://auth.localhost/login/x \
  | tr -d '\r' | awk -F': ' 'tolower($1) == "retry-after" {print $2}')"
check "sign-in: 429 says when to try again (Retry-After, 1 to 20 seconds)" "$( [[ "$ra" =~ ^[0-9]+$ ]] && [ "$ra" -ge 1 ] && [ "$ra" -le 20 ] && echo yes)" yes
got="$(docker exec "$P-client" curl -sk -D - --resolve "auth.localhost:443:$gw" https://auth.localhost/login/x | tr -d '\r')"
check "sign-in: 429 in words" "$(printf '%s\n' "$got" | grep -c '^Too many requests from your connection just now. Please wait a minute, then try again.$')" 1
check "sign-in: 429 with nosniff, without Server" "$(printf '%s\n' "$got" | grep -ci -e '^x-content-type-options: nosniff$' -e '^server:')" 1
check "sign-in held: the application's other pages still answer" "$(count "$(codes app.localhost /api/v1/me 5)" 200)" 5
check "sign-in held: webmail still answers" "$(count "$(codes webmail.localhost / 3)" 200)" 3
got="$(codes app.localhost /api/public/calendar/t.ics 10)"
check "public: 8 pass, then 429" "$(count "$got" 200) $(count "$got" 429)" "8 2"
got="$(burst app.localhost /x 60)"
check "everything else: 50 in 5 seconds (counted on every site), then 429" "$(count "$got" 429 | awk '{print ($1 >= 10) ? "held" : "not held"}')" held
check "everything else held: an upload now gets 429" "$(post app.localhost /api/v1/evidence 1000)" 429
sleep 6
check "app, 12 MiB upload (Spring's largest), the count past: through" "$(post app.localhost /api/v1/evidence 12582912)" 200
check "app, 14 MB: 413" "$(post app.localhost /api/v1/evidence 14000000)" 413
got="$(docker exec "$P-client" sh -c 'head -c 14000000 /dev/zero | curl -sk --resolve "app.localhost:443:$1" --data-binary @- https://app.localhost/api/v1/evidence' sh "$gw")"
check "app, 14 MB: 413 in words" "$got" "That is too large to send. Please try a smaller file."
check "sign-in host elsewhere, 1 MB: through" "$(post auth.localhost /api/v3/core/applications/ 1000000)" 200
check "webmail, 26,000,000 bytes (under PHP's 25 MiB with the form around it): through" "$(post webmail.localhost /upload 26000000)" 200
check "webmail, 28,000,000 bytes: 413" "$(post webmail.localhost /upload 28000000)" 413
# Slower than the old 30-second limit, as from a phone or an ADSL line: it arrives whole, over HTTP/2 as browsers send it.
got="$(docker exec "$P-client" sh -c 'head -c 1500000 /dev/zero | curl -sk --http2 --limit-rate 40k --max-time 120 \
  -w " %{http_code} %{http_version}" --resolve "app.localhost:443:$1" -H "Content-Type: application/octet-stream" \
  --data-binary @- https://app.localhost/api/v1/evidence' sh "$gw")"
check "app, 1.5 MB at 40 KB/s (about 37 seconds), HTTP/2: arrives whole" "$got" "1500000 200 2"

# --- port 80: Caddy's own redirect server took none of the limits (held 60 seconds); this file's http:// site does
got="$(docker exec "$P-client" curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: app.localhost' "http://$gw/x?y=1")"
check "port 80: sent to HTTPS" "$got" "308 https://app.localhost/x?y=1"
got="$(docker exec "$P-echo" python -c '
import socket, sys, time
s = socket.create_connection((sys.argv[1], 80), timeout=40)
s.sendall(b"GET / HTTP/1.1\r\nHost: app.localhost\r\n")
t = time.time()
try:
    while s.recv(1024):
        pass
except OSError:
    pass
print("cut off" if time.time() - t < 13 else "held %ds" % (time.time() - t))
' "$gw")"
check "port 80: a sender dribbling its headers is cut off after 10 seconds" "$got" "cut off"

# --- an office the operator confirmed (GATEWAY_LIMIT_EXEMPT): never counted; other addresses still are
start_gw Caddyfile on 192.0.2.255/32 "203.0.113.0/24 $CLIENT/32" || { echo "FAIL: Caddyfile didn't start with an office"; exit 1; }
check "office: 30 sign-in requests all pass" "$(count "$(codes auth.localhost /application/o/token/ 30)" 200)" 30

# --- behind a proxy of the operator's (the client itself): the address it saw is counted, nothing a client forged
start_gw Caddyfile on "$CLIENT/32" || { echo "FAIL: Caddyfile didn't start behind a named proxy"; exit 1; }
got="$(codes auth.localhost /application/o/token/ 20 -H 'X-Forwarded-For: 10.9.8.7')"
check "named proxy, a private address behind it: never counted" "$(count "$got" 200)" 20
got="$(codes auth.localhost /application/o/token/ 13 -H 'X-Forwarded-For: 198.51.100.1, 203.0.113.9')"
check "named proxy, 203.0.113.9 behind it: held after 12" "$(count "$got" 429)" 1
got="$(codes auth.localhost /application/o/token/ 2 -H 'X-Forwarded-For: 10.0.0.1, 203.0.113.9')"
check "named proxy: a forged private left-hand entry doesn't free 203.0.113.9" "$(count "$got" 429)" 2
got="$(codes auth.localhost /application/o/token/ 2 -H 'X-Forwarded-For: 203.0.113.10')"
check "named proxy: another address behind it isn't held" "$(count "$got" 200)" 2
# IPv6 counts by its /64, whichever way the address is written; another /64 isn't held.
got="$(for a in 1 2 3 4 5 6; do codes auth.localhost /application/o/token/ 2 -H "X-Forwarded-For: 2001:db8:1:2:${a}::${a}"; done
  codes auth.localhost /application/o/token/ 1 -H 'X-Forwarded-For: 2001:db8:1:2:ffff:ffff:ffff:ffff')"
check "IPv6: 13 from one /64, each address its own: the 13th held" "$(count "$got" 429)" 1
got="$(codes auth.localhost /application/o/token/ 2 -H 'X-Forwarded-For: 2001:db8:1:3::1')"
check "IPv6: the next /64 isn't held" "$(count "$got" 200)" 2
got="$(for a in 1 2 3 4 5 6; do codes auth.localhost /application/o/token/ 1 -H "X-Forwarded-For: 2001:db8::${a}"
  codes auth.localhost /application/o/token/ 1 -H "X-Forwarded-For: 2001:db8:0:0:${a}:0:0:${a}"; done
  codes auth.localhost /application/o/token/ 1 -H 'X-Forwarded-For: 2001:db8::ab:0:0:1')"
check "IPv6: a /64 written with :: among its first four groups, 13: the 13th held" "$(count "$got" 429)" 1
# Without being named, the proxy's own address is counted whatever it forwards.
start_gw Caddyfile on 192.0.2.255/32 || { echo "FAIL: Caddyfile didn't start"; exit 1; }
got="$(codes auth.localhost /application/o/token/ 13 -H 'X-Forwarded-For: 10.9.8.7')"
check "not a named proxy: a forged private X-Forwarded-For doesn't escape the count" "$(count "$got" 429)" 1

# --- off (the default): no per-address limit; the size limits stay
start_gw Caddyfile unset 192.0.2.255/32 || { echo "FAIL: Caddyfile didn't start with the switch unset"; exit 1; }
check "off: 30 sign-in requests all pass" "$(count "$(codes auth.localhost /application/o/token/ 30)" 200)" 30
check "off: public page, 300 KB: still 413" "$(post app.localhost /api/public/password-reset 300000)" 413

# --- the smoke file: plain HTTP, the application only
docker rm -f "$P-gw" >/dev/null 2>&1
docker run -d --name "$P-gw" --network "$P-net" -e GATEWAY_PER_ADDRESS_LIMITS=on -e GATEWAY_LIMIT_PUBLIC_PER_20S=8 \
  -v "$WORK/gateway:/etc/caddy/gateway:ro" "$IMAGE" caddy run --config /etc/caddy/gateway/Caddyfile.smoke --adapter caddyfile >/dev/null
sleep 2
gw="$(gw_ip)"
got="$(docker exec "$P-client" sh -c 'i=0; while [ $i -lt 9 ]; do curl -s -o /dev/null -w "%{http_code}\n" "http://$1/api/public/x"; i=$((i+1)); done' sh "$gw")"
check "Caddyfile.smoke: public page, over the limit: 429" "$(count "$got" 429)" 1

echo "gateway flood limits: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
