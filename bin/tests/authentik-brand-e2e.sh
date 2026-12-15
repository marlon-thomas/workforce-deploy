#!/usr/bin/env bash
# authentik-brand-e2e.sh — Workforce issue 502 on a live authentik at the compose.yaml pin: which brand is the default
# after the Workforce blueprint (rendered from the template) is applied, in each way an install can be found.
#   A  authentik's own default-brand.yaml applied first (its worker's first start): ours updates that brand, which
#      stays the default, with Workforce's title and the recovery flow;
#   B  the brand there but not the default, and no brand the default (an install from before this fix): made the
#      default;
#   C  ours applied first (no brand yet): created and made the default; default-brand.yaml applied after it then adds
#      nothing;
#   D  an organisation's own brand made the default by hand: the blueprint still applies (authentik refuses a second
#      default brand, which would fail the whole blueprint), that brand stays the default and ours is left as it is;
#   E  two brands named authentik-default (Workforce issue 507: both blueprints applied at the same moment): no blueprint
#      that names that domain applies any more; the role's own step (ansible/roles/authentik: brand-repair.py, then the
#      apply) leaves one, the default, with everything from both, and an organisation's own brand as it was; its check
#      afterwards does the same for a second brand that came during the apply; and while a brand's row is held by
#      somebody else nothing is changed, and the two are named;
#   each apply applies again (an update applies it every time);
#   F  (review of Workforce issue 652) authentik's own set-up files come before ours, whenever its worker gets to them: the
#      role's wait (defaults-first.py) ends on a new server only when every one is applied and none is queued; and
#      with one changed, as a new authentik does it, only after the worker has applied that one, which puts the title
#      and the password step's checks back; ours, applied then, stays when the worker looks at its files again.
# Needs Docker (pulls the pinned images) and python3 with jinja2 and yaml (Ansible's). A quarter of an hour, more on a
# busy machine. CI runs it when what it tests changes (.github/workflows/sign-in-brands.yml). Every container and
# network it makes is removed at the end. Exit 0 = all pass.
#   ./bin/tests/authentik-brand-e2e.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
pin() { awk -v s="  $1:" '$0 == s {on=1} on && /image:/ {print $2; exit}' "$REPO/compose.yaml"; }
AK_IMAGE="$(pin authentik-server)"
PG_IMAGE="$(pin authentik-postgres)"
# How compose.yaml starts that database (its command: jit=off, Workforce issue 652), one word a line.
mapfile -t PG_START < <(awk '/^  [^ ]/ {on = ($0 == "  authentik-postgres:")} on && $1 == "command:" {sub(/^[^[]*/, ""); print; exit}' \
  "$REPO/compose.yaml" | python3 -c 'import json,sys; print(*json.load(sys.stdin), sep="\n")' 2>/dev/null)
