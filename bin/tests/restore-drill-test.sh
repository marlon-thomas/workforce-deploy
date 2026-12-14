#!/usr/bin/env bash
# restore-drill-test.sh — hermetic self-test of what bin/restore-drill.sh says when a drill fails (Workforce issue 68):
# the wrong key is the wrong key, shown before anything is started, only a copy that doesn't restore is "NOT
# restorable", and one that restores without everything it should hold fails the drill, by name. The real script and bin/lib/common.sh; incus, docker and age are fakes on PATH, and restore.sh in the
# drill container is a stand-in (its own exit codes, with a real age: bin/tests/backup-encrypt-test.sh).
#   ./bin/tests/restore-drill-test.sh      exit 0 = all pass
# No Docker, no Incus, no network. Every key here is made up, and none is ever printed.
set -uo pipefail
exec </dev/null
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
PASS=0; FAILN=0
ok()  { PASS=$((PASS+1)); }
bad() { FAILN=$((FAILN+1)); printf 'FAIL: %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3] got [$2]"; fi; }
says() { case "$(tr '\n' ' ' < "$WORK/out")" in *"$2"*) ok ;; *) bad "$1: [$2] not said" ;; esac; }
never() { case "$(tr '\n' ' ' < "$WORK/out")" in *"$2"*) bad "$1: [$2] said" ;; *) ok ;; esac; }
WRONG="The key you gave doesn't open this copy, so nothing was tested. This says nothing about the backup. Try the key it was made for (an older one if the key has been changed since)."

key() { printf 'AGE-SECRET-KEY-1%058d' 0 | tr 0 "$1"; }
RIGHT="$(key Q)"; OLDER="$(key Z)"; OTHER="$(key X)"

# --- the bundle: the real drill, with a restore.sh that keeps the key it got and answers $FAKE_RESTORE_RC
mkdir -p "$WORK/b/bin/lib" "$WORK/fake" "$WORK/copies"
cp "$REPO/bin/restore-drill.sh" "$WORK/b/bin/"; cp "$REPO/bin/lib/common.sh" "$REPO/bin/lib/env-file.sh" "$WORK/b/bin/lib/"
echo "services: {}" > "$WORK/b/compose.yaml"; echo "fictitious token" > "$WORK/token"
cat > "$WORK/b/bin/restore.sh" <<'SH'
#!/usr/bin/env bash
echo "restore $*" >> "$STATE/calls"
case "$*" in *"--identity -"*) cat > "$STATE/restore-key" ;; esac
echo "(restore.sh's own words)"; exit "$FAKE_RESTORE_RC"
SH
chmod +x "$WORK/b/bin/restore.sh"
# --- the fakes: incus runs the container's commands here, with its /opt/workforce-deploy in $STATE/box
cat > "$WORK/fake/incus" <<'SH'
#!/usr/bin/env bash
BOX="$STATE/box"
case "$1" in
  launch) echo launched >> "$STATE/calls"; mkdir -p "$BOX" ;;
  delete) echo deleted >> "$STATE/calls" ;;
  file) cp "$3" "$BOX/${4#*/opt/workforce-deploy/}" ;;
  exec)
    shift 3
    printf '%s\n' "$*" >> "$STATE/args"
    a=(); for x in "$@"; do a+=("${x//\/opt\/workforce-deploy/$BOX}"); done
    case "${a[0]}" in networkctl) exit 0 ;; esac
    PATH="$STATE/../fake:$PATH" "${a[@]}" ;;
  *) echo "unexpected: incus $*" >&2; exit 9 ;;
esac
SH
# An encrypted copy here: age's own first line, a line for each key it opens with, then the archive as it is.
cat > "$WORK/fake/age" <<'SH'
#!/usr/bin/env bash
echo "age $*" >> "$STATE/age"
[ ! -f "$STATE/age-broken" ] || { echo "age: can't run here" >&2; exit 1; }
[ "$1 $2" = "-d -i" ] || exit 9
keys="$(cat "$3")"; opens=""
IFS= read -r first; [ "$first" = "age-encryption.org/v1" ] || { echo "age: error: not an age file" >&2; exit 1; }
while IFS= read -r line; do
  case "$line" in "-> "*) if printf '%s\n' "$keys" | grep -qxF -- "${line#-> }"; then opens=1; fi ;; *) break ;; esac
