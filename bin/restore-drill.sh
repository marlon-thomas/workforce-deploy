#!/usr/bin/env bash
# restore-drill.sh — prove a backup archive restores (deployment-spec D-DEP9).
#
# Runs on an operator/CI machine with Incus — NEVER on an appliance. Launches
# a throw-away Incus system container, brings up only the data plane
# (postgres, authentik-postgres, object-storage), restores the archive with
# the SAME bin/restore.sh customers use (--data-only), then checks that every
# part actually landed:
#   app DB      flyway history present (successful migrations > 0)
#   sign-in DB  authentik users present
#   evidence    object count in the bucket == file count in evidence.tar
# The container is deleted afterwards (KEEP=1 keeps it for inspection).
#
#   GHCR_TOKEN_FILE=~/.config/workforce-dev/ghcr-read.token \
#     ./bin/restore-drill.sh backups/2026-10-24_020000.tar.gz
#
# GHCR_TOKEN_FILE: a read:packages token (the MinIO images are private GHCR
# packages). Read from the file and fed to `docker login --password-stdin`
# inside the drill container — never placed on a command line.
# Optional: GHCR_USER (default marlon-thomas), DRILL_IMAGE (default
# images:ubuntu/24.04), DRILL_NAME, KEEP=1.
#
# Where the drill container runs. It needs nesting, which a restricted per-user Incus project
# refuses, and a network address, which a bridge with no working DHCP won't give it:
#   DRILL_INCUS    the incus command to use, e.g. "sudo -n incus --project appliance"
#   DRILL_ADDRESS  a free fixed address, e.g. 10.230.4.57/24, with DRILL_GATEWAY (and DRILL_DNS,
#                  default 1.1.1.1). Unset: the bridge's DHCP.
#
# An encrypted off-site copy (<archive>.tar.gz.age) also needs BACKUP_IDENTITY_FILE, a file holding
# its private key on this machine (or several, as before and after the key was changed: the one that opens
# the copy is used). The key goes to the drill container through stdin only, and the archive is decrypted
# by the same restore.sh customers use.
#
# Exit 0 = PASS. Exit 6 = the key given doesn't open this copy, or can't be read: nothing was tested, and it
# says nothing about the backup. Exit 1 = anything else. Its last line says which: "the backup is NOT restorable" (it
# doesn't restore) and "RESTORE DRILL FAILED" (it restores, but a part is missing) are about the backup; any other
# means that the drill couldn't run. Scheduling (nightly, against the newest off-site archive) is deliberately left to
# the operator — see RUNBOOK.md.
set -euo pipefail
cd "$(dirname "$0")/.."
BUNDLE="$(pwd)"

ARCHIVE="${1:-}"
[ -n "$ARCHIVE" ] && [ -f "$ARCHIVE" ] || { echo "Usage: GHCR_TOKEN_FILE=<file> [BACKUP_IDENTITY_FILE=<file>] ./bin/restore-drill.sh <archive.tar.gz[.age]>"; exit 1; }
ENCRYPTED=0
case "$ARCHIVE" in *.age) ENCRYPTED=1 ;; esac
if [ "$ENCRYPTED" -eq 1 ]; then
  # shellcheck source=lib/common.sh
  . ./bin/lib/common.sh
  IDENTITY_FILE="${BACKUP_IDENTITY_FILE:-}"; IDENTITY_FILE="${IDENTITY_FILE/#\~/$HOME}"
  # Read before anything is started, as restore.sh reads it.
  [ -n "$IDENTITY_FILE" ] && read_age_identity "$IDENTITY_FILE" \
    || { echo "This archive is encrypted: BACKUP_IDENTITY_FILE must name a readable file holding its private key. Nothing was tested."; exit 6; }
fi
[ -n "${GHCR_TOKEN_FILE:-}" ] && [ -r "${GHCR_TOKEN_FILE/#\~/$HOME}" ] \
  || { echo "GHCR_TOKEN_FILE must name a readable file holding a read:packages token."; exit 1; }
