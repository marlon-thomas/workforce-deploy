#!/usr/bin/env bash
# The playbook must load on the Ansible a first install really uses: install.sh installs Ubuntu's own
# ansible-core (2.16 on Ubuntu 24.04). That version reads a free-form shell task's text, comments
# included, for balanced quotes and Jinja blocks, so one apostrophe in a comment stopped every first
# install (Workforce issue 548). Updates and the appliance controller never run this playbook, so
# nothing else would notice.
#
# Runs ansible-playbook --syntax-check on site.yml in a pinned Ubuntu 24.04 container with apt's
# ansible-core, installed as install.sh installs it. Then runs three of the playbook's own tasks there,
# for real, as the service user: the one that writes .env (Workforce issues 150 and 431: what env.j2
# doesn't write is kept, a further run changes nothing, no value is printed even with --diff), the
# one that makes the app's sign-in service account (issue 482: a refusal is said in the script's own
# words, and the account's token never appears, even with -vvv) and the ones that apply the sign-in
# set-up (issue 507: two sign-in brands that can't be merged are named; issue 554: the first
# administrator's password is out of the file once it has applied, whatever fails after that; and while
# authentik's own set-up files aren't all applied, ours is applied and the play then says so), with
# docker as a fake. Needs docker; the repository is mounted read-only.
set -euo pipefail
cd "$(dirname "$0")/../.."
IMAGE="ubuntu:24.04@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT

cat > "$WORK/tasks.sh" <<'INSIDE'
#!/usr/bin/env bash
# As the service user, in the container: /tmp/a is the bundle's ansible/ folder.
set -uo pipefail
cd /tmp/t
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
# play ROLE "TASK NAME" VARS-FILE [option]... — that one task of the role, with the role's own files and templates;
# "FIRST .. LAST": those two and every task between them, in the role's order.
play() {
  local role="$1" task="$2" vars="$3"; shift 3
  rm -rf play; mkdir -p play/roles
  cp -r "/tmp/a/roles/$role" play/roles/one
  python3 - "/tmp/a/roles/$role/tasks/main.yml" "$task" play/roles/one/tasks/main.yml <<'PY' || return 99
import sys
import yaml
src, name, out = sys.argv[1:4]
role = yaml.safe_load(open(src, encoding="utf-8"))
at = [[i for i, t in enumerate(role) if t.get("name") == n] for n in name.split(" .. ")]
if any(len(found) != 1 for found in at):
    sys.exit("no single task named " + name)
tasks = role[at[0][0]:at[-1][0] + 1]
for t in (s for t in tasks for s in t.get("block", [t])):
    if "retries" in t:
        t["retries"], t["delay"] = 1, 0   # the same task, without the minute of waiting
yaml.safe_dump(tasks, open(out, "w", encoding="utf-8"))
PY
  printf -- '- hosts: all\n  connection: local\n  gather_facts: false\n  roles: [one]\n' > play/site.yml
  ansible-playbook -i localhost, play/site.yml -e "@$vars" "$@" > out 2>&1
}
changed() { sed -n 's/.* changed=\([0-9]*\) .*/\1/p' out | tail -n 1; }

# --- .env (roles/workforce)
D=/opt/workforce-deploy; ENV_TASK=".env present with pinned version and correct image path"
cat > env.json <<'JSON'
{"service_user": "workforce_app_sa", "env_name": "ci", "app_hostname": "app.example.test", "auth_hostname": "auth.example.test",
 "acme_email": "ops@example.test", "app_version": "0.2.1", "smtp_password": "fictitious relay password",
 "ops_heartbeat_url": "https://kuma.example.test/api/push/fictitious?status=up&msg=OK", "brand_product_name": "St Mary's"}
JSON
play workforce "$ENV_TASK" env.json --diff; check "first run: works" "$?" 0
check "first run: .env is made, owner-only" "$(stat -c '%a %U' "$D/.env")" "600 workforce_app_sa"
check "first run: the version" "$(grep '^APP_VERSION=' "$D/.env")" "APP_VERSION=0.2.1"
check "first run: an address with & in it is quoted" "$(grep -cxF "OPS_HEARTBEAT_URL='https://kuma.example.test/api/push/fictitious?status=up&msg=OK'" "$D/.env")" 1
check "first run: an apostrophe is in double quotes, for Docker Compose" "$(grep '^BRAND_PRODUCT_NAME=' "$D/.env")" "BRAND_PRODUCT_NAME=\"St Mary's\""
check "first run: the password isn't printed" "$(grep -c 'fictitious relay' out)" 0
check "first run: no second copy is left" "$([ -e "$D/.env.rendered" ] && echo left || echo gone)" gone
cat >> "$D/.env" <<'KEPT'
AWS_SECRET_ACCESS_KEY='fictitious/key+1'
TEST_INBOX_HASH='$2a$14$FictitiousFictitiousFuFictitiousFictitiousFictitious.Aa1'
WORKFORCE_CARE_AVAILABLE=false
KEPT
sed 's/0\.2\.1"/0.2.2"/' env.json > env2.json
play workforce "$ENV_TASK" env2.json --diff; check "again: works" "$?:$(changed)" "0:1"
check "again: env.j2's own setting moves on" "$(grep '^APP_VERSION=' "$D/.env")" "APP_VERSION=0.2.2"
check "again: what env.j2 doesn't write is kept, byte for byte" "$(grep -cxF -e "AWS_SECRET_ACCESS_KEY='fictitious/key+1'" \
  -e 'TEST_INBOX_HASH='\''$2a$14$FictitiousFictitiousFuFictitiousFictitiousFictitious.Aa1'\''' "$D/.env")" 2
