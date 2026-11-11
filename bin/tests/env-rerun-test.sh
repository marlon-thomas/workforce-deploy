#!/usr/bin/env bash
# env-rerun-test.sh — hermetic self-test: running the installer again keeps what .env says (Workforce issues 376 and
# 387). The installer renders .env from env.j2 with what install.sh hands Ansible (its WFV_ lines). On a first install
# those come from environments/<env>.env; on a second run from .env itself. This renders a first install, changes
# settings the way bin/staff-mail.sh, Setup -> Email and a person editing .env do, runs the second render with
# install.sh's own WFV_ lines, puts it in place with the role's own shell, which keeps what env.j2 doesn't write
# (Workforce issues 150 and 431), and checks every setting reads back the same, with none lost or added.
#   ./bin/tests/env-rerun-test.sh      exit 0 = all pass
# Needs python3 with jinja2, which Ansible renders with; without it the test is SKIPPED. No Docker, no network.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"

if ! python3 -c 'import jinja2' 2>/dev/null; then
  echo "env rerun self-test: SKIPPED (no python3 jinja2)"
  exit 0
fi

PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# install.sh's WFV_ lines as they are, made into exports, so the test uses the installer's own list.
sed -n '/^  WFV_app_hostname=/,/^  python3 -c/p' "$ROOT/bin/install.sh" | sed '$d' \
  | sed -e 's/^  /export /' -e 's/ \\$//' > "$TMP/wfv.sh"
lines="$(grep -c '^export WFV_' "$TMP/wfv.sh")"
[ "$lines" -ge 40 ] || { echo "FAIL: only ${lines} WFV_ lines found in bin/install.sh"; exit 1; }

# render OUT: env.j2 with the WFV_ values in this shell, as Ansible renders it (an unknown variable fails).
render() {
  python3 -I - "$ROOT/ansible/roles/workforce/templates/env.j2" "$1" <<'PY'
import os, shlex, sys
import jinja2
src, out = sys.argv[1:3]
env = jinja2.Environment(undefined=jinja2.StrictUndefined, keep_trailing_newline=True)
env.filters["quote"] = lambda v: shlex.quote(str(v))
values = {k[4:]: v for k, v in os.environ.items() if k.startswith("WFV_")}
with open(out, "w", encoding="utf-8") as f:
    f.write(env.from_string(open(src, encoding="utf-8").read()).render(**values))
PY
}

# --- a first install: the installer's answers and the environment file
(
  set +u
  APP_HOSTNAME=workforce.carehome.example.test AUTH_HOSTNAME=auth.carehome.example.test ENV_NAME=ci
  ACME_EMAIL=ops@elsewhere.example APP_VERSION=0.2.129 GW_IMAGE=caddy:2.8.4 GW_CADDYFILE=./gateway/Caddyfile
  ANSIBLE_SOCK=/run/user/1001/docker.sock RECOVERING=0 AI_PROVIDER=ANTHROPIC AI_MODEL=fictional-model
  . "$TMP/wfv.sh"
  render "$TMP/.env"
) || { echo "FAIL: the first render"; exit 1; }
check "first install: the environment file's AI service reaches .env" "$(env_get AI_PROVIDER "$TMP/.env")" ANTHROPIC
check "first install: the app's request limit is left to compose.yaml's default" "$(env_get WORKFORCE_MAX_BODY_BYTES "$TMP/.env")" ""
check "first install: no staff email" "$(env_get MAIL_SERVER_URL "$TMP/.env")" ""
check "first install: feedback is named after the environment" "$(env_get FEEDBACK_INSTALLATION "$TMP/.env")" ci

