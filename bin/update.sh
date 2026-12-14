#!/usr/bin/env bash
# update.sh — upgrade to a new pinned version (deployment-spec §B3).
#
#   0. the new version's signature            — refused before anything changes (Workforce issue 422)
#   1. full backup (fail-closed)              — the archive restore.sh can use
#   2. pull the new image by its signed digest — old version keeps serving
#   3. stop api + worker                      — no writes from here on
#   4. pre-update DB dump                     — the exact rollback point
#   5. pin the new version, run migrate EXPLICITLY (never implicitly via
#      `compose up`, whose depends_on would migrate before we could dump)
#   6. start the new version, health check
#   7. reload the gateway when the bundle's Caddyfile changed (bin/gateway-reload.sh); if that
#      step fails the update itself stands: exit 4 = updated and healthy, gateway step failed
#   8. the client-address check, then the gateway's per-address limits on or off by it (bin/gateway-limits.sh;
#      Workforce issue 519); neither rolls anything back
#   on failure at 5/6: restore the pre-update dump, re-pin the previous
#   version, start it. Rolling back the image alone against a migrated schema
#   is NOT a rollback. Never crosses major versions silently.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || { echo "No .env here. Run ./bin/install.sh first."; exit 1; }
# shellcheck source=lib/env-file.sh
. ./bin/lib/env-file.sh
ENV_PROBLEM="$(env_file_problem .env)"
[ -z "$ENV_PROBLEM" ] || { echo "Nothing was changed: $ENV_PROBLEM"; exit 1; }
# shellcheck disable=SC1091
. ./.env
# shellcheck source=lib/common.sh
. ./bin/lib/common.sh
# shellcheck source=lib/signatures.sh
. ./bin/lib/signatures.sh
# The test inbox is for the TEST appliance only (bin/lib/prod-guards.sh): refuse before anything changes.
# shellcheck source=lib/prod-guards.sh
. ./bin/lib/prod-guards.sh
prod_guard_start "${ENV_NAME:-prod}" "${TEST_INBOX:-}" "${TEST_INBOX_HOSTNAME:-}" "${COMPOSE_PROFILES:-}" || exit 1
use_docker_socket
# Workforce issue 462: the operator's own proxies in front of this server (RUNBOOK §7a), checked before they are used.
# shellcheck source=lib/client-address.sh
. ./bin/lib/client-address.sh
GTP_PROBLEM="$(gateway_proxies_problem)"
[ -z "$GTP_PROBLEM" ] || { echo "$GTP_PROBLEM (RUNBOOK §7a). Nothing was changed."; exit 1; }
# And the sign-in limits' settings (Workforce issue 462, contract R.3 and R.4).
SIL_PROBLEM="$(sign_in_limits_problem)"
[ -z "$SIL_PROBLEM" ] || { echo "$SIL_PROBLEM (RUNBOOK §7a). Nothing was changed."; exit 1; }
# And the gateway's flood limits (Workforce issue 519).
# shellcheck source=lib/gateway-limits.sh
. ./bin/lib/gateway-limits.sh
GL_PROBLEM="$(gateway_limits_problem)"
[ -z "$GL_PROBLEM" ] || { echo "$GL_PROBLEM (RUNBOOK §7a, \"Flood limits at the gateway\"). Nothing was changed."; exit 1; }
# Review of 15 November 2026, finding 17: CLIENT_ADDRESSES_CONFIRMED was the readiness check's only until this release;
# the sign-in server now gives the narrow entries a workplace's higher cap. Said on every update, so nobody misses it.
read -r SIL_SRC SIL_NET SIL_WIDE <<< "$(confirmed_limit_counts)"
if [ $((SIL_SRC + SIL_NET)) -gt 0 ]; then
  echo "     CLIENT_ADDRESSES_CONFIRMED also sets the sign-in limits: ${SIL_SRC} entr(ies) are workplace connections (${SIGN_IN_WORKPLACE_SOURCE_LIMIT:-50} wrong passwords in 15 minutes, not 10), ${SIL_NET} workplace IPv6 networks. Remove any that isn't your own office (RUNBOOK §7a)."
