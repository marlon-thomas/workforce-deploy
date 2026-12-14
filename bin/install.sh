#!/usr/bin/env bash
# install.sh — Workforce, B-mode appliance installer
# (deployment-spec §B2: "paste one line, answer six questions").
#
# Run as root on a fresh VPS:   ./bin/install.sh --env prod             (the release in environments/prod.env)
# The hosted platform:          ./bin/install.sh --env prod --hosted
# A particular release:         ./bin/install.sh --version <release>
# Local/no-TLS test run:        add --smoke
# Classic system docker:        add --system-docker
#
# This script is the INTERACTIVE front door only:
#   root phase  : service user, bundle relocation, Docker, registry login
#   prompts     : domain, email, admin password, backup target and its encryption key
#   convergent  : EVERYTHING else is delegated to the Ansible playbook
#                 (deploy/ansible/) — declarative, idempotent, re-runnable.
set -euo pipefail

cd "$(dirname "$0")/.."   # bundle root
# shellcheck source=lib/common.sh
. ./bin/lib/common.sh     # docker_socket / use_docker_socket (one discovery path)
# shellcheck source=lib/signatures.sh
. ./bin/lib/signatures.sh # a Workforce image is used only once its signature checks out (Workforce issue 422)

SMOKE=0
SYSTEM_DOCKER=0
RECOVERING=0
# Default for every phase/root-vs-service path (set -u kills raw $SERVICE_USER
# reads on a truly fresh service-phase run — the fresh install must work too).
SERVICE_USER="${SERVICE_USER:-workforce_app_sa}"
ENV_NAME_ARG=""
VERSION_ARG=""
HOSTED=0
while [ $# -gt 0 ]; do
  case "$1" in
    --smoke) SMOKE=1; shift ;;
    --system-docker) SYSTEM_DOCKER=1; shift ;;
    # bin/recover.sh, which has already put .env and secrets/ back. Nothing is asked and nothing is
    # generated, and that .env is kept as it came back.
    --recovering) RECOVERING=1; shift ;;
    --env)
      if [ $# -lt 2 ]; then echo "--env needs a value (test|prod)"; exit 1; fi
      ENV_NAME_ARG="$2"; shift 2 ;;
    # The release to install, when no environment file names one (and how the root phase tells the
    # service user's phase the version it settled on).
    --version)
      if [ $# -lt 2 ]; then echo "--version needs a release, e.g. --version 0.2.130"; exit 1; fi
      VERSION_ARG="$2"; shift 2 ;;
    # The hosted platform: environments/hosted.env on top of environments/prod.env (needs --env prod).
    --hosted) HOSTED=1; shift ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
  # No trailing shift here: each branch consumes exactly what it needs. A
  # bare `shift` after `--env X` had already exhausted $#, and under
  # `set -e` it exited the script silently (exit 1, no output) — the
  # installer died before printing anything at all.
done
[ -n "${ENV_NAME_ARG}" ] && { [ "${ENV_NAME_ARG}" = "test" ] || [ "${ENV_NAME_ARG}" = "prod" ] \
  || { echo "Unknown environment: ${ENV_NAME_ARG} (test|prod)"; exit 1; }; }
if [ "${HOSTED}" -eq 1 ] && [ "${ENV_NAME_ARG}" != "prod" ]; then
  echo "--hosted goes on top of the production settings: ./bin/install.sh --env prod --hosted"; exit 1
fi

# ---------------------------------------------------------------- the version, settled once
# Workforce issue 422: an image is used only by the digest the release key signed, so the installer must
# know which release before it touches one, and both phases must mean the same one. Settled here, from:
#   1. .env, on a server already installed: that's the version it runs (./bin/update.sh changes it);
#   2. --version <release>, or APP_VERSION=<release> in the environment;
#   3. APP_VERSION in environments/<env>.env (--env test|prod).
# Nothing else: with no version named the installer stops here, before anything changes. The root phase
# hands the result to the service user's phase as --version, so the two can't differ.
env_file_version() {   # FILE — the APP_VERSION it sets, if any
  [ -f "$1" ] || return 0
  sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}APP_VERSION=//p' "$1" | tail -1 | tr -d "\"' \r"
}
INSTALLED_ENV=".env"
if [ ! -f .env ] && [ "$(id -u)" -eq 0 ] && [ -f "${WORKFORCE_TARGET:-/opt/workforce-deploy}/.env" ]; then
  INSTALLED_ENV="${WORKFORCE_TARGET:-/opt/workforce-deploy}/.env"   # a root re-run from the original clone
fi
INSTALLED_VERSION="$(env_file_version "$INSTALLED_ENV")"
ASKED_VERSION="${VERSION_ARG:-${APP_VERSION:-}}"
if [ -n "$INSTALLED_VERSION" ]; then
  if [ -n "$ASKED_VERSION" ] && [ "$ASKED_VERSION" != "$INSTALLED_VERSION" ]; then
    echo "This server is already installed with ${INSTALLED_VERSION} (.env), not ${ASKED_VERSION}."
    echo "Change versions with ./bin/update.sh ${ASKED_VERSION}; the installer only resumes or repairs the version installed."
    exit 1
  fi
  INSTALL_VERSION="$INSTALLED_VERSION"
elif [ -n "$ASKED_VERSION" ]; then
  INSTALL_VERSION="$ASKED_VERSION"
elif [ -n "${ENV_NAME_ARG}" ] && [ -n "$(env_file_version "environments/${ENV_NAME_ARG}.env")" ]; then
  INSTALL_VERSION="$(env_file_version "environments/${ENV_NAME_ARG}.env")"
else
  echo "Which release should this install? None is named."
  echo "  An organisation's own server:  ./bin/install.sh --env prod            (the release in environments/prod.env)"
  echo "  The hosted platform:           ./bin/install.sh --env prod --hosted"
  echo "  A particular release:          ./bin/install.sh --version <release>   (e.g. 0.2.130; the release notes name the latest)"
  exit 1
fi
p="$(release_ref_problem ghcr.io/marlon-thomas/workforce-suite "$INSTALL_VERSION")"
[ -z "$p" ] || { echo "$p"; exit 1; }

