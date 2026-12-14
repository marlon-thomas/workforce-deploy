#!/usr/bin/env bash
# reset-admin.sh — the emergency administrator ("admin") back in, on an installation WITHOUT the appliance controller
# (deployment-spec §B3; Workforce issue 487). Where the controller runs, use its page instead ("Recover the emergency
# administrator": RUNBOOK, "admin's way back in"); this script is for host installs only.
#
# Identity verification is procedural (support phone call): the script prints a one-time verification phrase;
# support confirms it on the phone, then the org re-runs with the phrase. The real authority is being able to run
# commands on this server.
#
# What it does, in ONE database transaction inside the sign-in server (as the controller's recovery, Workforce issue
# 471; all of it commits together or none of it does):
#   - a new password, 24 random characters, shown here once. It reaches the container on stdin only: never the
#     command line, the environment (which `docker inspect` and the process list show) or a file on disk;
#   - every sign-in method of the account removed: every authenticator device class authentik has loaded (TOTP,
#     static recovery codes, WebAuthn and passkeys, email, SMS, Duo, endpoint and Apple devices in 2026.8.5);
#   - its sessions ended (and any sign-in held between its steps), its API, app-password, recovery and verification
#     tokens, its links to outside sign-in sources, and its OAuth and SAML grants;
#   - issue 462's unlock record (contract R.7.4: wrong passwords before now no longer count for it), by the sign-in
#     server's own clock; source and network holds are untouched;
#   - password resets by email held (attributes.workforce.recovery_mail_held), so a mailbox the organisation has lost
#     can't reset the account again; lift the hold with `./bin/reset-admin.sh --allow-reset-mail` once the mailbox is
#     the organisation's again, or the recovery address has been changed. The sign-in server enforces the hold itself
#     (the Workforce blueprint's workforce-recovery-staff-only refuses a reset link while it is set, final review of
#     the controller bundle, findings 2 and 6); the script checks that the installed set-up does, and says so if it
#     doesn't (an older set-up: then only a Workforce version that checks the hold would);
#   - a record of this recovery (custom_workforce_admin_recovery).
# After the commit it looks three more times, a second apart, and ends anything a request already under way added. That
# part never waits for long (Workforce issue 495): whatever happens in it, the new password is shown, and the hold is
# only called enforced when that is known.
# Then it ends admin's sessions inside Workforce itself, in the application's own database (Workforce issue 493;
# bin/lib/admin-app-sessions.sql, as the controller's recovery does), and says how many, or that it couldn't.
#
#   ./bin/reset-admin.sh                          prints a verification phrase
#   ./bin/reset-admin.sh --confirm <phrase>       the recovery
#   ./bin/reset-admin.sh --allow-reset-mail       lifts the hold on password resets by email
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || { echo "No .env here. Run ./bin/install.sh first."; exit 1; }
# shellcheck disable=SC1091
. ./.env

# Docker daemon selection (rootless-aware) lives in ONE place: bin/lib/common.sh.
# shellcheck source=lib/common.sh
. ./bin/lib/common.sh
use_docker_socket

# The program run inside authentik-server (`python -c`, the image's python as its PATH finds it: a fixed path broke
# when authentik moved its venv, second review of the controller bundle, finding 2). Its first line on stdin says what
# to do: "reset" (then the password and this recovery's id) or "allow-mail" (then a request id). It prints its counts
# (and, after a reset, "mail hold: enforced", "not enforced" or "unknown"; in both, "cache: kept" when authentik's cached
# answers about reset links couldn't be cleared), then one last line: OK, NOT_HELD, NONE, REFUSED, FAILED <kind of
# error> (nothing changed) or UNSURE (the time limit struck while committing). Never the password.
# A reset prints its first line ("removed sign-in methods: ...") only after its commit: once it is there the new
# password is set, whatever comes after it. Without that line or a known last one (its container stopped, say) nobody
# knows what happened, and the script says so: never "nothing was changed".
# bin/tests/authentik-lock-e2e.sh runs it on the pinned authentik, with a real database.
RESET_PY="$(cat <<'PYEOF'
import os, signal, sys, time

class TookTooLong(BaseException):
    """The program's time limit. Not an Exception, so no "except Exception" on its way (held()'s decoding, a broad
    except in authentik's own code) can swallow it and let a transaction run on with no limit."""

def late(*_):
    raise TookTooLong("took too long")
