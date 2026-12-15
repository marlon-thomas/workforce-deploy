#!/usr/bin/env bash
# doctor.sh — one-page green/red health check (deployment-spec §B3).
# Designed to be pasted to support verbatim. Exits with the number of FAIL rows (0 = all green).
#
#   ./bin/doctor.sh           the check, for people (colour)
#   ./bin/doctor.sh --plain   the same rows without colour, one per line, tab-separated:
#                             STATUS<TAB>check<TAB>detail (STATUS = OK|WARN|FAIL|SKIP); other lines
#                             start with '#' and the last is '# done fails=N' (bin/healthwatch.sh
#                             reads this — a missing 'done' line means the check stopped early)
#   ./bin/doctor.sh --gate    the deploy gate (install/update/restore): the operational checks —
#                             backup age, disk, staff mail, notifications, alerting — report at most
#                             WARN, so an unrelated problem never fails an install or rolls back a
#                             good update. Run by hand without it to see them as FAILs.
#   ./bin/doctor.sh --smoke   skip the TLS and reachability probes (pre-provisioning smoke run)
#
# Run inside the stack (the backup container, which sets WORKFORCE_IN_STACK=1) the gateway is
# probed at its address on the private network instead of the public name, so no hairpin NAT is
# needed; whether the outside world can reach the server is for an outside monitor to say.
set -euo pipefail
cd "$(dirname "$0")/.."

SMOKE=0; PLAIN=0; GATE=0
for arg in "$@"; do
  case "$arg" in
    --smoke) SMOKE=1 ;;
    --plain) PLAIN=1 ;;
    --gate)  GATE=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "doctor.sh: ignoring unknown option '$arg' (see --help)" >&2 ;;
  esac
done
# Nothing here asks anything, so nothing here reads our input: every `docker compose exec -T` below would pass it
# on, take what a caller meant for itself, and may wait for one that never ends (Workforce issue 509).
exec </dev/null
IN_STACK=0
[ "${WORKFORCE_IN_STACK:-}" = "1" ] && IN_STACK=1

if [ "$PLAIN" -eq 1 ]; then
  GREEN=""; RED=""; YELLOW=""; DIM=""; OFF=""
else
  GREEN="\033[1;32m"; RED="\033[1;31m"; YELLOW="\033[1;33m"; DIM="\033[2m"; OFF="\033[0m"
fi
FAILS=0
row() { # row <label> <ok|warn|fail|skip> <detail>
  if [ "$PLAIN" -eq 1 ]; then
    local s
    case "$2" in ok) s=OK ;; warn) s=WARN ;; fail) s=FAIL ;; *) s=SKIP ;; esac
    printf '%s\t%s\t%s\n' "$s" "$1" "$3"
  else
    case "$2" in
      ok)   printf " ${GREEN}OK  ${OFF} %-22s %s\n" "$1" "$3" ;;
      warn) printf " ${YELLOW}WARN${OFF} %-22s %s\n" "$1" "$3" ;;
      fail) printf " ${RED}FAIL${OFF} %-22s %s\n" "$1" "$3" ;;
      *)    printf " ${DIM}SKIP${OFF} %-22s %s\n" "$1" "$3" ;;
    esac
  fi
  if [ "$2" = fail ]; then FAILS=$((FAILS+1)); fi
  return 0
}
# oprow — an operational check: a FAIL by hand and for the health watch, at most WARN under --gate.
oprow() {
  if [ "$GATE" -eq 1 ] && [ "$2" = fail ]; then row "$1" warn "$3"; else row "$1" "$2" "$3"; fi
}
say_line() { if [ "$PLAIN" -eq 1 ]; then printf '# %s\n' "$*"; else printf '%s\n' "$*"; fi; }
rule() { if [ "$PLAIN" -eq 0 ]; then echo "-------------------------------------------------------------"; fi; }
finish() {
  rule
  if [ "$PLAIN" -eq 1 ]; then
    printf '# done fails=%s\n' "$FAILS"
  elif [ "$FAILS" -eq 0 ]; then
    printf " ${GREEN}All checks passed.${OFF}\n"
  else
    printf " ${RED}%s check(s) failed — copy this whole output to support.${OFF}\n" "$FAILS"
  fi
  exit "$FAILS"
}
is_count() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

say_line "Workforce — health check ($(date '+%Y-%m-%d %H:%M'))"
say_line "(first boot: api/authentik can take several minutes — re-run if FAILs persist)"
rule

# --- configuration present?
if [ ! -f .env ]; then
  row "configuration" fail ".env missing — the installer has not run here (./bin/install.sh --env prod)"
  finish
fi
# shellcheck source=lib/env-file.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/env-file.sh"
ENV_PROBLEM="$(env_file_problem .env)"
if [ -n "$ENV_PROBLEM" ]; then
  row "configuration" fail "$ENV_PROBLEM"
  finish
fi
# shellcheck disable=SC1091
. ./.env

# Docker daemon selection (rootless-aware) lives in ONE place: bin/lib/common.sh.
# shellcheck source=lib/common.sh
. ./bin/lib/common.sh
use_docker_socket
# Who the queries below run as: under the controller the health watch's read-only role (Workforce issue 447).
health_db_client
row "configuration" ok "hostname ${APP_HOSTNAME}"

# Inside the stack: reach the gateway at its private address, presenting the public names.
CURL_PIN=()
TLS_CONNECT="${APP_HOSTNAME}"
if [ "$IN_STACK" -eq 1 ]; then
  GW_IP="$(getent hosts gateway 2>/dev/null | awk 'NR==1 {print $1}')" || GW_IP=""
  if [ -n "$GW_IP" ]; then
    CURL_PIN=(--resolve "${APP_HOSTNAME}:443:${GW_IP}" --resolve "${AUTH_HOSTNAME}:443:${GW_IP}")
    TLS_CONNECT="$GW_IP"
  fi
fi
compose_state() { # compose_state <service> — "running", "exited", … or nothing
  docker compose ps --format '{{.State}}' "$1" 2>/dev/null | head -1 || true
}

# --- rootless Docker's port driver: the default shows every client as the Docker gateway, so
#     signature certificates and the audit would hold a meaningless address (host only: the
#     backup container can't see the daemon's process). Workforce issue 462: the sign-in limits too; the
#     "client addresses" row below says whether it is so, and this row turns FAIL with it.
PORT_DRIVER=""
if [ "$IN_STACK" -eq 0 ] && command -v pgrep >/dev/null 2>&1; then
  RK="$(pgrep -af 'rootlesskit --state-dir' 2>/dev/null | head -1)" || RK=""
  case "$RK" in
    "") : ;;
    *--port-driver=slirp4netns*) PORT_DRIVER=slirp4netns ;;
    *) PORT_DRIVER=builtin ;;
  esac
fi

# --- containers
# In the backup container, one clear failure rather than every service "not running" (a wrong
# DOCKER_SOCK means nightly backups and these checks cannot run at all).
if [ "$IN_STACK" -eq 1 ] && ! docker version >/dev/null 2>&1; then
  row "docker access" fail "the backup container can't reach Docker (DOCKER_SOCK=${DOCKER_SOCK:-unset}) — nightly backups and health checks can't run; $(same_version_fix) corrects it"
  finish
fi
for svc in gateway api worker postgres object-storage clamav authentik-server; do
  state="$(compose_state "$svc")"
  if [ "$state" = "running" ]; then row "service $svc" ok "running"
  else row "service $svc" fail "not running ($state)"; fi
done
# The backup container also runs the 15-minute health watch (bin/healthwatch.sh).
state="$(compose_state backup)"
if [ "$state" = "running" ]; then
  # Running isn't enough: it drives compose through the mounted socket. (docker may still be
  # installing on a first boot, which is not a fault.)
  if [ "$IN_STACK" -eq 0 ] && ! docker compose exec -T backup sh -c 'command -v docker >/dev/null || exit 0; docker version >/dev/null' >/dev/null 2>&1; then
    oprow "service backup" fail "running but can't reach Docker (DOCKER_SOCK=${DOCKER_SOCK:-unset}) — nightly backups and alerts don't run; $(same_version_fix) corrects it"
  else
    oprow "service backup" ok "running (nightly backup + health watch)"
  fi
