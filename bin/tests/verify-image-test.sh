#!/usr/bin/env bash
# Self-test for bin/lib/signatures.sh: a Workforce image is used only by the digest the release key signed
# (Workforce issue 422). Hermetic: temp files and a fake `docker` on PATH that plays the registry and cosign
# and logs what it was asked. bin/tests/verify-image-e2e.sh does the same against a real registry and cosign.
#   ./bin/tests/verify-image-test.sh      exit 0 = all pass
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bundle/bin/lib" "$WORK/fakebin"
cp "$HERE/../lib/signatures.sh" "$WORK/bundle/bin/lib/"
# shellcheck source=../lib/signatures.sh
. "$WORK/bundle/bin/lib/signatures.sh"

PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
contains() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAILN=$((FAILN+1)); printf 'FAIL: %s: [%s] not in: %s\n' "$1" "$3" "$2" ;; esac; }
lacks() { case "$2" in *"$3"*) FAILN=$((FAILN+1)); printf 'FAIL: %s: [%s] should not be in: %s\n' "$1" "$3" "$2" ;; *) PASS=$((PASS+1)) ;; esac; }

REPO=ghcr.io/example/workforce-suite
D="sha256:$(printf '%064d' 0 | tr 0 b)"
OTHER="sha256:$(printf '%064d' 0 | tr 0 c)"

# The fake docker: FAKE_RESOLVE is what triangulate prints (empty = the tag isn't there), FAKE_VERIFY its exit
# status, FAKE_LABEL the pulled image's version label. FAKE_REFUSED is what resolve, verify or pull (FAKE_REFUSED_AT)
# says instead, failing. Every call is logged, one per line.
cat > "$WORK/fakebin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  info) echo '["name=seccomp,profile=builtin"]' ;;
  run)
    args=" $* "
    case "$args" in
      *" triangulate "*)
        [ "${FAKE_REFUSED_AT:-}" != resolve ] || { printf '%s\n' "$FAKE_REFUSED" >&2; exit 1; }
        [ -n "${FAKE_RESOLVE:-}" ] || { echo "Error: MANIFEST_UNKNOWN: manifest unknown" >&2; exit 1; }
        echo "$FAKE_RESOLVE" ;;
      *" verify "*)
        [ "${FAKE_REFUSED_AT:-}" != verify ] || { printf '%s\n' "$FAKE_REFUSED" >&2; exit 1; }
        [ "${FAKE_VERIFY:-0}" = 0 ] || { echo "Error: no matching signatures: invalid signature when validating ASN.1 encoded signature" >&2; exit 1; }
        echo '[{"critical":{}}]' ;;
      *) exit 9 ;;
    esac ;;
  pull)
    [ "${FAKE_REFUSED_AT:-}" != pull ] || { printf '%s\n' "$FAKE_REFUSED" >&2; exit 1; }
    [ "${FAKE_PULL:-0}" = 0 ] || { echo "Error response from daemon: denied" >&2; exit 1; } ;;
  image) [ -n "${FAKE_LABEL+x}" ] || exit 1; echo "$FAKE_LABEL" ;;
  *) exit 9 ;;
esac
FAKE
chmod +x "$WORK/fakebin/docker"
export PATH="$WORK/fakebin:$PATH" FAKE_LOG="$WORK/docker.log"
: > "$FAKE_LOG"

# --- the key file
out="$(release_key_problem)"
contains "no cosign.pub: refused" "$out" "No release key yet"
contains "no cosign.pub: names the issue" "$out" "issue 353"
out="$(verified_image "$REPO" 1.2.3 2>&1)"; rc=$?
check "no cosign.pub: verified_image refuses" "$rc" 1
contains "no cosign.pub: says why" "$out" "No release key yet"
check "no cosign.pub: the registry is never asked" "$(cat "$FAKE_LOG")" ""

# Built from pieces, so this file holds no private-key header for ci-validate's "no private key tracked" check.
PRIV='PRIV''ATE'
printf -- '-----BEGIN ENCRYPTED SIGSTORE %s KEY-----\nabc\n-----END ENCRYPTED SIGSTORE %s KEY-----\n' "$PRIV" "$PRIV" > "$WORK/bundle/cosign.pub"
contains "a private key as cosign.pub" "$(release_key_problem)" "not one public key"
printf -- '-----BEGIN PUBLIC KEY-----\nabc\n-----END PUBLIC KEY-----\n-----BEGIN PUBLIC KEY-----\ndef\n-----END PUBLIC KEY-----\n' > "$WORK/bundle/cosign.pub"
contains "two keys in cosign.pub" "$(release_key_problem)" "not one public key"
: > "$WORK/bundle/cosign.pub"
contains "an empty cosign.pub" "$(release_key_problem)" "not one public key"
printf -- '-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEexample\n-----END PUBLIC KEY-----\n' > "$WORK/bundle/cosign.pub"
check "one public key" "$(release_key_problem)" ""