# What to type to resume after a failure (printed by every failure path).
RESUME_CMD="./bin/install.sh${ENV_NAME_ARG:+ --env ${ENV_NAME_ARG}}"
[ "${HOSTED}" -eq 1 ] && RESUME_CMD="${RESUME_CMD} --hosted"
[ -n "${VERSION_ARG}" ] && RESUME_CMD="${RESUME_CMD} --version ${INSTALL_VERSION}"
[ "${SMOKE}" -eq 1 ] && RESUME_CMD="${RESUME_CMD} --smoke"
[ "${RECOVERING}" -eq 1 ] && RESUME_CMD="./bin/recover.sh (as root, the same command as before)"

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m ->\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31mXX\033[0m %s\n' "$*"; exit 1; }

# read_mandatory VAR "prompt" [silent] — repeat until non-empty. Empty input
# on a mandatory value is usually an accidental Enter; never accept it.
# Ctrl+C is the way out (SIGINT terminates the script).
read_mandatory() {
  local __var="$1" __prompt="$2" __silent="${3:-}" __val=""
  while :; do
    if [ "$__silent" = "silent" ]; then
      read -rs -r -p "$__prompt" __val; echo >&2
    else
      read -r -p "$__prompt" __val
    fi
    if [ -n "$__val" ]; then printf -v "$__var" '%s' "$__val"; return 0; fi
    printf '     (required — Enter to retry, Ctrl+C to exit)\n' >&2
  done
}

# The administrator password the installer generates (Workforce issue 554). It is saved in ADMIN_RECORD, readable by
# its owner only, as soon as it is made: before the playbook gives it to the sign-in server, which creates `admin`
# with it once and never changes it after. So an install that stops after that point and is run again uses the
# same password, not a new one nobody has seen. Bash's own printf and read move it, so it is on no command line.
# The summary at the end shows it once; the file stays until the operator deletes it (README, "The first
# administrator password").
ADMIN_RECORD=secrets/initial-admin-password
admin_record_write() {   # PASSWORD — false when it couldn't be saved
  # In place, under its own name: secret_modes (bin/lib/common.sh) opens every other file in secrets/ to 644, so a
  # temporary file left by an installer killed at the wrong moment would not stay closed. Owner-only from the first
  # byte (umask), then read-only. A short or empty one left by a failed write is refused by admin_record_read.
  mkdir -p "${ADMIN_RECORD%/*}" && rm -f "$ADMIN_RECORD" || return 1
  ( umask 077 && printf '%s\n' "$1" > "$ADMIN_RECORD" ) && chmod 400 "$ADMIN_RECORD"
}
admin_record_read() {    # VAR — VAR set to the saved password; false when there is none that could be one
  local __pw=""
  [ -s "$ADMIN_RECORD" ] && [ -r "$ADMIN_RECORD" ] || return 1
  IFS= read -r __pw < "$ADMIN_RECORD" || [ -n "$__pw" ] || return 1
  # Shorter than any password the installer accepts: not one it saved (one run once left two stray bytes here).
  [ "${#__pw}" -ge 16 ] || return 1
  printf -v "$1" '%s' "$__pw"
}
# A first install that hasn't made `admin` yet, and how its password was chosen: ADMIN_PENDING says "generated" or
# "typed" from question 3 until the playbook has converged (it makes `admin` on the way), then it is removed. Only
# while it is there does a resume need the first password: the record is used, or a typed one is asked for again (it
# is never saved). After that a resume hands the playbook a random value that is never used, never the record: the
# blueprint the playbook renders is readable by every account on the host (review of issue 554). Not secret.
ADMIN_PENDING=secrets/first-admin-pending
admin_pending() {        # prints generated, typed, or nothing
  local __how=""
  if [ -f "$ADMIN_PENDING" ]; then IFS= read -r __how < "$ADMIN_PENDING" || true; fi
  printf '%s' "$__how"
}
# ask_admin_password PROMPT — ADMIN_PASSWORD and GENERATED_ADMIN set, and ADMIN_PENDING says which. Enter generates
# one, or takes the one an earlier try generated, saved before anything uses it; a typed one is asked twice and never
# saved. A record an earlier try left is set aside then, never removed: if .env was deleted after a full install, it
# may hold the only copy of the password `admin` really has. False when the answers ran out (no terminal).
ask_admin_password() {
  local __again="" __aside=""
  printf '%s' "$1"
  read -rs ADMIN_PASSWORD || [ -n "${ADMIN_PASSWORD}" ] || { echo ""; return 1; }
  echo ""
  # Review of the controller bundle (finding 1): wrong tries at this account lock only the address they come from
  # (its name is public, so a lock by account alone let anyone keep it locked). Its password must therefore be too
  # long to guess from many addresses: at least 16 characters.
  while [ -n "${ADMIN_PASSWORD}" ] && [ "${#ADMIN_PASSWORD}" -lt 16 ]; do
    printf '     At least 16 characters, please (Enter = generate one): '
    read -rs ADMIN_PASSWORD || [ -n "${ADMIN_PASSWORD}" ] || { echo ""; return 1; }
    echo ""
  done
  # Called after ||, so errexit is off in here: every step that matters says so itself.
  mkdir -p "${ADMIN_PENDING%/*}" || fail "Couldn't make the secrets/ folder, so the install stopped here."
  if [ -z "${ADMIN_PASSWORD}" ]; then
    # Saved before anything uses it (Workforce issue 554). One an earlier try saved is used again: that try may
    # already have made `admin` with it.
    if admin_record_read ADMIN_PASSWORD; then
      say "Using the password generated for the earlier try, kept in secrets/initial-admin-password."
    else
      ADMIN_PASSWORD="$(openssl rand -base64 18)"
      admin_record_write "$ADMIN_PASSWORD" || fail "Couldn't save the generated administrator password in secrets/, so the
     install stopped here. Check that $(id -un) owns secrets/ and can write there, then run ${RESUME_CMD}."
    fi
    GENERATED_ADMIN=1
    printf 'generated\n' > "$ADMIN_PENDING" || fail "Couldn't write ${ADMIN_PENDING}, so the install stopped here."
  else
    while :; do
      printf '     Confirm the administrator password: '
      read -rs __again || [ -n "$__again" ] || { echo ""; ADMIN_PASSWORD=""; return 1; }
      echo ""
      [ "${ADMIN_PASSWORD}" = "${__again}" ] && break
      printf '     Passwords did not match — enter again (Ctrl+C to exit).\n'
    done
    GENERATED_ADMIN=0
    printf 'typed\n' > "$ADMIN_PENDING" || fail "Couldn't write ${ADMIN_PENDING}, so the install stopped here."
    if [ -e "$ADMIN_RECORD" ]; then
      # Out of the way, so that nothing calls it the generated one: the resume, its summary, or a failed converge.
      __aside="$(mktemp "${ADMIN_RECORD}.earlier-try.XXXXXX")" && mv -f "$ADMIN_RECORD" "$__aside" \
        || fail "Couldn't set secrets/initial-admin-password aside, so the install stopped here. Check that $(id -un)
     owns secrets/, then run ${RESUME_CMD}."
      warn "secrets/initial-admin-password held a password generated for an earlier try, not the one you typed, so it
     is now ${__aside}. If this server was installed before, admin may still have that one.
     Once you can sign in with yours, delete that file."
    fi
  fi
}

# ============================================================ helpers

# The installer's mail and off-site backup questions (relay, alert address, uptime check, backup
# target and key): bin/lib/questions.sh.
# shellcheck source=lib/questions.sh
. ./bin/lib/questions.sh

open_port() {
  PORT="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$PORT/tcp" >/dev/null 2>&1 && say "Firewall (ufw): allowing ${PORT}/tcp" \
      || warn "Firewall (ufw): could not allow ${PORT}/tcp — check 'ufw status'."
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$PORT/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 \
      && say "Firewall (firewalld): allowing ${PORT}/tcp" \
      || warn "Firewall (firewalld): could not allow ${PORT}/tcp."
  else
    warn "No active firewall detected on this machine — ports 80/443 depend on your cloud provider's firewall."
  fi
}

verify_dns() {
  OK=1
  for H in "$APP_HOSTNAME" "$AUTH_HOSTNAME"; do
    RESOLVED="$(getent hosts "$H" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
    if [ -z "${RESOLVED}" ]; then
      echo "     '${H}' does not resolve yet."
      OK=0
    elif [ -n "${PUBLIC_IP}" ] && [[ " ${RESOLVED} " != *" ${PUBLIC_IP} "* ]]; then
      echo "     '${H}' points at ${RESOLVED}, but this machine is ${PUBLIC_IP}."
      OK=0
    fi
  done
  if [ "$OK" -eq 1 ]; then
    echo "     DNS OK: both hostnames point at this machine."
    return 0
  fi
  return 1
}

preflight_network() {
  say "Checking internet and registry reachability…"
  PING_OK=$(curl -4 -fsS -o /dev/null -w '%{http_code}' --max-time 8 https://get.docker.com 2>/dev/null || echo 0)
  [ "$PING_OK" != "0" ] || fail "This machine cannot reach the internet (get.docker.com unreachable).
     On Contabo/other providers the server may need its firewall panel opened, or
     IPv6 misconfiguration is breaking outbound access — try: curl -4 https://ifconfig.me"
  GH_OK=$(curl -4 -fsS -o /dev/null -w '%{http_code}' --max-time 8 https://ghcr.io/v2/ 2>/dev/null || echo 0)
  [ "$GH_OK" != "0" ] || fail "ghcr.io is unreachable from this machine (network filtering?)"
  echo "     Internet OK, ghcr.io reachable."
}

preflight_and_pull() {
  # The application image, with retries and honest diagnosis. Needs .env.
  # Trusted for its signature, never its tag (bin/lib/signatures.sh): the tag is resolved to a digest
  # once, the release key must have signed exactly that digest, and only the digest is pulled and run.
  say "Checking that ${APP_VERSION} is signed with the Workforce release key…"
  APP_REF="$(verified_image "${API_IMAGE}" "${APP_VERSION}")" \
    || fail "${APP_VERSION} is refused: the reason is just above. No Workforce image was pulled or started."
  echo "     signed: ${APP_REF}"
  say "Fetching the application image by that digest (retries automatically on network resets)…"
  PULL_ERR=""
  ATTEMPT=1
  while true; do
    # In an `if`: a bare assignment from a pull that fails would end the whole script there, with nothing said (set -e).
    if PULL_ERR="$(docker pull "${APP_REF}" 2>&1 >/dev/null)"; then PULL_ERR=""; break; fi
    PULL_ERR="$(printf '%s\n' "${PULL_ERR:-docker pull failed and gave no reason}" | tail -n 2)"
    # Trying again can't help a login the registry refuses.
    if [ "$ATTEMPT" -ge 4 ] || registry_login_refused <(printf '%s\n' "$PULL_ERR"); then break; fi
    warn "Pull attempt $ATTEMPT failed — waiting 15s and resuming (cached layers are kept)…"
    ATTEMPT=$((ATTEMPT+1))
    sleep 15
  done

  if [ -n "$PULL_ERR" ]; then
    echo "     last error: $PULL_ERR"
    # The stored GitHub token, which the signature check just above got through with, can still be refused here.
    if registry_login_refused <(printf '%s\n' "$PULL_ERR"); then
      registry_login_hint
      fail "Could not pull ${APP_REF}: the registry refused this server's login. No Workforce image was started."
    fi
    if docker manifest inspect "${APP_REF}" >/dev/null 2>&1; then
      case "$PULL_ERR" in
        *"connection reset"*|*timeout*|*EOF*)
          warn "Credentials are fine — the network path to the registry resets
     mid-transfer on this host (IPv6 route observed on Contabo). Preferring IPv4…"
          grep -q "precedence ::ffff:0:0/96" /etc/gai.conf 2>/dev/null \
            || echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
          fail "IPv4 preference set — re-run me and the pull resumes from cached layers."
          ;;
        *)
          fail "Could not pull ${APP_REF} — see the last error above."
          ;;
      esac
    else
      fail "The image ${APP_REF} can't be fetched: the reason is just above."
    fi
  fi
  WRONG_VERSION="$(release_version_problem "${APP_REF}" "${APP_VERSION}")"
  [ -z "$WRONG_VERSION" ] || fail "$WRONG_VERSION No Workforce image was started."
  # compose.yaml runs ${API_IMAGE}:${APP_VERSION}@${APP_DIGEST}: these bytes, whatever the tag names later.
  # Into .env now, and passed to env.j2 below so the playbook writes the same.
  APP_DIGEST="${APP_REF##*@}"
  pin_app_digest "${APP_DIGEST}" || fail "Could not write APP_DIGEST into .env."
}

run_ansible_site() {
  # ALL convergent provisioning (packages→users→docker→authentik→blueprint→
  # truststore→app stack→readiness) is declarative Ansible state — the playbook
  # converges this machine to the declared state idempotently. The shell only
  # handles the interactive parts.

  # GitHub token for the playbook's registry-login task (both paths). Extracted
  # from the service user's docker config — set at bootstrap, present on both
  # fresh and resumed installs.
  GITHUB_TOKEN="$(grep -o '"auth": "[^"]*"' "/home/${SERVICE_USER:-workforce_app_sa}/.docker/config.json" 2>/dev/null | cut -d'"' -f4 | base64 -d 2>/dev/null | cut -d: -f2 || echo "")"

  # The JWKS-URI secret (internal docker-network JWKS endpoint for the
  # api's id_token validation) must exist in EVERY path — fresh and resume —
  # compose recreates the api with a bind mount to it.
  # Written unconditionally (bind mounts pin the inode — a content change
  # without file replacement would never reach the container).
  printf 'http://authentik-server:9000/application/o/workforce/jwks/' > secrets/oidc_jwks_uri
  chown "$SERVICE_USER:$SERVICE_USER" secrets/oidc_jwks_uri 2>/dev/null || true
  chmod 644 secrets/oidc_jwks_uri 2>/dev/null || true

  # Migration: base64 OIDC client secrets break the token exchange (some
  # HTTP client layers URL-encode +/= in transit; authentik compares raw).
  # Rotate legacy base64 secrets to hex — idempotent, hex secrets pass.
  if ! grep -qE '^[0-9a-f]{64}$' secrets/oidc_client_secret 2>/dev/null; then
    say "Rotating the OIDC client secret to the hex format (legacy base64 detected)…"
    openssl rand -hex 32 > secrets/oidc_client_secret
    chown "$SERVICE_USER:$SERVICE_USER" secrets/oidc_client_secret 2>/dev/null || true
  fi

  say "Installing Ansible (one-time)…"
  if ! command -v ansible-playbook >/dev/null 2>&1; then
    # No pip on Ubuntu 24.04 by default, and PEP 668 blocks even --user
    # installs — the primary path is the root-phase ansible-core install;
    # these fallbacks cover exotic systems.
    python3 -m ensurepip --user >/dev/null 2>&1 || true
    python3 -m pip install --user --break-system-packages --quiet ansible-core 2>/dev/null \
      || python3 -m pip install --user --quiet ansible-core 2>/dev/null \
      || pip3 install --break-system-packages --quiet ansible-core 2>/dev/null \
      || true
    export PATH="$HOME/.local/bin:$PATH"
  fi
  command -v ansible-playbook >/dev/null 2>&1 \
    || fail "ansible-playbook is not available and could not be installed."
  export ANSIBLE_COLLECTIONS_PATH="${HOME}/.ansible/collections"
  if ! ansible-galaxy collection list community.docker >/dev/null 2>&1; then
    ansible-galaxy collection install community.general community.docker ansible.posix >/dev/null
  fi

  # Pull ALL stack images here, with live progress bars in the terminal —
  # the ansible compose tasks then start containers from local images with
  # no silent multi-minute downloads hidden inside a single task.
  # Idempotent: pulls are near-instant when everything is already local.
  say "Pulling all stack images (live progress — authentik ~1.6 GB, ClamAV ~1 GB; fast when already local)…"
  docker compose -f compose.yaml pull || warn "some images failed to pull — the playbook will retry"

  # Inventory generated from THIS deployment's values (works for test and
  # prod alike — the checked-in inventories describe remote hosts and would
  # converge the wrong hostnames). Connection is local: the playbook runs
  # as the invoking user, which IS the service user in this phase.
  say "Generating the local inventory from this deployment's values…"
  mkdir -p inventories/local
  cat > inventories/local/hosts.yml <<INV
all:
  hosts:
    workforce-local:
      ansible_host: localhost
      ansible_connection: local
      service_user: ${SERVICE_USER:-workforce_app_sa}
      env_name: ${ENV_NAME:-prod}
      tls_mode: ${TLS_MODE:-production}
      run_root_tasks: false
INV
  say "Converging the platform (ansible playbook — identity plane, blueprint, app plane)…"
  # First boots spend minutes inside ONE task with no ansible output (health
  # waits, blueprint import) — indistinguishable from a hang, so the loop
  # below surfaces the REAL container states. TTY-only by default (opt in
  # with FORCE_STATUS=1); kill-on-exit trap keeps an orphan impossible.
  # State-change driven, NEWLINE-TERMINATED status lines. The old in-place
  # \r\033[K spinner shared its line with ansible's output: TASK headers and
  # FAILED-RETRYING messages interleaved onto it and the next redraw deleted
  # evidence. A line now appears only when the aggregate container state
  # changes — quiet in the happy path, informative while converging, and
  # identical in TTYs and redirected logs.
  ticker_pid=""
  if [ -t 1 ] || [ "${FORCE_STATUS:-}" = "1" ]; then
    (
      t0=$SECONDS; last=""
      while :; do
        sleep 3
        sum=$(DOCKER_HOST="unix://$(docker_socket || echo "/run/user/$(id -u)/docker.sock")" docker ps -a \
              --format '{{.Names}} {{.Status}}' 2>/dev/null | awk '
          { name = $1; sub(/^workforce-deploy-/, "", name); sub(/-[0-9]+$/, "", name)
            if ($0 ~ /Exited \(0\)/) next
            total++
            if ($2 != "Up")         { w = w name " " tolower($2) ", ";  next }
            if ($0 ~ /health: starting/) { w = w name " starting, "; next }
            if ($0 ~ /unhealthy/)        { w = w name " unhealthy, "; next }
            ready++ }
          END { gsub(/, $/, "", w)
                out = ready + 0 "/" total + 0 " containers"
                if (w != "") out = out " — waiting: " w
                print out }')
        out="${sum:-waiting for docker…}"
        if [ "$out" != "$last" ]; then
          printf '  [status %4ds] %s\n' "$((SECONDS - t0))" "$out"
          last="$out"
        fi
      done
    ) &
    ticker_pid=$!
  fi

  # Gateway config fallbacks for boxes whose .env predates (or whose template
  # dropped) the GATEWAY_* keys — TLS_MODE from the environment file is the
  # authority; without this, compose silently falls back to the Let's Encrypt
  # Caddyfile, which can never self-issue for tailnet-only test domains.
  GW_CADDYFILE="${GATEWAY_CADDYFILE:-}"
  if [ -z "$GW_CADDYFILE" ]; then
    case "${TLS_MODE:-http01}" in
      certs) GW_CADDYFILE="./gateway/Caddyfile.localca" ;;
      dns01) GW_CADDYFILE="./gateway/Caddyfile.duckdns" ;;
      *)     GW_CADDYFILE="./gateway/Caddyfile" ;;
    esac
  fi
  # Workforce issue 519: every TLS mode runs Workforce's own gateway, by this bundle's pin (common.sh). A .env that
  # names stock caddy (installs before issue 519; by its tag alone before issue 53) or another build of ours gets the
  # pin when the installer runs again; any other image an operator chose is kept.
  GW_IMAGE="${GATEWAY_IMAGE:-$GATEWAY_OWN_IMAGE}"
  case "$GW_IMAGE" in
    ghcr.io/marlon-thomas/workforce-deploy-gateway|ghcr.io/marlon-thomas/workforce-deploy-gateway[:@]*) GW_IMAGE="$GATEWAY_OWN_IMAGE" ;;
    caddy|caddy[:@]*|docker.io/caddy|docker.io/caddy[:@]*|docker.io/library/caddy|docker.io/library/caddy[:@]*) GW_IMAGE="$GATEWAY_OWN_IMAGE" ;;
  esac
  # Ansible's default callback prints every poll of an `until` wait as an alarming
  # "FAILED - RETRYING:" line — for the OIDC/blueprint health waits these are routine
  # progress, not failures. Collapse them to one calm [wait] line per task (then every
  # 10th poll), keeping the real signal: TASK headers, ok/changed, and anything on
  # stderr (fatal errors) all pass through untouched. pipefail preserves the exit code.
  # Extra-vars travel in a 0600 temp file (-e @file), never on the command line:
  # argv is world-readable via ps//proc for the whole multi-minute converge, and
  # the GitHub token + admin password used to sit there in clear. JSON-encoded
  # by python (already a hard dependency) so no value can break the quoting.
  # Removed on ANY exit by the trap below.
  VARS_FILE="$(umask 077 && mktemp "${TMPDIR:-/tmp}/workforce-vars.XXXXXX")"
  trap 'rm -f "${VARS_FILE:-}"; [ -n "${ticker_pid:-}" ] && kill "$ticker_pid" 2>/dev/null' EXIT
  ANSIBLE_SOCK="$(docker_socket || echo "/run/user/$(id -u)/docker.sock")"
  # Server alert addresses (bin/healthwatch.sh): a list with spaces would break .env when sourced.
  OPS_ALERT_EMAIL="${OPS_ALERT_EMAIL:-}"; OPS_ALERT_EMAIL="${OPS_ALERT_EMAIL// /}"
  # Every setting env.j2 writes into .env comes in here, from environments/<env>.env on a first
  # install and from .env itself when the installer runs again. One that doesn't is written as its
  # default, and a value set in .env is lost (Workforce issue 376). bin/ci-validate.sh checks it.
  # What env.j2 doesn't write at all stays in .env as it is (Workforce issue 150; env_keep_unwritten in common.sh).
  # One exception: SIGNIN_SMTP_STARTTLS=false with no sign-in route was only the old default, so it is read as true
  # (second review of the controller bundle, findings 5 and 7; signin_starttls_old_default in bin/lib/common.sh).
  WFV_app_hostname="${APP_HOSTNAME}" \
  WFV_auth_hostname="${AUTH_HOSTNAME}" \
  WFV_env_name="${ENV_NAME:-prod}" \
  WFV_service_user="${SERVICE_USER:-workforce_app_sa}" \
  WFV_github_token="${GITHUB_TOKEN}" \
  WFV_ak_admin_password="${ADMIN_PASSWORD}" \
  WFV_acme_email="${ACME_EMAIL}" \
  WFV_app_version="${APP_VERSION}" \
  WFV_app_digest="${APP_DIGEST:-}" \
  WFV_gateway_image="${GW_IMAGE}" \
  WFV_gateway_caddyfile="${GW_CADDYFILE}" \
  WFV_duckdns_api_token="${DUCKDNS_API_TOKEN:-}" \
  WFV_smtp_host="${SMTP_HOST:-}" \
  WFV_smtp_port="${SMTP_PORT:-587}" \
  WFV_smtp_username="${SMTP_USERNAME:-}" \
  WFV_smtp_password="${SMTP_PASSWORD:-}" \
  WFV_smtp_starttls="${SMTP_STARTTLS:-false}" \
  WFV_smtp_from="${SMTP_FROM:-}" \
  WFV_signin_smtp_host="${SIGNIN_SMTP_HOST:-}" \
  WFV_signin_smtp_port="${SIGNIN_SMTP_PORT:-587}" \
  WFV_signin_smtp_username="${SIGNIN_SMTP_USERNAME:-}" \
  WFV_signin_smtp_password="${SIGNIN_SMTP_PASSWORD:-}" \
  WFV_signin_smtp_starttls="$([ -n "${SIGNIN_SMTP_HOST:-}" ] && printf '%s' "${SIGNIN_SMTP_STARTTLS:-true}" || printf true)" \
  WFV_signin_smtp_from="${SIGNIN_SMTP_FROM:-}" \
  WFV_compose_profiles="${COMPOSE_PROFILES:-}" \
  WFV_ops_alert_email="${OPS_ALERT_EMAIL}" \
  WFV_ops_alert_from="${OPS_ALERT_FROM:-}" \
  WFV_ops_heartbeat_url="${OPS_HEARTBEAT_URL:-}" \
  WFV_gateway_trusted_proxies="${GATEWAY_TRUSTED_PROXIES:-}" \
  WFV_gateway_rate_limits="${GATEWAY_RATE_LIMITS:-auto}" \
  WFV_gateway_per_address_limits="${GATEWAY_PER_ADDRESS_LIMITS:-off}" \
  WFV_gateway_limit_exempt="${GATEWAY_LIMIT_EXEMPT:-}" \
  WFV_gateway_limit_sign_in_per_20s="${GATEWAY_LIMIT_SIGN_IN_PER_20S:-}" \
  WFV_gateway_limit_public_per_20s="${GATEWAY_LIMIT_PUBLIC_PER_20S:-}" \
  WFV_gateway_limit_other_per_5s="${GATEWAY_LIMIT_OTHER_PER_5S:-}" \
  WFV_client_addresses_confirmed="${CLIENT_ADDRESSES_CONFIRMED:-}" \
  WFV_sign_in_workplace_source_limit="${SIGN_IN_WORKPLACE_SOURCE_LIMIT:-}" \
  WFV_sign_in_workplace_network_limit="${SIGN_IN_WORKPLACE_NETWORK_LIMIT:-}" \
  WFV_ai_test_services="${AI_TEST_SERVICES:-false}" \
  WFV_max_body_bytes="${WORKFORCE_MAX_BODY_BYTES:-}" \
  WFV_brand_product_name="${BRAND_PRODUCT_NAME:-Workforce}" \
  WFV_brand_logo_file="${BRAND_LOGO_FILE:-logo.png}" \
  WFV_ai_provider="${AI_PROVIDER:-}" \
  WFV_ai_endpoint="${AI_ENDPOINT:-}" \
  WFV_ai_model="${AI_MODEL:-}" \
  WFV_ai_region="${AI_REGION:-}" \
  WFV_ai_locked="${AI_LOCKED:-false}" \
  WFV_ai_allowed_providers="${AI_ALLOWED_PROVIDERS:-}" \
  WFV_ai_trusted_endpoints="${AI_TRUSTED_ENDPOINTS:-}" \
  WFV_hosted="${WORKFORCE_HOSTED:-false}" \
  WFV_server_health_visible="${WORKFORCE_SERVER_HEALTH_VISIBLE:-true}" \
  WFV_server_actions_visible="${WORKFORCE_SERVER_ACTIONS:-true}" \
  WFV_server_actions="${SERVER_ACTIONS:-on}" \
  WFV_server_actions_plain_relay="${SERVER_ACTIONS_PLAIN_RELAY:-}" \
  WFV_admin_recovery_email="${ADMIN_RECOVERY_EMAIL:-}" \
  WFV_webmail_hostname="${WEBMAIL_HOSTNAME:-}" \
  WFV_webmail_url="${WEBMAIL_URL:-}" \
  WFV_mail_hostname="${MAIL_HOSTNAME:-}" \
  WFV_mail_server_url="${MAIL_SERVER_URL:-}" \
  WFV_mail_tls_verify="${MAIL_TLS_VERIFY:-}" \
  WFV_mail_sign_in_allow_invalid_certs="${MAIL_SIGN_IN_ALLOW_INVALID_CERTS:-}" \
  WFV_mail_relay_host="${MAIL_RELAY_HOST:-}" \
  WFV_mail_relay_port="${MAIL_RELAY_PORT:-}" \
  WFV_mail_relay_user="${MAIL_RELAY_USER:-}" \
  WFV_mail_relay_implicit_tls="${MAIL_RELAY_IMPLICIT_TLS:-}" \
  WFV_mail_relay_spf_include="${MAIL_RELAY_SPF_INCLUDE:-}" \
  WFV_feedback_installation="${FEEDBACK_INSTALLATION:-}" \
  WFV_feedback_github_repo="${FEEDBACK_GITHUB_REPO:-}" \
  WFV_feedback_github_app_id="${FEEDBACK_GITHUB_APP_ID:-}" \
  WFV_feedback_github_installation_id="${FEEDBACK_GITHUB_INSTALLATION_ID:-}" \
  WFV_feedback_engineer_login="${FEEDBACK_ENGINEER_LOGIN:-}" \
  WFV_keep_env="$([ "${RECOVERING}" -eq 1 ] && echo true || echo false)" \
  WFV_backup_target="${BACKUP_TARGET:-}" \
  WFV_backup_encrypt_recipient="${BACKUP_ENCRYPT_RECIPIENT:-}" \
  WFV_docker_sock="${ANSIBLE_SOCK}" \
  python3 -c 'import json,os,sys; json.dump({k[4:]: v for k, v in os.environ.items() if k.startswith("WFV_")}, sys.stdout)' \
    > "$VARS_FILE"

  # Full, unfiltered playbook output is kept on disk (the console view below
  # collapses retry noise) so a failure is always diagnosable after the fact.
  mkdir -p logs
  INSTALL_LOG="logs/install-$(date +%Y%m%d-%H%M%S).log"
  : > "$INSTALL_LOG"; chmod 600 "$INSTALL_LOG"
  set +e
  ansible-playbook -i inventories/local/hosts.yml ansible/site.yml \
    --connection=local -e "ansible_connection=local" \
    -e "@${VARS_FILE}" 2>&1 \
  | tee -a "$INSTALL_LOG" \
  | awk '
    {
      raw = $0; line = raw
      gsub(/\033\[[0-9;]*m/, "", line)          # tolerate TTY color codes
      if (line !~ /^FAILED - RETRYING: \[/) { cur = ""; print raw; next }
      ts = substr(line, index(line, "]: ") + 3)
      lp = index(ts, " ("); if (lp == 0) { print raw; next }
      task = substr(ts, 1, lp - 1)
      rest = substr(ts, lp + 2)
      left = substr(rest, 1, index(rest, " ") - 1) + 0
      if (task != cur) { cur = task; seen = 0; start = left }
      seen++
      if (seen == 1 || seen % 10 == 0)
        printf "  [wait] %s — polling (%d/%d)\n", task, seen, start
      next
    }'
  ANSIBLE_RC=${PIPESTATUS[0]}
  set -e

  rm -f "$VARS_FILE"
  if [ -n "$ticker_pid" ]; then
    kill "$ticker_pid" 2>/dev/null; wait "$ticker_pid" 2>/dev/null || true
  fi
  trap - EXIT

  if [ "$ANSIBLE_RC" -ne 0 ]; then
    FAILED_TASK="$(awk '/^TASK \[/ { t = $0 } /^(fatal|failed):|FAILED!/ { f = t } END { print f }' "$INSTALL_LOG")"
    ADMIN_WORDS=""
    case "$(admin_pending)" in
      generated) [ ! -s "$ADMIN_RECORD" ] || ADMIN_WORDS="
     The administrator password generated at install is kept in secrets/initial-admin-password,
     and resuming uses that same one." ;;
      typed) ADMIN_WORDS="
     The administrator password you typed is not kept anywhere: resuming asks for it again." ;;
    esac
    fail "The platform did not converge (ansible exit ${ANSIBLE_RC}).
     Failed task : ${FAILED_TASK:-unknown — see the log}
     Full log    : $(pwd)/${INSTALL_LOG}
     Fix the cause, then resume (safe — already-converged steps are skipped):
       cd $(pwd) && ${RESUME_CMD}${ADMIN_WORDS}"
  fi
  # Converged, so the sign-in server has `admin`: no resume needs the first password from here on.
  rm -f "$ADMIN_PENDING"
  # The playbook applies this too. Here as well, so that whatever made a secret, it ends readable.
  # A file this account can't change shouldn't stop an install: the doctor's "app secrets" row names it.
  secret_modes || warn "Some secret files' modes couldn't be set; ./bin/doctor.sh will say if it matters."
}