# --- settings changed afterwards, the way each tool writes them
set_all() { while [ $# -ge 2 ]; do env_set "$1" "$2" "$TMP/.env" || { echo "FAIL: env_set $1"; exit 1; }; shift 2; done; }
# ./bin/staff-mail.sh, switching staff email on
set_all WEBMAIL_HOSTNAME webmail.carehome.example.test WEBMAIL_URL https://webmail.carehome.example.test \
  MAIL_HOSTNAME mail.carehome.example.test MAIL_SERVER_URL http://mail:8080 MAIL_RELAY_HOST smtp.relay.example \
  MAIL_RELAY_PORT 465 MAIL_RELAY_USER relay-user@carehome.example.test MAIL_RELAY_IMPLICIT_TLS true \
  MAIL_RELAY_SPF_INCLUDE spf.relay.example MAIL_TLS_VERIFY false MAIL_SIGN_IN_ALLOW_INVALID_CERTS true \
  COMPOSE_PROFILES staffmail
# Setup -> Email (bin/server-actions.sh), with the password quoted as it stores it
set_all SMTP_HOST smtp.relay.example SMTP_PORT 465 SMTP_USERNAME relay-user@carehome.example.test \
  SMTP_PASSWORD "$(env_single_quote 'fictional pass word')" SMTP_STARTTLS false SMTP_FROM workforce@carehome.example.test
# by hand, as the README says (reports from inside the app, the AI service, alerts)
set_all FEEDBACK_INSTALLATION riverside FEEDBACK_GITHUB_REPO example-org/feedback FEEDBACK_GITHUB_APP_ID 12345 \
  FEEDBACK_GITHUB_INSTALLATION_ID 67890 FEEDBACK_ENGINEER_LOGIN fictional-engineer \
  AI_PROVIDER OPENAI_COMPATIBLE AI_ENDPOINT http://ai-box.lan:8000/v1 AI_MODEL "'fictional model 7b'" AI_REGION uksouth \
  AI_LOCKED true AI_ALLOWED_PROVIDERS ANTHROPIC,OPENAI_COMPATIBLE AI_TRUSTED_ENDPOINTS 10.0.0.0/8,ai-box.lan \
  OPS_ALERT_EMAIL ops@elsewhere.example OPS_HEARTBEAT_URL "'https://ping.example/abc'" \
  ADMIN_RECOVERY_EMAIL recovery@elsewhere.example WORKFORCE_SERVER_HEALTH_VISIBLE false SERVER_ACTIONS off \
  WORKFORCE_MAX_BODY_BYTES 2MB
# Settings env.j2 doesn't write at all (Workforce issues 150 and 431): the off-site target's keys and one more, added by
# hand, and the test inbox's, written the way bin/test-inbox.sh writes them (the bcrypt hash has $ signs).
INBOX_HASH='$2a$14$FictitiousFictitiousFuFictitiousFictitiousFictitious.Aa1'
set_all AWS_ACCESS_KEY_ID AKIAEXAMPLE AWS_SECRET_ACCESS_KEY "'example/aws+secret'" \
  OPERATOR_NOTE "'kept by hand, with spaces'" OPERATOR_NOTE "'the last one'" \
  TEST_INBOX "'on'" TEST_INBOX_HOSTNAME "'testmail.carehome.example.test'" \
  TEST_INBOX_PASSWORD "'0123456789abcdef'" TEST_INBOX_HASH "'${INBOX_HASH}'"
# A setting nothing reads any more, which a server installed earlier still has.
set_all WORKFORCE_CARE_AVAILABLE false
# One setting twice, as an editor can leave it: the last line is the one that counts.
printf "OPERATOR_NOTE='the last one, really'\nexport OPERATOR_EXPORTED=yes\n" >> "$TMP/.env"

# --- the installer runs again: the environment file, then .env (which wins), then its gateway fallbacks
# The server's folder, with the shell of the role's task that puts the rendered file in place, as ansible runs it.
BOX="$TMP/box"; mkdir -p "$BOX/bin/lib"; cp "$ROOT/bin/lib/common.sh" "$BOX/bin/lib/"
awk '
  /^ *- name: \.env replaced by it/ { found = 1; next }
  found && /^ *ansible\.builtin\.shell: \|/ { match($0, /^ */); pad = RLENGTH + 2; body = 1; next }
  body && substr($0, 1, pad) ~ /^ +$/ { print substr($0, pad + 1); next }
  body { exit }' "$ROOT/ansible/roles/workforce/tasks/main.yml" | sed "s|/opt/workforce-deploy|$BOX|g" > "$TMP/role.sh"
grep -q '^env_keep_unwritten ' "$TMP/role.sh" || { echo "FAIL: the role's task that replaces .env isn't where this test looks"; exit 1; }
# ansible splits a shell task's text on quotes before running it, comments included (Workforce issue 548).
check "the role's shell: quotes balance, for ansible" \
  "$(( $(tr -cd "'" < "$TMP/role.sh" | wc -c) % 2 )):$(( $(tr -cd '"' < "$TMP/role.sh" | wc -c) % 2 ))" 0:0
role() { bash "$TMP/role.sh" > "$TMP/role.out" 2>&1; }
run_again() { # run_again [version] — render env.j2 from $BOX/.env, as a re-run does, and put it in place
  (
    set +u
    cd "$BOX" || exit 1
    # shellcheck disable=SC1091
    . "$ROOT/environments/test.env"
    # shellcheck disable=SC1091
    . ./.env
    RECOVERING=0 GW_CADDYFILE="${GATEWAY_CADDYFILE:-}" GW_IMAGE="${GATEWAY_IMAGE:-}" ANSIBLE_SOCK="${DOCKER_SOCK}"
    APP_VERSION="${1:-$APP_VERSION}"
    . "$TMP/wfv.sh"
    render "$BOX/.env.rendered"
  ) || { echo "FAIL: the render of a second run"; exit 1; }
  role
}
cp "$TMP/.env" "$BOX/.env"; chmod 644 "$BOX/.env"
( umask 077; : > "$BOX/.env.rendered" )   # ansible's template task makes it 0600
run_again 0.2.130; check "the role puts the new .env in place" "$?" 0
check "it prints nothing, so no value" "$(cat "$TMP/role.out")" ""
check "nothing of the render is left beside .env" "$([ -e "$BOX/.env.rendered" ] && echo left || echo gone)" gone
check ".env is the rendered file, owner-only" "$(stat -c %a "$BOX/.env")" 600
cp "$BOX/.env" "$TMP/again.env"
# The version is env.j2's: the new one, not the old .env's. Set back so the comparison below covers the rest.
check "env.j2's own setting is updated" "$(env_get APP_VERSION "$TMP/again.env")" 0.2.130
env_set APP_VERSION 0.2.129 "$TMP/again.env"

keys() { grep -oE '^(export )?[A-Z_][A-Z0-9_]*=' "$1" | sed 's/^export //' | tr -d = | grep -vxF "${ENV_RETIRED_KEYS// /$'\n'}" | sort -u | tr '\n' ' '; }
check "the same settings, none lost or added" "$(keys "$TMP/again.env")" "$(keys "$TMP/.env")"
# Read back as the tools read .env (env_get) and as bash and compose do (sourced).
sourced() { ( set +u; . "$1" >/dev/null 2>&1; printf '%s' "${!2}" ); }
for k in $(keys "$TMP/.env"); do
  check "$k kept (as the tools read it)" "$(env_get "$k" "$TMP/again.env")" "$(env_get "$k" "$TMP/.env")"
  check "$k kept (as bash reads it)" "$(sourced "$TMP/again.env" "$k")" "$(sourced "$TMP/.env" "$k")"
done
check "staff email still on" "$(sourced "$TMP/again.env" MAIL_SERVER_URL)" http://mail:8080
check "feedback still filed" "$(sourced "$TMP/again.env" FEEDBACK_GITHUB_APP_ID)" 12345
check "the app's request limit survives" "$(sourced "$TMP/again.env" WORKFORCE_MAX_BODY_BYTES)" 2MB
check "a model with spaces survives" "$(sourced "$TMP/again.env" AI_MODEL)" "fictional model 7b"
# What env.j2 doesn't write.
inbox_lines() { grep '^TEST_INBOX' "$1" | sort; }
check "the test inbox's four settings are kept byte for byte (Workforce issue 431)" "$(inbox_lines "$TMP/again.env")" "$(inbox_lines "$TMP/.env")"
check "the test inbox: all four" "$(inbox_lines "$TMP/again.env" | wc -l | tr -d ' ')" 4
check "the test inbox: its hash still reads as it was made" "$(sourced "$TMP/again.env" TEST_INBOX_HASH)" "$INBOX_HASH"
check "the off-site target's key is kept" "$(sourced "$TMP/again.env" AWS_SECRET_ACCESS_KEY)" example/aws+secret
check "a setting there twice is kept once, its last value" \
  "$(grep -c '^OPERATOR_NOTE=' "$TMP/again.env"):$(sourced "$TMP/again.env" OPERATOR_NOTE)" "1:the last one, really"
check "one written with export is kept" "$(sourced "$TMP/again.env" OPERATOR_EXPORTED)" yes
check "a retired setting is dropped" "$(grep -c '^WORKFORCE_CARE_AVAILABLE=' "$TMP/again.env")" 0
for k in $ENV_RETIRED_KEYS; do
  check "retired: $k is used nowhere" "$(grep -rlwF -- "$k" "$ROOT"/compose*.yaml "$ROOT/ansible" "$ROOT/environments" "$ROOT/bin" \
    | grep -v -e '/bin/lib/common.sh$' -e '/bin/tests/' | wc -l | tr -d ' ')" 0
done

# --- and again: nothing changes, and the role says so to ansible
cp "$BOX/.env" "$TMP/before.env"
run_again; check "a third run works" "$?" 0
check "a third run says unchanged" "$(cat "$TMP/role.out")" unchanged
check "a third run changes nothing" "$(cmp -s "$BOX/.env" "$TMP/before.env" && echo same || echo different)" same

# --- a first install stopped before there was any .env to keep from
rm -f "$BOX/.env"; printf 'A=1\n' > "$BOX/.env.rendered"
role; check "no .env yet: the render goes in" "$?:$(cat "$BOX/.env")" "0:A=1"

# --- a value over two lines would be cut short: refused by name, and .env stays as it was
printf "A=0\nOPERATOR_CERT='fictitious first line\nsecond line'\n" > "$BOX/.env"; cp "$BOX/.env" "$TMP/before.env"
printf 'A=1\n' > "$BOX/.env.rendered"
role; check "a value over two lines: the install stops" "$([ "$?" -ne 0 ] && echo stopped)" stopped
check "a value over two lines: .env is as it was" "$(cmp -s "$BOX/.env" "$TMP/before.env" && echo same || echo different)" same
check "a value over two lines: named, in words" "$(grep -c '^\.env: the value of OPERATOR_CERT runs over more than one line' "$TMP/role.out")" 1
check "a value over two lines: its value isn't printed" "$(grep -c fictitious "$TMP/role.out")" 0
check "a value over two lines: no copy of the settings is left" "$([ -e "$BOX/.env.rendered" ] && echo left || echo gone)" gone

# Second review of the controller bundle, findings 5 and 7: an old .env's SIGNIN_SMTP_STARTTLS=false with no sign-in
# route was only the old default. The installer reads it as true, and update.sh sets it to true; next to a route it
# is kept (the test appliance's mail catcher has one).
again_with() { # again_with OUT HOST STARTTLS — the installer's second run, with that sign-in route in .env
  (
    set +u
    cd "$TMP" || exit 1
    . ./again.env
    SIGNIN_SMTP_HOST="$2" SIGNIN_SMTP_STARTTLS="$3"
    RECOVERING=0 GW_CADDYFILE="${GATEWAY_CADDYFILE:-}" GW_IMAGE="${GATEWAY_IMAGE:-}" ANSIBLE_SOCK="${DOCKER_SOCK}"
    . "$TMP/wfv.sh"
    render "$1"
  ) || { echo "FAIL: the render for $2/$3"; exit 1; }
}
again_with "$TMP/old.env" "" false
check "the installer reads an old default false, with no route, as true" "$(env_get SIGNIN_SMTP_STARTTLS "$TMP/old.env")" true
again_with "$TMP/route.env" mailpit false
check "the installer keeps a route's own false (the test appliance's mail catcher)" "$(env_get SIGNIN_SMTP_STARTTLS "$TMP/route.env")" false
printf 'SMTP_HOST=smtp.relay.example\nSIGNIN_SMTP_HOST=\nSIGNIN_SMTP_STARTTLS=false\n' > "$TMP/old-default.env"
signin_starttls_old_default "$TMP/old-default.env"; check "update.sh's fix: it changed" "$?" 0
check "update.sh's fix: true now" "$(env_get SIGNIN_SMTP_STARTTLS "$TMP/old-default.env")" true
check "update.sh's fix: nothing else touched" "$(grep -c . "$TMP/old-default.env")" 3
signin_starttls_old_default "$TMP/old-default.env"; check "update.sh's fix: once only" "$?" 1
printf 'SIGNIN_SMTP_HOST=relay.example\nSIGNIN_SMTP_STARTTLS=false\n' > "$TMP/chosen.env"
signin_starttls_old_default "$TMP/chosen.env"; check "update.sh's fix: a false next to a route is kept" "$(env_get SIGNIN_SMTP_STARTTLS "$TMP/chosen.env")" false
check "update.sh runs it" "$(grep -c '^if signin_starttls_old_default .env; then' "$ROOT/bin/update.sh")" 1

echo "env rerun self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
