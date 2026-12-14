#!/usr/bin/env bash
# postgres-update-e2e.sh — an installation that already has data gets compose.yaml's PostgreSQL (Workforce issue 525):
# both databases are made by the one the bundles had before (16.4), filled, and then started by compose.yaml as it is
# now, on the same volumes, the way bin/update.sh does it (`docker compose up`). Proves that:
#   - the pin is a newer 16.x, so the databases open as they are (another major version would need its own migration);
#   - everything is there, sorted as it was, and the databases don't say their text sorting changed (that happens when
#     the image moves to another Debian: an index on text then misses rows until it is built again);
#   - every B-tree index holds exactly its table's rows (amcheck), and the rules that rest on an index (a unique name, no
#     two overlapping periods) still refuse;
#   - the one-shots that work on the databases at every start still do;
#   - a backup (backup.sh's own commands) checks and restores with the scripts' own functions (bin/lib/common.sh), one
#     made by 16.4 just before the update too;
#   - the previous bundle's PostgreSQL opens them again, so an update can be taken back.
# Everything is fictitious, in a Compose project of its own that is removed at the end, volumes included.
# Needs Docker; not part of bin/ci-validate.sh. About two minutes. PG_IMAGE overrides the image tried.
#   ./bin/tests/postgres-update-e2e.sh      exit 0 = all pass
set -uo pipefail
exec </dev/null
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# What the bundles ran up to 0.2.133.
BEFORE="postgres:16.4@sha256:e62fbf9d3e2b49816a32c400ed2dba83e3b361e6833e624024309c35d334b412"
WORK="$(mktemp -d)"
export COMPOSE_PROJECT_NAME="wfc-pg-update-$$"
unset COMPOSE_FILE COMPOSE_PROFILES COMPOSE_ENV_FILES
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
die() { echo "postgres-update-e2e: $*" >&2; exit 1; }

# ---- the bundle, in a folder of its own: compose.yaml as it is, its settings and its secrets
mkdir -p "$WORK/b/secrets"
cp "$REPO/compose.yaml" "$WORK/b/"
cat > "$WORK/b/.env" <<'ENV'
APP_HOSTNAME=app.ci.invalid
AUTH_HOSTNAME=auth.ci.invalid
ACME_EMAIL=ci@ci.invalid
DB_NAME=workforce
DB_USER=workforce_app
MINIO_BUCKET=workforce-evidence
AK_DB_NAME=authentik
AK_DB_USER=authentik
OIDC_ISSUER=https://auth.ci.invalid/application/o/workforce/
API_IMAGE=ghcr.io/ci/placeholder
APP_VERSION=0.0.0
ENV
for s in db_password ak_db_password health_db_password mail_db_password; do openssl rand -hex 16 | tr -d '\n' > "$WORK/b/secrets/$s"; done
chmod 755 "$WORK" "$WORK/b" "$WORK/b/secrets"; chmod 644 "$WORK/b/secrets/"*
SERVICES=(postgres authentik-postgres health-db-init ak-health-db-init mail-db-init)
override() { # override <image>: a Compose file that runs every PostgreSQL service on <image>
  echo "services:"
  for s in "${SERVICES[@]}"; do printf '  %s: { image: "%s" }\n' "$s" "$1"; done
}
override "$BEFORE" > "$WORK/b/before.yaml"
cd "$WORK/b" || exit 1
AFTER=(docker compose -f compose.yaml)
if [ -n "${PG_IMAGE:-}" ]; then override "$PG_IMAGE" > after.yaml; AFTER+=(-f after.yaml); fi
EARLIER=(docker compose -f compose.yaml -f before.yaml)
cleanup() { cd "$WORK/b" && docker compose -f compose.yaml --profile staffmail down -v --timeout 5 >/dev/null 2>&1; cd / && rm -rf "${WORK:?}"; }
trap cleanup EXIT

