#!/usr/bin/env bash
# reset-admin-e2e.sh — bin/reset-admin.sh ends the emergency administrator's sessions inside Workforce, and nobody
# else's (Workforce issue 493): the real script and its SQL (bin/lib/admin-app-sessions.sql) on a real PostgreSQL laid
# out like the application's database (only the columns that matter, everyone fictitious). A `docker` on PATH sends the
# script's `docker compose exec` to the test's own containers; the sign-in server's part is answered by a stand-in (it
# runs for real in bin/tests/authentik-lock-e2e.sh, section 9).
# Needs Docker; not part of bin/ci-validate.sh. PG_IMAGE overrides the image (default: compose.yaml's own pin).
#   ./bin/tests/reset-admin-e2e.sh      exit 0 = all pass
set -uo pipefail
exec </dev/null
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
IMAGE="${PG_IMAGE:-$(awk '$0 == "  postgres:" {on=1} on && /image:/ {print $2; exit}' "$REPO/compose.yaml")}"
WORK="$(mktemp -d)"
PG="wfc-reset-admin-$$-pg"
cleanup() { docker rm -f -v "$PG" >/dev/null 2>&1; rm -rf "${WORK:?}"; }
trap cleanup EXIT
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
says() { case "$(tr '\n' ' ' < "$WORK/out")" in *"$2"*) PASS=$((PASS+1)) ;; *) FAILN=$((FAILN+1)); printf 'FAIL: %s: [%s] not said\n' "$1" "$2" ;; esac; }

[ -n "$IMAGE" ] || { echo "compose.yaml's postgres image not found"; exit 1; }
docker run -d --name "$PG" --network none -e POSTGRES_USER=workforce_app -e POSTGRES_DB=workforce \
  -e POSTGRES_PASSWORD=fictitious-superuser "$IMAGE" >/dev/null || exit 1
for _ in $(seq 60); do docker exec "$PG" pg_isready -q -U workforce_app -d workforce 2>/dev/null && break; sleep 1; done
sleep 2   # the image's first start restarts the server once its init is done
for _ in $(seq 30); do docker exec "$PG" pg_isready -q -U workforce_app -d workforce 2>/dev/null && break; sleep 1; done
sql() { docker exec -i "$PG" psql -X -q -v ON_ERROR_STOP=1 -U workforce_app -d workforce -tA; }

# The script in a folder of its own, with its .env and a docker that reaches the test's database.
mkdir -p "$WORK/app/bin/lib" "$WORK/fake"
cp "$REPO/bin/reset-admin.sh" "$WORK/app/bin/"
cp "$REPO/bin/lib/common.sh" "$REPO/bin/lib/admin-app-sessions.sql" "$WORK/app/bin/lib/"
cat > "$WORK/fake/docker" <<SH
#!/usr/bin/env bash
case "\$*" in
  *"authentik-server python -c "*) cat >/dev/null; printf 'mail hold: enforced\nOK\n' ;;
  *"authentik-postgres psql "*) cat "$WORK/address" ;;
  "compose exec -T postgres psql "*) shift 4; DOCKER_HOST="\$REAL_DOCKER_HOST" exec "$(command -v docker)" exec -i "$PG" "\$@" ;;
  *) echo "unexpected: docker \$*" >&2; exit 9 ;;
esac
SH
chmod +x "$WORK/fake/docker"
env_file() { # env_file <issuer> <recovery address, quoted for the shell>
  printf 'AUTH_HOSTNAME=auth.example.test\nOIDC_ISSUER=%s\nDB_NAME=workforce\nDB_USER=workforce_app\nAK_DB_NAME=authentik\nAK_DB_USER=authentik\nADMIN_RECOVERY_EMAIL=%s\n' "$1" "$2" > "$WORK/app/.env"
}
REAL_HOST="${DOCKER_HOST:-$(docker context inspect -f '{{.Endpoints.docker.Host}}' 2>/dev/null)}"
reset_admin() { # reset_admin: the real script; its output in $WORK/out
  REAL_DOCKER_HOST="$REAL_HOST" DOCKER_HOST=tcp://fake.invalid:1 PATH="$WORK/fake:$PATH" \
    bash "$WORK/app/bin/reset-admin.sh" --confirm care-angels-abc123 > "$WORK/out" 2>&1
  check "${1}: exit 0" "$?" 0
  check "${1}: the new password shown" "$(grep -A2 '^The administrator password is now:$' "$WORK/out" | grep -cE '^  [A-Za-z0-9+/]{24}$')" 1
}
ISSUER=https://auth.example.test/application/o/workforce/
echo "admin@auth.example.test" > "$WORK/address"
env_file "$ISSUER" "''"

reset_admin "an application database with no tables yet"
says "an application database with no tables yet" "no database of its own yet"

sql <<'SQL' || exit 1
CREATE TABLE organisation (id uuid primary key);
INSERT INTO organisation VALUES ('00000000-0000-4000-8000-000000000001'), ('00000000-0000-4000-8000-000000000002');
CREATE TABLE app_user (id uuid primary key default gen_random_uuid(), oidc_issuer text not null, oidc_subject text not null,
  email text, status text not null default 'ACTIVE', is_system_account boolean not null default false, unique (oidc_issuer, oidc_subject));
CREATE TABLE user_access_grant (id uuid primary key default gen_random_uuid(), organisation_id uuid references organisation(id),
  app_user_id uuid references app_user(id), effective_from date not null);
CREATE TABLE sign_in_session (id uuid primary key default gen_random_uuid(), organisation_id uuid references organisation(id),
  app_user_id uuid not null references app_user(id), device_kind text not null check (device_kind in ('COMPUTER', 'PHONE')),
  device_hash text not null, signed_in_at timestamptz not null default now(), ended_at timestamptz,
  end_reason text check (end_reason in ('REPLACED', 'RESET', 'SIGNED_OUT')), check ((ended_at is null) = (end_reason is null)));