P="wf-brand-e2e-$$"
WORK="$(mktemp -d)"
cleanup() {
  if [ "${E2E_KEEP:-}" = 1 ]; then echo "kept for debugging: $P-* (remove them by hand)"; return; fi
  docker rm -f -v "$P-pg" "$P-server" "$P-worker" >/dev/null 2>&1 || true
  docker network rm "$P-data" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
die() { echo "authentik-brand-e2e: $*" >&2; docker logs --tail 40 "$P-server" 2>&1 | grep -v '"level": "debug"' | tail -20 >&2; exit 1; }

# ---- the blueprint, as the identity converge renders it (Ansible's Jinja), with a throwaway admin password
ADMIN_PW="e2e-$(openssl rand -hex 12)"
python3 - "$REPO/ansible/roles/authentik/templates" "$WORK/workforce-app.yaml" "$ADMIN_PW" <<'PY' || die "the blueprint didn't render (python3 with jinja2 is needed)"
import sys, jinja2
env = jinja2.Environment(loader=jinja2.FileSystemLoader(sys.argv[1]), undefined=jinja2.StrictUndefined, keep_trailing_newline=True)
open(sys.argv[2], "w").write(env.get_template("workforce-app.yaml.j2").render(
    app_hostname="app.e2e.test", auth_hostname="auth.e2e.test", oidc_client_id="e2e-client",
    oidc_client_secret="e2e-not-a-secret", ak_admin_password=sys.argv[3]))
PY
chmod -R a+rX "$WORK"

docker network create --internal "$P-data" >/dev/null || die "network"
SECRET="e2e-secret-$(openssl rand -hex 16)"; PGPW="e2e-$(openssl rand -hex 8)"
docker run -d --name "$P-pg" --network "$P-data" --network-alias authentik-postgres \
  -e POSTGRES_USER=authentik -e POSTGRES_PASSWORD="$PGPW" -e POSTGRES_DB=authentik "$PG_IMAGE" "${PG_START[@]}" >/dev/null || die "postgres"
AK_ENV=(-e TZ=Europe/London -e AUTHENTIK_POSTGRESQL__HOST=authentik-postgres -e AUTHENTIK_POSTGRESQL__USER=authentik
  -e AUTHENTIK_POSTGRESQL__NAME=authentik -e AUTHENTIK_POSTGRESQL__PASSWORD="$PGPW" -e AUTHENTIK_SECRET_KEY="$SECRET"
  -e AUTHENTIK_ERROR_REPORTING__ENABLED=false -e AUTHENTIK_WEB__BASE_URL=https://auth.e2e.test)
AK_VOL=(-v "$WORK/workforce-app.yaml:/blueprints/workforce-app.yaml:ro" -v "$REPO/authentik:/workforce:ro"
  -v "$REPO/branding:/branding:ro" -v "$REPO/branding/authentik-templates:/templates:ro")
docker create --name "$P-server" --network "$P-data" --user 1000:1000 "${AK_ENV[@]}" "${AK_VOL[@]}" \
  --entrypoint dumb-init "$AK_IMAGE" -- sh /workforce/email-route.sh server >/dev/null || die "server"
# The worker without the Workforce blueprint (its own discovery would apply it at the same moment as ours below); it
# applies authentik's own blueprints, default-brand.yaml among them, on its first start: case A.
docker create --name "$P-worker" --network "$P-data" --user 1000:1000 "${AK_ENV[@]}" "${AK_VOL[@]:2}" \
  --entrypoint dumb-init "$AK_IMAGE" -- sh /workforce/email-route.sh worker >/dev/null || die "worker"
docker start "$P-server" "$P-worker" >/dev/null || die "start"
sql() { docker exec "$P-pg" psql -U authentik -d authentik -tAc "$1"; }
akshell() { docker exec -i "$P-server" ak shell -c "$1" 2>/dev/null | grep -v '^{' ; }

echo "waiting for authentik (first start runs its migrations)…"
for _ in $(seq 1 90); do
  docker exec "$P-server" python -c 'import urllib.request; urllib.request.urlopen("http://localhost:9000/-/health/ready/", timeout=3)' \
    >/dev/null 2>&1 && break
  sleep 5
done
docker exec "$P-server" python -c 'import urllib.request; urllib.request.urlopen("http://localhost:9000/-/health/ready/", timeout=3)' \
  >/dev/null 2>&1 || die "authentik never became ready"
# role_step <a task of the role, in a block or not>: its command, as the role has it, on this test's server
APPLY_STEP="workforce blueprint applied"; AFTER_STEP="one sign-in brand"; FIRST_STEP="authentik's own set-up applied"
role_step() {
  local cmd
  cmd="$(python3 -c '
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
[step] = [s for t in tasks for s in t.get("block", [t]) if s.get("name") == sys.argv[2]]
print(step["ansible.builtin.shell"].replace("{{ role_path }}", sys.argv[3]).replace("workforce-deploy-authentik-server-1", sys.argv[4]))' \
    "$REPO/ansible/roles/authentik/tasks/main.yml" "$1" "$REPO/ansible/roles/authentik" "$P-server")" || return 99
  sh -c "$cmd" 2>&1 | grep -v '^{'
  return "${PIPESTATUS[0]}"
}
to_come() { sql "select count(*) from authentik_tasks_task where (actor_name like '%apply_blueprint' or actor_name like '%blueprints_discovery') and state not in ('done', 'rejected')"; }
echo "$(date +%T) F: a new server: the role waits for authentik's own set-up"
T0=$(date +%s)
out="$(role_step "$FIRST_STEP")"; check "F: the role's wait ends well" "$?:$(printf '%s\n' "$out" | tail -1 | sed 's/([0-9]* files)/(N files)/')" "0:workforce-defaults: authentik has applied its own set-up (N files)"
echo "     it took $(( $(date +%s) - T0 )) s: $(printf '%s\n' "$out" | tail -1)"
check "F: then nothing is queued, and every file is applied" "$(to_come):$(sql "select count(*) from authentik_blueprints_blueprintinstance where enabled and (status <> 'successful' or coalesce(last_applied_hash, '') = '')")" 0:0
check "F: more than 25 of them" "$(sql "select count(*) > 25 from authentik_blueprints_blueprintinstance")" t
# The worker is stopped now: from here on only this script applies blueprints, one at a time.
docker stop "$P-worker" >/dev/null || die "worker stop"

apply() { # apply <file>: 0 when it applied; the same retries as the identity converge (authentik still settling)
  local out
  for _ in $(seq 1 30); do
    out="$(docker exec -w / "$P-server" python /manage.py apply_blueprint "$1" 2>&1)" && \
      case "$out" in *"Blueprint invalid"*) : ;; *) return 0 ;; esac
    sleep 5
  done
  printf '%s\n' "$out" | grep -iv debug | grep -iE "invalid|error|default" | tail -8 >&2
  return 1
}
# Every brand, one line each: domain default title has-recovery-flow (sorted by domain).
brands() { sql "select domain || ' ' || \"default\" || ' ' || coalesce(branding_title, '-') || ' ' || (flow_recovery_id is not null)
                from authentik_brands_brand order by domain, \"default\"" | tr '\n' ';'; }