# The scripts' own functions (pg_verify_dump, pg_replace_db): they run `docker compose` in this folder, as on a server.
# shellcheck source=../lib/common.sh
. "$REPO/bin/lib/common.sh"
set +e
if [ -n "${PG_IMAGE:-}" ]; then export COMPOSE_FILE=compose.yaml:after.yaml; fi

pin_of() { "${AFTER[@]}" --profile '*' config --format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["services"][sys.argv[1]]["image"])' "$1"; }
NOW="$(pin_of postgres)" || die "compose.yaml did not resolve"
for s in "${SERVICES[@]}"; do check "compose.yaml: $s runs the same PostgreSQL" "$(pin_of "$s")" "$NOW"; done

sql() { docker compose exec -T "$1" psql -X -q -v ON_ERROR_STOP=1 -U "$2" -d "$3" -tA 2>&1; }   # sql <service> <user> <db>, on stdin
app() { sql postgres workforce_app "${2:-workforce}" <<< "$1"; }
ak() { sql authentik-postgres authentik authentik <<< "$1"; }

# ---- an installation of before: both databases by 16.4, with what the real ones lean on
"${EARLIER[@]}" up -d --wait postgres authentik-postgres >"$WORK/up.log" 2>&1 || { tail -20 "$WORK/up.log"; die "16.4 didn't start"; }
check "before: 16.4" "$(app 'show server_version_num')" 160004
# No index on a char(n) column, as in the real databases: since 16.16 amcheck calls one made before it wrong, though
# PostgreSQL's notes say it is sound.
DATA_SQL="
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE TABLE person (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL UNIQUE, kind char(1) NOT NULL,
  notes jsonb NOT NULL, born date, search tsvector GENERATED ALWAYS AS (to_tsvector('simple', name)) STORED);
-- Names whose order depends on the sorting rules: accents, case, hyphens, apostrophes, spaces and digits.
INSERT INTO person (name, kind, notes, born)
  SELECT w || s || n, chr(65 + n % 4), jsonb_build_object('n', n, 'w', w), date '1960-01-01' + n * 7
  FROM unnest(ARRAY['Zoë', 'zoe', 'Zoe', 'Ødegård', 'O''Neill', 'ONeill', 'o neill', 'Anne-Marie', 'Anne Marie', 'annemarie',
    'Éabha', 'Eabha', 'Łukasz', 'Lukasz', 'Straße', 'Strasse', '李', 'Ангелина', '12a', '012']) w,
    unnest(ARRAY[' ', '-', '', '_', '.']) s, generate_series(1, 60) n;
CREATE INDEX person_lower ON person (lower(name));
CREATE INDEX person_born ON person (born, name);
CREATE INDEX person_notes ON person USING gin (notes);
CREATE INDEX person_search ON person USING gin (search);
CREATE TABLE period (person_id uuid NOT NULL REFERENCES person(id), valid_from date NOT NULL, valid_to date,
  EXCLUDE USING gist (person_id WITH =, daterange(valid_from, valid_to, '[)') WITH &&));
INSERT INTO period SELECT id, born, born + 30 FROM person;
CREATE TABLE file (id int PRIMARY KEY, body bytea);
INSERT INTO file SELECT n, (SELECT string_agg(digest(n || ':' || i, 'sha256'), '' ORDER BY i) FROM generate_series(1, 1000) i) FROM generate_series(1, 20) n;
CREATE ROLE app_reader NOLOGIN;
GRANT SELECT ON person TO app_reader;
"
out="$(app "$DATA_SQL")"; check "before: the application's data" "$?:$out" "0:"
# The sign-in server's: the columns the health watch reads, among them, so its one-shot has something to grant.
out="$(ak "$DATA_SQL
CREATE TABLE authentik_core_user (id int PRIMARY KEY, username text UNIQUE, email text);
INSERT INTO authentik_core_user VALUES (1, 'admin', 'admin@example.test');")"; check "before: the sign-in server's data" "$?:$out" "0:"
# Everything in a database in one line: the rows, the order its text sorts in, the long values, the grants.
PRINT="SELECT (SELECT md5(string_agg(id || name || kind || notes || born, ',' ORDER BY id)) FROM person)
  || ' ' || (SELECT md5(string_agg(name, '|' ORDER BY name)) FROM person)
  || ' ' || (SELECT md5(string_agg(md5(body), ',' ORDER BY id)) FROM file)
  || ' ' || (SELECT count(*) FROM period)
  || ' ' || has_table_privilege('app_reader', 'person', 'SELECT')"