signal.signal(signal.SIGALRM, late)
signal.alarm(60)
sys.path.insert(0, "/authentik")
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")
import django
django.setup()
import hashlib, uuid
from datetime import timedelta, timezone as tz
from django.apps import apps
from django.db import connection, transaction
from django.utils import timezone
from authentik.core.models import AuthenticatedSession, Session, Token, User, UserSourceConnection
from authentik.events.models import Event
from authentik.stages.authenticator import device_classes

# Issue 462's lock per account (ansible/roles/authentik/templates/password-pause.py: WF_LOCK_ACCOUNT, wf_lock_key).
WF_LOCK_ACCOUNT = 1464225605
WF_KEEP = 31 * 86400
# Every kind of grant authentik 2026.8.5 keeps for a person (models with a user foreign key that let something act as
# them), by label; a label this authentik doesn't have is skipped. The same list as the controller's recovery.
GRANTS = ("authentik_providers_oauth2.AccessToken", "authentik_providers_oauth2.RefreshToken",
          "authentik_providers_oauth2.AuthorizationCode", "authentik_providers_oauth2.DeviceToken",
          "authentik_providers_saml.SAMLSession", "authentik_endpoints_connectors_agent.DeviceAuthenticationToken")
ACTED = ("authentik_providers_oauth2.AccessToken", "authentik_providers_oauth2.RefreshToken",
         "authentik_providers_oauth2.AuthorizationCode")

def model(label):
    try:
        return apps.get_model(label)
    except LookupError:
        return None

def held(u):
    """The sessions holding a sign-in for this account between its steps (its flow plan names it)."""
    from authentik.core.sessions import SessionStore
    from authentik.flows.planner import PLAN_CONTEXT_PENDING_USER
    from authentik.flows.views.executor import SESSION_KEY_PLAN
    store, out = SessionStore(), []
    for s in Session.objects.all().only("session_key", "session_data"):
        try:
            plan = store.decode(bytes(s.session_data)).get(SESSION_KEY_PLAN)
        except Exception:
            continue
        who = getattr(plan, "context", {}).get(PLAN_CONTEXT_PENDING_USER) if plan is not None else None
        if getattr(who, "pk", None) == u.pk:
            out.append(s.session_key)
    return out

def sign_ins(u):
    out = {"sessions": AuthenticatedSession.objects.filter(user=u).count(), "held": len(held(u)),
           "tokens": Token.objects.filter(user=u).count(), "sources": UserSourceConnection.objects.filter(user=u).count()}
    for label in GRANTS:
        m = model(label)
        if m is not None:
            out[label] = m.objects.filter(user=u).count() + (m.objects.filter(actor=u).count() if label in ACTED else 0)
    return out

def end_sign_ins(u):
    """Ends them all (the counts of what was there). Sessions first, so a held sign-in has nothing to finish in."""
    found = sign_ins(u)
    Session.objects.filter(session_key__in=held(u)).delete()
    Session.objects.filter(authenticatedsession__user=u).delete()
    AuthenticatedSession.objects.filter(user=u).delete()
    Token.objects.filter(user=u).delete()
    UserSourceConnection.objects.filter(user=u).delete()
    for label in GRANTS:
        m = model(label)
        if m is not None:
            m.objects.filter(user=u).delete()
            if label in ACTED:
                m.objects.filter(actor=u).delete()
    return found

def lock_key(text):
    return int(hashlib.sha256(text.encode("utf-8")).hexdigest()[:8], 16) - 2 ** 31