# registry_login USER TOKEN — on stdin, so the token is on no command line.
registry_login() {
  printf '%s\n' "$2" | sudo -u "$SERVICE_USER" env HOME="/home/${SERVICE_USER}" \
    docker login ghcr.io -u "$1" --password-stdin
}

# registry_login_note — after a login: Docker's warning about unencrypted credentials, in plain words (Workforce
# issue 550). A credential helper needs a desktop keyring or a GPG key to unlock, which a server updating itself
# unattended doesn't have, so the token stays in the file, closed to everyone but its owner.
registry_login_note() {
  local cfg="/home/${SERVICE_USER}/.docker/config.json"
  chmod 600 "$cfg" 2>/dev/null || true
  echo "   About Docker's warning that the credentials are stored unencrypted: that's expected here."
  echo "   What it keeps is the GitHub token you just gave, in ${cfg}."
  echo "   Only ${SERVICE_USER} and root can read that file (mode 600), as with the other secrets."
  echo "   Updates use it to fetch new images. To replace it, make a new token, then as ${SERVICE_USER}:"
  echo "   docker login ghcr.io -u <github-user>, and delete the old token on GitHub"
  echo "   (RUNBOOK, \"Replacing the GitHub token\")."
}

bootstrap() {
  # Root phase only. Runs once; hands over to the service user.
  if [ "$(id -u)" -ne 0 ]; then
    return 0
  fi

  echo ""
  echo "Setting up a service user (the system is never operated as root)…"
  SERVICE_USER="${SERVICE_USER:-workforce_app_sa}"
  if id "$SERVICE_USER" >/dev/null 2>&1; then
    echo "   user '$SERVICE_USER' already exists."
  else
    adduser --disabled-password --gecos "Workforce service account,,," "$SERVICE_USER"
    usermod -aG sudo "$SERVICE_USER"
    echo "   user '$SERVICE_USER' created (sudo member)."
    if [ "${RECOVERING}" -eq 1 ]; then
      echo "   No password set on it yet, so that this asks nothing: passwd $SERVICE_USER, when things are back."
    else
      while true; do
        if passwd "$SERVICE_USER"; then break; fi
        echo "   Passwords did not match or were rejected — try again."
      done
      echo "   Service account password set."
    fi
  fi

  TARGET="${WORKFORCE_TARGET:-/opt/workforce-deploy}"   # the variable is for bin/tests/recovery-test.sh
  CURRENT="$(cd "$(dirname "$0")/.." && pwd)"
  if [ "$CURRENT" != "$TARGET" ]; then
    # Legacy migration path: bootstrap now clones STRAIGHT to $TARGET, so this
    # only fires when an old staged clone (e.g. /root/workforce-deploy) runs me.
    # Sync the code (never lose a directory the old itemised copy missed);
    # untracked state (.env, secrets/, backups/) in $TARGET always survives.
    echo "Relocating the deployment bundle to $TARGET…"
    mkdir -p "$TARGET"
    cp -a "$CURRENT/." "$TARGET/"
    cd "$TARGET"
  fi
  # Out-of-band host files staged by bootstrap.py into the LOGIN user's home
  # (TLS_MODE=certs ships tls.crt/tls.key/ca.crt there; sftp cannot write to
  # /opt before the service user exists). Moved in BEFORE the ownership pass
  # below, so the tree ends up owned by $SERVICE_USER in one place. Absent
  # directory (prod / plain runs) is a no-op.
  mkdir -p secrets/tls
  if [ -d "${HOME}/tls-upload" ]; then
    mv -f "${HOME}"/tls-upload/tls.crt "${HOME}"/tls-upload/tls.key \
          "${HOME}"/tls-upload/ca.crt secrets/tls/ 2>/dev/null || true
    rmdir "${HOME}/tls-upload" 2>/dev/null || true
    echo "Staged TLS files moved into secrets/tls."
  fi
  chown -R "$SERVICE_USER:$SERVICE_USER" "$TARGET"

  if [ "${SYSTEM_DOCKER}" -eq 1 ]; then
    echo "Installing Docker (system daemon — --system-docker requested)…"
    command -v docker >/dev/null 2>&1 || curl -fsSL https://get.docker.com | sh
    usermod -aG docker "$SERVICE_USER" 2>/dev/null || true
    mkdir -p "/home/${SERVICE_USER}/.docker"
    chown -R "$SERVICE_USER:$SERVICE_USER" "/home/${SERVICE_USER}/.docker"
  elif command -v dockerd-rootless-setuptool.sh >/dev/null 2>&1 \
       && sudo -u "$SERVICE_USER" env HOME="/home/${SERVICE_USER}" \
            XDG_RUNTIME_DIR="/run/user/$(id -u "$SERVICE_USER")" \
            systemctl --user is-active docker >/dev/null 2>&1; then
    echo "Rootless Docker is already active for $SERVICE_USER."
  else
    echo "Installing Docker (rootless mode for $SERVICE_USER)…"
    command -v docker >/dev/null 2>&1 || curl -fsSL https://get.docker.com | sh
    usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$SERVICE_USER"
    loginctl enable-linger "$SERVICE_USER"
    apt-get -qq install -y uidmap dbus-user-session slirp4netns >/dev/null 2>&1 || true
    # 25: staff email's SMTP port (bin/staff-mail.sh); 80/443: the gateway.
    sysctl -w net.ipv4.ip_unprivileged_port_start=25 >/dev/null
    if grep -q "ip_unprivileged_port_start" /etc/sysctl.conf 2>/dev/null; then
      sed -i 's/^net.ipv4.ip_unprivileged_port_start=.*/net.ipv4.ip_unprivileged_port_start=25/' /etc/sysctl.conf
    else
      echo "net.ipv4.ip_unprivileged_port_start=25" >> /etc/sysctl.conf
    fi
    if ! sudo -u "$SERVICE_USER" env HOME="/home/${SERVICE_USER}" \
        XDG_RUNTIME_DIR="/run/user/$(id -u "$SERVICE_USER")" \
        dockerd-rootless-setuptool.sh install; then
      fail "Rootless Docker setup failed. If this kernel lacks unprivileged user
     namespaces (some OpenVZ/LXC images), re-run with --system-docker."
    fi
    # Real client addresses: the default port driver shows every client as the Docker gateway, which
    # would put a meaningless address on signature certificates, in the audit and in mail filtering.
    mkdir -p "/home/${SERVICE_USER}/.config/systemd/user/docker.service.d"
    cat > "/home/${SERVICE_USER}/.config/systemd/user/docker.service.d/source-ip.conf" <<'DROPIN'
[Service]
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=slirp4netns
DROPIN
    chown -R "$SERVICE_USER:$SERVICE_USER" "/home/${SERVICE_USER}/.config/systemd/user/docker.service.d"
    sudo -u "$SERVICE_USER" env HOME="/home/${SERVICE_USER}" \
      XDG_RUNTIME_DIR="/run/user/$(id -u "$SERVICE_USER")" \
      systemctl --user daemon-reload
    sudo -u "$SERVICE_USER" env HOME="/home/${SERVICE_USER}" \
      XDG_RUNTIME_DIR="/run/user/$(id -u "$SERVICE_USER")" \
      systemctl --user enable docker
    sudo -u "$SERVICE_USER" env HOME="/home/${SERVICE_USER}" \
      XDG_RUNTIME_DIR="/run/user/$(id -u "$SERVICE_USER")" \
      systemctl --user restart docker
    mkdir -p "/home/${SERVICE_USER}/.docker"
    chown -R "$SERVICE_USER:$SERVICE_USER" "/home/${SERVICE_USER}/.docker"
    cat > "/home/${SERVICE_USER}/.profile.d-docker" <<PROF
export DOCKER_HOST=unix:///run/user/$(id -u "$SERVICE_USER")/docker.sock
export XDG_RUNTIME_DIR=/run/user/$(id -u "$SERVICE_USER")
PROF
    if ! grep -q "profile.d-docker" "/home/${SERVICE_USER}/.bashrc" 2>/dev/null; then
      echo '. "$HOME/.profile.d-docker"' >> "/home/${SERVICE_USER}/.bashrc"
    fi
    chown "$SERVICE_USER:$SERVICE_USER" "/home/${SERVICE_USER}/.bashrc" "/home/${SERVICE_USER}/.profile.d-docker"
  fi

  if [ "${RECOVERING}" -eq 1 ] && [ -s secrets/.recover-registry ] \
     && ! sudo -u "$SERVICE_USER" sh -c 'grep -q ghcr.io ~/.docker/config.json' 2>/dev/null; then
    # Asked for by bin/recover.sh at the start, so that nobody has to wait around to answer it.
    { IFS= read -r GH_USER; IFS= read -r GH_TOKEN; } < secrets/.recover-registry
    rm -f secrets/.recover-registry
    registry_login "$GH_USER" "$GH_TOKEN" \
      || fail "The image registry refused that GitHub token. It needs read:packages. Run ${RESUME_CMD}."
    registry_login_note
  elif ! sudo -u "$SERVICE_USER" sh -c 'grep -q ghcr.io ~/.docker/config.json' 2>/dev/null; then
    echo ""
    echo "The container images are pulled from GitHub's registry (private while"
    echo "licensing is in development). A GitHub personal access token with"
    echo "read:packages is required (Settings -> Developer settings -> Tokens classic)."
    echo "Give it read:packages and nothing else, and an expiry date: this server keeps it."
    printf "GitHub username [marlon-thomas]: "
    read -r GH_USER
    GH_USER="${GH_USER:-marlon-thomas}"
    read_mandatory GH_TOKEN "GitHub token (read:packages): " silent
    until registry_login "$GH_USER" "$GH_TOKEN"; do
      echo "   Login failed — the token needs read:packages scope."
      read_mandatory GH_TOKEN "GitHub token (read:packages): " silent
    done
    registry_login_note
  fi

  echo ""
  # Ansible for the service-user phase: Ubuntu/Debian ship no pip and the
  # service user cannot apt-install (PEP 668). Root installs ansible-core
  # once here — covers both the fresh-install and already-active paths.
  if ! command -v ansible-playbook >/dev/null 2>&1; then
    echo "Installing ansible-core (one-time, via the system package manager)…"
    if command -v apt-get >/dev/null 2>&1; then
      apt-get install -y -qq ansible-core >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q ansible-core >/dev/null 2>&1 || true
    fi
  fi
  # Truststore for the api/worker JVMs: without this file docker creates a
  # DIRECTORY at the bind-mount source (classic bind-mount behaviour) and
  # the container entrypoint skips its -Djavax.net.ssl.trustStore wiring.
  # Content = the api image's own default cacerts (identical to what the JVM
  # would use anyway; exists so the mount is a real file).
  if [ -d secrets/api-truststore.jks ]; then rm -rf secrets/api-truststore.jks; fi
  # Socket via the shared helper: rootless (just set up above) or, under
  # --system-docker, /var/run/docker.sock — the old hard-coded runtime-dir
  # path pointed at a daemon that does not exist in system-docker mode.
  SU_SOCK="$(docker_socket || echo "/run/user/$(id -u "$SERVICE_USER")/docker.sock")"
  DSU="sudo -u $SERVICE_USER env HOME=/home/$SERVICE_USER \
    XDG_RUNTIME_DIR=/run/user/$(id -u $SERVICE_USER) \
    DOCKER_HOST=unix://${SU_SOCK}"
  # Root phase: API_IMAGE is not loaded yet — use the literal published
  # repository, and the version settled at the start (INSTALL_VERSION, the one the
  # service phase pins). Like every Workforce image, used only by the digest the
  # release key signed (Workforce issue 422), checked and pulled as the service
  # user, whose login it needs.
  SUITE_IMAGE=""
  if [ ! -f secrets/api-truststore.jks ] || [ -s secrets/tls/ca.crt ]; then
    SUITE_IMAGE="$($DSU bash ./bin/verify-image.sh "${INSTALL_VERSION}" ghcr.io/marlon-thomas/workforce-suite)" \
      || fail "${INSTALL_VERSION} is refused: the reason is just above. No Workforce image was used.
     Resume after fixing: ${RESUME_CMD}"
  fi
  if [ ! -f secrets/api-truststore.jks ]; then
    echo "Creating the JVM truststore (secrets/api-truststore.jks)…"
    CID=$($DSU docker create --entrypoint sh "${SUITE_IMAGE}" 2>/dev/null || true)
    if [ -n "${CID}" ]; then
      $DSU docker cp "${CID}:/opt/java/openjdk/lib/security/cacerts" \
        secrets/api-truststore.jks >/dev/null 2>&1 \
        || echo "  (cacerts copy failed — the api keeps its default trust store)"
      $DSU docker rm "${CID}" >/dev/null 2>&1 || true
    fi
    chown "$SERVICE_USER:$SERVICE_USER" secrets/api-truststore.jks 2>/dev/null || true
    chmod 644 secrets/api-truststore.jks 2>/dev/null || true
  fi
  # TLS_MODE=certs: the api JVM fetches OIDC discovery over HTTPS from the
  # PUBLIC issuer URL (it is baked into tokens and must match the browser's
  # view), so the gateway presents the local test CA — import its root into
  # the JVM truststore. Idempotent: "alias exists" counts as done. Recreate
  # api/worker only on a fresh import (bind-mounted file changes do not reach
  # a running container's inode, and `restart` is not enough).
  if [ -s secrets/tls/ca.crt ] && [ -f secrets/api-truststore.jks ]; then
    if $DSU docker run --rm --entrypoint sh \
        -v "$PWD/secrets:/s:Z" "${SUITE_IMAGE}" \
        -c 'keytool -importcert -noprompt -alias care-angels-test-ca \
            -file /s/tls/ca.crt -keystore /s/api-truststore.jks \
            -storepass changeit' >/dev/null 2>&1; then
      echo "Imported the test root CA into the JVM truststore; recreating api/worker…"
      chown "$SERVICE_USER:$SERVICE_USER" secrets/api-truststore.jks 2>/dev/null || true
      chmod 644 secrets/api-truststore.jks 2>/dev/null || true
      $DSU docker compose -f compose.yaml --env-file .env \
        up -d --force-recreate api worker >/dev/null 2>&1 || true
    fi
  fi

  # Base packages the playbook's common role would install in the
  # root-driven model — the local model skips that role, so root does it.
  echo "Ensuring base packages (git, curl, tar, unzip, ca-certificates, openssl)…"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get install -y -qq git curl tar unzip ca-certificates openssl >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q git curl tar unzip ca-certificates openssl >/dev/null 2>&1 || true
  fi

  # The questions are what open the firewall on a fresh install, and they're not being asked.
  if [ "${RECOVERING}" -eq 1 ]; then
    open_port 80
    open_port 443
    case ",$(env_get COMPOSE_PROFILES .env)," in *,staffmail,*) open_port 25 ;; esac
  fi

  echo "Bootstrap complete. Continuing as '$SERVICE_USER' from $TARGET…"
  # Forward the environment selection — without it the service-user phase
  # loses the env-file prefill (domain, subdomains, TLS mode) entirely.
  FLAGS=""
  [ -n "${ENV_NAME_ARG}" ] && FLAGS="--env ${ENV_NAME_ARG}"
  [ "${HOSTED}" -eq 1 ] && FLAGS="${FLAGS} --hosted"
  # The version settled at the start (checked there: plain characters only), so both phases install the same one.
  FLAGS="${FLAGS} --version ${INSTALL_VERSION}"
  [ "${SMOKE}" -eq 1 ] && FLAGS="${FLAGS} --smoke"
  [ "${SYSTEM_DOCKER}" -eq 1 ] && FLAGS="${FLAGS} --system-docker"
  [ "${RECOVERING}" -eq 1 ] && FLAGS="${FLAGS} --recovering"
  # shellcheck disable=SC2086
  exec sudo -u "$SERVICE_USER" bash "$TARGET/bin/install.sh" $FLAGS
}