read -r -a INCUS_COMMAND <<< "${DRILL_INCUS:-incus}"
command -v "${INCUS_COMMAND[0]}" >/dev/null 2>&1 || { echo "incus is required on this machine."; exit 1; }
incus() { command "${INCUS_COMMAND[@]}" "$@"; }   # `command`: by default that is incus itself, not this function

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31mXX\033[0m %s\n' "$*"; exit 1; }
wrong_key() {
  printf '\033[1;31mXX\033[0m %s\n' "The key you gave doesn't open this copy, so nothing was tested. This says nothing about the backup. Try the key it was made for (an older one if the key has been changed since)."
  exit 6
}

NAME="${DRILL_NAME:-workforce-drill-$(date +%Y%m%d-%H%M%S)}"
IMAGE="${DRILL_IMAGE:-images:ubuntu/24.04}"
W=/opt/workforce-deploy
cleanup() {
  if [ "${KEEP:-0}" = "1" ]; then
    echo "KEEP=1: drill container '$NAME' left running (incus delete -f $NAME when done)."
  else
    incus delete -f "$NAME" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
in_c() { incus exec "$NAME" -- "$@"; }

say "Launching scratch container $NAME ($IMAGE)…"
# nesting + syscall interception: Docker inside an unprivileged container.
incus launch "$IMAGE" "$NAME" \
  -c security.nesting=true \
  -c security.syscalls.intercept.mknod=true \
  -c security.syscalls.intercept.setxattr=true >/dev/null
if [ -n "${DRILL_ADDRESS:-}" ]; then
  [ -n "${DRILL_GATEWAY:-}" ] || fail "DRILL_ADDRESS also needs DRILL_GATEWAY."
  printf '[Match]\nName=eth0\n[Network]\nAddress=%s\nGateway=%s\nDNS=%s\n' \
      "$DRILL_ADDRESS" "$DRILL_GATEWAY" "${DRILL_DNS:-1.1.1.1}" \
    | in_c sh -c 'cat > /etc/systemd/network/10-eth0.network'
  # The container has only just started: its system bus may not be up yet.
  for _ in $(seq 1 30); do
    in_c networkctl reload >/dev/null 2>&1 </dev/null && break
    sleep 2
  done
fi
# A lookup with no network can hang for good, so each try has its own limit.
NETWORK_UP=0
for _ in $(seq 1 30); do
  if in_c sh -c 'timeout 5 getent hosts get.docker.com >/dev/null 2>&1' </dev/null; then NETWORK_UP=1; break; fi
  sleep 2
done
[ "$NETWORK_UP" -eq 1 ] || fail "The drill container has no working network. If this bridge gives no DHCP address, set DRILL_ADDRESS and DRILL_GATEWAY."

say "Installing Docker inside the drill container…"
in_c sh -c 'apt-get update -qq >/dev/null && apt-get install -y -qq curl ca-certificates openssl >/dev/null \
  && curl -fsSL https://get.docker.com | sh >/dev/null 2>&1'
in_c docker compose version >/dev/null || fail "Docker compose did not install in the drill container."
in_c sh -c "docker login ghcr.io -u '${GHCR_USER:-marlon-thomas}' --password-stdin >/dev/null" \
  < "${GHCR_TOKEN_FILE/#\~/$HOME}" || fail "GHCR login failed in the drill container (token needs read:packages)."

say "Shipping the deploy bundle (compose.yaml + bin/) and the archive…"
in_c mkdir -p "$W/secrets" "$W/backups"
tar -C "$BUNDLE" -cf - compose.yaml bin | in_c tar -xf - -C "$W"
DRILL_FILE=backups/drill.tar.gz
[ "$ENCRYPTED" -eq 0 ] || DRILL_FILE=backups/drill.tar.gz.age
incus file push "$ARCHIVE" "$NAME$W/$DRILL_FILE" >/dev/null

# The key, before the databases are started: the wrong one shows in seconds. Each key in the file is tried, in the drill
# container, against the copy's beginning. Only age's own "not for this key" counts: anything else (a damaged copy)
# is for restore.sh to find and say.
if [ "$ENCRYPTED" -eq 1 ]; then
  say "Checking that the key opens this copy…"
  KEYS="$AGE_IDENTITY"; KEY_RC=6
  while IFS= read -r AGE_IDENTITY; do
    KEY_RC=0
    printf '%s\n' "$AGE_IDENTITY" | in_c bash -c "cd $W && . ./bin/lib/common.sh && { age_here || use_docker_socket; } && read_age_identity - && age_pick_identity $DRILL_FILE" || KEY_RC=$?
    [ "$KEY_RC" -eq 6 ] || break
  done < <(printf '%s\n' "$KEYS")
  [ "$KEY_RC" -ne 6 ] || wrong_key
fi
give_key() { printf '%s\n' "$AGE_IDENTITY"; }   # bash's own printf: on no command line

# archive_stream — the archive as a gzip stream on this machine, for the counts below. An encrypted
# one is decrypted in the drill container, so nothing is left here either way.
archive_stream() {
  if [ "$ENCRYPTED" -eq 0 ]; then
    cat "$ARCHIVE"
  else
    give_key | in_c bash -c "cd $W && . ./bin/lib/common.sh && { age_here || use_docker_socket; } && read_age_identity - && age_decrypt < $DRILL_FILE"
  fi
}

# archive_part NAME — one part of the archive on stdout, or non-zero if it hasn't one. An off-site copy
# has the server's settings after the data. tar stops before them, so what's left is read and dropped,
# or the stream would die of a closed pipe and look like a failure.
archive_part() {
  archive_stream | gzip -dc | { tar -xOf - "$1" 2>/dev/null; rc=$?; cat >/dev/null; exit "$rc"; }
}

# Drill-only configuration: fresh throw-away credentials (dumps restore with
# --no-owner as the drill's own superuser, so production passwords are never
# needed), placeholder hostnames, and the image refs compose requires.
in_c sh -c "cd $W && umask 077 && cat > .env <<'ENV'
ENV_NAME=drill
APP_HOSTNAME=drill.invalid
AUTH_HOSTNAME=drill-auth.invalid
DB_NAME=workforce
DB_USER=workforce_app
MINIO_BUCKET=workforce-evidence
AK_DB_NAME=authentik
AK_DB_USER=authentik
OIDC_ISSUER=https://drill-auth.invalid/application/o/workforce/
API_IMAGE=drill.invalid/not-pulled
APP_VERSION=0.0.0
ENV
for s in db_password minio_access minio_secret oidc_client_id oidc_jwks_uri oidc_client_secret \
         ak_db_password ak_secret push_vapid_public push_vapid_private; do
  openssl rand -hex 24 > secrets/\$s
done"

say "Starting the data plane (postgres, authentik-postgres, object-storage)…"
in_c sh -c "cd $W && docker compose up -d --wait postgres authentik-postgres object-storage" \
  || fail "Data plane did not become healthy in the drill container."

say "Restoring with bin/restore.sh --data-only…"
RESTORE_RC=0
if [ "$ENCRYPTED" -eq 0 ]; then
  in_c sh -c "cd $W && ./bin/restore.sh --yes --data-only $DRILL_FILE" || RESTORE_RC=$?
else
  give_key | in_c sh -c "cd $W && ./bin/restore.sh --yes --data-only --identity - $DRILL_FILE" || RESTORE_RC=$?
fi
[ "$RESTORE_RC" -ne 6 ] || wrong_key
[ "$RESTORE_RC" -eq 0 ] || fail "restore.sh FAILED on this archive — the backup is NOT restorable."

say "Verifying what landed…"
RESULT=0
check() { # check <label> <ok?> <detail>
  if [ "$2" = ok ]; then printf ' PASS %-12s %s\n' "$1" "$3"; else printf ' FAIL %-12s %s\n' "$1" "$3"; RESULT=1; fi
}
FW="$(in_c sh -c "cd $W && docker compose exec -T postgres psql -U workforce_app -d workforce -tAc \
  \"select count(*) || ' (latest ' || coalesce((select version from flyway_schema_history where success and version is not null order by installed_rank desc limit 1),'none') || ')' from flyway_schema_history where success\"" 2>/dev/null || echo 0)"
case "$FW" in 0*|'') check "app DB" fail "no successful migrations restored" ;; *) check "app DB" ok "$FW migrations" ;; esac