def iso(t):
    return t.astimezone(tz.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")

def uuid4(text):
    try:
        return str(uuid.UUID(text, version=4)) == text
    except ValueError:
        return False

def record(action, u, at, **context):
    e = Event.new(action, app="workforce", **context)
    e.expires = at + timedelta(seconds=WF_KEEP)
    e.user = {"pk": int(u.pk), "username": str(u.username)}
    e.save()

def mail_hold_enforced():
    """Whether this sign-in server itself refuses a reset link while the hold is set: every brand's recovery flow has
    an enabled, not negated binding of the Workforce blueprint's workforce-recovery-staff-only, which reads it (since the
    final review of the controller bundle), and needs every binding to pass (review of 497af97, finding 3: with "any",
    another binding that passes lets a link through). No recovery flow: no link at all."""
    from authentik.brands.models import Brand
    from authentik.policies.expression.models import ExpressionPolicy
    from authentik.policies.models import PolicyBinding, PolicyEngineMode
    flows = [b.flow_recovery for b in Brand.objects.exclude(flow_recovery=None)]
    return all(f.policy_engine_mode == PolicyEngineMode.MODE_ALL and ExpressionPolicy.objects.filter(
        pk__in=PolicyBinding.objects.filter(target__pbm_uuid=f.pbm_uuid, enabled=True, negate=False).values("policy_id"),
        name="workforce-recovery-staff-only",
        expression__contains='wf.get("recovery_mail_held") is not None').exists() for f in flows)

def forget_recovery_answers():
    """Drops authentik's cached answers of every binding on a recovery flow (review of 497af97, finding 1). authentik
    keeps a policy's answer per account for cache.timeout_policies (300 s by default) and forgets it when a policy or
    binding changes, never an account: without this, a reset link made or checked in the 5 minutes before the hold was
    set lets the next one through, and after the lift a cached refusal stays. Run after the commit, never inside it (a
    request under way would put the old answer back). The same keys authentik's own invalidate_policy_cache drops."""
    from django.core.cache import cache
    from django.db.models import Q
    from authentik.brands.models import Brand
    from authentik.flows.models import Flow, FlowDesignation
    from authentik.policies.models import PolicyBinding
    from authentik.policies.types import CACHE_PREFIX
    targets = set(Flow.objects.filter(designation=FlowDesignation.RECOVERY).values_list("pbm_uuid", flat=True))
    targets |= set(Brand.objects.exclude(flow_recovery=None).values_list("flow_recovery__pbm_uuid", flat=True))
    for b in PolicyBinding.objects.filter(Q(target__pbm_uuid__in=targets) | Q(policy__name="workforce-recovery-staff-only")):
        cache.delete_many(cache.keys(f"{CACHE_PREFIX}{b.policy_binding_uuid.hex}_*") or [])

def forgotten():
    """Whether that worked."""
    try:
        forget_recovery_answers()
        return True
    except Exception:
        return False

def bounded_after():
    """The sign-in server's bounds on what comes after the commit (Workforce issue 495; as the controller's recovery). The
    cached answers are rows authentik's worker may hold for minutes while it applies a blueprint: a lock is waited for at
    most 5 seconds and a statement runs for at most 10; past either, that statement alone fails. For the session (a plain
    SET), which ends with this program; called only once its transaction has ended."""
    with connection.cursor() as cursor:
        cursor.execute("SET lock_timeout = '5s'")
        cursor.execute("SET statement_timeout = '10s'")

def mail_held(wf):
    """Whether this workforce attributes value holds resets by email: as the recovery flow's policy reads it (present
    and not null; review of 497af97, finding 2)."""
    return isinstance(wf, dict) and wf.get("recovery_mail_held") is not None

def workforce_attrs(u):
    wf = (u.attributes or {}).get("workforce")
    return dict(wf) if isinstance(wf, dict) else {}

def said(counts):
    return ", ".join("%s %d" % (k, v) for k, v in sorted(counts.items()) if v) or "none"

mode = sys.stdin.readline().strip()
first = User.objects.filter(username="admin", type="internal").first()
if first is None:
    print("NONE")
    sys.exit(0)
committing = False
try:
    if mode == "reset":
        pw = sys.stdin.readline().rstrip("\n")
        rid = sys.stdin.readline().strip()
        if len(pw) < 24 or not uuid4(rid):
            print("REFUSED")
            sys.exit(0)
        with transaction.atomic():
            with connection.cursor() as cursor:
                cursor.execute("SELECT pg_advisory_xact_lock(%s, %s)", [WF_LOCK_ACCOUNT, lock_key("account:%d" % int(first.pk))])
            u = User.objects.select_for_update().get(pk=first.pk)
            at = timezone.now()
            removed = {}
            for m in device_classes():
                removed[m._meta.label] = m.objects.filter(user=u).count()
                m.objects.filter(user=u).delete()
            ended = end_sign_ins(u)
            u.set_password(pw, signal=False)
            u.is_active = True
            wf = workforce_attrs(u)
            wf.pop("password_unlocked_at", None)
            wf.pop("controller_set", None)
            wf["recovery_mail_held"] = {"recovery": rid, "at": iso(at)}
            u.attributes = dict(u.attributes or {}, workforce=wf)
            u.save()
            record("workforce_password_unlock", u, at, wf_unlock_id=rid, wf_user_pk=int(u.pk), wf_at=iso(at), wf_was_paused=False)
            record("workforce_admin_recovery", u, at, wf_recovery_id=rid, wf_at=iso(at), wf_removed=removed, wf_ended=ended,
                   wf_by="reset-admin.sh")
            # Everything is written: from here the COMMIT runs. If the time limit strikes now nobody can say whether
            # it committed, so the answer is UNSURE, never FAILED.
            committing = True
        # Committed: from here the last line is OK whatever happens, so that the new password is shown. Every statement
        # is bounded (bounded_after()), and the whole part has 45 seconds.
        signal.alarm(45)
        print("removed sign-in methods: " + said(removed))
        print("ended: " + said(ended))
        forgot, enforces, found, missed = False, None, {}, None
        try:
            try:
                bounded_after()
                forgotten()
                for look in range(3):
                    time.sleep(1)
                    # A request under way at the commit may have cached the old answer since: the last look decides.
                    forgot = forgotten()
                    try:
                        for k, v in end_sign_ins(User.objects.get(pk=first.pk)).items():
                            found[k] = found.get(k, 0) + v
                        missed = None
                    except Exception as e:
                        missed = type(e).__name__
                enforces = mail_hold_enforced()
                print("ended after the change (requests already under way): " + said(found))
                if missed is None:
                    print("still there: " + said(sign_ins(User.objects.get(pk=first.pk))))
            except (Exception, TookTooLong) as e:
                missed = missed or type(e).__name__
            finally:
                signal.alarm(0)
        except TookTooLong as e:
            missed = missed or type(e).__name__     # it struck in the handler above; it strikes once
        if missed is not None:
            print("looking again after the change failed (%s): run this again to be sure" % missed)
        if not forgot:
            print("cache: kept")
        print("mail hold: " + ("not enforced" if enforces is False else "enforced" if forgot and enforces else "unknown"))
        print("OK")
    elif mode == "allow-mail":
        rid = sys.stdin.readline().strip()
        if not uuid4(rid):
            print("REFUSED")
            sys.exit(0)
        with transaction.atomic():
            with connection.cursor() as cursor:
                cursor.execute("SELECT pg_advisory_xact_lock(%s, %s)", [WF_LOCK_ACCOUNT, lock_key("account:%d" % int(first.pk))])
            u = User.objects.select_for_update().get(pk=first.pk)
            wf = (u.attributes or {}).get("workforce")
            if not mail_held(wf):
                out = "NOT_HELD"
            else:
                at = timezone.now()
                wf = dict(wf)
                was = wf.pop("recovery_mail_held")
                held_by = was.get("recovery") if isinstance(was, dict) else None
                u.attributes = dict(u.attributes or {}, workforce=wf)
                u.save(update_fields=["attributes"])
                record("workforce_admin_recovery_mail_allowed", u, at, wf_request_id=rid, wf_held_by=held_by, wf_at=iso(at),
                       wf_by="reset-admin.sh")
                out = "OK"
            committing = True
        # Committed (or nothing to do): the answer is printed whatever happens now, bounded as after a reset.
        signal.alarm(45)
        forgot = out != "OK"
        try:
            try:
                if not forgot:
                    bounded_after()
                    forgot = forgotten()
            except (Exception, TookTooLong):
                pass
            finally:
                signal.alarm(0)
        except TookTooLong:
            pass
        if not forgot:
            print("cache: kept")
        print(out)
    else:
        print("REFUSED")
except (Exception, TookTooLong) as e:
    # An error inside the transaction, before its commit, undid all of it. Only the kind of error is said, never its
    # text (which may quote values).
    print("UNSURE" if committing else "FAILED " + type(e).__name__)
PYEOF
)"