fi
# The TEST appliance confirms its testers' tailnet for the readiness check (environments/test.env; review finding
# 13): a box installed before that has no line for it, and update.sh never re-renders .env. Added once; a line the
# operator wrote, even an empty one, is theirs.
if [ "${ENV_NAME:-}" = test ] && ! grep -q '^CLIENT_ADDRESSES_CONFIRMED=' .env; then
  TEST_CONFIRMED="$(env_get CLIENT_ADDRESSES_CONFIRMED environments/test.env)"
  if [[ "$TEST_CONFIRMED" =~ ^[0-9a-fA-F.:/,]+$ ]] && env_set CLIENT_ADDRESSES_CONFIRMED "$TEST_CONFIRMED" .env; then
    CLIENT_ADDRESSES_CONFIRMED="$TEST_CONFIRMED"
    echo "     The TEST appliance's tailnet (${TEST_CONFIRMED}) is confirmed as the testers' own for the client-address check."
  fi
fi

# The backup container runs the nightly backup and the health watch through this socket. An older
# install recorded the system socket on a rootless host: permission denied in the container, so
# backups and health checks silently never ran. Put it right; `compose up` below applies it.
SOCK_NOW="$(docker_socket || true)"
if [ -n "$SOCK_NOW" ] && [ "${DOCKER_SOCK:-}" != "$SOCK_NOW" ]; then
  if grep -q '^DOCKER_SOCK=' .env; then
    sed -i "s|^DOCKER_SOCK=.*|DOCKER_SOCK=${SOCK_NOW}|" .env
  else
    printf 'DOCKER_SOCK=%s\n' "$SOCK_NOW" >> .env
  fi
  echo "Corrected DOCKER_SOCK in .env: ${DOCKER_SOCK:-(unset)} -> ${SOCK_NOW}"
  DOCKER_SOCK="$SOCK_NOW"
fi

# Second review of the controller bundle, findings 5 and 7: an old .env's SIGNIN_SMTP_STARTTLS=false, with no
# sign-in route, was only the old default (bin/lib/common.sh).
if signin_starttls_old_default .env; then
  SIGNIN_SMTP_STARTTLS=true
  echo "Set SIGNIN_SMTP_STARTTLS=true in .env: false was only the old default (there is no sign-in route yet)"
fi

TARGET="${1:-}"
if [ -z "$TARGET" ]; then
  echo "Usage: ./bin/update.sh <version>     (e.g. ./bin/update.sh 0.2.0)"
  echo "Announced versions are listed in the release notes; 'latest' is not allowed here."
  exit 1
fi
[ "$TARGET" = "latest" ] && { echo "Refusing 'latest' — pin a real version so rollback stays possible."; exit 1; }

MAJOR_BEFORE="${APP_VERSION%%.*}"; MAJOR_AFTER="${TARGET%%.*}"
if [ "$MAJOR_BEFORE" != "$MAJOR_AFTER" ]; then
  echo "This update changes the major version ($APP_VERSION -> $TARGET)."
  echo "Major upgrades are announced with their own instructions — follow those instead."
  exit 1