else oprow "service backup" fail "not running ($state) — no nightly backup and no alerts: docker compose up -d backup"; fi

# --- version identity (compare running vs configured)
# The api port is NOT published (only gateway 80/443 are) — probe via the gateway
# (TLS) and fall back to exec inside the api container.
# Under the controller, nothing runs commands in the api (its folders include the server jobs' requests).
RUNNING_META="$(curl -fsSk --max-time 5 "${CURL_PIN[@]}" "https://${APP_HOSTNAME}/api/v1/build-meta" 2>/dev/null \
  || { under_controller || docker compose exec -T api curl -fsS --max-time 5 http://localhost:8080/api/v1/build-meta 2>/dev/null; } \
  || true)"
if [ -n "$RUNNING_META" ]; then
  RV="$(echo "$RUNNING_META" | grep -o '"version":"[^"]*"' | cut -d'"' -f4)" || RV="?"
  row "running version" ok "$RV (configured: ${APP_VERSION})"
else
    DISC="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "${CURL_PIN[@]}" "https://${AUTH_HOSTNAME}/application/o/workforce/.well-known/openid-configuration" 2>/dev/null)" || DISC=000
    if [ "$DISC" = "404" ]; then
      row "running version" fail "api down — the sign-in blueprint has NOT applied (discovery 404). See authentik-worker logs"
    elif [ "$DISC" = "000" ]; then
      row "running version" fail "api down and sign-in unreachable — identity plane not converged; re-run me in 2 minutes"
    else
      row "running version" warn "api still booting (sign-in OK, discovery ${DISC}) — re-run me in a minute"
    fi
fi
# Workforce issue 422: the suite image runs by APP_DIGEST, which install.sh / update.sh wrote after checking
# the release key's signature on it. This row doesn't check the signature again (that needs the registry, and
# the doctor runs every few seconds during an update); it says what the server is pinned to. An install from
# before releases were signed runs its version by tag and must update to a signed release.
if [[ "${APP_DIGEST:-}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  row "release signature" ok "pinned to digest ${APP_DIGEST:7:12}… (checked against the release key when installed or updated)"
else
  row "release signature" warn "runs ${APP_VERSION} by its tag, unchecked: installed before releases were signed. Update to the first signed release (./bin/update.sh <release>); until then re-running the installer, ./bin/update.sh ${APP_VERSION} and recovery onto another server are refused"
fi

# --- DNS + TLS
RESOLVED="$(getent hosts "$APP_HOSTNAME" 2>/dev/null | awk 'NR==1 {print $1}')" || RESOLVED=""
if [ -n "$RESOLVED" ]; then row "DNS" ok "$APP_HOSTNAME -> $RESOLVED"; else row "DNS" fail "no resolution"; fi
if [ "$SMOKE" -eq 0 ]; then
  if command -v openssl >/dev/null 2>&1; then
    ISSUER="$(echo | timeout 8 openssl s_client -connect "${TLS_CONNECT}:443" -servername "${APP_HOSTNAME}" 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null | head -1)" || ISSUER=""
    if [ -n "$ISSUER" ]; then row "TLS" ok "certificate present"
    else row "TLS" warn "certificate not readable yet (first issuance can take a minute)"; fi
  else
    row "TLS" skip "openssl is not installed here"
  fi
  REACH="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "${CURL_PIN[@]}" "https://${APP_HOSTNAME}" 2>/dev/null)" || REACH=000
  if [ "${#CURL_PIN[@]}" -gt 0 ]; then
    case "$REACH" in
      000) row "reachability" fail "the gateway does not answer on 443 (checked from inside the stack)" ;;
      2*|3*|4*|5*) row "reachability" ok "the gateway answers (HTTP ${REACH}; checked from inside the stack)" ;;
      *) row "reachability" warn "unreadable answer (${REACH}) — re-run in a minute" ;;
    esac
  else
    case "$REACH" in
      000) row "reachability" fail "no answer on 443 — check the cloud provider's firewall (80/443) and DNS" ;;
      2*|3*|4*|5*) row "reachability" ok "https://${APP_HOSTNAME} answers (HTTP ${REACH})" ;;
      *) row "reachability" warn "unreadable answer (${REACH}) — re-run in a minute" ;;
    esac
  fi
fi

# --- database + migrations
DB_OK=$(docker compose exec -T postgres pg_isready -U "${DB_USER}" -d "${DB_NAME}" >/dev/null 2>&1 && echo yes || echo no)
if [ "$DB_OK" = yes ]; then row "database" ok "accepting connections"; else row "database" fail "not accepting"; fi
# role_refused <stderr> — psql said the health watch's role isn't there, or may not read (Workforce issue 447).
role_refused() { printf '%s' "$1" | grep -Eq 'role "[^"]*" does not exist|permission denied|password authentication failed|no pg_hba.conf entry'; }
DB_SKIP_WHY="database not answering"
PSQL_ERR="$(mktemp)"
FW=$(docker compose exec -T ${PSQL_ENV[@]+"${PSQL_ENV[@]}"} postgres psql -U "${PSQL_DB_USER}" -d "${DB_NAME}" -tAc \
  "select coalesce((select version from flyway_schema_history where success and version is not null order by installed_rank desc limit 1),'none')" 2>"$PSQL_ERR" || echo "?")
if [ "$DB_OK" = yes ] && under_controller && role_refused "$(head -c 2000 "$PSQL_ERR")"; then
  # One clear row, not a misleading FAIL for each check that reads the database.
  row "database access" fail "the health watch's database role (${HEALTH_DB_ROLE}) is missing or lacks access: check the health-db-init service"
  DB_OK=no; DB_SKIP_WHY="not checked: the health watch's database role is missing or lacks access"
  row "schema migrations" skip "$DB_SKIP_WHY"
else
  case "$FW" in
    none|\?|"") row "schema migrations" fail "no successful migration history" ;;
    *)          row "schema migrations" ok "at version $FW" ;;
  esac
fi

# The sign-in database, the same way: what authentik holds as the admin's address (the recovery email below), and
# whether the health watch's role may read it there.
AK_ROLE_BAD=0
AK_NOW="$(docker compose exec -T ${PSQL_ENV[@]+"${PSQL_ENV[@]}"} authentik-postgres psql -U "${PSQL_AK_USER}" -d "${AK_DB_NAME:-authentik}" -tAc \
  "select lower(email) from authentik_core_user where username = 'admin'" 2>"$PSQL_ERR" | tr -d '[:space:]' || true)"
if under_controller && role_refused "$(head -c 2000 "$PSQL_ERR")"; then
  AK_ROLE_BAD=1; AK_NOW=""
  row "sign-in database access" fail "the health watch's database role (${HEALTH_DB_ROLE}) is missing or lacks access on the sign-in database: check the ak-health-db-init service"
fi
rm -f "$PSQL_ERR"

# db_value <sql> — one READ-ONLY query on the application database; prints the value.
# Non-zero when the database or the query fails (callers degrade to WARN/SKIP). Each psql command here, word for
# word, is also in the controller's EXEC_RULES (controller/src/proxy/policy.mjs): change both together.
db_value() {
  docker compose exec -T -e "PGOPTIONS=-c default_transaction_read_only=on" ${PSQL_ENV[@]+"${PSQL_ENV[@]}"} postgres \
    psql -X -q -v ON_ERROR_STOP=1 -U "${PSQL_DB_USER}" -d "${DB_NAME}" -tAc "$1" 2>/dev/null
}
db_has_table() { [ "$(db_value "select to_regclass('$1') is not null" || true)" = t ]; }