APP_WAS="$(app "$PRINT")"; AK_WAS="$(ak "$PRINT")"
case "$APP_WAS" in *" 6000 true") PASS=$((PASS+1)) ;; *) die "the data of before can't be read: $APP_WAS" ;; esac
COLLATION="$(app "SELECT datcollate || ' ' || datcollversion FROM pg_database WHERE datname = 'workforce'")"
# The mail server's own database is on the application's server (mail-db-init), and the pre-update backup is by 16.4.
"${EARLIER[@]}" --profile staffmail run --rm --no-deps mail-db-init >"$WORK/mail.log" 2>&1; check "before: the mail server's database" "$?" 0
docker compose exec -T postgres pg_dump -U workforce_app -d workforce -Fc > "$WORK/before.dump"; check "before: a backup by 16.4" "$?" 0

# ---- the update: compose.yaml as it is now, the same volumes
"${AFTER[@]}" up -d --wait postgres authentik-postgres >"$WORK/up.log" 2>&1 || { tail -20 "$WORK/up.log"; docker compose logs --tail 20 postgres; die "the new PostgreSQL didn't open the databases"; }
VERSION="$(app 'show server_version_num')"
check "after: the same major version" "${VERSION%????}" 16
check "after: newer than 16.4 ($VERSION)" "$([ "$VERSION" -gt 160004 ] 2>/dev/null && echo yes)" yes
check "after: the version the image's name says" "$(app 'show server_version' | sed 's/ .*//')" "$(printf '%s' "$NOW" | sed -E 's/^postgres:([0-9.]+).*/\1/')"
check "after: both the same" "$(ak 'show server_version_num')" "$VERSION"
check "after: the sign-in server's doesn't compile its queries, the application's as PostgreSQL has it (issue 652)" \
  "$(ak 'show jit')/$(app 'show jit')" off/on
check "after: the application's data, sorted as before" "$(app "$PRINT")" "$APP_WAS"
check "after: the sign-in server's data, sorted as before" "$(ak "$PRINT")" "$AK_WAS"
# Every database of the server that can be opened, the mail server's included (template0 can't be, and has no version).
SAME="SELECT string_agg(datname, ',') FROM pg_database WHERE datallowconn AND datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid)"
check "after: text sorts by the same rules ($COLLATION)" "$(app "$SAME")" ""
check "after: and in the sign-in server's" "$(ak "$SAME")" ""
check "after: nothing in either log about sorting or damage" "$(docker compose logs postgres authentik-postgres 2>&1 | grep -ciE 'collation version|corrupt|invalid page|PANIC')" 0
# heapallindexed: every row is in the index, not only that the index is in order.
AMCHECK="CREATE EXTENSION IF NOT EXISTS amcheck;
SELECT count(*) > 100 FROM (SELECT bt_index_parent_check(c.oid, true) FROM pg_class c JOIN pg_am a ON a.oid = c.relam
  JOIN pg_index i ON i.indexrelid = c.oid WHERE a.amname = 'btree' AND c.relkind = 'i' AND c.relpersistence = 'p' AND i.indisvalid) x;