run_py() { # run_py: RESET_PY in authentik-server, stdin passed through; its output (authentik's JSON log lines left out)
  docker compose exec -T -w / authentik-server python -c "$RESET_PY" 2>&1 | grep -v '^{'
}
uuid() { cat /proc/sys/kernel/random/uuid; }
# said_line LINE, said_start TEXT: whether OUT has that line, or one that starts with TEXT.
said_line() { case $'\n'"$OUT"$'\n' in *$'\n'"$1"$'\n'*) return 0 ;; esac; return 1; }
said_start() { case $'\n'"$OUT" in *$'\n'"$1"*) return 0 ;; esac; return 1; }
AGAIN="Check that the sign-in server runs (docker compose ps authentik-server; after an install or an update, give it
five minutes), then run this same command again: that is safe."

# end_app_sessions <this recovery's id>: admin's sessions inside Workforce ended, in the application's database (issue
# 493; bin/lib/admin-app-sessions.sql, on stdin). Its login there is admin's address at the sign-in server, or the
# recovery address. At most three tries, each bounded. Prints ENDED <n>, NO_ACCOUNT or NO_APP_SCHEMA; returns 1, with
# nothing printed, when it couldn't be done. Nothing secret is passed: the database is asked inside its own container.
end_app_sessions() {
  local rid="$1" email other out try
  other="$(printf '%s' "${ADMIN_RECOVERY_EMAIL:-}" | tr -d '[:space:]')"
  for try in 1 2 3; do
    [ "$try" = 1 ] || sleep 2
    email="$(timeout 30 docker compose exec -T authentik-postgres psql -X -U "${AK_DB_USER:-${DB_USER}}" -d "${AK_DB_NAME:-authentik}" -tAc \
      "select lower(email) from authentik_core_user where username = 'admin'" </dev/null 2>/dev/null | tr -d '[:space:]')" || email=""
    [ -n "$email" ] || continue
    out="$({ printf "SET lock_timeout = '5s';\nSET statement_timeout = '10s';\n"; cat bin/lib/admin-app-sessions.sql; } \
      | timeout 30 docker compose exec -T postgres psql -X -q -U "${DB_USER}" -d "${DB_NAME}" -tA -v issuer="${OIDC_ISSUER}" \
          -v subject="$email" -v subject2="${other:-$email}" -v recovery="$rid" 2>/dev/null \
      | tr -d '\r' | grep -E '^(ENDED [0-9]+|NO_ACCOUNT|NO_APP_SCHEMA)$' | tail -n 1)" || out=""
    if [ -n "$out" ]; then printf '%s\n' "$out"; return 0; fi
  done
  return 1
}

