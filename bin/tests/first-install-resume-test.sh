#!/usr/bin/env bash
# first-install-resume-test.sh — hermetic self-test of a first install that stops part-way and is run again
# (Workforce issues 552 and 554): the real bin/install.sh, as the service user's phase, with docker, ansible, curl,
# id and chown as fakes on PATH. The fake playbook makes `admin` the way the blueprint does (once, with the password
# it is given first) and can fail after that. No Docker, no network, no root, nothing outside its own folder.
#   ./bin/tests/first-install-resume-test.sh      exit 0 = all pass
# Everything secret in here is made up for this run. Nothing prints one: a failure names the check only.
set -uo pipefail
exec </dev/null   # each run gets its answers on purpose; nothing may wait on a terminal
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
FAKE="$WORK/fake"; SENT="$WORK/sent"
mkdir -p "$FAKE" "$SENT" "$WORK/home" "$WORK/tmp"
RELAY_PW="fictitious-relay-pass-$$"
HEARTBEAT="https://hc.example.net/ping/fictitious-$$"
TYPED_PW="fictitious typed password $$"

PASS=0; FAILN=0
ok()  { PASS=$((PASS+1)); }
bad() { FAILN=$((FAILN+1)); printf 'FAIL: %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3] got [$2]"; fi; }
# Secrets are compared, never printed.
same() { if [ -n "$2" ] && [ "$2" = "$3" ]; then ok; else bad "$1: they differ (or are empty)"; fi; }
contains() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$3] not found" ;; esac; }
never_in() { local l="$1" p="$2"; shift 2; if [ -z "$p" ]; then bad "$l: nothing to look for"; elif grep -rqF -- "$p" "$@" 2>/dev/null; then bad "$l: it's there"; else ok; fi; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
json_get() { python3 -I -c 'import json,sys; v = json.load(open(sys.argv[1])).get(sys.argv[2]); sys.stdout.write("" if v is None else str(v))' "$1" "$2"; }

# --- the fakes
cat > "$FAKE/docker" <<'SH'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$FAKE_CALLS"
case "$*" in
  "pull "*)
    if [ -f "$FAKE_SENT/pull-refused" ]; then echo "Error response from daemon: error from registry: denied" >&2; exit 1; fi
    if [ -f "$FAKE_SENT/pull-resets" ]; then rm -f "$FAKE_SENT/pull-resets"; echo "read: connection reset by peer" >&2; exit 1; fi ;;
  # The release-signature gate (bin/lib/signatures.sh) as a signed release answers it (a fictitious digest).
  *"triangulate --type digest "*) ref="${!#}"; printf '%s@sha256:%064d\n' "${ref%:*}" 0 ;;
  *"image inspect --format"*org.opencontainers.image.version*) printf '0.0.0\n' ;;
esac
exit 0
SH
# The playbook. Keeps what it was handed; makes `admin` once, as the blueprint's state: created does; fails on request,
# before or after that.
cat > "$FAKE/ansible-playbook" <<'SH'
#!/usr/bin/env bash
printf 'ansible-playbook %s\n' "$*" >> "$FAKE_CALLS"
n=$(( $(find "$FAKE_SENT" -name 'vars-*.json' | wc -l) + 1 ))
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$FAKE_SENT/vars-$n.json" ;; esac; done
stat -c %i secrets/initial-admin-password > "$FAKE_SENT/record-inode" 2>/dev/null || : > "$FAKE_SENT/record-inode"
if [ -f "$FAKE_SENT/fail-before-blueprint" ]; then
  rm -f "$FAKE_SENT/fail-before-blueprint"; echo "TASK [common : something early]"; echo "fatal: [workforce-local]: FAILED!"; exit 2
fi
[ -s "$FAKE_SENT/admin-made-with" ] || python3 -I -c 'import json,sys; sys.stdout.write(json.load(open(sys.argv[1]))["ak_admin_password"])' \
  "$FAKE_SENT/vars-$n.json" > "$FAKE_SENT/admin-made-with"
if [ -f "$FAKE_SENT/fail-after-blueprint" ]; then
  rm -f "$FAKE_SENT/fail-after-blueprint"; echo "TASK [workforce : something later]"; echo "fatal: [workforce-local]: FAILED!"; exit 2
