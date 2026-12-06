#!/usr/bin/env bash
# truststore-task-test.sh — hermetic self-test of the playbook's truststore task (ansible/roles/workforce, "api JVM
# truststore present"; Workforce issue 555). The task's own shell, run on a folder of its own, with docker and keytool
# as fakes: the fake docker runs the container's script with the folder it mounts in place of /out, and the fake
# keytool keeps one line per alias. No Docker, no network, nothing outside its own folder.
#   ./bin/tests/truststore-task-test.sh      exit 0 = all pass
set -uo pipefail
exec </dev/null
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
ROLE="$REPO/ansible/roles/workforce/tasks/main.yml"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
FAKE="$WORK/fake"; JRE="$WORK/jre"
mkdir -p "$FAKE" "$JRE/lib/security"
printf 'the JRE default roots\n' > "$JRE/lib/security/cacerts"

PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# docker run --rm -e K=V... -v SRC:/out IMAGE sh -euc SCRIPT — the script runs here, SRC standing in for /out.
cat > "$FAKE/docker" <<'SH'
#!/usr/bin/env bash
printf 'docker %s\n' "$1" >> "$FAKE_CALLS"
[ "$1" = run ] || exit 0
shift
envs=(); src=""; dst=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rm) shift ;;
    -e) envs+=("$2"); shift 2 ;;
    -v) src="${2%%:*}"; dst="${2#*:}"; dst="${dst%%:*}"; shift 2 ;;
    *) break ;;
  esac
done
shift   # the image
[ "$1" = sh ] && [ "$dst" = /out ] || { echo "fake docker: not the expected call" >&2; exit 99; }
# What the container finds: under --system-docker it runs as the host root, so a truststore it made would be root's.
if [ -f "$src/api-truststore.jks" ] && [ ! -L "$src/api-truststore.jks" ]; then stat -c %i "$src/api-truststore.jks" > "$FAKE_SEEN"
else echo "no file" > "$FAKE_SEEN"; fi
script="${3//\/out/$src}"
exec env "${envs[@]}" JAVA_HOME="$FAKE_JRE" PATH="$FAKE_KT:$PATH" sh "$2" "$script"
SH
# keytool, as far as the task uses it. The keystore is a text file: one "alias fingerprint" line per entry.
mkdir -p "$WORK/kt"
cat > "$WORK/kt/keytool" <<'SH'
#!/usr/bin/env bash
printf 'keytool %s\n' "$1" >> "$FAKE_CALLS"
op="$1"; shift; alias=""; file=""; ks=""
while [ $# -gt 0 ]; do
  case "$1" in
    -alias) alias="$2"; shift 2 ;;
    -file) file="$2"; shift 2 ;;
    -keystore) ks="$2"; shift 2 ;;
    -storepass) shift 2 ;;
    *) shift ;;
  esac
done
fp() { sha256sum < "$1" | cut -c1-64; }
case "$op" in
  -printcert) [ -f "$file" ] || exit 1; printf 'Owner: CN=test\n\t SHA256: %s\n' "$(fp "$file")" ;;
  -list) line="$(grep "^$alias " "$ks")" || { echo "keytool error: Alias <$alias> does not exist" >&2; exit 1; }
         printf 'Alias name: %s\n\t SHA256: %s\n' "$alias" "${line#* }" ;;
  -delete) grep -q "^$alias " "$ks" || exit 1; grep -v "^$alias " "$ks" > "$ks.t"; cat "$ks.t" > "$ks"; rm -f "$ks.t" ;;
  -importcert)
    [ -f "$FAKE_KT_FAILS" ] && { echo "keytool error: fictitious failure" >&2; exit 1; }
    [ -f "$file" ] || { echo "keytool error: java.io.FileNotFoundException: $file" >&2; exit 1; }
    grep -q "^$alias " "$ks" && { echo "keytool error: Certificate not imported, alias <$alias> already exists" >&2; exit 1; }
    printf '%s %s\n' "$alias" "$(fp "$file")" >> "$ks" ;;
