#!/usr/bin/env bash
# reset-admin-test.sh — hermetic self-test of what bin/reset-admin.sh does around its two databases (Workforce issues
# 493 and 495): the real script, with docker and sleep as fakes on PATH. Its program for the sign-in server runs on a
# live authentik in bin/tests/authentik-lock-e2e.sh (section 9), its SQL for Workforce's database on a real PostgreSQL
# in bin/tests/reset-admin-e2e.sh. No Docker, no network, nothing outside its own folder; nothing here is a real name.
#   ./bin/tests/reset-admin-test.sh      exit 0 = all pass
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

mkdir -p "$WORK/app/bin/lib" "$WORK/fake" "$WORK/state"
cp "$REPO/bin/reset-admin.sh" "$WORK/app/bin/"
cp "$REPO/bin/lib/common.sh" "$REPO/bin/lib/admin-app-sessions.sql" "$WORK/app/bin/lib/"
cat > "$WORK/app/.env" <<'ENV'
AUTH_HOSTNAME=auth.example.test
OIDC_ISSUER=https://auth.example.test/application/o/workforce/
DB_NAME=workforce
DB_USER=workforce_app
AK_DB_NAME=authentik
AK_DB_USER=authentik
ADMIN_RECOVERY_EMAIL=Owner@Example.ORG
ENV
# The fake docker: the sign-in server's program answers $STATE/answer and keeps what it got on stdin; admin's address is
# $STATE/address; Workforce's database answers the lines of $STATE/app, one a try ("down": it fails).
cat > "$WORK/fake/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" | head -n 1 >> "$STATE/calls"
printf '%s\n' "$*" >> "$STATE/args"
case "$*" in
  *"authentik-server python -c "*) cat > "$STATE/program-stdin"; cat "$STATE/answer" ;;
  *"authentik-postgres psql "*) cat "$STATE/address" ;;
  *"exec -T postgres psql "*)
    cat > "$STATE/sql"
    line="$(head -n 1 "$STATE/app")"; sed -i 1d "$STATE/app"
    [ "$line" != down ] || { echo "psql: error: connection refused" >&2; exit 2; }
    printf 'SET\r\n%s\r\n' "$line" ;;
  *) echo "unexpected: docker $*" >&2; exit 9 ;;
esac
SH
printf '#!/bin/sh\necho "sleep $1" >> "$STATE/calls"\n' > "$WORK/fake/sleep"
chmod +x "$WORK/fake/docker" "$WORK/fake/sleep"

OK_LINES=$'removed sign-in methods: none\nended: none\nended after the change (requests already under way): none\nstill there: none'
run() { # run <the sign-in server's answer> <Workforce's answers, one a try> [argument…]
  rm -rf "$WORK/state"; mkdir -p "$WORK/state"
  printf '%s\n' "$1" > "$WORK/state/answer"; printf '%s\n' "$2" > "$WORK/state/app"
  printf '%s\n' "${ADDRESS-admin@example.org}" > "$WORK/state/address"
  shift 2
  [ "$#" -gt 0 ] || set -- --confirm care-angels-abc123
  env -i PATH="$WORK/fake:$PATH" HOME="$WORK" STATE="$WORK/state" DOCKER_HOST=tcp://fake.invalid:1 \
    bash "$WORK/app/bin/reset-admin.sh" "$@" > "$WORK/out" 2>&1
  RC=$?
  PW="$(sed -n 2p "$WORK/state/program-stdin" 2>/dev/null)"
}
shown() { # shown <label>: the new password is on the screen, and in no command's arguments
  if [ "${#PW}" -ge 24 ] && grep -qxF "  $PW" "$WORK/out"; then ok; else bad "$1: the new password isn't shown"; fi
  if grep -qF -- "$PW" "$WORK/state/args"; then bad "$1: the password is on a command line"; else ok; fi
}
app_tries() { grep -c 'exec -T postgres psql' "$WORK/state/args"; }

# ---- the sessions inside Workforce (issue 493)
run "$OK_LINES"$'\nmail hold: enforced\nOK' "ENDED 2"
check "recovered, 2 sessions: exit 0" "$RC" 0
shown "recovered"
says "recovered" "2 ended: whoever was using them is signed out"
says "recovered: the hold" "are held: the sign-in server makes no reset link"
never "recovered" "sign it out there"
check "one try" "$(app_tries)" 1
check "asked with the issuer, admin's address, the recovery address and the recovery's own id" \
  "$(grep 'exec -T postgres psql' "$WORK/state/args" | sed 's/.* -v issuer=/issuer=/; s/ -v / /g')" \
  "issuer=https://auth.example.test/application/o/workforce/ subject=admin@example.org subject2=Owner@Example.ORG recovery=$(sed -n 3p "$WORK/state/program-stdin")"
