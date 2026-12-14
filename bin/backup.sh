#!/usr/bin/env bash
# backup.sh — nightly (cron in the stack) and on-demand backup
# (deployment-spec §B3/B4). One archive holds everything restore.sh puts back:
#   database.dump   application DB   (pg_dump -Fc)
#   authentik.dump  sign-in DB       (users, MFA, OIDC provider + client secret)
#   evidence.tar    the whole evidence bucket (MinIO)
#   branding/       the phone icons organisations upload (best effort)
#   MANIFEST        versions + sha256 of each part
# Every part except branding is mandatory: a missing part FAILS the backup —
# an archive that silently lacks evidence is worse than no archive.
# Retention: nightly archives 14 daily / 8 weekly / 12 monthly; tagged
# archives (--tag final, …) are kept, except the routine pre-update /
# pre-authentik-upgrade ones (newest 5 of each).
# Optional off-site copy (BACKUP_TARGET), always encrypted first to BACKUP_ENCRYPT_RECIPIENT, the
# public half of an age key pair whose private half is kept off this server. No usable recipient
# means no off-site copy, never a plaintext one. Local archives stay as they are, on the same disk as
# the live data, and never hold the server's settings or secrets. Off-site copies do: after the
# archive comes a second gzip member holding .env and secrets/, which is what bin/recover.sh rebuilds
# a server from. tar stops at the end of the first, so everything that reads an archive sees only
# the data. RUNBOOK, "Off-site backup targets" and "Recovering onto a new server".
#
#   ./bin/backup.sh [--tag NAME] [--local-only]
#                                    make an archive, copy it off-site (not with --local-only: the caller sends it,
#                                    common.sh backup_before_change), apply retention
#   ./bin/backup.sh --offsite-only   copy the newest archive off-site by the same code and say whether
#                                    that worked. Exit 3 it failed, 4 no target set, 5 no archive yet
#   ./bin/backup.sh --verify-key <key file, or - to paste it> [<a copy fetched from the target>]
#                                    prove the private key matches the recipient, without a restore.
#                                    Exit 0 it does, 6 it doesn't, 1 it couldn't check
# One at a time: exit 75 if another backup is running. A tagged one, which an update or upgrade is
# waiting on, waits for it instead.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG=""; OFFSITE_ONLY=0; LOCAL_ONLY=0; VERIFY_KEY=""; VERIFY_COPY=""
if [ "${1:-}" = --tag ]; then TAG="-${2}"; shift 2; fi
case "${1:-}" in
  --local-only) LOCAL_ONLY=1; shift ;;
  --offsite-only) OFFSITE_ONLY=1; shift ;;
  --verify-key)
    VERIFY_KEY="${2:-}"; VERIFY_COPY="${3:-}"
    [ -n "$VERIFY_KEY" ] || { echo "Usage: ./bin/backup.sh --verify-key <key file, or - to paste it> [<a copy fetched from the target>]"; exit 1; }
    ;;
esac

[ -f .env ] || { echo "No .env here. Run ./bin/install.sh first."; exit 1; }
# shellcheck source=lib/env-file.sh
. ./bin/lib/env-file.sh
ENV_PROBLEM="$(env_file_problem .env)"
[ -z "$ENV_PROBLEM" ] || { echo "No backup was made: $ENV_PROBLEM"; exit 1; }
# shellcheck disable=SC1091
. ./.env
# shellcheck source=lib/common.sh
. ./bin/lib/common.sh
use_docker_socket

# Off-site S3 client, digest-pinned (ADR-0015) — `:latest` meant every
# nightly run could execute different, unreviewed bytes holding the bucket
# credentials. tag: 2.22.35 (manifest-list digest verified against Docker Hub).
AWS_CLI_IMAGE="amazon/aws-cli@sha256:6977c83ae3dc99f28fcf8276b9ea5eec33833cd5be40574b34112e98113ec7a2"

umask 077
mkdir -p backups