# recovering_on_this_host — bin/recover.sh put back another machine's .env. What in it depends on this
# machine, and what the questions would have checked on a fresh install.
recovering_on_this_host() {
  local sock
  # The backup container mounts this socket. Ansible would set it, but it isn't rendering .env here.
  sock="$(docker_socket || echo "/run/user/$(id -u)/docker.sock")"
  if [ "${DOCKER_SOCK:-}" != "$sock" ]; then
    env_set DOCKER_SOCK "$sock" .env
    DOCKER_SOCK="$sock"
    say "This machine's Docker socket is now in .env."
  fi
  mkdir -p backups actions/requests actions/results
  # .env doesn't hold TLS_MODE, and the environment file that set it may not be here: what the gateway
  # was running with says.
  case "${GATEWAY_CADDYFILE:-}" in
    *duckdns*) TLS_MODE=dns01 ;;
    *localca*) TLS_MODE=certs ;;
    ?*)        TLS_MODE=http01 ;;
  esac
  case "${TLS_MODE:-http01}" in
    dns01|certs) ;;   # certificates don't depend on these names pointing here
    *)
      PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')"
      say "Checking that ${APP_HOSTNAME} and ${AUTH_HOSTNAME} point at this machine (${PUBLIC_IP}): certificates depend on it…"
      for i in $(seq 1 60); do
        verify_dns && break
        [ "$i" = 60 ] && fail "DNS still doesn't point here. Change the A records for ${APP_HOSTNAME} and
       ${AUTH_HOSTNAME} to ${PUBLIC_IP} at your domain provider, then run ${RESUME_CMD}."
        sleep 15
      done ;;
  esac
}

