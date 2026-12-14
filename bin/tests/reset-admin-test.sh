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

# ---- cut off after the commit (the sign-in server's container stopped or was made again): the change is made, so the
# new password is shown, and nobody is told that nothing changed
DIED="Error response from daemon: container 0123 is not running"
for a in $'removed sign-in methods: none\nended: sessions 1, tokens 1' $'removed sign-in methods: totp 1' "$OK_LINES" \
         $'removed sign-in methods: none\nended: sessions 1\n'"$DIED" $'removed sign-in methods: none\nended: none\nUNSURE'; do
  run "$a" "ENDED 2"
  check "cut off after the commit: exit 0, Workforce asked" "$RC/$(app_tries)" 0/1
  shown "cut off after the commit"
  says "cut off after the commit" "removed sign-in methods: "
  says "cut off after the commit" "the change was made, but the sign-in server's answer was cut off after it: run this again to be sure"
  says "cut off after the commit: the hold" "it isn't known that the sign-in server enforces that: it stopped before that was checked"
  says "cut off after the commit: what to do" "then run this same command again: that is safe. It checks this, ends any such link, and sets another new password"
  never "cut off after the commit" "nothing was changed"; never "cut off after the commit" "Reset failed"
  never "cut off after the commit" "Error response"; never "cut off after the commit" "are held: the sign-in server"
done
run "$OK_LINES"$'\nmail hold: not enforced\nOK\na word from docker afterwards' "ENDED 0"
shown "a last line that isn't the program's"; says "a last line that isn't the program's" "set-up doesn't enforce that itself"

# ---- nothing changed, or nobody knows: no password, and Workforce isn't asked
for a in "FAILED IntegrityError" "FAILED TookTooLong" UNSURE NONE REFUSED "" "$DIED" 'service "authentik-server" is not running'; do
  run "$a" "ENDED 2"
  check "[$a]: exit 1, Workforce not asked" "$RC/$(app_tries)" 1/0
  if [ -n "$PW" ] && ! grep -qF -- "$PW" "$WORK/out"; then ok; else bad "[$a]: the password was shown"; fi
  case "$a" in
    FAILED*|NONE|REFUSED) grep -qi "nothing was changed" "$WORK/out" && ok || bad "[$a]: doesn't say that nothing was changed" ;;
    *) never "[$a]" "othing was changed"; says "[$a]" "Reset unsure: the sign-in server didn't say whether it made the change (last line: ${a:-none})"
       says "[$a]: the old password" "the old password of 'admin' may no longer work"; says "[$a]: what to do" "then run this same command again: that is safe. It sets and shows another password" ;;
  esac
done
run "FAILED TookTooLong" ""; says "too busy" "Wait five minutes and run this again"
for a in "FAILED IntegrityError" NONE REFUSED; do
  run "$a" "" --allow-reset-mail; check "the lift, [$a]: exit 1" "$RC" 1; says "the lift, [$a]" "That didn't work ($a): nothing was changed"
done
for a in UNSURE "" "$DIED"; do
  run "$a" "" --allow-reset-mail; check "the lift, [$a]: exit 1" "$RC" 1
  says "the lift, [$a]" "It isn't known whether that worked: the sign-in server didn't say (last line: ${a:-none})"
  says "the lift, [$a]: what to do" "then run this same command again: that is safe"; never "the lift, [$a]" "othing was changed"
done

# ---- one SQL file, its twin named
check "the SQL names its twin and acts as this script" \
  "$(grep -c 'controller/sql/admin-app-sessions.sql' "$REPO/bin/lib/admin-app-sessions.sql")/$(grep -c "'system:reset-admin'" "$REPO/bin/lib/admin-app-sessions.sql")/$(grep -v '^--' "$REPO/bin/lib/admin-app-sessions.sql" | grep -c 'system:controller')" 1/2/0

echo "reset-admin self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