# --- what can be checked
check "a repository and a version" "$(release_ref_problem "$REPO" 1.2.3)" ""
contains "latest is not a version" "$(release_ref_problem "$REPO" latest)" "'latest' is not a version"
contains "a version with a space" "$(release_ref_problem "$REPO" '1.2 3')" "is not a version"
contains "a version that is shell" "$(release_ref_problem "$REPO" '1;rm -rf /')" "is not a version"
contains "a repository with a tag in it" "$(release_ref_problem "$REPO:1.2.3" 1.2.3)" "is not an image repository"
contains "a repository with capitals" "$(release_ref_problem "ghcr.io/Example/x" 1.2.3)" "is not an image repository"

# --- signed: the digest, verified by digest with the committed key, cosign pinned and locked down
: > "$FAKE_LOG"
got="$(FAKE_RESOLVE="$REPO@$D" FAKE_VERIFY=0 verified_image "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
check "signed: accepted" "$rc" 0
check "signed: the digest, not the tag" "$got" "$REPO@$D"
log="$(cat "$FAKE_LOG")"
contains "resolved once, by tag" "$log" "triangulate --type digest $REPO:1.2.3"
contains "verified by digest with cosign.pub, no transparency log" "$log" "verify --key /release/cosign.pub --insecure-ignore-tlog=true $REPO@$D"
lacks "never verified by tag" "$(grep ' verify ' "$FAKE_LOG")" "$REPO:1.2.3"
contains "cosign is the pinned image" "$log" "$COSIGN_IMAGE"
contains "the committed key, read-only" "$log" "-v $WORK/bundle/cosign.pub:/release/cosign.pub:ro"
contains "cosign: no capabilities" "$log" "--cap-drop ALL"
contains "cosign: read-only" "$log" "--read-only"
contains "cosign: no new privileges" "$log" "--security-opt no-new-privileges:true"
lacks "nothing pulled by verified_image" "$log" "pull"
pinned=no; [[ "$COSIGN_IMAGE" =~ @sha256:[0-9a-f]{64}$ ]] && pinned=yes
check "cosign pinned by digest" "$pinned" yes

# --- refusals: non-zero, a reason, nothing on stdout
refused() {   # LABEL WANT-IN-STDERR  (env set by the caller)
  local out rc
  out="$(verified_image "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
  check "$1: refused" "$rc" 1
  check "$1: nothing to run" "$out" ""
  contains "$1: says why" "$(cat "$WORK/err")" "$2"
}
FAKE_RESOLVE="$REPO@$D" FAKE_VERIFY=1 refused "not signed with the key" "is not signed with the Workforce release key"
FAKE_RESOLVE="" refused "the tag isn't there" "Could not find $REPO:1.2.3"
FAKE_RESOLVE="ghcr.io/example/elsewhere@$D" refused "resolved to another repository" "no usable digest"
FAKE_RESOLVE="$REPO@sha256:short" refused "resolved to no digest" "no usable digest"
FAKE_RESOLVE="$REPO:1.2.3" refused "resolved to a tag" "no usable digest"

# --- the registry refuses this server's login (Workforce issue 160): still refused, with the way out, and never
# "not signed" or "not there", which nobody could have checked. The words are the pinned cosign's and docker's own.
HINT="docker login ghcr.io -u <github-user>"
URL="https://ghcr.io/token?scope=repository%3Aexample%2Fworkforce-suite%3Apull&service=ghcr.io"
EXPIRED="Error: GET $URL: DENIED: denied
error during command execution: GET $URL: DENIED: denied"
NO_LOGIN="WARNING: Skipping tlog verification is an insecure practice that lacks transparency and auditability verification for the signature.
error during command execution: GET $URL: UNAUTHORIZED: authentication required"
# The stored login is sent for cosign's own public image too, so that pull can be the one refused.
COSIGN_PULL="Unable to find image 'ghcr.io/sigstore/cosign/cosign:v3' locally
docker: Error response from daemon: error from registry: denied