fi
exit 0
SH
cat > "$FAKE/id" <<'SH'
#!/usr/bin/env bash
case "$*" in -un) echo workforce_app_sa ;; *) echo 1500 ;; esac
SH
cat > "$FAKE/curl" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *ifconfig.me*) echo 203.0.113.9 ;;
  *http_code*) echo 200 ;;
esac
SH
for t in chown sudo ansible-galaxy sleep; do
  printf '#!/usr/bin/env bash\nprintf "%s %%s\\n" "$*" >> "$FAKE_CALLS"\n' "$t" > "$FAKE/$t"
done
chmod +x "$FAKE"/*
export PATH="$FAKE:$PATH" FAKE_CALLS="$WORK/calls" FAKE_SENT="$SENT"
export DOCKER_HOST="unix://$WORK/no-such.sock" HOME="$WORK/home" TMPDIR="$WORK/tmp"
# A service user nobody has here: the installer reads the registry login from its home, which must not exist.
export SERVICE_USER="wf-nobody-$$"

# A clone of the bundle, with the environment file a first install reads. Not the repo's own test.env: that one sets
# the relay, and these runs answer the relay question.
make_bundle() { # make_bundle <dir> [environment-file line]...
  local d="$1"; shift
  mkdir -p "$d/environments" "$d/ansible" "$d/secrets/tls"
  cp -r "$REPO/bin" "$d/bin"
  cp "$REPO/cosign.pub" "$d/cosign.pub"
  : > "$d/ansible/site.yml"
  printf 'services: {}\n' > "$d/compose.yaml"
  printf 'ENV_NAME=test\nBASE_DOMAIN=example.test\nTLS_MODE=certs\nAPP_VERSION=0.0.0\n' > "$d/environments/test.env"
  for l in "$@"; do printf '%s\n' "$l" >> "$d/environments/test.env"; done
  printf '#!/usr/bin/env bash\nprintf "doctor %%s\\n" "$*" >> "$FAKE_CALLS"\n' > "$d/bin/doctor.sh"
  chmod +x "$d/bin/doctor.sh"
}
reset_run() { : > "$FAKE_CALLS"; rm -f "$SENT"/*; }
install_in() { # install_in <dir> <answers file or /dev/null> <output file>
  ( cd "$1" && bash ./bin/install.sh --env test --smoke --version 0.0.0 ) < "$2" > "$3" 2>&1
}
# The answers to a first install: Enter for a generated password, no recovery email, local backups only, then the
# relay (Other: host and port, user, password, the default From) and the alert address, with an uptime check.
answers_generated() {
  printf '\n\n\n7\nsmtp.example.test:587\nrelay-user@example.test\n%s\n\nops@elsewhere.example\n%s\n' "$RELAY_PW" "$HEARTBEAT"
}

# ------------------------------------------------------------------ fails after the blueprint made admin
B="$WORK/after"; make_bundle "$B"; reset_run
answers_generated > "$WORK/answers"
touch "$SENT/fail-after-blueprint"
install_in "$B" "$WORK/answers" "$WORK/out1"; rc=$?
check "after the blueprint: the first try fails" "$rc" 1
contains "after the blueprint: it says to resume" "$(cat "$WORK/out1")" "Fix the cause, then resume"
contains "after the blueprint: it says where the password is kept" "$(cat "$WORK/out1")" "kept in secrets/initial-admin-password"
REC="$(cat "$B/secrets/initial-admin-password" 2>/dev/null)"; REC="${REC%$'\n'}"
check "554: the generated password is saved before the playbook" "$([ -s "$B/secrets/initial-admin-password" ] && echo saved)" saved
check "554: owner-read-only" "$(mode_of "$B/secrets/initial-admin-password")" 400
same "554: admin was made with the saved password" "$(cat "$SENT/admin-made-with")" "$REC"
never_in "554: the failed try never shows it" "$REC" "$WORK/out1"
check "552: .env is owner-only" "$(mode_of "$B/.env")" 600
( cd "$B" && . ./bin/lib/env-file.sh && env_file_problem .env ) > "$WORK/envprob"
check "552: the scripts can read that .env" "$(cat "$WORK/envprob")" ""
check "552: the relay answers are in it" "$(cd "$B" && . ./bin/lib/common.sh && printf '%s|%s|%s|%s|%s' "$(env_get SMTP_HOST)" "$(env_get SMTP_PORT)" "$(env_get SMTP_USERNAME)" "$(env_get SMTP_STARTTLS)" "$(env_get SMTP_FROM)")" \
  "smtp.example.test|587|relay-user@example.test|true|noreply@example.test"
same "552: the relay password is in it" "$(cd "$B" && . ./bin/lib/common.sh && env_get SMTP_PASSWORD)" "$RELAY_PW"
check "552: the alert address is in it" "$(cd "$B" && . ./bin/lib/common.sh && env_get OPS_ALERT_EMAIL)" "ops@elsewhere.example"
same "552: the uptime check is in it" "$(cd "$B" && . ./bin/lib/common.sh && env_get OPS_HEARTBEAT_URL)" "$HEARTBEAT"

# --- resumed: the same password, and the same mail answers, reach the playbook. Nothing is asked.
rm -f "$SENT"/vars-*.json; : > "$FAKE_CALLS"
install_in "$B" /dev/null "$WORK/out2"; rc=$?
check "resume: succeeds" "$rc" 0
V="$SENT/vars-1.json"
same "554 resume: the playbook gets the saved password" "$(json_get "$V" ak_admin_password)" "$REC"
same "554 resume: which is what admin has" "$(cat "$SENT/admin-made-with")" "$REC"
never_in "554 resume: the password isn't shown" "$REC" "$WORK/out2"
contains "554 resume: it says where to read it" "$(cat "$WORK/out2")" "cat ./secrets/initial-admin-password"
check "554 resume: the file stays owner-read-only" "$(mode_of "$B/secrets/initial-admin-password")" 400
check "552 resume: relay" "$(json_get "$V" smtp_host):$(json_get "$V" smtp_port):$(json_get "$V" smtp_starttls)" "smtp.example.test:587:true"
check "552 resume: user and From" "$(json_get "$V" smtp_username) $(json_get "$V" smtp_from)" "relay-user@example.test noreply@example.test"
same "552 resume: the relay password" "$(json_get "$V" smtp_password)" "$RELAY_PW"
check "552 resume: the alert address" "$(json_get "$V" ops_alert_email)" "ops@elsewhere.example"
same "552 resume: the uptime check" "$(json_get "$V" ops_heartbeat_url)" "$HEARTBEAT"
never_in "no password on any command line" "$REC" "$FAKE_CALLS"
never_in "no relay password on any command line" "$RELAY_PW" "$FAKE_CALLS"
never_in "the install logs hold no admin password" "$REC" "$B/logs"
never_in "the vars file is gone" "$REC" "$WORK/tmp"
check "554 resume: no file outside secrets/ holds the password" "$(grep -rlF --exclude-dir=secrets -- "$REC" "$B" | wc -l | tr -d ' ')" 0
check "554 resume: the install has finished, so nothing is pending" "$([ -e "$B/secrets/first-admin-pending" ] && echo pending || echo none)" none

# --- run again once installed: the record is the operator's now, and is never handed to the playbook (the blueprint
# file it renders is readable on the host; review of issue 554). A random value goes instead, which `admin` never gets.
rm -f "$SENT"/vars-*.json; : > "$FAKE_CALLS"
install_in "$B" /dev/null "$WORK/out2b"; rc=$?
check "installed, run again: succeeds" "$rc" 0
GOT="$(json_get "$SENT/vars-1.json" ak_admin_password)"
check "installed, run again: the playbook doesn't get the record" "$([ -n "$GOT" ] && [ "$GOT" != "$REC" ] && echo random)" random
same "installed, run again: admin keeps its password" "$(cat "$SENT/admin-made-with")" "$REC"
contains "installed, run again: it still says where the record is" "$(cat "$WORK/out2b")" "cat ./secrets/initial-admin-password"

# --- the registry refuses the pull after the signature checked out (Workforce issue 160): the one hint there is
# (bin/lib/signatures.sh), and the playbook isn't run.
: > "$FAKE_CALLS"; touch "$SENT/pull-refused"
install_in "$B" /dev/null "$WORK/out2c"; check "pull refused: stops" "$?" 1
rm -f "$SENT/pull-refused"
HINT="$(. "$B/bin/lib/signatures.sh" && registry_login_hint)"
contains "pull refused: the way out, as every script says it" "$(cat "$WORK/out2c")" "$HINT"
contains "pull refused: the registry's own reason" "$(cat "$WORK/out2c")" "error from registry: denied"
check "pull refused: the playbook isn't run, and the pull isn't tried again" "$(grep -c '^ansible-playbook' "$FAKE_CALLS"):$(grep -c '^docker pull' "$FAKE_CALLS")" 0:1
: > "$FAKE_CALLS"; touch "$SENT/pull-resets"
install_in "$B" /dev/null "$WORK/out2c"; check "the network resets the pull once: it tries again and carries on" "$?:$(grep -c '^docker pull' "$FAKE_CALLS")" 0:2
contains "the network resets the pull once: said" "$(cat "$WORK/out2c")" "Pull attempt 1 failed"

# --- a .env bash can't read: named in words before anything else, and left as it is
cp "$B/.env" "$WORK/env.good"; printf 'OPERATOR_NOTE=fictitious note\n' >> "$B/.env"; cp "$B/.env" "$WORK/env.bad"; : > "$FAKE_CALLS"
install_in "$B" /dev/null "$WORK/out2d"; check "a .env that can't be read: stops" "$?" 1
contains "a .env that can't be read: which setting" "$(cat "$WORK/out2d")" "Nothing was changed: .env line $(wc -l < "$WORK/env.bad" | tr -d ' '): OPERATOR_NOTE's value has a space but no quotes"
check "a .env that can't be read: its value isn't shown" "$(grep -c 'fictitious note' "$WORK/out2d")" 0
check "a .env that can't be read: left as it was, nothing run" "$(cmp -s "$B/.env" "$WORK/env.bad" && echo same):$(grep -c -e '^ansible-playbook' -e 'docker pull' "$FAKE_CALLS")" same:0
cp "$WORK/env.good" "$B/.env"

# ------------------------------------------------------------------ fails before the blueprint made admin
B="$WORK/before"; make_bundle "$B"; reset_run
touch "$SENT/fail-before-blueprint"
install_in "$B" "$WORK/answers" "$WORK/out3"; rc=$?
check "before the blueprint: the first try fails" "$rc" 1
check "before the blueprint: nobody made admin yet" "$([ -e "$SENT/admin-made-with" ] && echo made || echo not)" not
REC="$(cat "$B/secrets/initial-admin-password" 2>/dev/null)"; REC="${REC%$'\n'}"
: > "$FAKE_CALLS"
install_in "$B" /dev/null "$WORK/out4"; rc=$?
check "before the blueprint, resumed: succeeds" "$rc" 0
same "554: admin is made with the password saved at the first try" "$(cat "$SENT/admin-made-with")" "$REC"

# ------------------------------------------------------------------ a first install that just works
B="$WORK/clean"; make_bundle "$B"; reset_run
install_in "$B" "$WORK/answers" "$WORK/out5"; rc=$?
check "clean install: succeeds" "$rc" 0
REC="$(cat "$B/secrets/initial-admin-password" 2>/dev/null)"; REC="${REC%$'\n'}"
same "clean install: admin has the saved password" "$(cat "$SENT/admin-made-with")" "$REC"
check "clean install: the summary shows it once" "$(grep -cF -- "$REC" "$WORK/out5")" 1
check "clean install: the file isn't written again after the playbook" "$(stat -c %i "$B/secrets/initial-admin-password")" "$(cat "$SENT/record-inode")"
check "clean install: owner-read-only" "$(mode_of "$B/secrets/initial-admin-password")" 400
check "clean install: no warning about the record" "$(grep -c 'WARNING' "$WORK/out5")" 0
check "clean install: nothing pending once it has converged" "$([ -e "$B/secrets/first-admin-pending" ] && echo pending || echo none)" none
rm -f "$SENT"/vars-*.json
install_in "$B" /dev/null "$WORK/out5b"; rc=$?
check "clean install, run again: succeeds" "$rc" 0
GOT="$(json_get "$SENT/vars-1.json" ak_admin_password)"
check "clean install, run again: the playbook doesn't get the record" "$([ -n "$GOT" ] && [ "$GOT" != "$REC" ] && echo random)" random
# Installed before the pending note existed: a record, .env, no note. The same: the record stays out of the playbook.
rm -f "$SENT"/vars-*.json "$B/secrets/first-admin-pending"
install_in "$B" /dev/null "$WORK/out5c"; rc=$?
GOT="$(json_get "$SENT/vars-1.json" ak_admin_password)"
check "installed before this change, run again: the playbook doesn't get the record" "$([ "$rc" -eq 0 ] && [ -n "$GOT" ] && [ "$GOT" != "$REC" ] && echo random)" random
check "the summary never writes the record" "$(sed -n '/^# -* summary/,$p' "$REPO/bin/install.sh" | grep -c '> *secrets/initial-admin-password\|> *"\$ADMIN_RECORD"')" 0

# ------------------------------------------------------------------ an earlier try saved one and stopped before .env
B="$WORK/earlier"; make_bundle "$B"; reset_run
EARLIER="fictitious-earlier-$$-0123456789"
printf '%s\n' "$EARLIER" > "$B/secrets/initial-admin-password"; chmod 400 "$B/secrets/initial-admin-password"
install_in "$B" "$WORK/answers" "$WORK/out6"; rc=$?
check "earlier try: succeeds" "$rc" 0
same "earlier try: Enter uses the saved one" "$(json_get "$SENT/vars-1.json" ak_admin_password)" "$EARLIER"
contains "earlier try: and says so" "$(cat "$WORK/out6")" "Using the password generated for the earlier try"

# ------------------------------------------------------------------ a typed password is never saved
B="$WORK/typed"; make_bundle "$B"; reset_run
printf '%s\n%s\n\n\n\n\n' "$TYPED_PW" "$TYPED_PW" > "$WORK/answers-typed"   # then: no relay, no alert address, no uptime check
install_in "$B" "$WORK/answers-typed" "$WORK/out7"; rc=$?
check "typed: succeeds" "$rc" 0
check "typed: no password file" "$([ -e "$B/secrets/initial-admin-password" ] && echo there || echo none)" none
same "typed: the playbook gets the typed one" "$(json_get "$SENT/vars-1.json" ak_admin_password)" "$TYPED_PW"
never_in "typed: never shown" "$TYPED_PW" "$WORK/out7"
check "552 typed, no relay: .env says so" "$(cd "$B" && grep -c "^SMTP_HOST=''\$" .env)" 1

# ------------------------------------------------------------------ a typed password, and the install stops before admin is made
B="$WORK/typed-stop"; make_bundle "$B"; reset_run
touch "$SENT/fail-before-blueprint"
install_in "$B" "$WORK/answers-typed" "$WORK/out9"; rc=$?
check "typed, stopped: the first try fails" "$rc" 1
contains "typed, stopped: it says the resume asks again" "$(cat "$WORK/out9")" "resuming asks for it again"
check "typed, stopped: nothing points at a record" "$(grep -c 'kept in secrets/initial-admin-password' "$WORK/out9")" 0
check "typed, stopped: still no password file" "$([ -e "$B/secrets/initial-admin-password" ] && echo there || echo none)" none
# Without a terminal the resume can't ask: it stops before anything runs, rather than make admin with a guess.
: > "$FAKE_CALLS"
install_in "$B" /dev/null "$WORK/out10"; rc=$?
check "typed, resumed with no answers: stops" "$rc" 1
contains "typed, resumed with no answers: says to run it in a terminal" "$(cat "$WORK/out10")" "in a terminal"
check "typed, resumed with no answers: the playbook didn't run" "$(grep -c '^ansible-playbook' "$FAKE_CALLS")" 0
# Typed again: admin is made with it.
printf '%s\n%s\n' "$TYPED_PW" "$TYPED_PW" > "$WORK/answers-again"
rm -f "$SENT"/vars-*.json
install_in "$B" "$WORK/answers-again" "$WORK/out11"; rc=$?
check "typed, resumed: succeeds" "$rc" 0
same "554: admin is made with the password typed again" "$(cat "$SENT/admin-made-with")" "$TYPED_PW"
contains "typed, resumed: says to sign in with it" "$(cat "$WORK/out11")" "the administrator password you typed"
never_in "typed, resumed: never shown" "$TYPED_PW" "$WORK/out9" "$WORK/out10" "$WORK/out11" "$FAKE_CALLS" "$B/logs"
check "typed, resumed: never saved" "$([ -e "$B/secrets/initial-admin-password" ] && echo there || echo none)" none
check "typed, resumed: nothing pending after" "$([ -e "$B/secrets/first-admin-pending" ] && echo pending || echo none)" none
# Once installed, a run again asks nothing.
rm -f "$SENT"/vars-*.json
install_in "$B" /dev/null "$WORK/out12"; rc=$?
check "typed, installed, run again: asks nothing and succeeds" "$rc" 0

# --- the same, but Enter at the resume: one is generated and saved, and that is the one admin gets
B="$WORK/typed-enter"; make_bundle "$B"; reset_run
touch "$SENT/fail-before-blueprint"
install_in "$B" "$WORK/answers-typed" "$WORK/out13"
printf '\n' > "$WORK/answers-enter"
install_in "$B" "$WORK/answers-enter" "$WORK/out14"; rc=$?
check "typed, Enter at the resume: succeeds" "$rc" 0
REC="$(cat "$B/secrets/initial-admin-password" 2>/dev/null)"; REC="${REC%$'\n'}"
same "typed, Enter at the resume: admin has the one saved" "$(cat "$SENT/admin-made-with")" "$REC"
contains "typed, Enter at the resume: says where it is" "$(cat "$WORK/out14")" "cat ./secrets/initial-admin-password"
never_in "typed, Enter at the resume: never shown" "$REC" "$WORK/out14"

# --- an earlier try generated one, this one types its own and stops before admin is made
B="$WORK/earlier-typed"; make_bundle "$B"; reset_run
EARLIER="fictitious-earlier-$$-9876543210"
printf '%s\n' "$EARLIER" > "$B/secrets/initial-admin-password"; chmod 400 "$B/secrets/initial-admin-password"
printf 'generated\n' > "$B/secrets/first-admin-pending"
touch "$SENT/fail-before-blueprint"
install_in "$B" "$WORK/answers-typed" "$WORK/out15"; rc=$?
check "earlier, then typed: the first try fails" "$rc" 1
ASIDE="$(find "$B/secrets" -maxdepth 1 -name 'initial-admin-password.earlier-try.*' | head -1)"
same "earlier, then typed: the earlier record is set aside, not removed" "$([ -n "$ASIDE" ] && cat "$ASIDE")" "$EARLIER"
check "earlier, then typed: still owner-read-only" "$([ -n "$ASIDE" ] && mode_of "$ASIDE")" 400
check "earlier, then typed: nothing left under the record's name" "$([ -e "$B/secrets/initial-admin-password" ] && echo there || echo none)" none
contains "earlier, then typed: and it says where" "$(cat "$WORK/out15")" "initial-admin-password.earlier-try."
contains "earlier, then typed: the resume will ask" "$(cat "$WORK/out15")" "resuming asks for it again"
install_in "$B" "$WORK/answers-again" "$WORK/out16"; rc=$?
check "earlier, then typed, resumed: succeeds" "$rc" 0
same "earlier, then typed, resumed: admin gets the typed one, not the earlier one" "$(cat "$SENT/admin-made-with")" "$TYPED_PW"
check "earlier, then typed, resumed: nothing calls the earlier one the password" "$(grep -c 'cat ./secrets/initial-admin-password' "$WORK/out16")" 0

# ------------------------------------------------------------------ an environment file's value .env can't quote
B="$WORK/envfile"; make_bundle "$B" "SMTP_HOST=mailpit" "SMTP_PORT=1025" "SMTP_PASSWORD=\"it's-fictitious\""; reset_run
printf '\n\n\n\n\n' > "$WORK/answers-envfile"   # the relay comes from the environment file; no alert address
install_in "$B" "$WORK/answers-envfile" "$WORK/out8"; rc=$?
check "environment file: succeeds" "$rc" 0
check "environment file: the relay is kept" "$(cd "$B" && . ./bin/lib/common.sh && env_get SMTP_HOST)" "mailpit"
check "environment file: a value with a quote is left out of .env" "$(grep -c '^SMTP_PASSWORD=' "$B/.env")" 0
contains "environment file: and it says so" "$(cat "$WORK/out8")" "SMTP_PASSWORD (from the environment file)"
( cd "$B" && . ./bin/lib/env-file.sh && env_file_problem .env ) > "$WORK/envprob"
check "environment file: the scripts can read that .env" "$(cat "$WORK/envprob")" ""

echo "first-install resume self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