# --- storage: the health check compose.yaml has for it. (`mc ready` was asked first, but its setting for "local" has no
# keys there, so a healthy store got a warning at every run: Workforce issue 69.)
if docker compose exec -T object-storage curl -fsS http://localhost:9000/minio/health/live >/dev/null 2>&1; then
  row "object storage" ok "health endpoint live"
else
  row "object storage" fail "unreachable"
fi

# --- the application can read its secrets (it runs unprivileged; a 0600 file silently switches a
#     feature off: staff email, invitations, the assistant, push). Names only, never contents.
if under_controller; then
  # The controller writes each service's secrets with the modes it reads them by (Workforce ADR-0032), and
  # nothing may run commands in the api, whose folders include the server jobs' requests.
  row "app secrets" skip "given to the application by the controller"
elif UNREADABLE=$(docker compose exec -T -u 999 api sh -c 'for f in /run/secrets/*; do [ -r "$f" ] || printf "%s " "$(basename "$f")"; done' 2>/dev/null); then
  if [ -z "$UNREADABLE" ]; then
    row "app secrets" ok "all readable by the application"
  else
    row "app secrets" fail "unreadable: ${UNREADABLE}(run ./bin/update.sh, which fixes the permissions)"
  fi
else
  row "app secrets" warn "not checked — the api container is not answering"
fi

# --- AI services listed for testing only (ADR-0021 §6): offered only on the test appliance.
if [ "${AI_TEST_SERVICES:-false}" = "true" ]; then
  if [ "${ENV_NAME:-prod}" = "test" ]; then
    row "AI test services" warn "offered (test appliance): fictitious people only"
  else
    row "AI test services" fail "AI_TEST_SERVICES=true on '${ENV_NAME:-prod}': set it to false in .env — never in production"
  fi
fi

# --- the emergency administrator's recovery email (Workforce ADR-0026): outside this server, or a
#     locked-out administrator cannot read the reset email (mail here needs the lost sign-in).
#     Warns only; never fails. Staff domains come from a read-only query, skipped if unavailable.
RECOVERY="$(printf '%s' "${ADMIN_RECOVERY_EMAIL:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
if [ -z "$RECOVERY" ]; then
  row "admin recovery email" warn "ADMIN_RECOVERY_EMAIL is empty: set an address outside this server in .env, then ./bin/update.sh"
else
  R_DOMAIN="${RECOVERY##*@}"
  # This server's names and their parent domains (only names with a dot: never a bare TLD).
  HOSTED="$(printf '%s\n' "${APP_HOSTNAME:-}" "${AUTH_HOSTNAME:-}" "${WEBMAIL_HOSTNAME:-}" \
    "${APP_HOSTNAME#*.}" "${AUTH_HOSTNAME#*.}" | tr '[:upper:]' '[:lower:]' | grep '\.' | sort -u || true)"
  STAFF_DOMAINS=""
  [ "$DB_OK" = yes ] && STAFF_DOMAINS="$(docker compose exec -T ${PSQL_ENV[@]+"${PSQL_ENV[@]}"} postgres psql -U "${PSQL_DB_USER}" -d "${DB_NAME}" -tAc \
    "select staff_domain from mail_setting where staff_domain is not null" 2>/dev/null || true)"
  ON_HERE=""
  for d in $HOSTED $STAFF_DOMAINS; do
    case "$R_DOMAIN" in "$d"|*."$d") ON_HERE="$d"; break ;; esac
  done
  # What authentik holds now (applied by the identity converge in ./bin/update.sh): AK_NOW, read above.
  MASKED="${RECOVERY:0:1}•••@${R_DOMAIN}"
  if [ -n "$ON_HERE" ]; then
    row "admin recovery email" warn "${MASKED} is on ${ON_HERE}, which this server may host: use an address outside this server"
  elif [ -n "$AK_NOW" ] && [ "$AK_NOW" != "$RECOVERY" ]; then
    row "admin recovery email" warn "${MASKED} is set in .env but not applied yet: run ./bin/update.sh"
  else
    row "admin recovery email" ok "${MASKED} (outside this server)"
  fi
fi

# --- antivirus
CV=$(docker compose exec -T clamav sh -c "nc -z localhost 3310" >/dev/null 2>&1 && echo ok || echo no)
if [ "$CV" = ok ]; then row "antivirus" ok "ClamAV listening"
else row "antivirus" warn "not answering (it can take minutes on first ever start)"; fi

# --- the app's own view of the services it calls (from inside the api/worker containers, which
#     have bash, curl and openssl). A service can be up yet unreachable from the app (network, name).
# in_app <service> <script> [args…] — runs a bash snippet in that container; non-zero if it fails.
in_app() { local svc="$1"; shift; docker compose exec -T "$svc" bash -c "$@" >/dev/null 2>&1; }
TCP='exec 3<>"/dev/tcp/$1/$2"'
# Under the controller, from the worker alone: it is the api's image on the same networks, and nothing may
# run commands in the api itself (its folders include the server jobs' requests).
APP_SVCS="api worker"; FROM_APP=api
if under_controller; then APP_SVCS=worker; FROM_APP=worker; fi
AV_BAD=""
for svc in $APP_SVCS; do
  in_app "$svc" "timeout 5 bash -c '$TCP' _ clamav 3310" || AV_BAD="${AV_BAD:+${AV_BAD}, }${svc}"
done
if [ -z "$AV_BAD" ]; then row "antivirus from app" ok "$(echo "$APP_SVCS" | sed 's/ / and /') reach ClamAV"
else oprow "antivirus from app" fail "${AV_BAD} can't reach clamav:3310 — uploads stay unscanned and unreadable"; fi

if in_app "$FROM_APP" 'curl -fsS --max-time 5 http://gotenberg:3000/health'; then
  row "PDF service" ok "the ${FROM_APP} reaches Gotenberg"
else
  oprow "PDF service" fail "the ${FROM_APP} can't reach gotenberg:3000 — PDF reports and exports fail"
fi

# --- outgoing email (the app's notifications: invitations, password resets, reminders)
if [ -z "${SMTP_HOST:-}" ]; then
  if [ "${ENV_NAME:-prod}" = test ]; then
    row "outgoing email" warn "SMTP_HOST not set — emails stay queued, nothing is sent"
  else
    oprow "outgoing email" fail "SMTP_HOST not set — invitations, password resets and reminders are never sent (set SMTP_* in .env; RUNBOOK question 5)"
  fi
else
  SMTP_TO="${SMTP_HOST}:${SMTP_PORT:-587}"
  if under_controller; then
    # Only the api reaches the relay, and nothing may run commands in it under the controller.
    row "outgoing email" skip "relay ${SMTP_TO}: send a test email from the app (Setup, Email) to check it"
  elif ! in_app api "timeout 6 bash -c '$TCP' _ \"\$1\" \"\$2\"" _ "${SMTP_HOST}" "${SMTP_PORT:-587}"; then
    oprow "outgoing email" fail "the api can't reach the relay ${SMTP_TO} — emails stay queued"
  elif [ "${SMTP_STARTTLS:-false}" = true ] && ! in_app api 'timeout 12 openssl s_client -starttls smtp -connect "$1:$2" -servername "$1" -brief </dev/null' _ "${SMTP_HOST}" "${SMTP_PORT:-587}"; then
    oprow "outgoing email" fail "the relay ${SMTP_TO} answers but STARTTLS fails — check SMTP_PORT (587) and SMTP_STARTTLS"
  else
    row "outgoing email" ok "relay ${SMTP_TO} reachable from the api$([ "${SMTP_STARTTLS:-false}" = true ] && echo ' (STARTTLS ok)')"
  fi
fi
# --- sign-in code emails the sign-in server couldn't send in the last day (Workforce issue 290). authentik keeps a
# failed send only as a failed send_mail task; counted inside it, no addresses read. One it gave up on after its retries
# ends as "rejected", not "error" (Workforce issue 650), so both are counted. The controller's health job runs this
# query word for word (controller/src/proxy/policy.mjs, AK_CODE_MAIL): change both together. Shown in Setup -> Server health
# through the health watch, and with the latest error in Setup -> Email delivery.
# Issue 290: also unusually many in the last hour. Since issue 347 the sign-in server itself sends a person at most one
# code a minute and 6 in 15 minutes (the blueprint's workforce-code-email-limit); this still catches many people's
# codes asked for at once, or the limit not working: more than 30 in an hour, and four times the last week's hourly
# average, is a warning.
if docker compose ps --status running -q authentik-server 2>/dev/null | grep -q .; then
  # shellcheck disable=SC2016
  CODE_ROW="$(docker compose exec -T authentik-server ak shell -c 'from datetime import timedelta
from django.utils.timezone import now
from authentik.tasks.models import Task
mail = Task.objects.filter(actor_name__endswith="send_mail")
print("CODEFAIL", mail.filter(aggregated_status__in=("error", "rejected"), mtime__gte=now() - timedelta(days=1)).count(),
      mail.filter(mtime__gte=now() - timedelta(hours=1)).count(), mail.filter(mtime__gte=now() - timedelta(days=7)).count())' 2>/dev/null | sed -n 's/^CODEFAIL //p' | tail -1)" || CODE_ROW=""
  CODE_FAILS=""; CODE_HOUR=""; CODE_WEEK=""
  read -r CODE_FAILS CODE_HOUR CODE_WEEK <<< "$CODE_ROW" || true
  case "$CODE_FAILS" in
    0) if is_count "$CODE_HOUR" && is_count "$CODE_WEEK" && [ "$CODE_HOUR" -gt 30 ] \
          && [ "$CODE_HOUR" -ge $(( (CODE_WEEK * 4 + 167) / 168 )) ]; then
         row "sign-in code emails" warn "${CODE_HOUR} sign-in emails in the last hour, far more than usual — someone may be asking for codes with a person's password"
       else
         row "sign-in code emails" ok "every sign-in code email in the last day went"
       fi ;;
    ''|*[!0-9]*) row "sign-in code emails" skip "couldn't ask the sign-in server" ;;
    *) oprow "sign-in code emails" fail "${CODE_FAILS} sign-in code email(s) couldn't be sent in the last day — people can't sign in without them (check SIGNIN_SMTP_* / SMTP_*)" ;;
  esac