esac
SH
chmod +x "$FAKE/docker" "$WORK/kt/keytool"
export PATH="$FAKE:$PATH" FAKE_CALLS="$WORK/calls" FAKE_JRE="$JRE" FAKE_KT="$WORK/kt" FAKE_KT_FAILS="$WORK/kt-fails" FAKE_SEEN="$WORK/seen"
export DOCKER_HOST="unix://$WORK/no-such.sock"

# The task's shell, as ansible runs it, with its paths moved to the folder given.
task_shell() { # task_shell <folder>
  awk '
    index($0, "- name: api JVM truststore") == 1 { found = 1; next }
    found && /^  ansible\.builtin\.shell: \|/ { body = 1; next }
    body && /^    / { print substr($0, 5); next }
    body { exit }' "$ROLE" | sed -e "s|/opt/workforce-deploy|$1|g"
}
make_ca() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$WORK/k.tmp" -subj "/CN=$2" -days 2 -out "$1" 2>/dev/null; rm -f "$WORK/k.tmp"; }
der_fp() { openssl x509 -in "$1" -outform DER | sha256sum | cut -c1-64; }
D="$WORK/box"; mkdir -p "$D/secrets/tls"; cp -r "$REPO/bin" "$D/bin"
task_shell "$D" > "$WORK/task.sh"
[ -s "$WORK/task.sh" ] || { echo "FAIL: no truststore task in $ROLE"; exit 1; }
run_task() { : > "$FAKE_CALLS"; bash "$WORK/task.sh" > "$WORK/out" 2> "$WORK/err"; }

check "the task never uses the host's /tmp for the certificate" "$(task_shell /opt/workforce-deploy | grep -c '/tmp')" 0
check "the task stops on the first error" "$(grep -c '^set -euo pipefail' "$WORK/task.sh")" 1
# ansible splits a shell task's text on quotes before running it, comments included.
check "quotes balance, for ansible" "$(( $(tr -cd "'" < "$WORK/task.sh" | wc -c) % 2 )):$(( $(tr -cd '"' < "$WORK/task.sh" | wc -c) % 2 ))" 0:0
check "no jinja left but what ansible fills" "$(grep -c '{{\|{%\|{#' "$WORK/task.sh")" 0

# --- certs mode: the test CA goes in, from a file the container can see
make_ca "$D/secrets/tls/ca.crt" "Fictitious Test CA"
printf 'the JRE default roots\n' > "$D/secrets/api-truststore.jks"; chmod 600 "$D/secrets/api-truststore.jks"
run_task; rc=$?
check "certs mode: the task succeeds" "$rc" 0
check "certs mode: the test CA is imported" "$(grep -c "^care-angels-test-ca $(der_fp "$D/secrets/tls/ca.crt")\$" "$D/secrets/api-truststore.jks")" 1
check "certs mode: the default roots are kept" "$(grep -c 'the JRE default roots' "$D/secrets/api-truststore.jks")" 1
check "certs mode: ansible counts it a change" "$(grep -c 'test CA imported' "$WORK/out")" 1
check "certs mode: the truststore is readable by the containers" "$(mode_of "$D/secrets/api-truststore.jks")" 644
check "certs mode: no certificate is left in secrets/" "$(find "$D/secrets" -maxdepth 1 -name '*.der' | wc -l | tr -d ' ')" 0

# --- run again: already there counts as done
run_task; rc=$?
check "again: the task succeeds" "$rc" 0
check "again: nothing imported" "$(grep -c 'keytool -importcert' "$FAKE_CALLS")" 0
check "again: one entry, not two" "$(grep -c '^care-angels-test-ca ' "$D/secrets/api-truststore.jks")" 1

# --- install.sh's root phase got there first, under the same alias
printf 'the JRE default roots\ncare-angels-test-ca %s\n' "$(der_fp "$D/secrets/tls/ca.crt")" > "$D/secrets/api-truststore.jks"
run_task; rc=$?
check "root phase first: the task succeeds" "$rc" 0
check "root phase first: nothing imported" "$(grep -c 'keytool -importcert' "$FAKE_CALLS")" 0