resume_or_start() {
  # Environment defaults (from --env or environments/<name>.env): pre-fills the
# domain so prompt 1 only needs Enter in known environments.
if [ -n "${ENV_NAME_ARG}" ] && [ -f "environments/${ENV_NAME_ARG}.env" ]; then
  say "Loading environment: ${ENV_NAME_ARG} (environments/${ENV_NAME_ARG}.env)"
  # shellcheck disable=SC1091
  # shellcheck disable=SC1090  # chosen at run time
  . "environments/${ENV_NAME_ARG}.env"
fi
# The hosted platform's few differences, on top of prod.env (Workforce ADR-0008, issue 341).
if [ "${HOSTED}" -eq 1 ]; then
  say "Loading the hosted platform's settings (environments/hosted.env)"
  # shellcheck source=../environments/hosted.env
  . environments/hosted.env
fi
# The version settled at the start, whatever the files just read say (they can only agree or be older).
APP_VERSION="${INSTALL_VERSION}"

if [ -f .env ]; then
    warn "This deployment is already configured (.env exists) — resuming…"
    # The handover from root doesn't carry SERVICE_USER into this shell.
    SERVICE_USER="${SERVICE_USER:-workforce_app_sa}"
    # A line bash can't read would stop it here with a puzzling error: say which, as update.sh does.
    # shellcheck source=lib/env-file.sh
    . ./bin/lib/env-file.sh
    ENV_PROBLEM="$(env_file_problem .env)"
    [ -z "$ENV_PROBLEM" ] || fail "Nothing was changed: ${ENV_PROBLEM}"
    # shellcheck disable=SC1091
    . ./.env
    APP_VERSION="${INSTALL_VERSION}"   # .env's own, settled at the start
    if [ "${API_IMAGE}" = "ghcr.io/careangels/workforce-suite" ]; then
      sed -i 's|^API_IMAGE=.*|API_IMAGE=ghcr.io/marlon-thomas/workforce-suite|' .env
      API_IMAGE="ghcr.io/marlon-thomas/workforce-suite"
      warn "Migrated the image registry path in .env (early placeholder)."
    fi
    [ "${RECOVERING}" -eq 0 ] || recovering_on_this_host
    # The test inbox is for the TEST appliance only (bin/lib/prod-guards.sh), on a resume too.
    # shellcheck source=lib/prod-guards.sh
    . ./bin/lib/prod-guards.sh
    prod_guard_start "${ENV_NAME:-prod}" "${TEST_INBOX:-}" "${TEST_INBOX_HOSTNAME:-}" "${COMPOSE_PROFILES:-}" || exit 1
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
    # ADMIN_PASSWORD for the playbook. The blueprint's user entry is state:created: it only applies to a NEW user
    # and never reverts an existing admin password. While the first install hasn't made `admin` (ADMIN_PENDING),
    # its password is needed: the one it generated and saved (Workforce issue 554), or the one typed, asked for
    # again, before anything else here. Otherwise a random value, which a server already installed never uses:
    # never the record, which would end up in the blueprint file (review of issue 554). Not shown here.
    RESUME_ASKED=0
    case "$(admin_pending)" in
      "") ADMIN_PASSWORD="$(openssl rand -base64 18)" ;;
      *)
        if [ "$(admin_pending)" != generated ] || ! admin_record_read ADMIN_PASSWORD; then
          say "This server's first install stopped before it finished, and the administrator password chosen for it
    isn't kept here (one you type never is). Type it again: if that install stopped before it made the administrator,
    this is the password the administrator gets. If it got further, the one chosen then stays, whatever you answer."
          ask_admin_password "     Administrator password (Enter = generate one instead): " \
            || fail "No answer to the administrator password question, so nothing was changed. Run ${RESUME_CMD} in a terminal."
          RESUME_ASKED=1
        fi ;;
    esac
    preflight_network
    preflight_and_pull
    run_ansible_site
    # doctor exits non-zero only on FAIL rows (WARN rows never count), so a
    # red health check is a failed install, not a footnote.
    # --gate: operational checks (backup age, disk, staff mail, notifications) are WARN at most.
    DOCTOR_ARGS="--gate"; [ "${SMOKE}" -eq 1 ] && DOCTOR_ARGS="--gate --smoke"
    # shellcheck disable=SC2086
    ./bin/doctor.sh $DOCTOR_ARGS || fail "Health check failed after converging — see the FAIL rows above.
     Resume after fixing: cd $(pwd) && ${RESUME_CMD}"
    echo ""
    # Resume never changes the admin password, and asks for it only when a first install stopped before it made
    # `admin` with a typed one; if the original was auto-generated it lives in the recoverable file (#15). Where it
    # is, never what it is: a first install that stopped part-way never showed it, and the file is how to read it
    # (issue 554).
    [ -f secrets/initial-admin-password ] && \
      echo "  (the administrator password generated at install, unless you changed it: cat ./secrets/initial-admin-password;
   store it somewhere safe, then delete that file)"
    [ "${RESUME_ASKED}" -eq 1 ] && [ "${GENERATED_ADMIN:-1}" -eq 0 ] && \
      echo "  (sign in as admin with the administrator password you typed)"
    echo "Re-run ./bin/update.sh <version> to change versions."
    exit 0
  fi

  [ "${RECOVERING}" -eq 0 ] || fail "--recovering needs the .env that bin/recover.sh puts back."
  [ -f compose.yaml ] || fail "compose.yaml not found — run me from the deployment bundle directory."
  [ -f ansible/site.yml ] || fail "ansible/site.yml not found — the bundle is incomplete."
  preflight_network
}