# backup_status_write — under the appliance controller, what this run did, for the health watch, which can't list
# backups/ (Workforce issue 447): backup-status/last.json, in the format common.sh describes, from BS_* (as
# backup_status_read sets them, changed by this run). A temporary file renamed into place, 0644: the health job
# reads it, and never sees half of one. On today's host layout nothing: the watch reads backups/ itself. A
# status that can't be written is said, and changes nothing else here.
backup_status_write() {
  under_controller || return 0
  local dir tmp kept=0 p iso_last=null iso_off=null arc=null
  dir="$(dirname "$BACKUP_STATUS_FILE")"
  case "${BS_ARCHIVE:-}" in ''|*[!A-Za-z0-9._-]*) ;; *) arc="\"${BS_ARCHIVE}\"" ;; esac
  for p in backups/*.tar.gz; do if [ -e "$p" ]; then kept=$((kept + 1)); fi; done
  [ -z "${BS_LAST_EPOCH:-}" ] || iso_last="\"$(date -u -d "@${BS_LAST_EPOCH}" '+%Y-%m-%dT%H:%M:%SZ')\""
  [ -z "${BS_OFFSITE_EPOCH:-}" ] || iso_off="\"$(date -u -d "@${BS_OFFSITE_EPOCH}" '+%Y-%m-%dT%H:%M:%SZ')\""
  tmp="${dir}/.last.json.tmp.$$"
  if { printf '{"schema":1,"lastAt":%s,"lastAtEpoch":%s,"sizeBytes":%s,"archive":%s,"kept":%s,"offsite":{"lastCopy":"%s","at":%s,"atEpoch":%s}}\n' \
         "$iso_last" "${BS_LAST_EPOCH:-null}" "${BS_SIZE:-null}" "$arc" "$kept" \
         "${BS_OFFSITE:-UNKNOWN}" "$iso_off" "${BS_OFFSITE_EPOCH:-null}" > "$tmp"; } 2>/dev/null \
     && chmod 644 "$tmp" && mv -f "$tmp" "$BACKUP_STATUS_FILE"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  echo "  (the backup's status for the health watch could not be written to ${BACKUP_STATUS_FILE})"
  return 0
}
# backup_status_offsite <0|1> — the off-site copy just made worked (0) or didn't (1): into the status.
backup_status_offsite() {
  under_controller || return 0
  backup_status_read || true
  if [ "$1" -eq 0 ]; then BS_OFFSITE=OK; else BS_OFFSITE=FAILED; fi
  BS_OFFSITE_EPOCH="$(date +%s)"
  backup_status_write
}
# The encrypted file an rsync copy sends from, for as long as that takes. Only the holder of the lock
# below touches it.
SEND_DIR="backups/.offsite-send"

# age_start_opens — stdin is the start of an encrypted archive, or all of it. Does the key open it?
# 0 yes, 6 wrong key, 1 something else is wrong. It's a gzip file inside, so its first two bytes say so.
age_start_opens() {
  local hex
  hex="$(head -c 262144 | age_decrypt 2>"$VERIFY_TMP/err" | head -c 2 | od -An -tx1 | tr -d ' \n')" || true
  if [ "$hex" = 1f8b ]; then return 0; fi
  if grep -q 'no identity matched' "$VERIFY_TMP/err"; then return 6; fi
  return 1
}

# s3_newest_copy_start — the first bytes of the newest encrypted copy on an S3 target, or nothing and
# non-zero if these credentials can't read it, which is what a write-only key should do.
s3_newest_copy_start() {
  local bucket_path bucket prefix newest
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION
  helper_args "${COMPOSE_PROJECT_NAME:-x}_back"   # a way out to the target, under the controller
  newest="$(docker run --rm "${HELPER[@]}" -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION \
    "$AWS_CLI_IMAGE" s3 ls "${BACKUP_TARGET%/}/" 2>/dev/null \
    | awk '{ print $NF }' | { grep -E '\.tar\.gz\.age$' || true; } | sort | tail -n 1)" || return 1
  [ -n "$newest" ] || return 1
  echo "Reading the start of ${newest} from the target…" >&2
  bucket_path="${BACKUP_TARGET#s3://}"; bucket_path="${bucket_path%/}"
  bucket="${bucket_path%%/*}"
  prefix=""; [ "$bucket_path" = "$bucket" ] || prefix="${bucket_path#*/}/"
  # shellcheck disable=SC2016  # expanded inside the container
  docker run --rm "${HELPER[@]}" -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION --log-driver none \
    --entrypoint sh "$AWS_CLI_IMAGE" -c \
    'aws s3api get-object --bucket "$1" --key "$2" --range bytes=0-262143 /tmp/start >/dev/null && cat /tmp/start' \
    sh "$bucket" "${prefix}${newest}" 2>/dev/null
}