fi

# --- client addresses (Workforce issue 462; contract 2.3): wrong passwords pause one account on one connection, so
# the sign-in server must see each person's own address, and no forwarded header may choose it. Three parts, the row
# is the worst; Workforce shows it as a required setup check (anything but OK is "not ready", WARN included).
#   (a) the probe: through the gateway, with forged headers (bin/lib/client-address.sh). On the host layout doctor.sh
#       runs it when its record is missing or a day old (install.sh and update.sh run it after every start); under
#       the controller the controller runs it after each apply. Older than 8 days counts as not checked.
#   (b) where sign-ins really came from in the last 7 days, as the sign-in server recorded them (connection keys,
#       counted inside it, no names): never this server's own networks or a named proxy; not most sign-ins of 3+
#       people over 2+ days through one or two addresses the operator hasn't confirmed (CLIENT_ADDRESSES_CONFIRMED:
#       a load balancer, an HA pair or a CDN nobody named looks just like that; WARN for one public address, FAIL
#       otherwise); and not most of them forwarded by a peer nobody named (the gateway's X-Workforce-Forwarded mark).
#   (c) the gateway files themselves: bin/ci-validate.sh.
# shellcheck source=lib/client-address.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/client-address.sh"
CA_STATE=ok; CA_DETAIL=""; CA_CONFIRMED_NOTE=""
if ! under_controller; then
  CA_RC=0; client_address_read || CA_RC=$?
  if [ "$CA_RC" -ne 0 ] || [ "$(( $(date +%s) - ${CA_AT:-0} ))" -gt 86400 ]; then
    client_address_probe >/dev/null 2>&1 || true
  fi
fi
CA_RC=0; client_address_read || CA_RC=$?
if [ "$CA_RC" -eq 1 ]; then
  ca_worse fail "not checked yet: the sign-in server's address check hasn't run (it runs after each install and update)"
elif [ "$CA_RC" -ne 0 ]; then
  ca_worse fail "the address check's record (${CLIENT_ADDRESS_FILE}) can't be read: run ./bin/update.sh, or the controller's update, again"
elif [ "$(( $(date +%s) - CA_AT ))" -gt $(( 8 * 86400 )) ]; then
  ca_worse fail "not checked since $(date -u -d "@$CA_AT" +%Y-%m-%d 2>/dev/null || echo "over a week")"
elif [ "$CA_OK" != true ]; then
  ca_worse fail "${CA_WHY:-the sign-in server doesn't see the probe's own address}. See RUNBOOK §7a."
fi
# This server's own set: its Docker networks (under the controller as the controller read them from Docker, in the
# probe's record: null there is a failure; on the host read here), the rootless network, loopback, link-local, and
# any proxy named in GATEWAY_TRUSTED_PROXIES.
OWN_SET=(10.0.2.0/24 127.0.0.0/8)
if under_controller; then
  if [ "$CA_RC" -eq 0 ] && [ "$CA_NETWORKS_KNOWN" = yes ] && [ -n "$CA_NETWORKS" ]; then
    while read -r n; do [ -z "$n" ] || OWN_SET+=("$n"); done <<< "$CA_NETWORKS"
  elif [ "$CA_RC" -eq 0 ]; then
    ca_worse fail "the server's own networks couldn't be read (the controller's address check found none), so sign-ins from them can't be told apart. See RUNBOOK §7a."
  fi
else
  while read -r n; do [ -z "$n" ] || OWN_SET+=("$n"); done < <(stack_networks || true)
fi
GTP_LIST="${GATEWAY_TRUSTED_PROXIES:-}"; for n in ${GTP_LIST//,/ }; do OWN_SET+=("$n"); done
CA_ASKED=0; SIGNIN_ALERTS=""
if docker compose ps --status running -q authentik-server 2>/dev/null | grep -q .; then
  CA_OUT="$(docker compose exec -T authentik-server ak shell -c "$CLIENT_ADDRESS_AK" 2>/dev/null | grep -E '^WF(CONN|SIGNINS|INSUM|FWD|ALERTS|CRED) ' | head -n 2000)" || CA_OUT=""
  if printf '%s\n' "$CA_OUT" | grep -q '^WFSIGNINS '; then
    CA_ASKED=1
    client_address_signins "$CA_OUT"
    if [ "${CA_PEOPLE:-0}" = 0 ]; then
      ca_worse skip "Not checked yet: sign in to Workforce from your own computer, then look again."
    fi
  fi
fi
[ "$CA_ASKED" -eq 1 ] || ca_worse skip "couldn't ask the sign-in server where sign-ins came from"
case "$CA_STATE" in
  ok) row "client addresses" ok "each person's own address reaches the sign-in server (forged headers ignored; checked $(date -u -d "@$CA_AT" '+%Y-%m-%d %H:%M' 2>/dev/null) UTC)${CA_CONFIRMED_NOTE:+; ${CA_CONFIRMED_NOTE}}" ;;
  fail) oprow "client addresses" fail "$CA_DETAIL" ;;
  *) row "client addresses" "$CA_STATE" "$CA_DETAIL" ;;
esac
# --- gateway limits (Workforce issue 519; RUNBOOK §7a, "Flood limits at the gateway"). Every Caddyfile always limits how
# long a request may take and how large it may be. The per-address rate limits are on only while the row above is OK
# and the gateway has the plugin: bin/gateway-limits.sh switches them (GATEWAY_PER_ADDRESS_LIMITS in .env), after every
# install and update. On while that row isn't OK, they may throttle everyone together: FAIL.
# shellcheck source=lib/gateway-limits.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/gateway-limits.sh"
GL_PROBLEM="$(gateway_limits_problem)"
GL_ON="${GATEWAY_PER_ADDRESS_LIMITS:-off}"
if [ -n "$GL_PROBLEM" ]; then
  oprow "gateway limits" fail "${GL_PROBLEM}: the gateway would refuse its configuration when it next starts (RUNBOOK §7a)"