# ============================================================ main

bootstrap
resume_or_start

# ---------------------------------------------------------------- the six questions
PUBLIC_IP="$(curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')"
if [ -n "${BASE_DOMAIN:-}" ]; then
  echo "1/6  Organisation web domain (from environment file): ${BASE_DOMAIN}"
else
  read_mandatory BASE_DOMAIN "1/6  What is your organisation's web domain? (e.g. carehome.org.uk): "
fi
BASE_DOMAIN="${BASE_DOMAIN#http://}"; BASE_DOMAIN="${BASE_DOMAIN#https://}"
BASE_DOMAIN="${BASE_DOMAIN%/}"
case "$BASE_DOMAIN" in
  workforce.*|auth.*) BASE_DOMAIN="${BASE_DOMAIN#*.}" ;;
esac
APP_SUB="${WF_SUBDOMAIN:-workforce}"
AUTH_SUB="${AUTH_SUBDOMAIN:-auth}"
APP_HOSTNAME="${APP_SUB}.${BASE_DOMAIN}"
AUTH_HOSTNAME="${AUTH_SUB}.${BASE_DOMAIN}"
echo "     The app will be served at:  ${APP_HOSTNAME}"
echo "     Sign-in will be served at:  ${AUTH_HOSTNAME}"

if [ "${SMOKE}" -eq 0 ]; then
  say "Opening the firewall for the web (80/tcp, 443/tcp)…"
  open_port 80
  open_port 443
  case "${TLS_MODE:-http01}" in
    dns01)
      # Certificates come via the DuckDNS API (DNS-01): no A records are needed
      # for issuance, and reachability is provided by Tailscale rather than a
      # public IP. The hostname may legitimately resolve to a 100.x tailnet
      # address, so the HTTP-01 DNS check would be wrong here — skip it.
      say "TLS_MODE=dns01: certificates will be issued via the DuckDNS API —
        no A records needed. Reachability comes from Tailscale (the VM's
        tailnet address must be in the DuckDNS A record for the hostnames
        you will browse from)."
      DUCKDNS_API_TOKEN=""
      TOKEN_FILE="${DUCKDNS_TOKEN_FILE:-}"
      if [ -n "${TOKEN_FILE}" ] && [ -f "${TOKEN_FILE/#\~/$HOME}" ]; then
        # shellcheck disable=SC1090  # chosen at run time
        . "${TOKEN_FILE/#\~/$HOME}"
        DUCKDNS_API_TOKEN="${DUCKDNS_TOKEN:-}"
        [ -n "${DUCKDNS_API_TOKEN}" ] && say "DuckDNS token loaded from ${TOKEN_FILE}."
      fi
      if [ -z "${DUCKDNS_API_TOKEN}" ]; then
        read_mandatory DUCKDNS_API_TOKEN \
          "     DuckDNS API token (for certificate issuance): " silent
      fi ;;
    certs)
      # TEST ENVIRONMENT ONLY: TLS terminates on a leaf issued by the
      # workstation's private CA (bin/gen-test-ca.sh). No public CA, no ACME,
      # no rate limits, no A records — browsers trust it once the root is
      # imported on each machine. Production never reaches this branch.
      # (The root phase already moved tls.crt/tls.key from the bootstrap
      # upload dir into secrets/tls, or they survive there from a resume.)
      say "TLS_MODE=certs: using a locally-issued certificate (private test CA)."
      if [ ! -s secrets/tls/tls.crt ] || [ ! -s secrets/tls/tls.key ]; then
        fail "secrets/tls/tls.crt|key not found — bootstrap.py normally ships them
       from the workstation's CA dir. Fix: run ./bin/gen-test-ca.sh on the
       workstation, then re-run bootstrap.py --env <name> (it uploads to
       \$HOME/tls-upload and the installer moves them into place)."
      fi ;;
    *)
      say "Checking that both addresses point at this machine (this can take a few minutes
      on a fresh domain — create TWO 'A' records: ${APP_HOSTNAME} and ${AUTH_HOSTNAME}
      -> ${PUBLIC_IP})…"
      for i in $(seq 1 60); do
        verify_dns && break
        [ "$i" = 60 ] && fail "DNS still not pointing here. At your domain provider create
       two 'A' records: ${APP_HOSTNAME} -> ${PUBLIC_IP} and ${AUTH_HOSTNAME} -> ${PUBLIC_IP},
       then re-run me."
        sleep 15
      done ;;
  esac
