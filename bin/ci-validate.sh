#!/usr/bin/env bash
# ci-validate.sh — static validation of the deploy apparatus. Run by
# .github/workflows/validate.yml on every push/PR; run it locally before
# pushing. Touches no host and starts no container.
#   1. bash -n on every shell script
#      and nothing busybox on musl refuses (a regular-expression bound over 255, flock -w)
#      and every live test (bin/tests/*-e2e.sh) is run by a workflow
#   2. python byte-compile of every python script (no __pycache__ written)
#   3. `docker compose config -q` for compose.yaml (+ each overlay) against a
#      placeholder env file — catches YAML/interpolation breakage at PR time,
#      not at an appliance's next converge; and bin/check-docreader.py on the
#      resolved file (the docreader's isolation, the api's /tmp size and init)
#   4. settings reach the app: every variable compose.yaml reads is written
#      into .env by env.j2, and every value env.j2 writes is passed in by
#      install.sh (Workforce issue 376)
#   5. shellcheck -S error, when shellcheck is installed
#   6. the release key: cosign.pub, once committed, is one public key, and no private key is
#      tracked anywhere (Workforce issues 353 and 422)
#   7. the hermetic shell self-tests in bin/tests/ (no Docker, no network)
#   8. the gateway files: client addresses (Workforce issue 462), flood limits (Workforce issue 519) and security
#      headers (Workforce issue 523)
#   9. no expression inside a run: or script: script, in workflows and composite actions (bin/check-workflow-inputs.py;
#      Workforce issue 678)
set -euo pipefail
cd "$(dirname "$0")/.."
# Nothing here asks anything. Started with an input that never ends (a background tool's pipe), a check or a
# self-test's stand-in that reads its input would otherwise wait for ever (Workforce issue 509).
exec </dev/null

RC=0
bad() { printf 'FAIL %s\n' "$*"; RC=1; }