# verify_key <key source> [<fetched copy>] — exits. Encrypts a test blob to the recipient and opens it
# with the key, which proves the pair; then, if a real copy can be reached, opens the start of that.
verify_key() {
  local src="$1" copy="${2:-}" problem probe got rc=0 what
  read_age_identity "$src" || exit 1
  problem="$(offsite_encryption_problem "${BACKUP_ENCRYPT_RECIPIENT:-}")"
  if [ -n "$problem" ]; then echo "Can't check the key: ${problem}."; exit 1; fi
  VERIFY_TMP="$(mktemp -d)"; trap 'rm -rf "$VERIFY_TMP"' EXIT
  probe="workforce-key-check-$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
  got="$(printf '%s' "$probe" | age_encrypt "$BACKUP_ENCRYPT_RECIPIENT" 2>/dev/null | age_decrypt 2>/dev/null)" || got=""
  if [ "$got" != "$probe" ]; then
    echo "This key does NOT match BACKUP_ENCRYPT_RECIPIENT: it can't open the off-site copies being made now."
    echo "Find the right key, or rotate to a new pair (RUNBOOK, \"Off-site backup targets\")."
    exit 6
  fi
  echo "OK: this key matches BACKUP_ENCRYPT_RECIPIENT (checked with a test blob)."
  if [ -n "$copy" ]; then
    [ -f "$copy" ] || { echo "No such file: $copy"; exit 1; }
    what="$copy"
    age_start_opens < "$copy" || rc=$?
  else
    case "${BACKUP_TARGET:-}" in
      s3://*)
        what="the newest copy on the target"
        if ! s3_newest_copy_start > "$VERIFY_TMP/start" || [ ! -s "$VERIFY_TMP/start" ]; then
          echo "Couldn't read a copy back from the target, which is normal with a write-only key."
          echo "To check a real copy, fetch one with your own access and add its path to this command."
          exit 0
        fi
        age_start_opens < "$VERIFY_TMP/start" || rc=$?
        ;;
      *:*)
        echo "A write-only rsync key can't read copies back. To check a real copy, fetch one with your own"
        echo "access to the target and add its path to this command."
        exit 0
        ;;
      *) exit 0 ;;
    esac
  fi
  case "$rc" in
    0) echo "OK: this key opens ${what}." ;;
    6) echo "This key does NOT open ${what}: it was encrypted for a different key, perhaps from before a rotation."; exit 6 ;;
    *) echo "Couldn't read ${what}: it isn't an encrypted Workforce backup, or it's damaged."; exit 1 ;;
  esac
  exit 0
}

if [ -n "$VERIFY_KEY" ]; then verify_key "$VERIFY_KEY" "$VERIFY_COPY"; fi

# Until a recovery has the data back, this server holds an empty install. A backup of that, sent off-site
# as the newest copy, is worse than none. From then on it's real data, so backups run, even if nobody
# ever comes back to finish the recovery: a marker left behind mustn't quietly stop them on a live site.
if recovery_data_not_back; then
  echo "A recovery is under way and the data isn't back yet, so no backup was taken ($RECOVERY_MARK)."
  exit 1