elif [ "$GL_ON" = on ] && [ "$CA_STATE" != ok ]; then
  oprow "gateway limits" fail "per-address limits are on, but the client addresses check isn't OK: they may throttle everyone together. ./bin/gateway-limits.sh switches them off (RUNBOOK §7a)"
elif [ "$GL_ON" = on ]; then
  row "gateway limits" ok "per-address limits on ($(gateway_limits_words)); time and size limits on"
elif [ "${GATEWAY_RATE_LIMITS:-auto}" = off ]; then
  row "gateway limits" warn "per-address limits switched off in .env (GATEWAY_RATE_LIMITS=off); time and size limits on"
elif under_controller; then
  row "gateway limits" skip "per-address limits off: the appliance controller doesn't switch them yet; time and size limits on"
elif [ "$CA_STATE" = ok ]; then
  GL_MODS="$(docker compose exec -T gateway caddy list-modules 2>/dev/null || true)"
  if [ "$(printf '%s\n' "$GL_MODS" | grep -cx 'http.handlers.rate_limit' || true)" -gt 0 ]; then
    row "gateway limits" warn "per-address limits off, though each person's own address reaches the gateway: ./bin/gateway-limits.sh switches them on; time and size limits on"
  else
    row "gateway limits" skip "per-address limits off until the gateway image has the rate-limit plugin (an update to a bundle that pins Workforce's own gateway with it brings it); time and size limits on"
  fi
else
  row "gateway limits" skip "per-address limits off until the client addresses row is OK (they would throttle everyone together); time and size limits on"
fi
case "$PORT_DRIVER" in
  slirp4netns) row "port driver" ok "rootless Docker keeps clients' addresses (slirp4netns)" ;;
  builtin)
    if [ "$CA_STATE" = fail ]; then
      oprow "port driver" fail "rootless Docker's default port driver shows every client as the Docker gateway: see RUNBOOK §7a"
    else
      row "port driver" warn "rootless Docker's default port driver hides client addresses, so certificates and the audit record the Docker gateway — see RUNBOOK §7a"
    fi ;;
esac
# Spread wrong passwords the sign-in server noticed in the last day (contract 3.6, R.3): counts only, installation-wide;
# Workforce shows each organisation its own on Today. Never a lock. A workplace connection held, or an IPv6 network
# tightened, means many staff may be affected: the health email carries this row to the installation's contact.
if [ -n "$SIGNIN_ALERTS" ]; then
  read -r _ AL_CONN AL_ACCOUNT AL_THROTTLED AL_WORKPLACE AL_NETWORK <<< "$SIGNIN_ALERTS"
  AL_WORKPLACE="${AL_WORKPLACE:-0}"; AL_NETWORK="${AL_NETWORK:-0}"
  if is_count "$AL_CONN" && is_count "$AL_ACCOUNT" && is_count "$AL_THROTTLED" && is_count "$AL_WORKPLACE" && is_count "$AL_NETWORK"; then
    if [ $((AL_CONN + AL_ACCOUNT + AL_THROTTLED + AL_WORKPLACE + AL_NETWORK)) -eq 0 ]; then
      row "sign-in attacks" ok "no spread of wrong passwords in the last day"
    else
      AL_MORE=""
      [ "$AL_WORKPLACE" -eq 0 ] || AL_MORE="${AL_MORE}, ${AL_WORKPLACE} workplace connection(s) held back (their staff may have had to wait 15 minutes or use another connection)"
      [ "$AL_NETWORK" -eq 0 ] || AL_MORE="${AL_MORE}, ${AL_NETWORK} IPv6 network(s) tightened (connections nobody signs in from were held there)"
      row "sign-in attacks" warn "in the last day: ${AL_CONN} connection(s) trying many accounts, ${AL_ACCOUNT} account(s) tried from many places, ${AL_THROTTLED} connection(s) held back${AL_MORE}. Nobody is locked out of their account by it; Workforce shows each organisation its own on Today"
    fi
  fi
fi
# Workforce's own account at the sign-in server (issue 462 review of 15 November 2026, finding 5): its token may change
# accounts, its own groups included, so a role an operator adds later could give it every event (sign-in codes and
# reset links among them). invite-service-account.py refuses that on every update; this row looks on every run.
SIGNIN_CRED="$(printf '%s\n' "${CA_OUT:-}" | sed -n 's/^WFCRED //p' | tail -n 1)"
case "$SIGNIN_CRED" in
  "") ;;
  ok) row "sign-in server account" ok "Workforce's account there reads no events and is in no other group" ;;
  missing) row "sign-in server account" warn "Workforce's account at the sign-in server isn't there yet: run ./bin/update.sh <running version>" ;;
  *) oprow "sign-in server account" fail "Workforce's account at the sign-in server has more than it needs (${SIGNIN_CRED//[^a-z_,]/}): it could read sign-in codes and reset links. Take it out of that group or role in authentik, then run ./bin/update.sh <running version> (RUNBOOK §7a)" ;;
esac
# The sign-in limits' settings (Workforce issue 462, contract R.3 and R.4): a value the sign-in server can't use is
# replaced there by its default (50, 300, or the entry ignored), so say which.
SIL_PROBLEM="$(sign_in_limits_problem)"
if [ -n "$SIL_PROBLEM" ]; then
  row "sign-in limits" warn "${SIL_PROBLEM}; the sign-in server uses its default instead (RUNBOOK §7a)"
else
  read -r SIL_SRC SIL_NET SIL_WIDE <<< "$(confirmed_limit_counts)"
  SIL_CONF=""
  [ $((SIL_SRC + SIL_NET + SIL_WIDE)) -eq 0 ] || SIL_CONF="; CLIENT_ADDRESSES_CONFIRMED: ${SIL_SRC} entr(ies) make workplace connections, ${SIL_NET} workplace networks, ${SIL_WIDE} too wide to raise a limit (the readiness check only)"
  row "sign-in limits" ok "workplace connections ${SIGN_IN_WORKPLACE_SOURCE_LIMIT:-50}, workplace networks ${SIGN_IN_WORKPLACE_NETWORK_LIMIT:-300} wrong passwords in 15 minutes (ordinary: 10 and 30)${SIL_CONF}"
fi

# --- test-only things on a real install (owner, 8 November 2026): the test inbox and mailpit
# shellcheck source=lib/prod-guards.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/prod-guards.sh"
if [ "${ENV_NAME:-prod}" != test ]; then
  mailpit_up=no
  if docker compose ps --status running -q mailpit 2>/dev/null | grep -q .; then mailpit_up=yes; fi
  # The gateway config this install really uses (GATEWAY_CADDYFILE), not only the ones in the repo (finding 35).
  guard="$(prod_guard_caddyfile "${GATEWAY_CADDYFILE:-./gateway/Caddyfile}")" || true
  if [ -z "$guard" ] && guard="$(prod_guard_runtime "${ENV_NAME:-prod}" "${TEST_INBOX:-}" "${TEST_INBOX_HOSTNAME:-}" "${COMPOSE_PROFILES:-}" "$mailpit_up")"; then
    row "test-only parts" ok "no test inbox or mailpit"
  else
    # A real FAIL even under --gate (review finding 22): the install and update gates stop on it.
    row "test-only parts" fail "$(printf '%s' "$guard" | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
  fi
fi