fi

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31mXX\033[0m %s\n' "$*"; exit 1; }
PREV="$APP_VERSION"

# The image is trusted for its signature, never its tag (bin/lib/signatures.sh): the tag is resolved to a
# digest once, the release key must have signed exactly that digest, and only that digest is pulled and
# run. Checked first, so an image that doesn't verify is refused before anything changes.
say "Checking that $TARGET is signed with the Workforce release key…"
TARGET_REF="$(verified_image "${API_IMAGE}" "$TARGET")" \
  || fail "$TARGET is refused: the reason is just above. Nothing was changed."
TARGET_DIGEST="${TARGET_REF##*@}"
echo "     signed: ${TARGET_REF}"

# Secrets added by later releases, created when absent BEFORE anything else: compose refuses to
# start any service (including a rollback) while a secret file it references is missing.
# ADR-0021: the AI credential key is generated only when absent — regenerating it would make
# organisations' stored AI keys unreadable; the server-wide AI key starts empty.
ensure_secrets() {
  if [ ! -s secrets/ai_credential_key ]; then
    ( umask 077; openssl rand -base64 32 | tr -d '\n' > secrets/ai_credential_key )
    say "Created secrets/ai_credential_key (keep it with the server's other secrets)"
  fi
  [ -e secrets/ai_api_key ] || ( umask 077; : > secrets/ai_api_key )
  # feedback-spec: the GitHub App key for filing reports; empty until the operator adds it.
  [ -e secrets/feedback_github_key ] || ( umask 077; : > secrets/feedback_github_key )
  # Staff email (mail-calendar-spec §11): generated whether or not staff email is switched on, so
  # compose always finds them; the relay password stays empty until there is a relay.
  for s in mail_admin_password mail_db_password mail_lookup_key webmail_oidc_secret webmail_des_key; do
    [ -s "secrets/$s" ] || ( umask 077; openssl rand -hex 24 | tr -d '\n' > "secrets/$s" )
  done
  [ -e secrets/mail_relay_password ] || ( umask 077; : > secrets/mail_relay_password )
  # Workforce issue 447: the health watch's read-only database role; health-db-init sets it at every start.
  [ -s secrets/health_db_password ] || ( umask 077; openssl rand -hex 24 | tr -d '\n' > secrets/health_db_password )
  # The authentik containers bind-mount the webmail blueprint; the identity converge renders it.
  mkdir -p blueprints
  [ -e blueprints/webmail-app.yaml ] || printf 'version: 1\nentries: []\n' > blueprints/webmail-app.yaml
}
ensure_secrets
secret_modes   # existing installs: secrets created 0600 were unreadable to the app (common.sh)
pin_gateway_image   # a .env naming stock caddy, or another build of our gateway, gets this bundle's pin (common.sh)

say "Backing up before touching anything…"
backup_before_change pre-update || fail "Backup failed — update aborted (nothing was changed)."

# authentik cannot skip versions: when this bundle pins a newer authentik than the box runs,
# walk the ladder up to it now (it takes its own backup), before anything starts the pin directly.
./bin/upgrade-authentik.sh --if-needed \
  || fail "The sign-in server (authentik) upgrade did not complete — update aborted; the application was not touched."

# ADR-0017: converge the identity plane first — sign-in/enrolment flows, the invitation service
# account and its token (compose refuses to start the api without the token file). Idempotent:
# unchanged blueprints and an existing token are left alone. No admin password is passed, so the
# installer's first-admin entry (state: created) is not re-rendered. ADMIN_RECOVERY_EMAIL from .env
# (Workforce ADR-0026) is set on the installer's Administrator and authentik's akadmin here; .env
# itself is never re-rendered by this script, so add the line to .env by hand on older installs.
if [ -f inventories/local/hosts.yml ] && command -v ansible-playbook >/dev/null 2>&1; then
  say "Converging the identity plane (sign-in and staff invitations)…"
  if ! ansible-playbook -i inventories/local/hosts.yml ansible/site.yml --tags identity \
      -e github_token=unused -e ak_admin_password= \
      -e "app_hostname=${APP_HOSTNAME}" -e "auth_hostname=${AUTH_HOSTNAME}" \
      -e "webmail_hostname=${WEBMAIL_HOSTNAME:-}" \
      -e "admin_recovery_email=${ADMIN_RECOVERY_EMAIL:-}" \
      -e "smtp_host=${SMTP_HOST:-}" -e "signin_smtp_host=${SIGNIN_SMTP_HOST:-}" \
      >"backups/identity-converge.log" 2>&1; then
    IDENTITY_WHY="$(identity_converge_reason backups/identity-converge.log)"
    fail "Identity converge failed — update aborted (nothing else was changed).${IDENTITY_WHY:+ ${IDENTITY_WHY}.} See backups/identity-converge.log"
  fi
fi
secret_modes   # again: the converge may (re)write secret files; the app must still read them
mkdir -p actions/requests actions/results   # older installs; bin/server-actions.sh sets their modes

say "Fetching version $TARGET by its signed digest (the current version keeps running meanwhile)…"
docker pull -q "$TARGET_REF" >/dev/null \
  || fail "Could not fetch $TARGET — update aborted (nothing was changed)."
WRONG_VERSION="$(release_version_problem "$TARGET_REF" "$TARGET")"
[ -z "$WRONG_VERSION" ] || fail "$WRONG_VERSION Update aborted (nothing was changed)."

say "Stopping the application for the upgrade…"
docker compose stop api worker

say "Taking the pre-update database dump (rollback point)…"
umask 077
ROLLBACK_DUMP="backups/pre-update-db-$(date +%Y-%m-%d_%H%M%S).dump"
if ! docker compose exec -T postgres pg_dump -U "${DB_USER}" -d "${DB_NAME}" -Fc > "$ROLLBACK_DUMP" \
   || [ ! -s "$ROLLBACK_DUMP" ]; then
  rm -f "$ROLLBACK_DUMP"
  docker compose start api worker || true
  fail "Could not take the pre-update database dump — update aborted; $PREV restarted, nothing changed."
fi

# rollback <what failed> — DB first, then images. If the DB cannot be put
# back, do NOT start the old version against a half-migrated schema.
rollback() {
  say "$1 — rolling back to $PREV (database restored from the pre-update dump)…"
  docker compose stop api worker || true
  cp -p .env.pre-update .env
  if ! pg_replace_db postgres "${DB_USER}" "${DB_NAME}" "$ROLLBACK_DUMP"; then
    fail "ROLLBACK INCOMPLETE: the database could not be restored, so the application
  was left STOPPED (the old version must not run on a half-migrated schema).
  Restore the full pre-update backup:  ./bin/restore.sh $(ls -1t backups/*-pre-update.tar.gz | head -1)
  then send ./bin/doctor.sh output to support."
  fi
  docker compose up -d || true
  sleep 15
  ./bin/doctor.sh --gate || true
  fail "$1. You are back on $PREV with the database as it was before the update
  (rollback dump kept: $ROLLBACK_DUMP). Send the output above to support."
}

say "Pinning version $TARGET…"
cp -p .env .env.pre-update
sed -i.bak "s|^APP_VERSION=.*|APP_VERSION=$TARGET|" .env
# compose.yaml runs ${API_IMAGE}:${APP_VERSION}@${APP_DIGEST}: the digest checked above, whatever the tag names now.
pin_app_digest "$TARGET_DIGEST" || rollback "Could not write APP_DIGEST into .env"

say "Running the database migration…"
docker compose run --rm migrate || rollback "The database migration did not complete"

say "Starting $TARGET…"
docker compose up -d || rollback "The new version would not start"

say "Health check…"
HEALTHY=0
# Same ~2-minute budget as before, but probed every 5s: a fixed 20s sleep before the
# first probe added up to 20s to every update that was already healthy.
# --gate: operational checks (backup age, disk, staff mail, notifications) never roll back an update.
DEADLINE=$(( $(date +%s) + 120 ))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  sleep 5
  if ./bin/doctor.sh --gate >/dev/null 2>&1; then HEALTHY=1; break; fi
done
./bin/doctor.sh --gate || true
[ "$HEALTHY" -eq 1 ] || rollback "The new version did not pass the health check"

rm -f "$ROLLBACK_DUMP" .env.pre-update

# Issue 289: Caddy reads its Caddyfile only at start, and `compose up` leaves a gateway whose
# definition did not change running. Reload it when this bundle's Caddyfile differs from what it
# runs (no downtime; nothing happens when it is the same). After the health check, so the new
# version is not rolled back for it. Its own last lines say what state the gateway is in.
say "Gateway configuration…"
if ! ./bin/gateway-reload.sh; then
  printf '\033[1;31mXX\033[0m %s\n' "Updated to $TARGET and healthy (nothing was rolled back), but the gateway step failed:
  the \"Gateway\" lines just above say what state the gateway is in and what to do."
  exit 4
fi
# Workforce issue 462: does the sign-in server see each person's own address, whatever forwarded headers say? The
# health check's "client addresses" row (and Workforce's Setup) reads what this finds; it never rolls anything back.
say "Client addresses…"
if CA_WORDS="$(client_address_probe)"; then echo "     $CA_WORDS"
else printf '\033[1;33m!!\033[0m %s\n' "$CA_WORDS — Workforce's Setup says \"not ready\" until it is fixed: RUNBOOK §7a."; fi
# Workforce issue 519: per-address limits at the gateway on only while that check is OK and the gateway has the plugin.
# Never rolls anything back: the time and size limits are on whatever it says.
say "Gateway limits…"
./bin/gateway-limits.sh || printf '\033[1;33m!!\033[0m %s\n' "The gateway's per-address limits aren't as they should be: see the lines above (RUNBOOK §7a, \"Flood limits at the gateway\")."
say "Updated to $TARGET successfully. Your pre-update backup is kept in ./backups."