# --- a new test CA replaces the old one
make_ca "$D/secrets/tls/ca.crt" "Another Fictitious Test CA"
run_task; rc=$?
check "new CA: the task succeeds" "$rc" 0
check "new CA: the new one is trusted" "$(grep -c "^care-angels-test-ca $(der_fp "$D/secrets/tls/ca.crt")\$" "$D/secrets/api-truststore.jks")" 1
check "new CA: the old one is gone" "$(grep -c '^care-angels-test-ca ' "$D/secrets/api-truststore.jks")" 1

# --- the root phase's copy failed: the truststore is made from the JRE's own, then the CA goes in
rm -f "$D/secrets/api-truststore.jks"
run_task; rc=$?
check "no truststore: the task succeeds" "$rc" 0
check "no truststore: made from the JRE's default roots" "$(grep -c 'the JRE default roots' "$D/secrets/api-truststore.jks")" 1
check "no truststore: and the CA is in it" "$(grep -c '^care-angels-test-ca ' "$D/secrets/api-truststore.jks")" 1
check "no truststore: ansible counts it a change" "$(grep -c 'truststore: created' "$WORK/out")" 1
# The finding of the review of issue 555: made by the container under --system-docker, it was root's, and secret_modes
# (update.sh) stopped on it. Made here first, the container only writes into it.
check "no truststore: it is made before the container runs, and the container keeps that file" \
  "$(cat "$WORK/seen")" "$(stat -c %i "$D/secrets/api-truststore.jks")"
check "no truststore: owned like secrets/" "$(stat -c %u:%g "$D/secrets/api-truststore.jks")" "$(stat -c %u:%g "$D/secrets")"
# docker made a folder where the file should be (a bind mount of a missing file)
rm -f "$D/secrets/api-truststore.jks"; mkdir "$D/secrets/api-truststore.jks"
run_task; rc=$?
check "a folder in its place: the task succeeds" "$rc" 0
check "a folder in its place: now a file" "$([ -f "$D/secrets/api-truststore.jks" ] && echo file)" file
check "a folder in its place: the file is made before the container runs" \
  "$(cat "$WORK/seen")" "$(stat -c %i "$D/secrets/api-truststore.jks")"

# --- an import that fails stops the install, and still leaves no certificate behind
make_ca "$D/secrets/tls/ca.crt" "A Third Fictitious Test CA"
touch "$FAKE_KT_FAILS"
run_task; rc=$?
rm -f "$FAKE_KT_FAILS"
check "failed import: the task fails" "$([ "$rc" -ne 0 ] && echo failed)" failed
check "failed import: no certificate is left in secrets/" "$(find "$D/secrets" -maxdepth 1 -name '*.der' | wc -l | tr -d ' ')" 0

# --- other modes: a public CA's certificate, already trusted. Nothing is fetched or imported.
rm -rf "$D/secrets/tls"
printf 'the JRE default roots\n' > "$D/secrets/api-truststore.jks"
run_task; rc=$?
check "public certificates: the task succeeds" "$rc" 0
check "public certificates: docker isn't used" "$(grep -c '^docker' "$FAKE_CALLS")" 0
check "public certificates: the truststore is left as it is" "$(cat "$D/secrets/api-truststore.jks")" "the JRE default roots"
check "public certificates: no change" "$(grep -c 'truststore: unchanged' "$WORK/out")" 1
rm -f "$D/secrets/api-truststore.jks"
run_task; rc=$?
check "public certificates, no truststore: the task succeeds" "$rc" 0
check "public certificates, no truststore: made from the JRE's" "$(cat "$D/secrets/api-truststore.jks")" "the JRE default roots"
check "public certificates, no truststore: nothing imported" "$(grep -c 'keytool -importcert' "$FAKE_CALLS")" 0
check "public certificates, no truststore: made before the container runs" \
  "$(cat "$WORK/seen")" "$(stat -c %i "$D/secrets/api-truststore.jks")"

echo "truststore task self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