# --- sign-in codes and server alerts (Workforce ADR-0039): their own route, apart from staff mail's relay
if [ -n "${SIGNIN_SMTP_HOST:-}" ]; then
  case "$SIGNIN_SMTP_HOST" in
    mail|stalwart|"${MAIL_HOSTNAME:-mail.localhost}")
      row "sign-in email" fail "SIGNIN_SMTP_HOST is this server's own mail server: sign-in codes would depend on staff mail (use a relay account of its own)" ;;
    *)
      # Review of the controller bundle (finding 2): unencrypted, the codes and the relay's password cross the
      # network in the clear. Only the test appliance's local catcher (mailpit) is let off.
      if [ "${SIGNIN_SMTP_PORT:-587}" != 465 ] && [ "${SIGNIN_SMTP_STARTTLS:-true}" != true ] && [ "$SIGNIN_SMTP_HOST" != mailpit ]; then
        oprow "sign-in email" fail "SIGNIN_SMTP_STARTTLS=${SIGNIN_SMTP_STARTTLS}: sign-in codes and the relay's password would be sent unencrypted (set it to true, or use port 465)"
      else
        row "sign-in email" ok "codes and alerts go by their own route (${SIGNIN_SMTP_HOST}:${SIGNIN_SMTP_PORT:-587})"
      fi ;;
  esac
elif [ -n "${SMTP_HOST:-}" ]; then
  row "sign-in email" warn "sign-in codes and alerts share the outgoing relay with notifications and staff mail: set SIGNIN_SMTP_* in .env to keep them apart"
else
  oprow "sign-in email" fail "no outgoing mail: nobody can get a sign-in code (set SIGNIN_SMTP_* or SMTP_* in .env)"
fi
if [ -z "${NOTIFICATION_BASE_URL:-}" ]; then
  row "email links" warn "NOTIFICATION_BASE_URL not set — links in emails won't open Workforce"
fi

# --- secret files that must not be empty (names and sizes only — never contents). Some are empty
#     by design until a feature is used: ai_api_key, mail_relay_password, feedback_github_key.
EMPTY=""
need_secret() { [ -s "secrets/$1" ] || EMPTY="${EMPTY:+${EMPTY}, }$1"; }
for s in db_password minio_access minio_secret ak_db_password ak_secret oidc_client_id \
         oidc_client_secret oidc_jwks_uri ai_credential_key health_db_password; do need_secret "$s"; done
case ",${COMPOSE_PROFILES:-}," in
  *,staffmail,*) for s in mail_admin_password mail_db_password mail_lookup_key webmail_oidc_secret webmail_des_key; do need_secret "$s"; done ;;
esac
[ -z "${MAIL_RELAY_USER:-}" ] || need_secret mail_relay_password
[ -z "${FEEDBACK_GITHUB_APP_ID:-}" ] || need_secret feedback_github_key
if [ ! -d secrets ]; then
  row "secret files" warn "no secrets/ folder here"
elif [ -z "$EMPTY" ]; then
  row "secret files" ok "none missing or empty"
else
  row "secret files" fail "missing or empty: ${EMPTY} — see RUNBOOK (secrets)"
fi

# --- sign-in server
# Probe authentik readiness via the gateway auth vhost (stable path from the host),
# falling back to exec python inside the container.
AH=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 6 "${CURL_PIN[@]}" "https://${AUTH_HOSTNAME}/-/health/ready/" 2>/dev/null) || AH=000
case "$AH" in
  2*|3*) AH=ok ;;
  *) AH=$(docker compose exec -T authentik-server python -c 'import urllib.request; urllib.request.urlopen("http://localhost:9000/-/health/ready/", timeout=3)' >/dev/null 2>&1 && echo ok || echo no) ;;
esac
if [ "$AH" = ok ]; then row "sign-in server" ok "healthy"; else row "sign-in server" fail "not healthy"; fi

# --- a recovery nobody finished. Only ever a warning: the server may be working perfectly well.
if [ -f "$RECOVERY_MARK" ]; then
  if [ "$(env_get stage "$RECOVERY_MARK")" = restored ]; then
    row "recovery" warn "the data is back, but the recovery wasn't finished: as root, run ./bin/recover.sh again, with the same copy (it only re-checks), or remove $RECOVERY_MARK"
  else
    row "recovery" warn "a recovery is under way and the data isn't back yet, so backups are paused: as root, run ./bin/recover.sh again, with the same copy, to carry on"
  fi
fi

# --- does the app trust the key authentik signs with? Everything else stays green when it doesn't,
#     and nobody can sign in. Yes or no only, never the keys.
if ! command -v openssl >/dev/null 2>&1; then
  row "sign-in key" skip "openssl is not installed here"
elif [ "$AK_ROLE_BAD" = 1 ]; then
  row "sign-in key" skip "not checked: the health watch's database role is missing or lacks access on the sign-in database"
else
  AK_PUB="$(oidc_signing_pub)" || AK_PUB=""
  case "$AK_PUB" in
    *"BEGIN PUBLIC KEY"*)
      if [ ! -s secrets/oidc_signing_pub.pem ]; then
        row "sign-in key" fail "the application has no copy of the sign-in key, so nobody can sign in: run ./bin/refresh-signing-key.sh"
      elif [ "$AK_PUB" = "$(cat secrets/oidc_signing_pub.pem)" ]; then
        row "sign-in key" ok "the application trusts the key the sign-in server uses"
      else
        row "sign-in key" fail "the sign-in server uses a different key from the one the application trusts, so nobody can sign in: run ./bin/refresh-signing-key.sh"
      fi ;;
    *) row "sign-in key" warn "not checked — couldn't read the key from the sign-in database" ;;
  esac
fi