CREATE UNIQUE INDEX sign_in_session_one_per_kind ON sign_in_session (app_user_id, device_kind) WHERE ended_at IS NULL;
CREATE TABLE audit_event (id bigserial primary key, organisation_id uuid references organisation(id), actor_user_id uuid,
  actor_subject text, action text not null, resource_type text not null, resource_id text, outcome text not null default 'SUCCESS',
  diff jsonb, occurred_at timestamptz not null default now());
-- admin, the installation's own account: its subject as the sign-in server once wrote it (another case), its issuer
-- without the last slash. Pat, a person whose address is what the installer has as the recovery address. Another
-- issuer's own account with admin's address. A second organisation's administrator by the same issuer.
INSERT INTO app_user (id, oidc_issuer, oidc_subject, is_system_account) VALUES
  ('00000000-0000-4000-8000-0000000000a1', 'https://auth.example.test/application/o/workforce', 'Admin@Auth.Example.Test', true),
  ('00000000-0000-4000-8000-0000000000b1', 'https://auth.example.test/application/o/workforce/', 'pat.o''example@example.org', false),
  ('00000000-0000-4000-8000-0000000000c1', 'https://other.example.test/application/o/workforce/', 'admin@auth.example.test', true),
  ('00000000-0000-4000-8000-0000000000d1', 'https://auth.example.test/application/o/workforce/', 'second@example.org', true);
INSERT INTO user_access_grant (organisation_id, app_user_id, effective_from) VALUES
  ('00000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-0000000000a1', '2026-02-01'),
  ('00000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-0000000000a1', '2026-01-01');
INSERT INTO sign_in_session (app_user_id, device_kind, device_hash, ended_at, end_reason)
  SELECT id, k, 'hash-' || k, null, null FROM app_user, unnest(array['COMPUTER', 'PHONE']) k;
INSERT INTO sign_in_session (app_user_id, device_kind, device_hash, signed_in_at, ended_at, end_reason)
  VALUES ('00000000-0000-4000-8000-0000000000a1', 'COMPUTER', 'older', '2026-01-02', '2026-01-03', 'SIGNED_OUT');
SQL
live() { echo "select string_agg(right(app_user_id::text, 2) || ':' || n, ' ' order by app_user_id) from (select u.id app_user_id, count(s.id) filter (where s.ended_at is null) n from app_user u left join sign_in_session s on s.app_user_id = u.id group by u.id) x" | sql; }
audits() { echo "select count(*) from audit_event" | sql; }
check "before: two sessions each" "$(live)" "a1:2 b1:2 c1:2 d1:2"
env_file "$ISSUER" "\"pat.o'example@example.org\""

# Someone holds one of admin's sessions in a transaction (a request that stalled): the script waits 5 seconds a try.
docker exec "$PG" psql -X -q -U workforce_app -d workforce -c "begin; select id from sign_in_session where app_user_id = '00000000-0000-4000-8000-0000000000a1' for update; select pg_sleep(90); rollback" >/dev/null 2>&1 &
HOLDER=$!
for _ in $(seq 50); do [ "$(echo "select count(*) from pg_stat_activity where query like '%pg_sleep(90)%' and wait_event = 'PgSleep'" | sql)" = 1 ] && break; sleep 0.2; done
T0=$(date +%s); reset_admin "a session's row is held"; T=$(( $(date +%s) - T0 ))
says "a session's row is held" "THAT COULDN'T BE DONE"
check "a session's row is held: it gives up within a minute (${T} s)" "$([ "$T" -lt 60 ] && echo yes)" yes
check "a session's row is held: nothing ended, nothing audited" "$(live)/$(audits)" "a1:2 b1:2 c1:2 d1:2/0"
echo "select pg_terminate_backend(pid) from pg_stat_activity where query like '%pg_sleep(90)%' and pid <> pg_backend_pid()" | sql >/dev/null
wait "$HOLDER" 2>/dev/null

reset_admin "the recovery"
says "the recovery" "2 ended: whoever was using them is signed out"
check "only admin's sessions ended: nobody else's (a person at the recovery address, another issuer's, another account's)" \
  "$(live)" "a1:0 b1:2 c1:2 d1:2"
check "ended as RESET; an older one is as it was" \
  "$(echo "select string_agg(end_reason, ' ' order by ended_at) from sign_in_session where app_user_id::text like '%a1'" | sql)" "SIGNED_OUT RESET RESET"
check "audited once, as this script, for admin, in its first organisation, with how many" \
  "$(echo "select actor_subject || ' ' || action || ' ' || right(resource_id, 2) || ' ' || right(organisation_id::text, 1) || ' ' || outcome || ' ' || (diff->>'sessionsEnded') || ' ' || (length(diff->>'recovery')) from audit_event" | sql)" \
  "system:reset-admin EMERGENCY_ADMIN_RECOVERED a1 1 SUCCESS 2 36"
reset_admin "again"
says "again" "None was open"
check "again: nothing more ended" "$(live)/$(audits)" "a1:0 b1:2 c1:2 d1:2/2"

echo "renamed@example.org" > "$WORK/address"; env_file "$ISSUER" "''"
reset_admin "an address Workforce doesn't know"
says "an address Workforce doesn't know" "None was ended: no sign-in of the emergency administrator"
check "an address Workforce doesn't know: nothing changed" "$(live)/$(audits)" "a1:0 b1:2 c1:2 d1:2/2"
docker stop -t 5 "$PG" >/dev/null
reset_admin "the database is stopped"
says "the database is stopped" "THAT COULDN'T BE DONE"

echo "reset-admin.sh on a real PostgreSQL ($IMAGE): ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