else
  warn "--smoke: DNS verification skipped."
fi

if [ "${TLS_MODE:-http01}" = "certs" ]; then
  # No ACME account exists in local-CA mode — the notice email is unused.
  ACME_EMAIL="local-ca@invalid"
  say "2/6  Email for certificate notices — skipped (no public CA in test mode)."
else
  read_mandatory ACME_EMAIL "2/6  Email for security-certificate notices: "
fi

ENTER_WORDS="generate a strong one"
admin_record_read EARLIER_ADMIN && ENTER_WORDS="the one generated for an earlier try"
unset EARLIER_ADMIN
ask_admin_password "3/6  Pick a password for the first administrator (Enter = ${ENTER_WORDS}): " \
  || fail "No answer to the administrator password question, so nothing was installed. Run ${RESUME_CMD} in a terminal."
ask_recovery_email

ask_backup_target || fail "No answer to the off-site backup question, so nothing was saved. Run me again."

ask_relay
ask_alert_address

# ---------------------------------------------------------------- secrets + config
say "Generating secrets (they are never displayed)…"
mkdir -p secrets backups blueprints
gen() { [ -s "secrets/$1" ] || openssl rand -base64 32 | tr -d '\n' > "secrets/$1"; }
gen db_password; gen minio_access; gen minio_secret
gen ak_db_password; gen ak_secret
# ADR-0021: the key that encrypts organisations' own AI keys (32 random bytes, base64), and an
# empty server-wide AI key — fill it (and AI_* in .env) to give every organisation an AI service.
gen ai_credential_key
[ -e secrets/ai_api_key ] || : > secrets/ai_api_key
# Reports from inside the app go to GitHub once the installation's App key is put here (feedback-spec).
[ -e secrets/feedback_github_key ] || : > secrets/feedback_github_key
# Staff email (mail-calendar-spec §11): always present so compose finds them, used once staff email is on.
for s in mail_admin_password mail_db_password mail_lookup_key webmail_oidc_secret webmail_des_key; do
  [ -s "secrets/$s" ] || openssl rand -hex 24 | tr -d '\n' > "secrets/$s"
done
[ -e secrets/mail_relay_password ] || : > secrets/mail_relay_password
# Workforce issue 447: the health watch's read-only database role (health-db-init in compose.yaml).
[ -s secrets/health_db_password ] || openssl rand -hex 24 | tr -d '\n' > secrets/health_db_password
[ -e blueprints/webmail-app.yaml ] || printf 'version: 1\nentries: []\n' > blueprints/webmail-app.yaml
{
  echo "secret_key: $(cat secrets/ak_secret)"
  echo "postgresql:"
  echo "  password: $(cat secrets/ak_db_password)"
} > secrets/ak_config.yml
OIDC_CLIENT_ID="workforce-$(openssl rand -hex 4)"
echo "$OIDC_CLIENT_ID" > secrets/oidc_client_id
# The api validates id_tokens against the JWKS over the INTERNAL docker
# network (authentik-server:9000) — the public tailnet route proved
# flaky for the JVM's JWKS fetch (read timeouts mid-hairpin).
printf 'http://authentik-server:9000/application/o/workforce/jwks/' > secrets/oidc_jwks_uri
# Hex-only secret: base64 secrets contain + and = which some HTTP client
# layers URL-encode in transit — authentik then compares the encoded value
# against the raw stored one and rejects every token exchange (observed:
# presented '...%2B...%3D' vs stored '...+...='). Hex has nothing to encode.
openssl rand -hex 32 > secrets/oidc_client_secret
# Web push VAPID pair (#30): P-256, stored as b64url raw point (65B) + scalar (32B)
# exactly as the app's WebPushCrypto reads them. Idempotent like the gen() family —
# regenerating would orphan every browser subscription, so absence-only.
if [ ! -s secrets/push_vapid_public ] || [ ! -s secrets/push_vapid_private ]; then
  VAPID_TMP="$(mktemp)"
  if openssl ecparam -name prime256v1 -genkey -noout -out "$VAPID_TMP" 2>/dev/null \
     && openssl pkey -in "$VAPID_TMP" -pubout -outform DER 2>/dev/null | tail -c 65 \
        | python3 -c 'import sys,base64;sys.stdout.write(base64.urlsafe_b64encode(sys.stdin.buffer.read()).decode().rstrip("="))' > secrets/push_vapid_public \
     && [ -s secrets/push_vapid_public ] \
     && openssl pkey -in "$VAPID_TMP" -text -noout 2>/dev/null | awk '/priv:/{f=1;next} /^pub:/{f=0} f' \
        | tr -d ' :\n' | tail -c 64 \
        | python3 -c 'import sys,base64;sys.stdout.write(base64.urlsafe_b64encode(bytes.fromhex(sys.stdin.read().strip())).decode().rstrip("="))' > secrets/push_vapid_private \
     && [ -s secrets/push_vapid_private ]; then
    echo "  generated web-push VAPID keypair"
  else
    rm -f secrets/push_vapid_public secrets/push_vapid_private
    echo "WARNING: VAPID keypair generation failed - web push stays disabled (email unaffected)" >&2
  fi
  rm -f "$VAPID_TMP"