check "again: a retired setting goes" "$(grep -c WORKFORCE_CARE_AVAILABLE "$D/.env")" 0
check "again: no value is printed" "$(grep -c -e fictitious -e Fictitious out)" 0
cp "$D/.env" before
play workforce "$ENV_TASK" env2.json; check "a third run: says nothing changed" "$?:$(changed)" "0:0"
check "a third run: nothing did" "$(cmp -s before "$D/.env" && echo same)" same
printf 'OPERATOR_CERT="fictitious \\"one\nfictitious two"\n' >> "$D/.env"; cp "$D/.env" before
play workforce "$ENV_TASK" env2.json; check "a value over two lines: stops, .env as it was" "$([ "$?" -ne 0 ] && echo stopped):$(cmp -s before "$D/.env" && echo same)" stopped:same
check "a value over two lines: named, not printed" "$([ "$(grep -c "the value of OPERATOR_CERT runs over more than one line" out)" -gt 0 ] && echo named):$(grep -c 'fictitious' out)" named:0
play workforce "$ENV_TASK" env.json -e keep_env=true; check "a recovery: keeps the whole .env" "$?:$(cmp -s before "$D/.env" && echo same)" "0:same"

# --- the app's sign-in service account (roles/authentik): the fake docker shows the token in every way it could
TOKEN="FictitiousToken$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
mkdir -p fake; cat > fake/docker <<'SH'
#!/usr/bin/env bash
case "$*" in
  *" python - after") cat > /dev/null; echo "$BRANDS"; exit "${AFTER_RC:-${BRANDS_RC:-0}}" ;;
  *" python -"*) if grep 'def wf_defaults_first' > /dev/null; then echo "workforce-defaults: (fictitious)"; exit "${OWN_RC:-0}"; fi
    echo "$BRANDS"; exit "${BRANDS_RC:-0}" ;;
  *" apply_blueprint "*) echo "$APPLY"; exit 0 ;;
  *"ak shell"*) ;;
  *) cat > /dev/null; exit 0 ;;
esac
key="$(cat)"
echo "### authentik shell"; echo "workforce-invites: $key"
echo "{\"event\": \"noise $key\"}" >&2
if [ "$SAY" = ok ]; then echo "workforce-invites converged"; exit 0; fi
echo "$SAY" >&2; exit 1
SH
chmod +x fake/docker; export PATH="$PWD/fake:$PATH"
printf '{"service_user": "workforce_app_sa", "ak_invite_token": "%s", "ak_su_uid": {"stdout": "0"}}' "$TOKEN" > sa.json
SA_TASK="invite service account"
LEAK="workforce-invites: it may read every authentik event (a role or group gives it): remove that, then run this again"
. /opt/workforce-deploy/bin/lib/common.sh
SAY="$LEAK" play authentik "$SA_TASK" sa.json -vvv; check "a refusal: the play fails" "$([ "$?" -ne 0 ] && echo failed)" failed
check "a refusal: said in the script's words" "$(identity_converge_reason out)" "The sign-in service account (workforce-invites) is not set up: $LEAK"
check "a refusal: the token appears nowhere, even with -vvv" "$(grep -c "$TOKEN" out)" 0
SAY="Traceback: something with $TOKEN" play authentik "$SA_TASK" sa.json -vvv; check "another failure: the play fails" "$([ "$?" -ne 0 ] && echo failed)" failed
check "another failure: says where to look" "$(identity_converge_reason out | grep -c 'without a reason that is safe to show.*docker compose ps authentik-server')" 1
check "another failure: the token appears nowhere" "$(grep -c "$TOKEN" out)" 0
SAY=ok play authentik "$SA_TASK" sa.json -vvv; check "it works: the play goes on" "$?" 0
check "it works: no reason given" "$(identity_converge_reason out)" ""
check "it works: the token appears nowhere" "$(grep -c "$TOKEN" out)" 0