Run 'docker run --help' for more information"
export FAKE_REFUSED FAKE_REFUSED_AT
for FAKE_REFUSED in "$EXPIRED" "$NO_LOGIN" "$COSIGN_PULL"; do
  FAKE_REFUSED_AT=resolve FAKE_RESOLVE="$REPO@$D" refused "login refused, finding the version" "$HINT"
  lacks "login refused, finding the version: not called missing" "$(cat "$WORK/err")" "Could not find"
  contains "login refused, finding the version: the registry's reason too" "$(head -1 "$WORK/err" | tr '[:upper:]' '[:lower:]')" "$(grep -oiE 'denied|unauthorized' <<<"$FAKE_REFUSED" | head -1 | tr '[:upper:]' '[:lower:]')"
  FAKE_REFUSED_AT=verify FAKE_RESOLVE="$REPO@$D" refused "login refused, checking the signature" "$HINT"
  contains "login refused, checking the signature: that is what it says" "$(cat "$WORK/err")" "could not be checked"
  lacks "login refused, checking the signature: not called unsigned" "$(cat "$WORK/err")" "not signed"
done
contains "login refused: whose login, and where to read more" "$(cat "$WORK/err")" "As workforce_app_sa run:"
contains "login refused: the runbook's section" "$(cat "$WORK/err")" "Replacing the GitHub token"
check "the runbook has that section" "$(grep -c '^### Replacing the GitHub token$' "$HERE/../../RUNBOOK.md")" 1
FAKE_REFUSED="Error response from daemon: error from registry: denied"
got="$(FAKE_REFUSED_AT=pull FAKE_RESOLVE="$REPO@$D" FAKE_LABEL=1.2.3 verified_pull "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
check "login refused, pulling: refused" "$rc:$got" "1:"
contains "login refused, pulling: the way out" "$(cat "$WORK/err")" "$HINT"
# Not the login: no such hint, and the reason as it was.
FAKE_REFUSED="docker: permission denied while trying to connect to the Docker daemon socket"
FAKE_REFUSED_AT=resolve refused "Docker's socket is closed to this user" "permission denied while trying"
lacks "Docker's socket: no word of a token" "$(cat "$WORK/err")" "docker login"
FAKE_REFUSED_AT="" FAKE_RESOLVE="" refused "no such version" "Could not find $REPO:1.2.3 in the registry"
lacks "no such version: no word of a token" "$(cat "$WORK/err")" "docker login"
FAKE_REFUSED_AT="" FAKE_RESOLVE="$REPO@$D" FAKE_VERIFY=1 refused "a wrong signature" "is not signed with the Workforce release key"
lacks "a wrong signature: no word of a token" "$(cat "$WORK/err")" "docker login"
FAKE_REFUSED_AT=""

# --- verified_pull: the digest is pulled, and the image must say it is that version
: > "$FAKE_LOG"
got="$(FAKE_RESOLVE="$REPO@$D" FAKE_LABEL=1.2.3 verified_pull "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
check "pull: accepted" "$rc" 0
check "pull: prints the digest" "$got" "$REPO@$D"
contains "pull: by digest" "$(cat "$FAKE_LOG")" "pull -q $REPO@$D"
lacks "pull: never by tag" "$(grep '^pull' "$FAKE_LOG")" "$REPO:1.2.3"
got="$(FAKE_RESOLVE="$REPO@$D" FAKE_LABEL=1.2.2 verified_pull "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
check "another version's signed image under the tag: refused" "$rc" 1
check "another version's signed image: nothing to run" "$got" ""
contains "another version's signed image: says why" "$(cat "$WORK/err")" "names a signed image of version '1.2.2', not 1.2.3"
got="$(FAKE_RESOLVE="$REPO@$D" FAKE_LABEL='' verified_pull "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
check "no version label: refused" "$rc" 1
got="$(FAKE_RESOLVE="$REPO@$D" FAKE_PULL=1 FAKE_LABEL=1.2.3 verified_pull "$REPO" 1.2.3 2>"$WORK/err")"; rc=$?
check "pull fails: refused" "$rc" 1
contains "pull fails: says why" "$(cat "$WORK/err")" "Could not pull $REPO@$D"
got="$(FAKE_RESOLVE="$REPO@$D" FAKE_VERIFY=1 FAKE_LABEL=1.2.3 verified_pull "$REPO" 1.2.3 2>/dev/null)"; rc=$?
check "unsigned: verified_pull refuses" "$rc" 1