if [ "${1:-}" = "--allow-reset-mail" ]; then
  OUT="$(printf 'allow-mail\n%s\n' "$(uuid)" | run_py)" || true
  LAST="$(printf '%s\n' "$OUT" | tail -1)"
  case "$LAST" in
    OK) if said_line 'cache: kept'; then
          echo "Password resets by email for 'admin' are allowed again (within 5 minutes: the sign-in server may still refuse until then)."
        else
          echo "Password resets by email for 'admin' are allowed again."
        fi ;;
    NOT_HELD) echo "Password resets by email for 'admin' weren't held: nothing changed." ;;
    NONE|REFUSED|"FAILED "*) echo "That didn't work ($LAST): nothing was changed. Send ./bin/doctor.sh output to support."; exit 1 ;;
    *) echo "It isn't known whether that worked: the sign-in server didn't say (last line: ${LAST:-none})."
       echo "$AGAIN If it says the same, send ./bin/doctor.sh output to support."; exit 1 ;;
  esac
  exit 0
fi

if [ "$#" -lt 2 ] || [ "$1" != "--confirm" ] || [ -z "${2:-}" ]; then
  PHRASE="care-angels-$(openssl rand -hex 3)"
  cat <<EOF

Password reset — identity verification required.

This command sets a new password for the 'admin' account, removes every sign-in
method it has and ends its sessions. To prevent unauthorised resets it only works
with a one-time phrase:

  1. Call support and ask for an administrator password reset.
  2. Read them this verification phrase: ${PHRASE}
  3. If support confirms your identity, run:

       ./bin/reset-admin.sh --confirm ${PHRASE}

EOF
  exit 0
fi

PHRASE="$2"
case "$PHRASE" in
  care-angels-*) : ;;
  *) echo "The phrase must look like care-angels-xxxxxx — run without arguments to obtain one."; exit 1 ;;
esac