fi
# Readable inside the containers (the app runs unprivileged), folder closed: bin/lib/common.sh.
secret_modes
# Compose would make these anyway, but as whoever runs the daemon. The helper sets their modes.
mkdir -p actions/requests actions/results

say "Writing configuration…"
# Workforce issue 519: one gateway image, Workforce's own, whatever the TLS mode (common.sh).
GATEWAY_IMAGE_DEFAULT="$GATEWAY_OWN_IMAGE"
GATEWAY_CADDYFILE_DEFAULT="./gateway/Caddyfile"
case "${TLS_MODE:-http01}" in
  dns01) [ "${SMOKE}" -eq 1 ] || GATEWAY_CADDYFILE_DEFAULT="./gateway/Caddyfile.duckdns" ;;
  certs) [ "${SMOKE}" -eq 1 ] || GATEWAY_CADDYFILE_DEFAULT="./gateway/Caddyfile.localca" ;;
esac
# The test inbox is for the TEST appliance only (bin/lib/prod-guards.sh): refuse before anything is written.
# shellcheck source=lib/prod-guards.sh
. ./bin/lib/prod-guards.sh
prod_guard_start "${ENV_NAME:-prod}" "${TEST_INBOX:-}" "${TEST_INBOX_HOSTNAME:-}" "${COMPOSE_PROFILES:-}" || exit 1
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
# Owner-only from the first byte: it holds the relay password and tokens (umask in a subshell of its own).
( umask 077 && cat > .env ) <<ENV
ENV_NAME=${ENV_NAME:-prod}
APP_HOSTNAME=${APP_HOSTNAME}
AUTH_HOSTNAME=${AUTH_HOSTNAME}
ACME_EMAIL=${ACME_EMAIL}
GATEWAY_IMAGE=${GATEWAY_IMAGE_DEFAULT}
GATEWAY_CADDYFILE=${GATEWAY_CADDYFILE_DEFAULT}
DUCKDNS_API_TOKEN=${DUCKDNS_API_TOKEN:-}

DB_NAME=workforce
DB_USER=workforce_app

MINIO_BUCKET=workforce-evidence

AK_DB_NAME=authentik
AK_DB_USER=authentik

OIDC_ISSUER=https://${AUTH_HOSTNAME}/application/o/workforce/

API_IMAGE=ghcr.io/marlon-thomas/workforce-suite
APP_VERSION=${APP_VERSION}

# ADR-0026: the emergency administrator's recovery email, OUTSIDE this server.
ADMIN_RECOVERY_EMAIL=${ADMIN_RECOVERY_EMAIL:-}

BACKUP_TARGET=${BACKUP_TARGET}
# The public half of the age key off-site copies are encrypted to; the private half stays off this
# server. With a target and no usable recipient, nothing goes off-site (RUNBOOK).
BACKUP_ENCRYPT_RECIPIENT=${BACKUP_ENCRYPT_RECIPIENT:-}

# Outgoing email and server alerts, as answered above (Workforce issue 552). Kept here from the start: an install
# that stops before the playbook writes .env, and is run again, still has them. The playbook writes them again.
ENV
chmod 600 .env
# In single quotes, which bash and Docker Compose both read exactly as written. questions.sh refuses a single
# quote, or a backslash at the end, in each answer; only a value from the environment file can have one, and that
# file is read again on a resume. printf is bash's own, so the relay password is on no command line.
for k in SMTP_HOST SMTP_PORT SMTP_USERNAME SMTP_PASSWORD SMTP_STARTTLS SMTP_FROM OPS_ALERT_EMAIL OPS_HEARTBEAT_URL; do
  v="${!k:-}"
  case "$v" in
    *"'"*|*\\) warn "${k} (from the environment file) can't go into .env in single quotes; a resume reads it from that file again." ;;
    *) printf "%s='%s'\n" "$k" "$v" >> .env ;;
  esac
done
unset k v

# Load for the preflight/pull + the ansible extra-vars.
# shellcheck disable=SC1091
. ./.env
preflight_network
preflight_and_pull

# ---------------------------------------------------------------- converge (ansible)
# Everything below is declarative Ansible state (../ansible/): the identity plane
# starts first and the playbook WAITS for the OIDC discovery document to answer 200
# (blueprint applied, provider published) before building the app plane. The api
# boots against a finished issuer — no OIDC race.
run_ansible_site

# ---------------------------------------------------------------- health check
say "Final health check:"
# Captured, not ignored: the admin password below must still be shown/saved
# (it is already live in authentik), THEN a red check fails the install.
DOCTOR_RC=0
# Workforce issue 462: does the sign-in server see each person's own address? Read by the "client addresses" row.
if [ "${SMOKE}" -eq 0 ]; then
  if CA_WORDS="$(client_address_probe)"; then echo "     $CA_WORDS"
  else warn "$CA_WORDS — Workforce's Setup says \"not ready\" until it is fixed: RUNBOOK §7a."; fi
  # Workforce issue 519: per-address limits on only where that check is OK (a first install has no sign-ins yet, so
  # they stay off until ./bin/update.sh or ./bin/gateway-limits.sh runs after people have signed in). Never fails
  # the install: the time and size limits are on whatever it says.
  ./bin/gateway-limits.sh || warn "The gateway's per-address limits weren't checked as they should be: see the lines above (RUNBOOK §7a, \"Flood limits at the gateway\")."
fi
if [ "${SMOKE}" -eq 1 ]; then
  ./bin/doctor.sh --gate --smoke || DOCTOR_RC=$?
else
  ./bin/doctor.sh --gate || DOCTOR_RC=$?
fi

# ---------------------------------------------------------------- summary
OFFSITE_WORDS=""
if [ -n "${BACKUP_TARGET}" ]; then
  if [ -n "${BACKUP_ENCRYPT_RECIPIENT:-}" ]; then OFFSITE_WORDS=" and, encrypted, off-site to ${BACKUP_TARGET}"
  else OFFSITE_WORDS=" (nothing goes off-site until BACKUP_ENCRYPT_RECIPIENT is set in .env)"; fi
fi
cat <<DONE

------------------------------------------------------------------------
  Staff will use:  https://${APP_HOSTNAME}
  First sign-in:   https://${AUTH_HOSTNAME}  (user: admin)
  Then the setup wizard inside the app completes your organisation.

  Backups run nightly to ./backups${OFFSITE_WORDS}.
  Useful commands (from this directory):
    ./bin/doctor.sh    health check (send output to support when something looks wrong)
    ./bin/update.sh    upgrade when a new version is announced
    ./bin/backup.sh    make a backup right now
------------------------------------------------------------------------
DONE

if [ "${GENERATED_ADMIN}" -eq 1 ]; then
  echo "  Your administrator password (shown once — save it now):"
  echo "      ${ADMIN_PASSWORD}"
  echo ""
  # Recoverable record (#15): this banner can scroll away under deploy_to_test's
  # STEP 5 output before an operator ever reads it. Saved 0400 when it was
  # generated, before the playbook ran (admin_record_write, Workforce issue 554),
  # and not written again here: that file is what `admin` was made with.
  # Never leave a silently-garbage record: one cold-boot run left a 2-byte
  # literal backslash-n here (cause not identified). Say so LOUDLY instead.
  [ "${#ADMIN_PASSWORD}" -ge 16 ] || { echo "WARNING: generated admin password looks wrong (len=${#ADMIN_PASSWORD}) — run ./bin/reset-admin.sh after install" >&2; }
  REC_PW=""; admin_record_read REC_PW || REC_PW=""
  [ "$REC_PW" = "$ADMIN_PASSWORD" ] || echo "WARNING: secrets/initial-admin-password doesn't hold the password above — keep the one shown here; if it doesn't sign you in, run ./bin/reset-admin.sh" >&2
  unset REC_PW
  echo "  Also saved to ./secrets/initial-admin-password — move it somewhere safe"
  echo "  and DELETE the file. deploy_to_test reminds you while it is still there."
  echo ""
fi

# Prove the alert path end to end (relay + address) while the operator is still here.
if [ "${DOCTOR_RC}" -eq 0 ] && [ "${SMOKE}" -eq 0 ] && [ -n "${OPS_ALERT_EMAIL:-}" ] && [ -n "${SMTP_HOST:-}" ]; then
  say "Sending a test alert to ${OPS_ALERT_EMAIL}…"
  if ./bin/healthwatch.sh --test; then
    echo "  Check that it arrived. If it didn't, look in spam, then check the relay settings in .env."
  else
    warn "The test alert could not be sent — check the relay settings in .env, then: ./bin/healthwatch.sh --test"
  fi
fi

if [ "${DOCTOR_RC}" -ne 0 ]; then
  fail "Installed, but the final health check is RED (see the FAIL rows above).
     Fix the cause, then resume: cd $(pwd) && ${RESUME_CMD}"
fi