# --- staff email (only when switched on: COMPOSE_PROFILES has staffmail — bin/staff-mail.sh)
case ",${COMPOSE_PROFILES:-}," in
  *,staffmail,*)
    MS="$(docker compose ps --format '{{.State}}/{{.Health}}' mail 2>/dev/null | head -1)" || MS=""
    case "$MS" in
      running/unhealthy) oprow "mail server" fail "running but unhealthy — docker compose logs mail" ;;
      running/*)         oprow "mail server" ok "running" ;;
      *)                 oprow "mail server" fail "not running (${MS%/*}) — ./bin/staff-mail.sh status" ;;
    esac
    WS="$(docker compose ps --format '{{.State}}/{{.Health}}' webmail 2>/dev/null | head -1)" || WS=""
    case "$WS" in
      running/unhealthy) oprow "webmail" fail "running but unhealthy — docker compose logs webmail" ;;
      running/*)         oprow "webmail" ok "running" ;;
      *)                 oprow "webmail" fail "not running (${WS%/*}) — ./bin/staff-mail.sh status" ;;
    esac ;;
esac
# Sync between Workforce and the mail server (app DB, read-only). An organisation-level sync error
# or every mailbox failing means the mail server is unreachable; single mailbox errors are a WARN.
if [ "$DB_OK" != yes ]; then
  row "mail sync" skip "$DB_SKIP_WHY"
elif ! db_has_table mail_mailbox; then
  row "mail sync" skip "staff email is not in this version"
else
  MR="$(db_value "select (select count(*) from mail_setting where enabled)
                  || '|' || (select count(*) from mail_setting where enabled and last_sync_error is not null)
                  || '|' || (select count(*) from mail_mailbox where sync_error is not null)
                  || '|' || (select count(*) from mail_mailbox where kind = 'BUILT_IN' and suspended_at is null)
                  || '|' || (select count(*) from mail_mailbox where kind = 'BUILT_IN' and suspended_at is null and sync_error is not null)")" || MR=""
  IFS='|' read -r M_ORGS M_ORG_ERR M_BOX_ERR M_ACTIVE M_ACTIVE_ERR <<< "$MR" || true
  if ! is_count "${M_ORGS:-}" || ! is_count "${M_ORG_ERR:-}" || ! is_count "${M_BOX_ERR:-}" \
     || ! is_count "${M_ACTIVE:-}" || ! is_count "${M_ACTIVE_ERR:-}"; then
    row "mail sync" warn "could not read the mail sync state from the database"
  elif [ "$M_ORG_ERR" -gt 0 ]; then
    oprow "mail sync" fail "failing for ${M_ORG_ERR} organisation(s) — Setup → Email shows the error; is the mail server up?"
  elif [ "$M_ACTIVE" -gt 0 ] && [ "$M_ACTIVE_ERR" -eq "$M_ACTIVE" ]; then
    oprow "mail sync" fail "all ${M_ACTIVE} mailbox(es) fail to sync — is the mail server up?"
  elif [ "$M_BOX_ERR" -gt 0 ]; then
    row "mail sync" warn "${M_BOX_ERR} mailbox(es) with a sync error — Setup → Email"
  elif [ "$M_ORGS" -eq 0 ] && [ "$M_ACTIVE" -eq 0 ]; then
    row "mail sync" skip "staff email not in use"
  else
    row "mail sync" ok "no sync errors (${M_ACTIVE} mailbox(es))"
  fi
fi

# --- staff email sending (Workforce issue 290): a mailbox that reached its outside-sending limit, or sent far more than
# usual, in the last day (each is a line on Today for whoever manages email), and whether the mail server's reports are
# reaching Workforce at all (without them neither can be noticed). App DB, read-only; counts only, no addresses.
if [ "$DB_OK" != yes ]; then
  row "mail volume" skip "$DB_SKIP_WHY"
elif ! db_has_table mail_send_alert; then
  row "mail volume" skip "not in this version"
else
  VR="$(db_value "select (select count(*) from mail_setting where enabled)
                  || '|' || (select count(distinct address) from mail_send_alert where kind = 'LIMIT_REACHED' and first_at > now() - interval '24 hours')
                  || '|' || (select count(distinct address) from mail_send_alert where kind = 'UNUSUAL' and first_at > now() - interval '24 hours')
                  || '|' || coalesce((select floor(extract(epoch from now() - last_at) / 3600)::int from mail_event_feed where id = 1), -1)")" || VR=""
  IFS='|' read -r V_ORGS V_LIMIT V_UNUSUAL V_HOURS <<< "$VR" || true
  if ! is_count "${V_ORGS:-}" || ! is_count "${V_LIMIT:-}" || ! is_count "${V_UNUSUAL:-}" || [ -z "${V_HOURS:-}" ]; then
    row "mail volume" warn "could not read staff email sending from the database"
  elif [ "$V_ORGS" -eq 0 ]; then
    row "mail volume" skip "staff email not in use"
  elif [ "$V_LIMIT" -gt 0 ] || [ "$V_UNUSUAL" -gt 0 ]; then
    row "mail volume" warn "in the last day ${V_LIMIT} mailbox(es) reached the sending limit and ${V_UNUSUAL} sent far more than usual — Today says whose; their passwords may be known to someone else"
  elif [ "$V_HOURS" = -1 ]; then
    row "mail volume" skip "no reports from the mail server yet (they start with the first email sent or received)"
  elif [ "$V_HOURS" -ge 48 ]; then
    row "mail volume" warn "no reports from the mail server for ${V_HOURS} hours — sending limits still hold, but nobody would be told (is MAIL_EVENTS_URL set for the api and worker?)"
  else
    row "mail volume" ok "no mailbox reached its sending limit or sent far more than usual in the last day"
  fi
fi

# --- outbound notifications (expiry reminders, invitations, …) in the last 24 h, read-only.
# Rows FAILED for want of an address (a person with no email) are not a mail fault — not counted.
if [ "$DB_OK" != yes ]; then
  row "notifications" skip "$DB_SKIP_WHY"
elif ! db_has_table notification_delivery; then
  row "notifications" skip "no notification ledger in this version"
else
  NR="$(db_value "select count(*) filter (where state = 'FAILED' and created_at > now() - interval '24 hours'
                           and coalesce(error_message, '') not like 'no deliverable address%'
                           and coalesce(error_message, '') not like 'pre-#6 row%')
                  || '|' || count(*) filter (where state = 'SENT' and sent_at > now() - interval '24 hours')
                  || '|' || count(*) filter (where state = 'QUEUED' and created_at < now() - interval '1 hour')
                  from notification_delivery")" || NR=""
  IFS='|' read -r N_FAILED N_SENT N_STUCK <<< "$NR" || true
  if ! is_count "${N_FAILED:-}" || ! is_count "${N_SENT:-}" || ! is_count "${N_STUCK:-}"; then
    row "notifications" warn "could not read the notification ledger"
  elif [ "$N_FAILED" -ge 3 ] && [ "$N_SENT" -eq 0 ]; then
    oprow "notifications" fail "${N_FAILED} email(s) failed in 24 h and none were sent — the mail relay (SMTP_HOST) is refusing?"
  elif [ "$N_FAILED" -gt 0 ]; then
    row "notifications" warn "${N_FAILED} email(s) failed in 24 h (${N_SENT} sent) — Settings → Notifications"
  elif [ -n "${SMTP_HOST:-}" ] && [ "$N_STUCK" -gt 0 ]; then
    row "notifications" warn "${N_STUCK} email(s) queued for over an hour — is the worker running?"
  else
    row "notifications" ok "${N_SENT} sent in 24 h, none failed"
  fi
fi

# --- disk: the bundle's filesystem (backups, logs) and Docker's data (images, volumes, databases).
# disk_row <label> <path> — WARN under 15 % free, FAIL under 5 %.
disk_row() {
  local line used avail mnt pct gb
  line="$(df -Pk "$2" 2>/dev/null | awk 'NR==2 {print $3, $4, $6}')" || line=""
  read -r used avail mnt <<< "$line" || true
  if ! is_count "${used:-}" || ! is_count "${avail:-}" || [ $((used + avail)) -eq 0 ]; then
    row "$1" warn "could not read the free space of $2"; return 0
  fi
  pct=$(( avail * 100 / (used + avail) ))
  gb="$(awk -v k="$avail" 'BEGIN { printf "%.1f", k / 1048576 }')"
  if [ "$pct" -lt 5 ]; then oprow "$1" fail "${pct}% free (${gb} GB) on ${mnt} — free space now: old backups, docker image prune"
  elif [ "$pct" -lt 15 ]; then row "$1" warn "${pct}% free (${gb} GB) on ${mnt} — consider archiving"
  else row "$1" ok "${pct}% free (${gb} GB) on ${mnt}"; fi
}
if [ "${WORKFORCE_CONTROLLER:-}" = 1 ]; then
  # Under the appliance controller the bundle is its volume, where the backups grow; the host's own folders
  # are not this script's to look at. Docker's data is measured below, from this container's root.
  disk_row "disk space (the controller's volume)" backups/
else
  disk_row "disk space" .
fi
if [ "$IN_STACK" -eq 1 ]; then
  DOCKER_ROOT=/          # this container's root sits on Docker's data filesystem
else
  DOCKER_ROOT="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)" || DOCKER_ROOT=""
  [ -d "$DOCKER_ROOT" ] || DOCKER_ROOT=/var/lib/docker
fi
BUNDLE_MNT="$(df -Pk . 2>/dev/null | awk 'NR==2 {print $6}')" || BUNDLE_MNT=""
DOCKER_MNT="$(df -Pk "$DOCKER_ROOT" 2>/dev/null | awk 'NR==2 {print $6}')" || DOCKER_MNT=""
if [ -n "$DOCKER_MNT" ] && [ "$DOCKER_MNT" != "$BUNDLE_MNT" ]; then
  disk_row "disk space (docker)" "$DOCKER_ROOT"
fi

# --- backups: backup.sh only ever leaves a finished archive in backups/ (a failed run leaves none),
#     so the newest archive's age is the age of the last successful backup. Under the controller the health
#     job can't list backups/: the backup job's own record of it says (backup-status/last.json, common.sh).
LAST_BACKUP=""; BACKUP_LOG="backups/cron.log"; OFFSITE_FAILED=0; BS_RC=0
if under_controller; then
  BACKUP_LOG="the backup job's log (the controller's volume, jobs/backup)"
  backup_status_read || BS_RC=$?
  if [ "$BS_RC" -eq 0 ]; then
    LAST_BACKUP="$BS_LAST_EPOCH"
    [ "$BS_OFFSITE" != FAILED ] || OFFSITE_FAILED=1
  fi
else
  LATEST=$( { ls -1t backups/*.tar.gz 2>/dev/null || true; } | head -1 )
  [ -z "$LATEST" ] || LAST_BACKUP="$(stat -c %Y "$LATEST" 2>/dev/null)" || LAST_BACKUP=""
  # The newest run's off-site copy (backup.sh logs a failure but keeps the local archive).
  OFFSITE_FAILED="$( { tail -n 400 backups/cron.log 2>/dev/null || true; } \
    | awk '/^Dumping the application database|^Testing the off-site copy/ { f = 0 } /Off-site copy failed/ { f = 1 } END { print f + 0 }')" || OFFSITE_FAILED=0
fi
if [ "$BS_RC" -eq 2 ]; then
  # Not what backup.sh writes, or it couldn't be read in time (a pipe where the file should be): said as that.
  oprow "last backup" fail "the backup's status (backup-status/last.json) could not be read — see ${BACKUP_LOG}"
elif is_count "$LAST_BACKUP"; then
  AGE_S=$(( $(date +%s) - 10#$LAST_BACKUP )); AGE_H=$(( AGE_S / 3600 ))
  if [ "$AGE_S" -le $((26 * 3600)) ]; then row "last backup" ok "$AGE_H h ago"
  else oprow "last backup" fail "$AGE_H h old — the nightly backup is not succeeding: see ${BACKUP_LOG}, run ./bin/backup.sh"; fi
else
  # Installed more than 26 h ago (the secrets are written once, at install) and never backed up.
  SINCE="$(stat -c %Y secrets/db_password 2>/dev/null)" || SINCE=""
  if is_count "$SINCE" && [ $(( $(date +%s) - 10#$SINCE )) -gt $((26 * 3600)) ]; then
    oprow "last backup" fail "none at all — see ${BACKUP_LOG}, run ./bin/backup.sh"
  else
    row "last backup" warn "none yet — ./bin/backup.sh after your first data entry"
  fi
fi
if [ -z "${BACKUP_TARGET:-}" ]; then
  row "off-site backup" warn "no BACKUP_TARGET — backups stay on this server and are lost with it"
elif OFFSITE_PROBLEM="$(offsite_encryption_problem "${BACKUP_ENCRYPT_RECIPIENT:-}")" && [ -n "$OFFSITE_PROBLEM" ]; then
  # Backups are never sent unencrypted, so a target with no usable recipient means no off-site copy.
  oprow "off-site backup" fail "nothing is going off-site: ${OFFSITE_PROBLEM}, and backups never leave this server unencrypted — RUNBOOK, \"Off-site backup targets\""
else
  case "$BACKUP_TARGET" in s3://*) KIND=S3 ;; *) KIND=rsync ;; esac
  if [ "$OFFSITE_FAILED" = 1 ]; then row "off-site backup" warn "the last off-site copy failed (${KIND}) — see ${BACKUP_LOG}"
  else row "off-site backup" ok "configured (${KIND}, encrypted)"; fi
fi

# --- server alerts (bin/healthwatch.sh): who outside this server hears about the FAILs above.
alerts_row() {
  local addrs="${OPS_ALERT_EMAIL:-}" issues="" a dom h p ok_to="" hosted="" onhost="" ts age
  local -a list
  addrs="${addrs// /}"
  if [ -z "$addrs" ]; then
    if [ "${ENV_NAME:-prod}" = test ]; then
      row "ops alerts" skip "OPS_ALERT_EMAIL not set — problems are only logged (logs/healthwatch.log)"
    else
      row "ops alerts" warn "OPS_ALERT_EMAIL not set — nobody outside this server hears about problems"
    fi
    return 0
  fi
  # The domains this server answers for: the app/sign-in/mail names and their parent domains.
  for h in "${APP_HOSTNAME:-}" "${AUTH_HOSTNAME:-}" "${MAIL_HOSTNAME:-}" "${WEBMAIL_HOSTNAME:-}"; do
    case "$h" in ""|*.localhost|localhost) continue ;; esac
    hosted="${hosted} ${h}"
    p="${h#*.}"
    case "$p" in *.*) ;; *) continue ;; esac                       # never a bare TLD
    case "$p" in co.uk|org.uk|me.uk|ltd.uk|plc.uk|net.uk|ac.uk|gov.uk|nhs.uk|com.au|net.au|org.au|co.nz|org.nz|co.za) continue ;; esac
    hosted="${hosted} ${p}"
  done
  IFS=',' read -r -a list <<< "$addrs"
  for a in "${list[@]}"; do
    [ -n "$a" ] || continue
    case "$a" in
      *@*.*) ;;
      *) issues="${issues}; '${a}' is not an email address"; continue ;;
    esac
    dom="$(printf '%s' "${a##*@}" | tr '[:upper:]' '[:lower:]')"
    for h in $hosted; do
      h="$(printf '%s' "$h" | tr '[:upper:]' '[:lower:]')"
      if [ "$dom" = "$h" ] || [ "${dom%".${h}"}" != "$dom" ]; then
        onhost="${onhost:+${onhost}, }${a}"; break
      fi
    done
    ok_to="${ok_to:+${ok_to}, }${a}"
  done
  [ -z "$onhost" ] || issues="${issues}; ${onhost} on this server's own domain — if this server handles that mail, alerts stop with it: use an address elsewhere"
  # Alerts go by the sign-in route when it has its own host (bin/healthwatch.sh use_signin_route; review finding 34).
  alert_host="${SIGNIN_SMTP_HOST:-${SMTP_HOST:-}}"
  alert_var=SMTP_HOST; [ -z "${SIGNIN_SMTP_HOST:-}" ] || alert_var=SIGNIN_SMTP_HOST
  if [ -z "$alert_host" ]; then
    issues="${issues}; SIGNIN_SMTP_HOST and SMTP_HOST are empty — alerts cannot be sent, only logged"
  else
    case "$alert_host" in
      mail|stalwart|"${MAIL_HOSTNAME:-mail.localhost}")
        issues="${issues}; ${alert_var} is this server's own mail server — alerts stop when it does" ;;
    esac
  fi
  # Under the controller the watch keeps its state in its own folder (bin/healthwatch.sh).
  local state=state/healthwatch.state where="is the backup container running?"
  if under_controller; then state=logs/healthwatch.state; where="is the controller running its jobs?"; fi
  ts="$(sed -n 's/^last_run=\([0-9][0-9]*\)$/\1/p' "$state" 2>/dev/null | head -1)" || ts=""
  if is_count "$ts"; then
    age=$(( ( $(date +%s) - ts ) / 60 ))
    [ "$age" -le 60 ] || issues="${issues}; the health watch last ran ${age} min ago — ${where}"
    ok_to="${ok_to} (watch ran ${age} min ago)"
  else
    ok_to="${ok_to} (the watch has not run yet)"
  fi
  if [ -n "$issues" ]; then row "ops alerts" warn "${issues#; }"
  else row "ops alerts" ok "to ${ok_to}"; fi
}
alerts_row
# Outside uptime check (RUNBOOK §7c): the only alert that works when this server is off.
if [ -n "${OPS_HEARTBEAT_URL:-}" ]; then
  row "uptime check" ok "outside heartbeat set"
elif [ "${ENV_NAME:-prod}" = test ]; then
  row "uptime check" skip "OPS_HEARTBEAT_URL not set (optional on the test appliance)"
else
  row "uptime check" warn "OPS_HEARTBEAT_URL not set — if this server stops, nobody is told (RUNBOOK §7c)"
fi

# --- license (slot; populated when licensing ships)
row "license" ok "not yet enforced (deployment-spec §B7 slot)"

finish