# --- the sign-in set-up, with two sign-in brands that can't be merged (Workforce issue 507; the same fake docker)
BP_TASK="authentik's own set-up applied .. authentik's own set-up came first"; SAID="The sign-in set-up (workforce-app.yaml) did not apply: "
LEFT="The sign-in set-up (workforce-app.yaml) is not finished: it applied, but "
# The file as the role rendered it for a first install: the administrator's password in it, for everyone to read.
BP="$D/blueprints/workforce-app.yaml"; FIRST_PW="Fictitious-Admin-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
mkdir -p "$D/blueprints"
render() { printf -- '  - attrs:\n      username: admin\n      password: %s\n    state: created\n' "$FIRST_PW" > "$BP"; chmod 644 "$BP"; }
left_in_file() { grep -cF -- "$FIRST_PW" "$BP"; }
render
export BRANDS="workforce-brands: a1 (titled authentik, the default, without the recovery flow); b2 (titled Workforce, not the default, with the recovery flow) couldn't be merged into one (OperationalError)" BRANDS_RC=1
APPLY="Blueprint invalid" play authentik "$BP_TASK" sa.json; check "two sign-in brands: the play fails" "$([ "$?" -ne 0 ] && echo failed)" failed
check "two sign-in brands: both are named, with what to do" \
  "$(identity_converge_reason out | grep -c "^The sign-in set-up (workforce-app.yaml) did not apply: there is more than one .* a1 (titled authentik.*; b2 (titled Workforce.*Run this again in a few minutes.*under Brands$")" 1
check "two sign-in brands, not applied: the password stays for the next try" "$(left_in_file)" 1
APPLY=applied play authentik "$BP_TASK" sa.json; check "the same after the apply: the play fails, and says that it did apply" \
  "$([ "$?" -ne 0 ] && echo failed):$(identity_converge_reason out | grep -c "^${LEFT}there is more than one .*b2 (titled Workforce.*under Brands$")" failed:1
check "the same after the apply: the first administrator's password is out of the file" "$(left_in_file):$(grep -c 'username: admin' "$BP")" 0:1
export BRANDS="workforce-brands: one named authentik-default, nothing to merge" BRANDS_RC=0
APPLY="Blueprint invalid" play authentik "$BP_TASK" sa.json; check "one brand, the blueprint refused: no brand is blamed" "$([ "$?" -ne 0 ] && echo failed):$(identity_converge_reason out | grep -c "^${SAID}authentik refused it")" failed:1
render; AFTER_RC=137 APPLY=applied play authentik "$BP_TASK" sa.json; check "applied, then the sign-in server went away: the play fails, and says that it did apply" \
  "$([ "$?" -ne 0 ] && echo failed):$(identity_converge_reason out | grep -c "^${LEFT}its brands couldn't be checked after that")" failed:1
check "applied, then the sign-in server went away: the password is out of the file" "$(left_in_file)" 0
render; APPLY=applied play authentik "$BP_TASK" sa.json; check "it applies: the play goes on, no reason given" "$?:$(identity_converge_reason out)" 0:
check "it applies: the password is out of the file, and nowhere in the output" "$(left_in_file)/$(grep -cF -- "$FIRST_PW" out)" 0/0
# authentik's own set-up files not all applied after the wait (3), or no answer to the question at all (1).
for rc in 3 1; do
  render; OWN_RC=$rc APPLY=applied play authentik "$BP_TASK" sa.json; check "authentik's own set-up not known to be applied ($rc): ours is, the play then fails and says so" \
    "$([ "$?" -ne 0 ] && echo failed):$(grep -c 'TASK .*workforce blueprint applied' out):$(identity_converge_reason out | grep -c "^${LEFT}the sign-in server hasn't applied all of its own set-up yet.*docker compose ps authentik-worker.*then run this again$")" failed:1:1
  check "($rc) and the password is out of the file" "$(left_in_file)" 0
done
[ "$FAILN" -eq 0 ] || { echo "--- the last play's output"; grep -v "$TOKEN" out | tail -n 25; }
echo "playbook tasks on Ubuntu's ansible: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
INSIDE

chmod 755 "$WORK" "$WORK/tasks.sh"   # read in there by another user
docker run --rm -v "$PWD:/w:ro" -v "$WORK:/s:ro" "$IMAGE" bash -c '
  set -euo pipefail
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  # Exactly as install.sh does it: with its recommends, which bring the Ubuntu ansible package and the
  # collections the playbook uses.
  apt-get install -y -qq ansible-core >/dev/null
  ansible --version | head -1
  cp -r /w/ansible /tmp/a
  cd /tmp/a
  ansible-playbook -i localhost, --syntax-check site.yml
  useradd -m workforce_app_sa
  mkdir -p /opt/workforce-deploy/bin/lib /tmp/t
  cp /w/bin/lib/common.sh /w/bin/lib/env-file.sh /opt/workforce-deploy/bin/lib/
  chown -R workforce_app_sa: /opt/workforce-deploy /tmp/t /tmp/a
  su workforce_app_sa -s /bin/bash -c "bash /s/tasks.sh"
'
echo "ok   ansible/site.yml loads on Ubuntu 24.04's ansible-core, and its .env, service-account and sign-in set-up tasks do what they say there"