OURS="authentik-default true Workforce true;"

echo "$(date +%T) A: authentik's own default brand first"
check "A: authentik made its default brand" "$(sql "select count(*) from authentik_brands_brand where domain = 'authentik-default' and \"default\"")" 1
apply /blueprints/workforce-app.yaml; check "A: the blueprint applies" $? 0
check "A: one brand, the default, Workforce's, with the recovery flow" "$(brands)" "$OURS"
apply /blueprints/workforce-app.yaml; check "A: and applies again" $? 0
check "A: unchanged" "$(brands)" "$OURS"

echo "$(date +%T) B: the brand there, no brand the default"
sql "update authentik_brands_brand set \"default\" = false" >/dev/null
apply /blueprints/workforce-app.yaml; check "B: the blueprint applies" $? 0
check "B: made the default" "$(brands)" "$OURS"

echo "$(date +%T) C: ours first, then default-brand.yaml"
akshell "from authentik.brands.models import Brand; Brand.objects.all().delete()" >/dev/null
check "C: no brand" "$(sql "select count(*) from authentik_brands_brand")" 0
apply /blueprints/workforce-app.yaml; check "C: the blueprint applies" $? 0
check "C: created as the default" "$(brands)" "$OURS"
apply /blueprints/default/default-brand.yaml; check "C: default-brand.yaml applies after it" $? 0
check "C: and adds nothing" "$(brands)" "$OURS"
apply /blueprints/workforce-app.yaml; check "C: ours applies again" $? 0
check "C: unchanged" "$(brands)" "$OURS"

echo "$(date +%T) D: an organisation's own brand is the default"
sql "update authentik_brands_brand set \"default\" = false" >/dev/null
akshell "from authentik.brands.models import Brand; Brand.objects.create(domain='org.e2e.test', default=True, branding_title='Org')" >/dev/null
check "D: the organisation's brand is the default" "$(sql "select domain from authentik_brands_brand where \"default\"")" org.e2e.test
apply /blueprints/workforce-app.yaml; check "D: the blueprint still applies" $? 0
check "D: the organisation's brand stays the default; ours is left as it is" "$(brands)" "authentik-default false Workforce true;org.e2e.test true Org false;"
apply /blueprints/workforce-app.yaml; check "D: and applies again" $? 0
check "D: unchanged" "$(brands)" "authentik-default false Workforce true;org.e2e.test true Org false;"