check "in the application's database, as its own user" "$(grep -c 'exec -T postgres psql -X -q -U workforce_app -d workforce ' "$WORK/state/args")" 1
check "the SQL on stdin, each wait bounded first" "$(sed -n 1,2p "$WORK/state/sql" | tr '\n' ' ')$(tail -n +3 "$WORK/state/sql" | cmp -s - "$REPO/bin/lib/admin-app-sessions.sql" && echo same)" \
  "SET lock_timeout = '5s'; SET statement_timeout = '10s'; same"
check "after the sign-in server's part" "$(grep -n 'authentik-server python\|exec -T postgres psql' "$WORK/state/calls" | cut -d: -f2 | cut -d' ' -f1-7 | sed 's/ -w.*//' | paste -sd'|' -)" \
  "compose exec -T|compose exec -T postgres psql -X -q"
run "$OK_LINES"$'\nmail hold: enforced\nOK' "ENDED 0"; says "none open" "None was open"; shown "none open"
run "$OK_LINES"$'\nmail hold: enforced\nOK' "ENDED 1"; says "one" "1 ended"
run "$OK_LINES"$'\nmail hold: enforced\nOK' NO_APP_SCHEMA; says "no schema" "no database of its own yet"; shown "no schema"
run "$OK_LINES"$'\nmail hold: enforced\nOK' NO_ACCOUNT; says "no account" "None was ended: no sign-in of the emergency administrator"; shown "no account"
run "$OK_LINES"$'\nmail hold: enforced\nOK' $'down\ndown\nENDED 3'
check "the database is down twice: three tries" "$(app_tries)/$(grep -c '^sleep 2$' "$WORK/state/calls")" 3/2
says "down twice, then up" "3 ended"
run "$OK_LINES"$'\nmail hold: enforced\nOK' $'down\ndown\ndown\nENDED 3'
check "down three times: no fourth try, exit 0 (the password is set)" "$(app_tries)/$RC" 3/0
says "down three times" "THAT COULDN'T BE DONE"
says "down three times: what to do" "each ends the older session of its kind"
shown "down three times"
run "$OK_LINES"$'\nmail hold: enforced\nOK' $'ENDED lots\nhello\nENDED 1 or 2'
says "an answer that isn't one is no answer" "THAT COULDN'T BE DONE"
ADDRESS="" run "$OK_LINES"$'\nmail hold: enforced\nOK' "ENDED 2"
check "admin's address can't be read: Workforce isn't asked" "$(app_tries)" 0
says "admin's address can't be read" "THAT COULDN'T BE DONE"; shown "admin's address can't be read"

# ---- the hold, said as it is (issue 495)
run "$OK_LINES"$'\ncache: kept\nmail hold: unknown\nOK' "ENDED 0"
check "the cached answers couldn't be cleared: exit 0" "$RC" 0
shown "the cached answers couldn't be cleared"
says "the cached answers couldn't be cleared" "it isn't known that the sign-in server enforces that yet"
says "and what to do" "Wait 5 minutes, then run this same command again"
never "the cached answers couldn't be cleared" "are held: the sign-in server makes no reset link"
run "looking again after the change failed (TookTooLong): run this again to be sure"$'\ncache: kept\nmail hold: unknown\nOK' "ENDED 0"
says "the part after the change cut short" "run this again to be sure"; shown "cut short"
run "$OK_LINES"$'\nmail hold: not enforced\nOK' "ENDED 0"
says "a set-up that doesn't enforce it" "set-up doesn't enforce that itself"; shown "a set-up that doesn't enforce it"
run $'cache: kept\nOK' "" --allow-reset-mail
check "the lift, the cached answers kept: exit 0" "$RC" 0
says "the lift, the cached answers kept" "within 5 minutes: the sign-in server may still refuse until then"

# ---- nothing changed, or nobody knows: no password, and Workforce isn't asked
for a in "FAILED IntegrityError" "FAILED TookTooLong" UNSURE NONE REFUSED ""; do
  run "$a" "ENDED 2"
  check "[$a]: exit 1, Workforce not asked" "$RC/$(app_tries)" 1/0
  if [ -n "$PW" ] && ! grep -qF -- "$PW" "$WORK/out"; then ok; else bad "[$a]: the password was shown"; fi
done
run "FAILED TookTooLong" ""; says "too busy" "Wait five minutes and run this again"

# ---- one SQL file, its twin named
check "the SQL names its twin and acts as this script" \
  "$(grep -c 'controller/sql/admin-app-sessions.sql' "$REPO/bin/lib/admin-app-sessions.sql")/$(grep -c "'system:reset-admin'" "$REPO/bin/lib/admin-app-sessions.sql")/$(grep -v '^--' "$REPO/bin/lib/admin-app-sessions.sql" | grep -c 'system:controller')" 1/2/0

echo "reset-admin self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