AKU="$(in_c sh -c "cd $W && docker compose exec -T authentik-postgres psql -U authentik -d authentik -tAc \
  'select count(*) from authentik_core_user'" 2>/dev/null || echo "")"
if archive_part authentik.dump >/dev/null; then
  case "$AKU" in ''|0) check "sign-in DB" fail "no authentik users restored" ;; *) check "sign-in DB" ok "$AKU users" ;; esac
else
  check "sign-in DB" fail "archive has no authentik.dump (pre-fix backup format)"
fi

if archive_part evidence.tar >/dev/null; then
  WANT="$(archive_part evidence.tar | tar -tvf - | grep -c '^-' || true)"
  # shellcheck disable=SC2016  # expanded inside the init container
  GOT="$(in_c sh -c "cd $W && docker compose run --rm --no-deps -T --entrypoint /bin/sh init -c '
    mc alias set local http://object-storage:9000 \"\$(cat /run/secrets/minio_access)\" \"\$(cat /run/secrets/minio_secret)\" >/dev/null
    mc ls --recursive local/\${MINIO_BUCKET} | wc -l'" 2>/dev/null | tr -dc '0-9')"
  [ "${GOT:-x}" = "$WANT" ] && check "evidence" ok "$GOT objects" \
                            || check "evidence" fail "bucket has ${GOT:-?} objects, archive has $WANT"
else
  check "evidence" fail "archive has no evidence.tar (pre-fix backup format)"
fi

[ "$RESULT" -eq 0 ] && say "RESTORE DRILL PASSED for $ARCHIVE" || fail "RESTORE DRILL FAILED for $ARCHIVE"