echo "$(date +%T) E: two brands named authentik-default"
two_brands() { # two_brands: authentik's own (the default, with its flows) and Workforce's (the recovery flow, the branding)
  akshell "
from authentik.brands.models import Brand
from authentik.flows.models import Flow
Brand.objects.filter(domain='authentik-default').delete()
f = lambda slug: Flow.objects.get(slug=slug)
has_default = Brand.objects.filter(default=True).exists()
Brand.objects.create(domain='authentik-default', default=not has_default, flow_authentication=f('default-authentication-flow'),
                     flow_invalidation=f('default-invalidation-flow'), flow_user_settings=f('default-user-settings-flow'))
Brand.objects.create(domain='authentik-default', branding_title='Workforce', branding_custom_css='/* e2e */', flow_recovery=f('workforce-recovery'),
                     attributes={'settings': {'theme': {'base': 'light'}}})
print('TWO')" | grep -c '^TWO$'; }
whole() { sql "select count(*) from authentik_brands_brand b where domain = 'authentik-default' and (select slug from authentik_flows_flow where flow_uuid = b.flow_authentication_id) = 'default-authentication-flow' and (select slug from authentik_flows_flow where flow_uuid = b.flow_recovery_id) = 'workforce-recovery' and flow_invalidation_id is not null and flow_user_settings_id is not null and attributes->'settings'->'theme'->>'base' = 'light'"; }
sql "delete from authentik_brands_brand where domain = 'org.e2e.test'" >/dev/null
check "E: two made" "$(two_brands)" 1
check "E: there are two" "$(brands)" "authentik-default false Workforce true;authentik-default true authentik false;"
out="$(docker exec -w / "$P-server" python /manage.py apply_blueprint /blueprints/workforce-app.yaml 2>&1)"; rc=$?
check "E: the blueprint alone doesn't apply" "$([ "$rc" = 0 ] && case "$out" in *"Blueprint invalid"*) false ;; esac && echo applied)" ""
out="$(role_step "$APPLY_STEP")"; check "E: the role's step applies it, at the first try" "$?:$(printf '%s' "$out" | grep -c 'Blueprint invalid')" 0:0
check "E: and says what it merged" "$(printf '%s\n' "$out" | grep -c '^workforce-brands: merged into one, from .*titled authentik, the default, without the recovery flow); .*titled Workforce, not the default, with the recovery flow)$')" 1
check "E: one brand, the default, Workforce's, with the recovery flow" "$(brands)" "$OURS"
check "E: and authentik's own flows" "$(whole)" 1
out="$(role_step "$APPLY_STEP")"; check "E: the role's step again: applies, nothing to merge" "$?:$(printf '%s\n' "$out" | grep '^workforce-brands')" \
  "0:workforce-brands: one named authentik-default, nothing to merge"
apply /blueprints/workforce-app.yaml; check "E: the blueprint alone applies again" $? 0
check "E: unchanged" "$(brands)" "$OURS"
check "E: a second one again, as if it came during the apply" "$(two_brands)" 1
out="$(role_step "$AFTER_STEP")"; check "E: the role's check afterwards merges them" "$?:$(brands):$(whole)" "0:$OURS:1"
# An organisation's own brand is the default: never touched, and Workforce's isn't made the default.
sql "update authentik_brands_brand set \"default\" = false" >/dev/null
akshell "from authentik.brands.models import Brand; Brand.objects.create(domain='org.e2e.test', default=True, branding_title='Org', branding_custom_css='/* org */')" >/dev/null
ORG="$(sql "select md5(b::text) from authentik_brands_brand b where domain = 'org.e2e.test'")"
check "E: two, and an organisation's own the default" "$(two_brands):$(sql "select count(*) from authentik_brands_brand")" 1:3
role_step "$APPLY_STEP" >/dev/null; check "E: the role's step applies it" $? 0
check "E: one of ours, not the default; the organisation's as it was, byte for byte" \
  "$(brands)$(sql "select md5(b::text) from authentik_brands_brand b where domain = 'org.e2e.test'")" "authentik-default false Workforce true;org.e2e.test true Org false;$ORG"
sql "delete from authentik_brands_brand where domain = 'org.e2e.test'" >/dev/null
# A brand's row held by somebody else for longer than the repair waits: nothing changed, both named.
check "E: two once more" "$(two_brands)" 1
docker exec "$P-pg" psql -X -q -U authentik -d authentik -c "begin; select 1 from authentik_brands_brand for update; select pg_sleep(120); rollback" >/dev/null 2>&1 &
HOLDER=$!
for _ in $(seq 50); do [ "$(sql "select count(*) from pg_stat_activity where query like '%pg_sleep(120)%' and wait_event = 'PgSleep'")" = 1 ] && break; sleep 0.2; done
out="$(role_step "$AFTER_STEP")"; check "E: held: the role's check fails" $? 1
check "E: held: both are named" "$(printf '%s\n' "$out" | grep -cE '^workforce-brands: [0-9a-f-]{36} \(titled authentik, the default.*; [0-9a-f-]{36} \(titled Workforce.* couldn.t be merged into one \(OperationalError\)$')" 1
check "E: held: nothing changed" "$(brands)" "authentik-default false Workforce true;authentik-default true authentik false;"
sql "select pg_terminate_backend(pid) from pg_stat_activity where query like '%pg_sleep(120)%' and pid <> pg_backend_pid()" >/dev/null
wait "$HOLDER" 2>/dev/null
role_step "$APPLY_STEP" >/dev/null; check "E: let go: merged and applied" "$?:$(brands)" "0:$OURS"

echo "$(date +%T) F: a new authentik changed one of its files, and its worker comes to it late"
ours() { # ours: what authentik's own file for the sign-in changes back: the title, and how passwords are checked
  sql "select title from authentik_flows_flow where slug = 'default-authentication-flow'"
  sql "select 'TokenBackend' = any(select regexp_replace(unnest(p.backends), '.*\.', '')) from authentik_stages_password_passwordstage p join authentik_flows_stage s on s.stage_uuid = p.stage_ptr_id where s.name = 'default-authentication-password'"
}
check "F: Workforce's sign-in, before it" "$(ours | paste -sd'/')" "Sign in to Workforce/f"
sql "update authentik_blueprints_blueprintinstance set last_applied_hash = 'an older file' where path = 'default/flow-default-authentication-flow.yaml'" >/dev/null
docker start "$P-worker" >/dev/null || die "worker start"
out="$(role_step "$FIRST_STEP")"; check "F: the wait ends well" $? 0
check "F: only once authentik's own file is applied, which undid ours, and with nothing queued" "$(ours | paste -sd'/'):$(to_come)" "Welcome to authentik!/t:0"
role_step "$APPLY_STEP" >/dev/null; check "F: ours applied after it" "$?:$(ours | paste -sd'/')" "0:Sign in to Workforce/f"
looked() { sql "select count(*) from authentik_tasks_task where actor_name like '%blueprints_discovery' and state = 'done'"; }
LOOKED="$(looked)"; docker restart "$P-worker" >/dev/null || die "worker restart"
for _ in $(seq 60); do [ "$(looked)" -gt "$LOOKED" ] && [ "$(to_come)" = 0 ] && break; sleep 3; done
check "F: the worker started again and looked at its files" "$([ "$(looked)" -gt "$LOOKED" ] && echo yes):$(to_come)" yes:0
check "F: ours stays" "$(ours | paste -sd'/')" "Sign in to Workforce/f"

echo "authentik-brand-e2e: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" = 0 ]