NEW_PW="$(openssl rand -base64 18)"
RID="$(uuid)"
echo "Setting a new administrator password…"
# printf is the shell's own: the password is in no process's arguments, only on the pipe to the container.
OUT="$(printf 'reset\n%s\n%s\n' "$NEW_PW" "$RID" | run_py)" || true
LAST="$(printf '%s\n' "$OUT" | tail -1)"
if [ "$LAST" != OK ] && ! said_start 'removed sign-in methods: '; then
  case "$LAST" in
    "FAILED TookTooLong") echo "Reset failed: the sign-in server was too busy to make the change within a minute, as while its set-up is"
       echo "being applied (after an install or an update). Nothing was changed. Wait five minutes and run this again." ;;
    NONE|REFUSED|"FAILED "*) echo "Reset failed ($LAST): nothing was changed. Send ./bin/doctor.sh output to support." ;;
    *) echo "Reset unsure: the sign-in server didn't say whether it made the change (last line: ${LAST:-none}), so no password is"
       echo "shown, and the old password of 'admin' may no longer work."
       echo "$AGAIN It sets and shows another password. If it says the same, send ./bin/doctor.sh output to support." ;;
  esac
  exit 1
fi
# Made, so from here on the new password is shown, even when the program was cut off after that: the old one is gone.
printf '%s\n' "$OUT" | grep '^removed sign-in methods: \|^ended\|^still there: \|^looking again after ' | sed 's/^/  /' || true
[ "$LAST" = OK ] || echo "  the change was made, but the sign-in server's answer was cut off after it: run this again to be sure"
if said_line 'mail hold: enforced'; then
  HOLD="Password resets by email
for 'admin' are held: the sign-in server makes no reset link for it until you run
./bin/reset-admin.sh --allow-reset-mail (do that once its email address is one
only your organisation reads)."
elif said_line 'mail hold: not enforced'; then
  HOLD="Password resets by email
for 'admin' are recorded as held, BUT this sign-in server's set-up doesn't enforce
that itself (it is older than this script, or its recovery flow was changed): whoever
reads admin's recovery email address may still be sent a reset link. Bring the set-up
up to date now (./bin/update.sh), and until then change admin's email address in
Workforce to one only your organisation reads."
elif ! said_start 'mail hold: '; then
  HOLD="Password resets by email
for 'admin' are recorded as held, BUT it isn't known that the sign-in server enforces
that: it stopped before that was checked. Until it is, whoever reads admin's recovery
email address may still be sent a reset link, which would then work for a day.
${AGAIN}
It checks this, ends any such link, and sets another new password."
else
  HOLD="Password resets by email
for 'admin' are recorded as held, BUT it isn't known that the sign-in server enforces
that yet: it was busy, and its earlier answers about reset links couldn't be cleared or
checked. They last 5 minutes at most. Until then whoever reads admin's recovery email
address may still be sent a reset link, which would then work for a day. Wait 5 minutes,
then run this same command again: it ends any such link, and sets another new password."
fi

# The password first: it is kept nowhere else, so nothing after this point can lose it.
cat <<EOF

Done. Every sign-in method on the account has been removed (add an authenticator
app again from Workforce if you want one), its sessions and tokens at the sign-in
server ended, and any pause after wrong passwords lifted. ${HOLD}

The administrator password is now:

  ${NEW_PW}

Shown once and saved nowhere: store it in your password manager now. Sign in at
https://${AUTH_HOSTNAME} (user: admin).

EOF
echo "Ending the sessions of 'admin' inside Workforce itself…"
APP="$(end_app_sessions "$RID")" || APP=""
case "$APP" in
  "ENDED 0") echo "None was open: nobody is signed in to Workforce as 'admin'." ;;
  "ENDED 1") echo "1 ended: whoever was using it is signed out at their next click." ;;
  "ENDED "*) echo "${APP#ENDED } ended: whoever was using them is signed out at their next click." ;;
  NO_APP_SCHEMA) echo "There are none: Workforce has no database of its own yet." ;;
  NO_ACCOUNT)
    cat <<EOF
None was ended: no sign-in of the emergency administrator in Workforce has its address. That is right if 'admin'
has never signed in to Workforce. If it has, someone may still be signed in there as 'admin': sign in to Workforce
as 'admin' yourself, on a computer and on a phone (each ends the older session of its kind), and send
./bin/doctor.sh output to support.
EOF
    ;;
  *)
    cat <<EOF
THAT COULDN'T BE DONE (three tries): Workforce's database didn't answer. The password above is set all the same, but
whoever is signed in to Workforce as 'admin' stays signed in there. Check that the database runs
(docker compose ps postgres), then run this same command again (it sets another new password); or sign in to
Workforce as 'admin' yourself, on a computer and on a phone: each ends the older session of its kind.
EOF
    ;;
esac