done
[ -n "$opens" ] || { cat >/dev/null; echo "age: error: no identity matched any of the recipients" >&2; exit 1; }
cat
SH
cat > "$WORK/fake/docker" <<'SH'
#!/usr/bin/env bash
echo "docker $*" >> "$STATE/calls"
case "$*" in
  "login "*) cat >/dev/null ;;
  *flyway_schema_history*) echo "${FAKE_MIGRATIONS-161 (latest 161)}" ;;
  *authentik_core_user*) echo "${FAKE_ACCOUNTS-7}" ;;
  *"compose run "*) echo "${FAKE_OBJECTS-2}" ;;
esac
exit 0
SH
for c in apt-get curl getent sleep; do printf '#!/bin/sh\nexit 0\n' > "$WORK/fake/$c"; done
chmod +x "$WORK"/fake/*

# --- the copies
mkdir -p "$WORK/data"; ( cd "$WORK/data" && mkdir e && echo 1 > e/a && echo 2 > e/b && tar -cf evidence.tar e && echo d > database.dump && echo a > authentik.dump
  tar -czf "$WORK/copies/plain.tar.gz" database.dump authentik.dump evidence.tar
  tar -czf "$WORK/copies/no-sign-in.tar.gz" database.dump evidence.tar; tar -czf "$WORK/copies/no-evidence.tar.gz" database.dump authentik.dump )
{ printf 'age-encryption.org/v1\n-> %s\n---\n' "$RIGHT"; cat "$WORK/copies/plain.tar.gz"; } > "$WORK/copies/copy.tar.gz.age"
printf 'age-encryption.org/v1 but not a whole one' > "$WORK/copies/damaged.tar.gz.age"

drill() { # drill <restore.sh's exit code> <copy> [key file]
  rm -rf "$WORK/state"; mkdir -p "$WORK/state"; : > "$WORK/state/calls"; : > "$WORK/state/args"; : > "$WORK/state/age"
  [ -z "${AGE_BROKEN:-}" ] || : > "$WORK/state/age-broken"
  env -i PATH="$WORK/fake:$PATH" HOME="$WORK" STATE="$WORK/state" FAKE_RESTORE_RC="$1" GHCR_TOKEN_FILE="$WORK/token" \
    ${LANDED:+"$LANDED"} ${3:+BACKUP_IDENTITY_FILE="$3"} bash "$WORK/b/bin/restore-drill.sh" "$WORK/copies/$2" > "$WORK/out" 2>&1
  RC=$?
}
started() { grep -c 'docker compose up' "$WORK/state/calls"; }
restored() { grep -c '^restore ' "$WORK/state/calls"; }
no_key_shown() { # no_key_shown <label>: in the output, the container's command lines or age's
  if grep -qF AGE-SECRET-KEY "$WORK/out" "$WORK/state/args" "$WORK/state/age" "$WORK/state/calls"; then bad "$1: a key is on a command line or the screen"; else ok; fi
}
printf '# a key\n%s\n' "$RIGHT" > "$WORK/right"; printf '%s\n' "$OTHER" > "$WORK/other"
printf '# newest\n%s\n# before that\n%s\n%s\n' "$OLDER" "$OTHER" "$RIGHT" > "$WORK/several"
echo "nothing here" > "$WORK/nokey"

drill 0 copy.tar.gz.age "$WORK/right"
check "the right key, a good copy: passes" "$RC" 0; says "a good copy" "RESTORE DRILL PASSED"
check "restore.sh got the key" "$(cat "$WORK/state/restore-key")" "$RIGHT"; no_key_shown "a good copy"
drill 0 copy.tar.gz.age "$WORK/several"
check "several keys in the file: the one that opens the copy is used" "$RC:$(cat "$WORK/state/restore-key")" "0:$RIGHT"; no_key_shown "several keys"

drill 0 copy.tar.gz.age "$WORK/other"
check "the wrong key: exit 6" "$RC" 6; says "the wrong key" "$WRONG"; never "the wrong key" "NOT restorable"
check "the wrong key: known before the databases start, restore.sh not run, the container gone" "$(started)/$(restored)/$(grep -c deleted "$WORK/state/calls")" 0/0/1
no_key_shown "the wrong key"
for f in "$WORK/nokey" "$WORK/no-such-file" ""; do
  drill 0 copy.tar.gz.age "$f"
  check "a key file that holds none or can't be read [${f##*/}]: exit 6, nothing started" "$RC/$(wc -l < "$WORK/state/calls" | tr -d ' ')" 6/0
  says "[${f##*/}]" "BACKUP_IDENTITY_FILE must name a readable file"; never "[${f##*/}]" "NOT restorable"