fi

# Nothing else takes this lock, and it goes when the process does, however it ended.
if { exec 8>>backups/.backup.lock; } 2>/dev/null && command -v flock >/dev/null 2>&1; then
  if [ -n "$TAG" ]; then
    lock_wait 8 3600 || { echo "Another backup has been running for over an hour; not waiting any longer."; exit 75; }
  elif ! flock -n 8; then
    echo "Another backup is already running."; exit 75
  fi
fi
# The manifest is written in a folder of the backup's own, not in secrets/ (review of the controller bundle,
# finding 3): under the appliance controller, secrets/ is the controller's copy, which the job may read but not
# write, so every off-site copy left the settings out. The settings are packed from a stand-in folder there:
# the manifest at secrets/.config-manifest, and links to .env and to everything in secrets/, which tar follows
# (-h), so a recovery finds the same names as before. Busybox's tar (the controller's) can't rename or change
# folder part-way, which is why it's links.
CONFIG_STAGE="backups/.config-stage"
CONFIG_MANIFEST="$CONFIG_STAGE/secrets/.config-manifest"
trap 'rm -rf "$SEND_DIR" "$CONFIG_STAGE"' EXIT

# config_manifest — the checksum of every file in the settings and secrets, so that a recovery can tell
# it has all of them: an install would quietly regenerate a missing secret, and what it protected would
# be lost. In a closed folder, and only for as long as the copy takes to pack. (An older version's
# secrets/.config-manifest, if one was left behind, is neither counted nor packed.) `find -L`, as config_stream's
# `tar -h`: a secret that is a link is packed as the file it points to, so it is counted as one (second review of
# the controller bundle, finding 10); a link to nothing makes the pack fail, and the copy is reported failed.
config_manifest() {
  local here f
  here="$(pwd -P)"
  rm -rf "$CONFIG_STAGE"
  ( umask 077; mkdir -p "$CONFIG_STAGE/secrets" \
      && find -L .env secrets -type f ! -name .config-manifest ! -path 'secrets/.recover*' -exec sha256sum {} + > "$CONFIG_MANIFEST" ) || return 1
  ln -s "$here/.env" "$CONFIG_STAGE/.env" || return 1
  for f in secrets/* secrets/.[!.]* secrets/..?*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ "${f#secrets/}" != .config-manifest ] || continue
    ln -s "$here/$f" "$CONFIG_STAGE/$f" || return 1
  done
}

# config_stream — this server's settings and secrets as a gzipped tar, on stdout only, so they're never
# in a plaintext file. The names a recovery leaves behind if it's interrupted stay out. The manifest
# comes first (and again with the folder, which does no harm), so no cut can lose it and keep the rest.
config_stream() { ( cd "$CONFIG_STAGE" && tar -czhf - --exclude='secrets/.recover*' secrets/.config-manifest .env secrets ); }

# offsite_stream ARCHIVE — what goes off-site: the archive as it is, then the settings and secrets as
# a second gzip member. A gzip file may hold several and gunzip joins them, so an older copy (one
# member) and a newer one read the same way, and the data comes first, byte for byte. The manifest is
# made only now, as the data can take hours to send and a setting could change meanwhile.
# Returns 1 if the archive couldn't be read, 2 if the settings couldn't.
offsite_stream() {
  cat "$1" || return 1
  [ "$CONFIG_READABLE" -eq 1 ] || return 0
  if ! { config_manifest && config_stream; }; then
    rm -rf "$CONFIG_STAGE"
    return 2
  fi
  rm -rf "$CONFIG_STAGE"
}

# offsite_copy ARCHIVE — encrypt it and the server's settings, and send them as <name>.tar.gz.age. Says
# what happened, and returns non-zero when it didn't work. Nothing is ever sent if it can't be encrypted.
# Works from the backup container as well as from the host: S3 is a stream through stdin, with no bind
# mount and no second copy on disk. rsync can't read a pipe, and its write-only key (rrsync -wo) allows
# nothing else, so there it's an encrypted file beside the archive, removed as soon as the copy ends.
offsite_copy() {
  local problem sent
  problem="$(offsite_encryption_problem "${BACKUP_ENCRYPT_RECIPIENT:-}")"
  if [ -z "$problem" ] && ! printf 'x' | age_encrypt "$BACKUP_ENCRYPT_RECIPIENT" >/dev/null 2>&1; then
    problem="age can't encrypt to BACKUP_ENCRYPT_RECIPIENT here"
  fi
  if [ -n "$problem" ]; then
    echo "Off-site copy failed — nothing was sent: ${problem}, and backups never leave this server unencrypted (backup is still local). RUNBOOK.md, \"Off-site backup targets\", has the steps."
    return 1
  fi
  sent="$(basename "$1").age"
  # Read through once before anything is sent. An unreadable file mustn't stop the data leaving, so
  # the data still goes, and the copy is reported as failed because it can't rebuild the server.
  CONFIG_READABLE=1
  if ! { config_manifest && config_stream 2>/dev/null | cat >/dev/null; }; then CONFIG_READABLE=0; fi
  rm -rf "$CONFIG_STAGE"
  case "$BACKUP_TARGET" in
    s3://*)
      echo "Copying off-site to ${BACKUP_TARGET}…"
      # .env sets these but doesn't export them, and `docker run -e NAME` only passes an exported value.
      export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION
      helper_args "${COMPOSE_PROJECT_NAME:-x}_back"
      offsite_stream "$1" | age_encrypt "$BACKUP_ENCRYPT_RECIPIENT" | docker run --rm -i "${HELPER[@]}" -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_DEFAULT_REGION \
        "$AWS_CLI_IMAGE" s3 cp - "${BACKUP_TARGET%/}/${sent}" --sse AES256
      local rc=("${PIPESTATUS[@]}")
      if [ "${rc[0]}" -eq 2 ]; then
        # The stream can't be taken back, so a file is there that looks complete.
        echo "Off-site copy failed — the server's settings couldn't be read part-way, so ${sent} on the target holds the data but can't rebuild the server, and bin/recover.sh will refuse it. Check who owns the files in secrets/ (backup is still local)."
        return 1
      elif [ "${rc[0]}" -ne 0 ]; then
        echo "Off-site copy failed — the backup itself couldn't be read, so ${sent} on the target is incomplete: don't rely on it (backup is still local)."
        return 1
      elif [ "${rc[1]}" -ne 0 ] || [ "${rc[2]}" -ne 0 ]; then
        echo "Off-site copy failed — check the backup target credentials (backup is still local)."
        return 1
      fi
      ;;
    *:*)
      rm -rf "$SEND_DIR"; mkdir -p "$SEND_DIR"
      if ! offsite_stream "$1" | age_encrypt "$BACKUP_ENCRYPT_RECIPIENT" > "$SEND_DIR/$sent" || ! is_age_file "$SEND_DIR/$sent"; then
        rm -rf "$SEND_DIR"
        echo "Off-site copy failed — making the encrypted copy didn't finish, so nothing was sent. Is the disk full, or is something in secrets/ unreadable? (backup is still local)."
        return 1
      fi
      echo "Copying off-site to ${BACKUP_TARGET}…"
      # An SSH target needs a key: secrets/backup_ssh_key (RUNBOOK), since cron has no agent or home.
      RSYNC_SSH=(); if [ -s secrets/backup_ssh_key ]; then RSYNC_SSH=(-e "ssh -i secrets/backup_ssh_key -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=backups/.known_hosts"); fi
      rsync -az "${RSYNC_SSH[@]}" "$SEND_DIR/$sent" "$BACKUP_TARGET/backups/" || {
        rm -rf "$SEND_DIR"
        echo "Off-site copy failed — backup is still local."
        return 1
      }
      rm -rf "$SEND_DIR"
      ;;
    *)
      echo "Off-site copy failed — BACKUP_TARGET is neither s3://… nor host:path (backup is still local)."
      return 1
      ;;
  esac
  if [ "$CONFIG_READABLE" -eq 0 ]; then
    echo "Off-site copy failed — the data went off-site, but .env or something in secrets/ couldn't be read, so this copy can't rebuild the server. Check who owns the files in secrets/."
    return 1
  fi
}

if [ "$OFFSITE_ONLY" -eq 1 ]; then
  [ -n "${BACKUP_TARGET:-}" ] || { echo "No off-site target is set (BACKUP_TARGET in .env)."; exit 4; }
  NEWEST=""
  for p in backups/*.tar.gz; do
    [ -e "$p" ] || continue
    if [ -z "$NEWEST" ] || [ "$p" -nt "$NEWEST" ]; then NEWEST="$p"; fi
  done
  [ -n "$NEWEST" ] || { echo "No backup to copy yet."; exit 5; }
  echo "Testing the off-site copy with ${NEWEST}…"
  RC=0; offsite_copy "$NEWEST" || RC=3
  backup_status_offsite "$RC"
  echo "Off-site copy test finished."
  exit "$RC"
fi

STAMP="$(date +%Y-%m-%d_%H%M%S)"
OUT="backups/${STAMP}${TAG}.tar.gz"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP" "${OUT}.part" "$SEND_DIR"' EXIT

echo "Dumping the application database…"
docker compose exec -T postgres pg_dump -U "${DB_USER}" -d "${DB_NAME}" -Fc \
  > "${TMP}/database.dump"
[ -s "${TMP}/database.dump" ] || { echo "Application database dump is empty — backup FAILED."; exit 1; }

echo "Dumping the sign-in (authentik) database…"
docker compose exec -T authentik-postgres pg_dump -U "${AK_DB_USER}" -d "${AK_DB_NAME}" -Fc \
  > "${TMP}/authentik.dump"
[ -s "${TMP}/authentik.dump" ] || { echo "Sign-in database dump is empty — backup FAILED."; exit 1; }

# Staff email (mail-calendar-spec §11): the mail server's database, when this installation has one. The question is
# on the command line, so it gets no input of its own: `exec -T` would pass on ours, which may never end (Workforce
# issue 509).
if docker compose exec -T postgres psql -U "${DB_USER}" -d "${DB_NAME}" -tAc "SELECT 1 FROM pg_database WHERE datname = 'stalwart'" </dev/null 2>/dev/null | grep -q 1; then
  echo "Dumping the staff mail database…"
  docker compose exec -T postgres pg_dump -U "${DB_USER}" -d stalwart -Fc > "${TMP}/mail.dump"
  [ -s "${TMP}/mail.dump" ] || { echo "Staff mail database dump is empty — backup FAILED."; exit 1; }
fi

echo "Copying evidence…"
evidence_export > "${TMP}/evidence.tar" \
  || { echo "Evidence copy FAILED — no archive written (evidence is never silently dropped)."; exit 1; }

PARTS="MANIFEST database.dump authentik.dump evidence.tar"
[ -s "${TMP}/mail.dump" ] && PARTS="${PARTS} mail.dump"
# Under the controller, `compose cp` (Docker's archive calls) is refused by its proxy, and nothing may run
# commands in the api: the files come out of the api's data volume, mounted read-only into a one-off helper
# with no network, as a tar stream (--log-driver none: what it prints isn't kept by Docker).
copy_branding() {
  if under_controller; then
    mkdir -p "${TMP}/branding" && docker run --rm --label "com.docker.compose.project=${COMPOSE_PROJECT_NAME:?}" \
      --label com.docker.compose.oneoff=True --network none --log-driver none \
      --mount "type=volume,source=${COMPOSE_PROJECT_NAME}_app_data,target=/d,readonly" \
      "$AGE_IMAGE" tar -C /d/branding -cf - . | tar -C "${TMP}/branding" -xf -
  else
    docker compose cp api:/app/data/branding "${TMP}/branding"
  fi
}
if copy_branding >/dev/null 2>&1; then
  PARTS="${PARTS} branding"
else
  echo "  (no branding assets captured — api not running or none uploaded)"
fi

{
  echo "created=${STAMP}"
  echo "app_version=${APP_VERSION:-unknown}"
  echo "authentik_image=$(grep -m1 -oE 'goauthentik/server:[0-9.]+' compose.yaml || echo unknown)"
  # What the sign-in database was actually on (the pin can be ahead mid-upgrade); restore.sh
  # refuses to load it into a different authentik version.
  AK_VER="$(authentik_version)"
  echo "authentik_version=${AK_VER:-unknown}"
  ( cd "$TMP" && sha256sum database.dump authentik.dump evidence.tar )
  if [ -s "${TMP}/mail.dump" ]; then ( cd "$TMP" && sha256sum mail.dump ); fi
} > "${TMP}/MANIFEST"

# shellcheck disable=SC2086  # PARTS is a word list on purpose
tar -czf "${OUT}.part" -C "$TMP" ${PARTS}
mv "${OUT}.part" "$OUT"
chmod 600 "$OUT"
echo "Wrote $OUT ($(du -h "$OUT" | cut -f1))"
if under_controller; then
  backup_status_read || true
  BS_LAST_EPOCH="$(date +%s)"; BS_SIZE="$(stat -c %s "$OUT" 2>/dev/null)" || BS_SIZE=""
  case "$BS_SIZE" in ''|*[!0-9]*) BS_SIZE="" ;; esac
  BS_ARCHIVE="$(basename "$OUT")"
  backup_status_write
fi

# --- off-site (optional) -----------------------------------------------------
# A failed copy is reported and the local archive stands: this isn't a failed backup.
if [ -n "${BACKUP_TARGET:-}" ] && [ "$LOCAL_ONLY" -eq 0 ]; then
  OFFSITE_RC=0; offsite_copy "$OUT" || OFFSITE_RC=1
  backup_status_offsite "$OFFSITE_RC"
fi

# --- retention ---------------------------------------------------------------
# Nightly (untagged) archives: keep the newest per day for 14 days, per ISO
# week for 8 weeks, per month for 12 months. Dates come from the file names,
# not mtimes (rsync/restore can reset those).
# Portable listing (busybox in the backup container has no find -printf);
# grep's no-match exit is not an error under pipefail here.
archives() { for p in backups/*.tar.gz; do if [ -e "$p" ]; then printf '%s\n' "${p##*/}"; fi; done; }
nightly_prune_list() {
  archives | { grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}\.tar\.gz$' || true; } | sort -r \
    | while read -r f; do
        d="${f%%_*}"
        printf '%s %s %s %s\n' "$f" "$d" "$(date -d "$d" +%G-W%V)" "${d%-*}"
      done \
    | awk '{ keep = 0
             if (!($2 in D)) { D[$2] = 1; if (++nd <= 14) keep = 1 }
             if (!($3 in W)) { W[$3] = 1; if (++nw <= 8)  keep = 1 }
             if (!($4 in M)) { M[$4] = 1; if (++nm <= 12) keep = 1 }
             if (!keep) print $1 }'
}
nightly_prune_list | while read -r old; do rm -f "backups/$old"; done
# Routine safety-net archives from update.sh / upgrade-authentik.sh: newest 5
# of each. Any other tag (final, manual, …) is never pruned automatically.
for t in pre-update pre-authentik-upgrade; do
  archives | { grep -E "^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}-${t}\.tar\.gz$" || true; } | sort -r \
    | tail -n +6 | while read -r old; do rm -f "backups/$old"; done
done
echo "Retention applied (nightly: 14 daily / 8 weekly / 12 monthly; tagged archives kept)."
# How many are kept now, for the health watch.
if under_controller; then backup_status_read || true; backup_status_write; fi