DROP EXTENSION amcheck;"
check "after: every B-tree index whole, the application's" "$(app "$AMCHECK")" t
check "after: every B-tree index whole, the sign-in server's" "$(ak "$AMCHECK")" t
found() { app "SET enable_seqscan = off; $1"; }
check "after: found by name, by the index" "$(found "SELECT count(*) FROM person WHERE name = 'Ødegård-7'")" 1
check "after: found by a word, by the index" "$(found "SELECT count(*) FROM person WHERE search @@ to_tsquery('simple', 'anne')")" "$(app "SELECT count(*) FROM person WHERE name ~ '^Anne[- ]'" )"
check "after: found by what is in the notes, by the index" "$(found "SELECT count(*) FROM person WHERE notes @> '{\"n\": 7}'")" 100
refuses() { case "$(app "$2" "${3:-workforce}")" in *"$4"*) PASS=$((PASS+1)) ;; *) FAILN=$((FAILN+1)); echo "FAIL: $1: it wasn't refused" ;; esac; }
refuses "after: a name that is there" "INSERT INTO person (name, kind, notes) VALUES ('Zoë 1', 'A', '{}')" workforce "duplicate key value"
refuses "after: an overlapping period" "INSERT INTO period SELECT person_id, valid_from + 1, NULL FROM period LIMIT 1" workforce "exclusion constraint"
out="$(app "INSERT INTO person (name, kind, notes) VALUES ('Zoë after', 'A', '{}'); SELECT count(*) FROM person")"; check "after: it takes new rows" "$out" 6001
for s in health-db-init ak-health-db-init; do
  "${AFTER[@]}" run --rm --no-deps "$s" >"$WORK/$s.log" 2>&1; check "after: $s" "$?:$(grep -c 'database role is ready' "$WORK/$s.log")" 0:1
done
"${AFTER[@]}" --profile staffmail run --rm --no-deps mail-db-init >"$WORK/mail.log" 2>&1; check "after: mail-db-init" "$?" 0

# ---- a backup and a restore on the new PostgreSQL, by the scripts' own commands
APP_NOW="$(app "$PRINT")"
docker compose exec -T postgres pg_dump -U workforce_app -d workforce -Fc > "$WORK/after.dump"; check "a backup" "$?" 0
docker compose exec -T authentik-postgres pg_dump -U authentik -d authentik -Fc > "$WORK/after-ak.dump"; check "a backup of the sign-in server's" "$?" 0
pg_verify_dump postgres workforce_app "$WORK/after.dump" 2>/dev/null; check "the backup checks" "$?" 0
app "TRUNCATE person, period, file" >/dev/null
pg_replace_db postgres workforce_app workforce "$WORK/after.dump" >"$WORK/restore.log" 2>&1; check "the restore" "$?:$(cat "$WORK/restore.log")" "0:"
check "restored: everything as it was" "$(app "$PRINT")" "$APP_NOW"
pg_verify_dump authentik-postgres authentik "$WORK/after-ak.dump" 2>/dev/null; check "the sign-in server's backup checks" "$?" 0
pg_replace_db authentik-postgres authentik authentik "$WORK/after-ak.dump" >"$WORK/restore.log" 2>&1; check "its restore" "$?:$(cat "$WORK/restore.log")" "0:"
check "restored: the sign-in server's, as it was" "$(ak "$PRINT")" "$AK_WAS"
# The backup every update makes first is the old PostgreSQL's: a rollback after the new one has started restores it.
pg_verify_dump postgres workforce_app "$WORK/before.dump" 2>/dev/null; check "the backup by 16.4 checks on the new one" "$?" 0
pg_replace_db postgres workforce_app workforce "$WORK/before.dump" >"$WORK/restore.log" 2>&1; check "and restores" "$?:$(cat "$WORK/restore.log")" "0:"
check "restored: as it was before the update" "$(app "$PRINT")" "$APP_WAS"

# ---- back to the bundle of before
"${EARLIER[@]}" up -d --wait postgres authentik-postgres >"$WORK/up.log" 2>&1; check "back: the earlier PostgreSQL opens them" "$?" 0
check "back: it is 16.4" "$(app 'show server_version_num')" 160004
check "back: the application's data" "$(app "$PRINT")" "$APP_WAS"
check "back: the sign-in server's data" "$(ak "$PRINT")" "$AK_WAS"

echo "postgres-update e2e (16.4 to ${NOW%@*}): ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