echo "== bash -n"
for f in bin/*.sh bin/lib/*.sh bin/tests/*.sh; do
  [ -e "$f" ] || continue
  bash -n "$f" || bad "syntax: $f"
done

echo "== every live test runs in CI"
# The tests that need containers aren't run below, so a workflow must run each: bin/tests/authentik-brand-e2e.sh, the
# only live test of a repair that deletes rows in the sign-in server's database, was run by none (Workforce issue 507).
# A workflow that runs only when some files change must look for the same ones on a push and on a pull request.
python3 -I - bin/tests/*-e2e.sh <<'PY' || bad "a live test that CI doesn't run"
import glob, re, sys
files = {p: open(p, encoding="utf-8").read() for p in sorted(glob.glob(".github/workflows/*.yml"))}
run = "\n".join(line for t in files.values() for line in t.splitlines() if not line.lstrip().startswith("#"))
failed = False
for test in sys.argv[1:]:
    if not re.search(r"^\s*(- )?(run: )?\./" + re.escape(test) + r"(\s|$)", run, re.M):
        print("FAIL %s is run by no workflow in .github/workflows" % test)
        failed = True
for path, t in files.items():
    lists = [re.findall(r"^      - (\S+)", m, re.M) for m in re.findall(r"^    paths:[^\n]*\n((?:      - [^\n]*\n)+)", t, re.M)]
    if any(one != lists[0] for one in lists):
        print("FAIL %s doesn't look for the same files on a push and on a pull request" % path)
        failed = True
sys.exit(1 if failed else 0)
PY
[ "$RC" -ne 0 ] || echo "ok   every bin/tests/*-e2e.sh is run by a workflow"

echo "== busybox: the controller image and the backup container"
# Their sed, grep, awk and flock are busybox on musl (bin/tests/controller-busybox-e2e.sh runs the self-tests
# there). musl refuses a regular-expression bound over 255 ("Invalid contents of {}"), in sed, grep, awk and
# bash's =~ alike, and busybox's flock has no -w: client_address_read read every record as "the server's own
# networks couldn't be read", and backup.sh --tag (every update's first step) stopped at once (found by the
# comparison of Workforce PRs 467 and 499). Comment lines are skipped.
python3 -I - bin/*.sh bin/lib/*.sh <<'PY' || bad "a script uses what busybox on musl refuses"
import re, sys
failed = False
bound = re.compile(r"\\?\{([0-9]+)(?:,([0-9]*))?\\?\}")
for path in sys.argv[1:]:
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if line.lstrip().startswith("#"):
            continue
        for m in bound.finditer(line):
            if any(g and int(g) > 255 for g in m.groups()):
                print("FAIL %s:%d: the bound %s is over 255; use * and check the length in shell" % (path, n, m.group(0)))
                failed = True
        if re.search(r"\bflock\s+(-[a-z]*w|--wait|--timeout)", line):
            print("FAIL %s:%d: busybox's flock has no -w; use lock_wait (bin/lib/common.sh)" % (path, n))
            failed = True
sys.exit(1 if failed else 0)
PY
[ "$RC" -ne 0 ] || echo "ok   no regular-expression bound over 255 and no -w to flock in bin/*.sh or bin/lib/*.sh"

echo "== python compile"
for f in bin/*.py; do
  [ -e "$f" ] || continue
  python3 -I -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1], "exec")' "$f" \
    || bad "python: $f"
done

# Workforce issue 453: the role's Python files are run by the controller's one-shot too (identity-setup).
for f in ansible/roles/authentik/files/*.py; do
  [ -e "$f" ] || continue
  python3 -I -c 'import sys; compile(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1], "exec")' "$f" \
    || bad "python: $f"
done

echo "== sign-in templates the controller renders"
# Workforce issue 453: under the appliance controller nothing runs Ansible; the controller renders these templates
# itself, and knows only a few plain forms (bin/check-identity-templates.py says which).
if python3 -I bin/check-identity-templates.py ansible/roles/authentik/templates; then
  echo "ok   ansible/roles/authentik/templates: only forms the controller renders"
else
  bad "a sign-in template the controller can't render (above)"
fi

echo "== docker compose config"
if docker compose version >/dev/null 2>&1; then
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  # Placeholders only — every key compose interpolates without a default.
  cat > "$TMP/ci.env" <<'ENV'
APP_HOSTNAME=app.ci.invalid
AUTH_HOSTNAME=auth.ci.invalid
ACME_EMAIL=ci@ci.invalid
DB_NAME=workforce
DB_USER=workforce_app
MINIO_BUCKET=workforce-evidence
AK_DB_NAME=authentik
AK_DB_USER=authentik
OIDC_ISSUER=https://auth.ci.invalid/application/o/workforce/
API_IMAGE=ghcr.io/ci/placeholder
APP_VERSION=0.0.0
ENV
  # Workforce issue 53: every image pinned by digest, and each service's least privilege, as compose resolves them
  # with every profile on (bin/check-hardening.py says which service, and why).
  resolved=()
  for overlay in "" compose.smoke.yaml compose.dev.yaml; do
    out="$TMP/resolved${overlay:+-$overlay}.json"
    if docker compose --env-file "$TMP/ci.env" -f compose.yaml ${overlay:+-f "$overlay"} --profile '*' config --format json > "$out" 2>/dev/null; then
      resolved+=("$out")
    fi
  done
  if [ "${#resolved[@]}" -gt 0 ] && python3 -I bin/check-hardening.py "${resolved[@]}"; then
    echo "ok   images pinned by digest, least privilege per service"
  else
    bad "image pins or least privilege (bin/check-hardening.py, above)"
  fi
  for overlay in "" compose.smoke.yaml compose.dev.yaml; do
    label="compose.yaml${overlay:+ + $overlay}"
    if docker compose --env-file "$TMP/ci.env" -f compose.yaml ${overlay:+-f "$overlay"} config -q; then
      echo "ok   $label"
    else
      bad "compose config: $label"
    fi
  done
  # As compose resolves them, every profile on: both databases have time for a first set-up (Workforce issue 624), one
  # PostgreSQL runs everywhere and on the same Debian as ever (issue 525), the sign-in server's without its query compiler
  # (issue 652), the app always gets a request limit it can read, and the development overlay publishes on this machine
  # alone (issue 536).
  if python3 -I - "$TMP/resolved.json" "$TMP/resolved-compose.dev.yaml.json" <<'PY'; then
import json
import re
import sys

base, dev = (json.load(open(p, encoding="utf-8"))["services"] for p in sys.argv[1:3])
failed = False


def bad(what):
    global failed
    failed = True
    print("FAIL " + what)


for name in ("postgres", "authentik-postgres"):
    check = base[name].get("healthcheck", {})
    if check.get("start_period") != "2m0s":
        bad(f"{name}: the health check's start_period is {check.get('start_period')}, not 120s")
    if "start_interval" in check:
        bad(f"{name}: start_interval stops Compose on Docker before 25")
# Workforce issue 525. Both databases and their one-shots (pg_dump, psql) run one and the same PostgreSQL. Its tag says
# -bookworm: the plain one has moved to a newer Debian, which sorts text in another order than the indexes of every
# database already out there were built in, so rows would go missing until each index is built again. And it is a 16: the
# next major version doesn't open a 16's files at all. RUNBOOK, "Updating PostgreSQL".
postgres = {}
for label, services in (("compose.yaml", base), ("compose.dev.yaml", dev)):
    for name, service in services.items():
        if re.match(r"(docker\.io/)?(library/)?postgres[:@]", service.get("image", "")):
            postgres.setdefault(service["image"], []).append(f"{label}: {name}")
if len(postgres) != 1:
    bad(f"not one PostgreSQL but {len(postgres)}: {postgres}")
for image, where in postgres.items():
    if not re.fullmatch(r"postgres:16\.[0-9]+-bookworm@sha256:[0-9a-f]{64}", image):
        bad(f"{', '.join(where)}: {image} isn't postgres:16.<minor>-bookworm by digest")
# Workforce issue 652: the sign-in server's database doesn't compile its queries (jit=off); the application's keeps
# PostgreSQL's own settings. Issue 663: neither writes a refused row to its log, in a DETAIL line or a STATEMENT line.
TERSE = ("-c", "log_error_verbosity=terse", "-c", "log_min_error_statement=panic")
for label, services in (("compose.yaml", base), ("compose.dev.yaml", dev)):
    start = services["authentik-postgres"].get("command") or []
    if start[:1] != ["postgres"] or ("-c", "jit=off") not in zip(start, start[1:]):
        bad(f"{label}: authentik-postgres starts with {start}, without jit=off: the sign-in set-up takes minutes longer")
    if tuple(start[-len(TERSE):]) != TERSE:
        bad(f"{label}: authentik-postgres starts with {start}, not ending {' '.join(TERSE)}: its log keeps refused rows")
    start = services["postgres"].get("command")
    if start != ["postgres", *TERSE]:
        bad(f"{label}: postgres starts with {start}, not with PostgreSQL's own settings and {' '.join(TERSE)}")
limit = base["api"]["environment"].get("WORKFORCE_MAX_BODY_BYTES")
if limit != "1048576":
    bad(f"api: WORKFORCE_MAX_BODY_BYTES is {limit!r} when nothing sets it, not the app's own 1048576")


def published(service):
    return {(p.get("host_ip", ""), str(p.get("published")), p.get("target")) for p in service.get("ports", [])}


opened = 0
for name, service in dev.items():
    for host, port, target in sorted(published(service) - published(base.get(name, {}))):
        opened += 1
        if host != "127.0.0.1":
            bad(f"compose.dev.yaml: {name} publishes {port} on {host or 'every address'}, not on 127.0.0.1")
if not opened:
    bad("compose.dev.yaml publishes no port: this check has nothing to look at")
sys.exit(1 if failed else 0)
PY
    echo "ok   databases' first set-up time and their one PostgreSQL 16 on bookworm, the sign-in server's with jit=off, neither logging a refused row, the app's request limit, development ports on 127.0.0.1 alone"
  else
    bad "a compose setting (above)"
  fi
  # Workforce ADR-0042 and issue 333: the docreader's isolation and the api's /tmp and init, as compose resolves them.
  if docker compose --env-file "$TMP/ci.env" -f compose.yaml config --format json > "$TMP/compose.json" \
     && python3 -I bin/check-docreader.py "$TMP/compose.json"; then
    echo "ok   docreader isolation and api tmpfs/init"
  else
    bad "docreader isolation or api tmpfs/init"
  fi
  # Workforce ADR-0032 §2: the suite as the appliance controller runs it. No host path, no file secret and no Docker
  # socket; each service only its own folder of the controller's volume, read-only.
  # Every profile the controller can switch on: all of them except the one only today's host layout uses.
  ctl_profiles="$(docker compose --env-file "$TMP/ci.env" -f compose.yaml -f compose.controller.yaml config --profiles | grep -vx host-layout-only | paste -sd, -)"
  if COMPOSE_PROFILES="$ctl_profiles" docker compose --env-file "$TMP/ci.env" -f compose.yaml -f compose.controller.yaml config --format json > "$TMP/controller.json" \
     && COMPOSE_PROFILES="$ctl_profiles" docker compose --env-file "$TMP/ci.env" -f compose.yaml config --format json > "$TMP/base.json" \
     && python3 -I bin/check-controller-compose.py "$TMP/controller.json" "$TMP/base.json"; then
    echo "ok   compose.controller.yaml: no host path, file secret or socket; each service its own folder"
  else
    bad "compose.controller.yaml (bin/check-controller-compose.py, above)"
  fi
  # The images the controller may run (its proxy refuses any other): images.lock must be what they are now.
  if python3 -I bin/images-lock.py "$TMP/controller.json" > "$TMP/images.lock" && diff -u images.lock "$TMP/images.lock"; then
    echo "ok   images.lock: every image the controller's Compose file and the scripts run, by digest"
  else
    bad "images.lock is not what bin/images-lock.py prints (run it: the header says how)"
  fi
  # Workforce issue 422: with APP_DIGEST in .env (install.sh and update.sh write it once the release key's
  # signature checks out), every service of the suite image runs that digest.
  { cat "$TMP/ci.env"; echo "APP_DIGEST=sha256:$(printf '%064d' 0 | tr 0 a)"; } > "$TMP/ci-digest.env"
  if docker compose --env-file "$TMP/ci-digest.env" -f compose.yaml --profile '*' config --format json > "$TMP/digest.json" \
     && python3 -I - "$TMP/digest.json" <<'PY'; then echo "ok   the suite image runs by APP_DIGEST"; else bad "the suite image doesn't run by APP_DIGEST"; fi
import json
import sys

want = "ghcr.io/ci/placeholder:0.0.0@sha256:" + "a" * 64
services = json.load(open(sys.argv[1], encoding="utf-8"))["services"]
suite = {name: s.get("image") for name, s in services.items() if str(s.get("image", "")).startswith("ghcr.io/ci/placeholder")}
wrong = {name: image for name, image in suite.items() if image != want}
for name, image in sorted(wrong.items()):
    print(f"FAIL {name} runs {image}, not {want}")
sys.exit(1 if wrong or not suite else 0)
PY
else
  bad "docker compose is not available — the compose check cannot be skipped"
fi

echo "== settings reach the app"
# compose.yaml reads its settings from .env. The installer renders .env from env.j2, with the values
# install.sh hands Ansible as WFV_*: from environments/<env>.env on a first install, and from .env
# itself when it runs again. A setting env.j2 writes that install.sh doesn't pass in arrives empty, and
# a value set in .env is lost the next time the installer runs (Workforce issues 376 and 387: the AI,
# staff email and feedback settings). One that env.j2 doesn't write never arrives from the environment
# file; in a server's .env it is kept as it is (Workforce issue 150). bin/tests/env-rerun-test.sh checks
# the second run itself.
if python3 -I - <<'PY'; then echo "ok   compose.yaml <- env.j2 <- install.sh"; else bad "settings wiring (see above)"; fi
import re
import sys

compose = open("compose.yaml", encoding="utf-8").read()
env_j2 = open("ansible/roles/workforce/templates/env.j2", encoding="utf-8").read()
install = open("bin/install.sh", encoding="utf-8").read()

# ${VAR...} is read from .env; $${VAR} is the container's own shell, not compose's.
read = set(re.findall(r"(?<!\$)\$\{([A-Z_][A-Z0-9_]*)", compose))
written = set(re.findall(r"(?m)^([A-Z_][A-Z0-9_]*)=", env_j2))
inputs = set(re.findall(r"\{\{\s*([a-z_][a-z0-9_]*)", env_j2))
passed = set(re.findall(r"\bWFV_([a-z0-9_]+)=", install))

# Written into .env by a script of their own, not by env.j2: bin/test-inbox.sh sets these on the TEST
# appliance only, and deploy_to_test.py runs it on every deploy (prod-guards keep them out of production). When
# the installer runs again they stay in .env as they are, so the test inbox keeps its password (the workforce
# role's .env task, common.sh env_keep_unwritten; Workforce issue 431).
outside_env_j2 = {"TEST_INBOX_HOSTNAME", "TEST_INBOX_HASH"}

failed = False
for name in sorted(read - written - outside_env_j2):
    print(f"FAIL compose.yaml reads ${{{name}}}, which env.j2 never writes into .env")
    failed = True
# A value written bare is read by bash as code: a ping address with & in it came back empty (Workforce issue 150).
# Only a host name, which the installer checks, may sit inside a value.
for name, value in re.findall(r"(?m)^([A-Z_][A-Z0-9_]*)=(.*\{\{.*)$", env_j2):
    if not re.fullmatch(r"\{\{ [^{}]* \| quote \}\}", value) \
       and set(re.findall(r"\{\{ (.*?) \}\}", value)) - {"app_hostname", "auth_hostname"}:
        print(f"FAIL env.j2 writes {name} without the quote filter")
        failed = True
for name in sorted(inputs - passed):
    print(f"FAIL env.j2 writes {{{{ {name} }}}}, which install.sh never passes in (no WFV_{name})")
    failed = True
sys.exit(1 if failed else 0)
PY

if command -v shellcheck >/dev/null 2>&1; then
  echo "== shellcheck -S error"
  shellcheck -S error -x bin/*.sh bin/lib/*.sh bin/tests/*.sh || bad "shellcheck"
else
  echo "== shellcheck not installed — skipped (CI runners have it)"
fi

echo "== the release key"
# install.sh and update.sh use a Workforce image only by the digest the key behind cosign.pub signed
# (bin/lib/signatures.sh). cosign.pub is committed (Workforce issue 353); a bundle without one refuses
# every image, so a missing one fails here.
if [ -e cosign.pub ]; then
  # shellcheck source=lib/signatures.sh
  KEY_PROBLEM="$(. bin/lib/signatures.sh && release_key_problem)"
  if [ -n "$KEY_PROBLEM" ]; then bad "cosign.pub: $KEY_PROBLEM"; else echo "ok   cosign.pub is one public key"; fi
else
  bad "no cosign.pub: every install and update would refuse every Workforce image (Workforce issue 353)"
fi
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  PRIVATE_KEYS="$(git grep -lE -- '-----BEGIN ([A-Z0-9 ]+ )?PRIVATE KEY-----' -- . 2>/dev/null | grep -v '^bin/ci-validate.sh$' || true)"
  if [ -n "$PRIVATE_KEYS" ]; then bad "a private key is tracked: $PRIVATE_KEYS"; else echo "ok   no private key tracked"; fi
fi

echo "== test-only things stay out of production"
# shellcheck source=lib/prod-guards.sh
. bin/lib/prod-guards.sh
for f in environments/*.env; do
  [ "$(basename "$f")" = test.env ] && continue
  out="$(prod_guard_env_file "$f")" || bad "$out"
done
for f in gateway/Caddyfile*; do
  [ "$f" = gateway/Caddyfile.localca ] && continue
  out="$(prod_guard_caddyfile "$f")" || bad "$out"
done
[ "$RC" -ne 0 ] || echo "ok   no test inbox, mailpit or plain relay outside the TEST appliance"

echo "== client addresses: every gateway file"
# Workforce issue 462 (contract 2.1 and 2.3 c): the gateway alone decides a client's address. Each gateway file has
# the servers block (trusted proxies from GATEWAY_TRUSTED_PROXIES, read strictly, X-Forwarded-For only), every
# reverse_proxy imports client_address (one X-Forwarded-For, every other client header removed), and every site
# imports client_forwarded (the mark for forwarding by a peer nobody named), except the http:// site, which only
# redirects to HTTPS and proxies nothing (the flood-limits check below holds it to that).
# bin/tests/gateway-client-address-e2e.sh runs them on the pinned Caddy.
python3 -I - gateway/Caddyfile* <<'PY' || bad "a gateway file doesn't decide client addresses as it must (contract 2.1)"
import re, sys
failed = False
for path in sys.argv[1:]:
    lines = [l.split("#", 1)[0].rstrip() if not l.lstrip().startswith("#") else "" for l in open(path, encoding="utf-8")]
    text = "\n".join(lines)
    for need in ("trusted_proxies static {$GATEWAY_TRUSTED_PROXIES:192.0.2.255/32}", "trusted_proxies_strict",
                 "client_ip_headers X-Forwarded-For", "(client_address) {", "header_up X-Forwarded-For {client_ip}",
                 "header_up -Forwarded", "header_up -X-authentik-remote-ip", "header_up -X-authentik-outpost-token",
                 "header_up -X-Forwarded-Prefix", "header_up -X-Forwarded-Port", "header_up -X-Forwarded-Ssl"):
        if need not in text:
            print("FAIL %s: no '%s'" % (path, need)); failed = True
    depth = 0
    for i, line in enumerate(lines):
        if depth == 0 and line.endswith("{") and not line.startswith("(") and line.strip() != "{":
            nxt = next((l.strip() for l in lines[i + 1:] if l.strip()), "")
            if nxt != "import client_forwarded" and not line.startswith("http:// "):
                print("FAIL %s:%d: the site doesn't begin with 'import client_forwarded'" % (path, i + 1)); failed = True
        m = re.match(r"^\s*reverse_proxy\s+\S+(.*)$", line)
        if m:
            body = []
            if m.group(1).strip() == "{":
                d = 1
                for l in lines[i + 1:]:
                    d += l.count("{") - l.count("}")
                    if d <= 0:
                        break
                    body.append(l.strip())
            if "import client_address" not in body:
                print("FAIL %s:%d: a reverse_proxy without 'import client_address'" % (path, i + 1)); failed = True
        depth += line.count("{") - line.count("}")
sys.exit(1 if failed else 0)
PY
[ "$RC" -ne 0 ] || echo "ok   every reverse_proxy imports client_address; every file trusts GATEWAY_TRUSTED_PROXIES only"

echo "== flood limits: every gateway file"
# Workforce issue 519 (RUNBOOK §7a, "Flood limits at the gateway"): every gateway file has the server time limits and
# the header size limit, every site a request size limit and, right after client_forwarded, the switch's import and
# the refusals in words; the per-address limits are one snippet, the same in every file, and rate_limit appears nowhere
# else, so with the switch off a gateway without the plugin still reads every file. Every file with automatic HTTPS
# has its own http:// site, which only redirects, so port 80 takes the time limits too. bin/tests/gateway-limits-e2e.sh
# runs them on the gateway image this bundle builds.
python3 -I - gateway/Caddyfile* <<'PY' || bad "a gateway file doesn't have the flood limits as it must (Workforce issue 519)"
import sys
failed = False
snippets = {}
for path in sys.argv[1:]:
    lines = [l.split("#", 1)[0].rstrip() if not l.lstrip().startswith("#") else "" for l in open(path, encoding="utf-8")]
    text = "\n".join(lines)
    for need in ("\t\ttimeouts {\n\t\t\tread_header 10s\n\t\t\tread_body 10m\n\t\t\twrite 20m\n\t\t\tidle 2m\n\t\t}",
                 "\t\tmax_header_size 32KB", "(per_address_limits_on) {", "(per_address_limits_off) {\n}",
                 "(gateway_refusals) {\n\thandle_errors 429 {", "\thandle_errors 413 {"):
        if need not in text:
            print("FAIL %s: no '%s'" % (path, need.strip().splitlines()[0])); failed = True
    if "(per_address_limits_on) {" in text:
        start = text.index("(per_address_limits_on) {")
        end = text.index("\n}\n", start) + 2
        snippets[path] = text[start:end]
        if text.count("rate_limit") != snippets[path].count("rate_limit"):
            print("FAIL %s: rate_limit outside the per_address_limits_on snippet" % path); failed = True
    auto_https = "auto_https off" not in text
    if auto_https and "\nhttp:// {\n\tredir https://{host}{uri} 308\n}\n" not in text:
        print("FAIL %s: no http:// site of its own redirecting to HTTPS (port 80 would miss the time limits)" % path); failed = True
    depth = 0
    for i, line in enumerate(lines):
        if depth == 0 and line.endswith("{") and not line.startswith("(") and line.strip() != "{":
            body, d = [], 1
            for l in lines[i + 1:]:
                d += l.count("{") - l.count("}")
                if d <= 0:
                    break
                body.append(l.strip())
            body = [b for b in body if b]
            if line.startswith("http:// "):
                if body != ["redir https://{host}{uri} 308"]:
                    print("FAIL %s:%d: the http:// site does more than redirect to HTTPS" % (path, i + 1)); failed = True
                depth += line.count("{") - line.count("}")
                continue
            if body[1:3] != ["import per_address_limits_{$GATEWAY_PER_ADDRESS_LIMITS:off}", "import gateway_refusals"]:
                print("FAIL %s:%d: the site's second and third lines aren't the per-address switch's and the refusals' imports" % (path, i + 1)); failed = True
            if not any(b.startswith("request_body") for b in body) or not any(b.startswith("max_size ") for b in body):
                print("FAIL %s:%d: the site has no request size limit (request_body max_size)" % (path, i + 1)); failed = True
        depth += line.count("{") - line.count("}")
if len(set(snippets.values())) > 1:
    print("FAIL the per_address_limits_on snippet differs between " + ", ".join(sorted(snippets))); failed = True
sys.exit(1 if failed else 0)
PY
[ "$RC" -ne 0 ] || echo "ok   every gateway file: time, header and size limits, port 80 too; refusals in words; one per-address snippet behind the switch"

echo "== security headers: every gateway file"
# Workforce issue 523: the application's health check is never answered from outside; the application's policies are
# set by the gateway (its Content-Security-Policy replaces the application's own, so it may not lack one of its limits);
# the sign-in server and webmail are never shown inside another site's page. Their own Content-Security-Policy (webmail's
# for HTML attachments, the sign-in server's for the files it serves) must never be replaced: only added to, with +. The same
# in every file, the smoke file having the application's site only. bin/tests/gateway-client-address-e2e.sh runs them.
python3 -I - gateway/Caddyfile* <<'PY' || bad "a gateway file doesn't have the security headers as it must (Workforce issue 523)"
import re, sys
failed = False


def bad(what):
    global failed
    failed = True
    print("FAIL " + what)


APP = {
    "Strict-Transport-Security": "max-age=31536000; includeSubDomains",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    # form-action names the sign-in host: signing out is a form whose answer redirects there, and without it Chrome,
    # Edge and Safari stop it (tried in each engine).
    "Content-Security-Policy": "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; "
                               "script-src 'self'; object-src 'none'; frame-src 'self' blob:; frame-ancestors 'none'; "
                               "base-uri 'self'; form-action 'self' https://{$AUTH_HOSTNAME}",
    # geolocation stays: clocking in asks where the phone is.
    "Permissions-Policy": "camera=(), microphone=(), payment=(), usb=(), geolocation=(self)",
}
SIGN_IN = {
    "Strict-Transport-Security": "max-age=31536000; includeSubDomains",
    "X-Content-Type-Options": "nosniff",
    "?X-Frame-Options": "SAMEORIGIN",
    "+Content-Security-Policy": "frame-ancestors 'self'",
    "?Referrer-Policy": "same-origin",
}
WEBMAIL = {
    "Strict-Transport-Security": "max-age=31536000",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "SAMEORIGIN",
    "+Content-Security-Policy": "frame-ancestors 'self'",
    "Referrer-Policy": "same-origin",
}
SITES = {"api:8080": ("the application's site", APP), "authentik-server:9000": ("the sign-in site", SIGN_IN),
         "webmail:80": ("webmail's site", WEBMAIL)}
for path in sys.argv[1:]:
    text = "".join(l for l in open(path, encoding="utf-8") if not l.lstrip().startswith("#"))
    found = {}
    # A site's block, from its address to the } at the start of a line.
    for site in re.findall(r"(?m)^[^\s(}][^\n]*\{\n((?:(?!\}).*\n)*)\}", text):
        for upstream in re.findall(r"(?m)^\treverse_proxy (\S+)", site):
            found[upstream] = site
    for upstream, (name, headers) in SITES.items():
        if upstream not in found:
            if upstream == "api:8080" or not path.endswith(".smoke"):
                bad("%s: no site for %s" % (path, upstream))
            continue
        blocks = re.findall(r"(?m)^\theader \{\n((?:\t\t.*\n)*)\t\}", found[upstream])
        if len(blocks) != 1:
            bad("%s: %s has %d header blocks, not one" % (path, name, len(blocks)))
            continue
        have = [line.strip() for line in blocks[0].splitlines()]
        want = ['%s "%s"' % header for header in headers.items()] + ["-Server"]
        for line in want:
            if have.count(line) != 1:
                bad("%s: %s lacks this header: %s" % (path, name, line))
        for line in have:
            if line not in want:
                bad("%s: %s sets a header this check doesn't know (change it here and in every file): %s" % (path, name, line))
        if upstream == "api:8080" and "\t@actuator path /actuator /actuator/*\n\trespond @actuator 404\n" not in found[upstream]:
            bad("%s: the application's health check (/actuator) isn't refused from outside" % path)
sys.exit(1 if failed else 0)
PY
[ "$RC" -ne 0 ] || echo "ok   every gateway file: no health check from outside; the application's policies; sign-in and webmail in no other site's page"

echo "== workflow scripts take no expressions"
# An input, event field or step output pasted into a run: script runs as code with the job's token; bump-test-pin did
# that with a write token (Workforce issue 678). Values reach scripts through env:. Composite actions too.
# shellcheck disable=SC2046 # one path per line, none with spaces
if python3 -I bin/check-workflow-inputs.py .github/workflows/*.y*ml $(git ls-files '*action.yml' '*action.yaml'); then
  echo "ok   no expression inside a run: or script: script"
else
  bad "an expression inside a workflow's or action's script"
fi

echo "== self-tests"
for t in bin/tests/*-test.sh; do
  [ -e "$t" ] || continue
  if bash "$t"; then echo "ok   $t"; else bad "self-test: $t"; fi
done

[ "$RC" -eq 0 ] && echo "All deploy-apparatus checks passed." || echo "Validation FAILED."
exit "$RC"