# --- rootless Docker: cosign runs as the container's root, which is the service user
cat > "$WORK/fakebin/docker-rootless" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in info) echo '["name=seccomp,profile=builtin","name=rootless"]' ;; *) exit 0 ;; esac
FAKE
chmod +x "$WORK/fakebin/docker-rootless"
mkdir -p "$WORK/rl"; cp "$WORK/fakebin/docker-rootless" "$WORK/rl/docker"
: > "$FAKE_LOG"
PATH="$WORK/rl:$PATH" cosign_run version >/dev/null 2>&1
contains "rootless: --user 0:0" "$(cat "$FAKE_LOG")" "--user 0:0"
: > "$FAKE_LOG"
cosign_run version >/dev/null 2>&1
contains "system daemon: the caller's uid" "$(grep '^run' "$FAKE_LOG")" "--user $(id -u):$(id -g)"
mkdir -p "$WORK/home/.docker"; echo '{}' > "$WORK/home/.docker/config.json"
: > "$FAKE_LOG"
HOME="$WORK/home" DOCKER_CONFIG='' cosign_run version >/dev/null 2>&1
contains "the registry login, read-only" "$(grep '^run' "$FAKE_LOG")" "-v $WORK/home/.docker/config.json:/auth/config.json:ro"

# --- pin_app_digest
cd "$WORK" || exit 1
printf 'API_IMAGE=%s\nAPP_VERSION=1.2.3\n' "$REPO" > .env
pin_app_digest "$D"; check "pin: appended" "$(grep -c "^APP_DIGEST=$D$" .env)" 1
pin_app_digest "$OTHER"; check "pin: replaced" "$(grep '^APP_DIGEST=' .env)" "APP_DIGEST=$OTHER"
check "pin: one line" "$(grep -c '^APP_DIGEST=' .env)" 1
pin_app_digest "sha256:nope; rm -rf /"; check "pin: not a digest, refused" "$?" 1
check "pin: not a digest, .env untouched" "$(grep '^APP_DIGEST=' .env)" "APP_DIGEST=$OTHER"

# --- common.sh: every install runs our own gateway by this bundle's pin (Workforce issue 519); the same-version hint
# knows an unsigned install
# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
pinned=no; [[ "$GATEWAY_OWN_IMAGE" =~ ^ghcr\.io/marlon-thomas/workforce-deploy-gateway:latest@sha256:[0-9a-f]{64}$ ]] && pinned=yes
check "own gateway pinned by digest" "$pinned" yes
for old in "ghcr.io/marlon-thomas/workforce-deploy-gateway:latest" "ghcr.io/marlon-thomas/workforce-deploy-gateway" \
           "ghcr.io/marlon-thomas/workforce-deploy-gateway:latest@$D" "caddy:2.8.4" "caddy" \
           "caddy:2.8.4@sha256:226d1f059b75399fe19182893c7184591c07b97afc8dfcf44eeb80c9a77a530f" \
           "docker.io/library/caddy:2.10.2" "docker.io/caddy@$D"; do
  printf 'GATEWAY_IMAGE=%s\nAPP_VERSION=1.2.3\n' "$old" > .env
  pin_gateway_image >/dev/null
  check "gateway repinned from $old" "$(grep '^GATEWAY_IMAGE=' .env)" "GATEWAY_IMAGE=$GATEWAY_OWN_IMAGE"
  check "gateway repinned from $old: the rest of .env kept" "$(grep -c '^APP_VERSION=1.2.3$' .env)" 1
done
printf 'GATEWAY_IMAGE=%s\n' "$GATEWAY_OWN_IMAGE" > .env
check "own gateway already pinned: nothing said" "$(pin_gateway_image)" ""
printf 'GATEWAY_IMAGE=registry.example.org/caddy-custom@%s\n' "$D" > .env
pin_gateway_image >/dev/null
check "an operator's own image left alone" "$(grep '^GATEWAY_IMAGE=' .env)" "GATEWAY_IMAGE=registry.example.org/caddy-custom@$D"
check "same version, signed install" "$(APP_DIGEST="$D" APP_VERSION=1.2.3 same_version_fix)" "./bin/update.sh 1.2.3"
contains "same version, unsigned install" "$(APP_DIGEST='' APP_VERSION=1.2.3 same_version_fix)" "<first signed release>"

printf 'verify-image self-test: %d passed, %d failed\n' "$PASS" "$FAILN"
[ "$FAILN" -eq 0 ]