done

drill 1 copy.tar.gz.age "$WORK/right"
check "the right key, and restore.sh fails: exit 1" "$RC/$(restored)" 1/1
says "restore.sh fails" "the backup is NOT restorable"; never "restore.sh fails" "The key you gave"
drill 1 damaged.tar.gz.age "$WORK/right"
check "a damaged copy isn't called a wrong key: restore.sh decides" "$RC/$(restored)" 1/1; says "a damaged copy" "the backup is NOT restorable"
AGE_BROKEN=1 drill 1 copy.tar.gz.age "$WORK/right"
check "age can't run: not called a wrong key either" "$RC/$(restored)" 1/1; never "age can't run" "The key you gave"
drill 6 copy.tar.gz.age "$WORK/right"
check "restore.sh itself says it's the key: exit 6" "$RC" 6; says "restore.sh says it's the key" "$WRONG"; never "restore.sh says it's the key" "NOT restorable"

drill 0 plain.tar.gz; check "a plain archive: no key, no age" "$RC/$(wc -l < "$WORK/state/age" | tr -d ' ')" 0/0
drill 1 plain.tar.gz; check "a plain archive that doesn't restore" "$RC" 1; says "a plain archive that doesn't restore" "the backup is NOT restorable"

# --- it restores, but not everything landed: about the backup too, though restore.sh found nothing wrong (RUNBOOK,
# "Restore drill", says which endings are)
landed() { # landed <label> <what the fakes answer> <copy> <the FAIL line>
  LANDED="$2" drill 0 "$3" "$WORK/right"
  check "$1: exit 1" "$RC" 1; says "$1" "RESTORE DRILL FAILED for"; never "$1" "RESTORE DRILL PASSED"; never "$1" "NOT restorable"
  check "$1: named, and only that" "$(grep '^ FAIL ' "$WORK/out" | tr -s ' ')" " FAIL $4"
}
landed "no sign-in accounts" FAKE_ACCOUNTS=0 copy.tar.gz.age "sign-in DB no authentik users restored"
landed "the sign-in database doesn't answer" FAKE_ACCOUNTS= plain.tar.gz "sign-in DB no authentik users restored"
landed "no migrations" "FAKE_MIGRATIONS=0 (latest none)" plain.tar.gz "app DB no successful migrations restored"
landed "fewer evidence files than the copy has" FAKE_OBJECTS=1 copy.tar.gz.age "evidence bucket has 1 objects, archive has 2"
landed "no sign-in database in the copy" "" no-sign-in.tar.gz "sign-in DB archive has no authentik.dump (pre-fix backup format)"
landed "no evidence in the copy" "" no-evidence.tar.gz "evidence archive has no evidence.tar (pre-fix backup format)"
check "RUNBOOK says that both endings are about the backup" "$(grep -c '^| 1, "\(the backup is NOT restorable\|RESTORE DRILL FAILED\)" | about the backup: ' "$REPO/RUNBOOK.md")" 2

echo "restore drill self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
