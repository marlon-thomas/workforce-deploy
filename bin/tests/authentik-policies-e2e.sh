#!/usr/bin/env bash
# authentik-policies-e2e.sh — the blueprint's expression policies that reach into authentik's own code, run on the
# pinned authentik image itself (compose.yaml's authentik-server, by digest). Second review of the controller bundle,
# findings 2, 4 and 6:
#   (the wrong-password pause of Workforce issue 462, which replaced the wrong-tries lock, runs on a live authentik
#     with a real database in bin/tests/authentik-lock-e2e.sh)
#   - the emergency administrator's password rule (wf-emergency-password; zxcvbn) and authentik's own
#     change-password page refusing that account (wf-emergency-not-here); nobody else is affected.
#   - Workforce issue 533: the rule for a password a person chooses (wf-password-hard-to-guess, which asks authentik's own
#     password policy with the template's settings, wf-password-policy): a common password, a name with a year and the
#     person's own name refused, with the words the page shows; four unrelated words accepted; which score the threshold
#     refuses; no question to the internet (--network none, and authentik's own function for it made to fail); the
#     installer's and reset-admin.sh's kind of password passes, by the emergency administrator's rule too. authentik's
#     own change-password page asks for the same score.
#   - the login step's own check (wf-password-unchanged, issue 474): it answers yes only for an unchanged password, and
#     records the completed sign-in 31 left in the plan then and only then (Workforce issue 494); a record that can't be
#     written neither refuses the sign-in nor lets one through.
#   (./bin/reset-admin.sh's program, which since Workforce issue 487 removes every sign-in method and ends sessions
#     and tokens in one transaction, runs on a real database in bin/tests/authentik-lock-e2e.sh, section 9.)
# Each policy's source is read from the template, so a change there is what gets tested. No database: the queries
# go to fakes that check the model's field names; authentik's own expression evaluator runs the code. Needs Docker,
# no network (the image must be present or pullable). Not part of bin/ci-validate.sh.
# When compose.yaml moves the authentik pin, run this against the new image, then set VERIFIED_AUTHENTIK below to
# the new version: bin/tests/blueprint-test.sh fails until the two agree.
#   ./bin/tests/authentik-policies-e2e.sh      exit 0 = all pass
VERIFIED_AUTHENTIK=2026.8.5
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
IMAGE="${AUTHENTIK_IMAGE:-$(awk '/^  authentik-server:/{on=1} on && /image:/{print $2; exit}' "$REPO/compose.yaml")}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
chmod 755 "$WORK"   # authentik's image runs as uid 1000

case "$IMAGE" in
  *":${VERIFIED_AUTHENTIK}@sha256:"*) : ;;
  *) [ -n "${AUTHENTIK_IMAGE:-}" ] || { echo "FAIL: compose.yaml pins $IMAGE, this test says $VERIFIED_AUTHENTIK"; exit 1; } ;;
esac

# The policies' source, from the template.
python3 -I - "$REPO/ansible/roles/authentik/templates/workforce-app.yaml.j2" "$WORK" <<'PY' || exit 1
import os, re, sys
template, work = sys.argv[1:3]
text = open(template, encoding="utf-8").read()
def included(m):
    """The template's own code files, indented as its filter does: {% filter indent(8, true) %}, one or more includes."""
    code = "".join(open(os.path.join(os.path.dirname(template), name), encoding="utf-8").read()
                   for name in re.findall(r"\{% include '([\w.-]+)' %\}", m.group(1)))
    return "".join("        " + line + "\n" if line else "\n" for line in code.rstrip("\n").split("\n"))
text = re.sub(r"\{% filter indent\(8, true\) %\}\n((?:\{% include '[\w.-]+' %\}\n)+)\{% endfilter %\}\n", included, text)
for key in ("wf-emergency-password", "wf-emergency-not-here", "wf-password-unchanged", "wf-sign-in-code", "wf-password-hard-to-guess"):
    m = re.search(r"\n    id: " + re.escape(key) + r"\n(?:.*\n)*?      expression: \|\n((?:        .*\n|\n)+)", text)
    if not m or text[m.end():m.end() + 2] == "{%":
        sys.exit("FAIL: no expression for " + key + " in the template")
    body = "".join(line[8:] + "\n" for line in m.group(1).splitlines())
    open(os.path.join(work, key + ".py"), "w", encoding="utf-8").write(body)
# And the password policy's own settings, as the template gives them to authentik (plain YAML, no Jinja in it).
m = re.search(r"\n    id: wf-password-policy\n(?:    identifiers: .*\n)    attrs:\n((?:      .*\n)+)", text)
if not m or "{{" in m.group(1) or "{%" in m.group(1):
    sys.exit("FAIL: no plain settings for wf-password-policy in the template")
open(os.path.join(work, "wf-password-policy.yaml"), "w", encoding="utf-8").write(m.group(1))
PY
# admin's password as the installer and reset-admin.sh make it (the line is read from each, so a change there fails here).
grep -qF 'ADMIN_PASSWORD="$(openssl rand -base64 18)"' "$REPO/bin/install.sh" && grep -qF 'NEW_PW="$(openssl rand -base64 18)"' "$REPO/bin/reset-admin.sh" \
  || { echo "FAIL: install.sh or reset-admin.sh makes admin's password in another way now: change this test with it"; exit 1; }
for _ in $(seq 200); do openssl rand -base64 18; done > "$WORK/admin-passwords"

mkdir -p "$WORK/site"
# Run first in every python the container starts: Django set up (no database: the policies here don't query one).
cat > "$WORK/site/sitecustomize.py" <<'PY'
import os, sys
sys.path.insert(0, "/")
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")
import django
django.setup()
PY

cat > "$WORK/policies.py" <<'PY'
import sys
sys.path.insert(0, "/t/site")
import sitecustomize
from django.test import RequestFactory
from authentik.core.models import User
from authentik.policies.expression.evaluator import PolicyEvaluator
from authentik.policies.types import PolicyRequest

passed = failed = 0
def check(name, ok):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
        print("FAIL:", name)

src = {k: open("/t/%s.py" % k).read() for k in ("wf-emergency-password", "wf-emergency-not-here", "wf-password-unchanged",
                                                "wf-sign-in-code", "wf-password-hard-to-guess")}

class Log:
    def __init__(self):
        self.lines = []
    def warning(self, *a, **kw):
        self.lines.append((a, kw))

class Brand:
    branding_title = "Workforce"
SESSION = {}
def asked(user, ip="192.0.2.10", context=None):
    req = PolicyRequest(user)
    req.http_request = RequestFactory().post("/if/flow/default-authentication-flow/", REMOTE_ADDR=ip)
    req.http_request.brand = Brand()
    req.http_request.session = SESSION
    req.context.update(context or {})
    return req
def run(key, user, ip="192.0.2.10", context=None, groups=(), errors=False):
    req = asked(user, ip, context)
    ev = PolicyEvaluator(key)
    ev.set_policy_request(req)
    ev._globals["ak_is_group_member"] = lambda u, **kw: kw.get("name") in groups
    # Each policy's guard turns an error into a refusal and a log line (Workforce issue 474 review): none may happen
    # here, or a refusal below could be an error rather than the rule.
    log = Log()
    ev._globals["ak_logger"] = log
    result = ev.evaluate(src[key])
    check(key + (": an error logged" if errors else ": no error inside its guard") + ": %s" % log.lines, bool(log.lines) == errors)
    return result

# User.is_superuser asks the database (a group with superuser rights); here it is what the test says.
User.is_superuser = property(lambda self: getattr(self, "_wf_superuser", False))
def person(name, superuser=False):
    u = User(username=name, type="internal")
    u._wf_superuser = superuser
    return u

admin, pat = person("admin"), person("pat")

# The emergency administrator's password rule (prompt validation: request.user is the pending user).
def pw(user, password, **kw):
    return run("wf-emergency-password", user, context={"prompt_data": {"password": password}}, **kw)
r = pw(admin, "Kestrel12!")
check("admin: 10 characters refused", not r.passing and any("16 characters" in m for m in r.messages))
r = pw(admin, "passwordpassword")
check("admin: 16 easy characters refused", not r.passing and any("too easy" in m for m in r.messages))
check("admin: one letter 16 times refused", not pw(admin, "a" * 16).passing)
check("admin: 'administrator' and digits refused", not pw(admin, "administrator123").passing)
check("admin: four unrelated words accepted", pw(admin, "violet tractor ocean pebble").passing)
check("admin: reset-admin.sh's kind of password accepted", pw(admin, "q8Vw3mZt0RkLx2Nf+7bYc1Hs").passing)
check("staff: not this rule (the one below decides)", pw(pat, "Kestrel12!").passing)
check("a superuser called admin: not this rule", pw(person("admin", superuser=True), "Kestrel12!").passing)
check("no password given: refused for admin", not run("wf-emergency-password", admin, context={}).passing)

# Workforce issue 533: the rule for a password a person chooses, as a page's prompt stage asks it (with the emergency
# administrator's, on the reset link's and the account menu's page: all must pass, and every one's words are shown).
import glob, yaml
from django.contrib.auth.models import AnonymousUser
from zxcvbn import zxcvbn
from authentik.policies.password.models import PasswordPolicy
settings = yaml.safe_load(open("/t/wf-password-policy.yaml"))
def online(self, short_hash):
    raise AssertionError("haveibeenpwned was asked")
PasswordPolicy.check_hibp = online
rule = PasswordPolicy(**settings)
class Rules:
    """The query the pages' rule makes: workforce-password-policy, with the template's settings."""
    def get(self, name):
        assert name == settings["name"] == "workforce-password-policy"
        return rule
PasswordPolicy.objects = Rules()
def choose(password, user=None, name=None, emergency=False):
    """(accepted, the words shown) on the invitation's page (nobody signed in, the name typed there), or for an account
    (a reset link, the account menu)."""
    user = user if user is not None else AnonymousUser()
    typed = dict({"password": password, "password_repeat": password}, **({"name": name} if name else {}))
    context = {"prompt_data": typed}
    results = [run("wf-password-hard-to-guess", user, context=context)]
    if emergency:
        results.append(run("wf-emergency-password", user, context=context))
    return all(r.passing for r in results), " | ".join(str(m) for r in results for m in r.messages)
def refused(what, password, *words, **kw):
    ok, said = choose(password, **kw)
    check("533: %s: refused, saying %s: %r" % (what, " and ".join(words), said), not ok and all(w in said for w in words)
          and "score" not in said.lower())
def accepted(what, password, **kw):
    got = choose(password, **kw)
    check("533: %s: accepted, nothing said: %r" % (what, got), got == (True, ""))

# What the threshold means in this version: the score it names is refused, the next one passes.
scores = {p: zxcvbn(p)["score"] for p in ("kestrel12!", "careworker1", "violet tractor ocean pebble")}
check("533: three passwords of 2, 3 and 4 to try the threshold with: %s" % scores, list(scores.values()) == [2, 3, 4])
def by_itself(password, threshold=None):
    p = PasswordPolicy(**dict(settings, **({} if threshold is None else {"check_zxcvbn": True, "zxcvbn_score_threshold": threshold})))
    return p.passes(asked(AnonymousUser(), context={"prompt_data": {"password": password}})).passing
check("533: authentik refuses a score equal to its threshold, so 2 accepts 3 and 4, and 3 only 4",
      [[by_itself(p, t) for p in scores] for t in (2, 3)] == [[False, True, True], [False, False, True]])
check("533: the template's own settings accept 3 and 4", [by_itself(p) for p in scores] == [False, True, True])

HOW = "Try three or four words that have nothing to do with you or with each other."
refused("a common password", "Password123!", "This password is too easy to guess: many people use it, or one very like it.", HOW)
refused("ten keys in a row", "qwertyuiop", "many people use it", HOW)
refused("a name with a year", "Margaret1984", "too easy to guess: it is built on a person's name, and a year or numbers after it don't help much.", HOW)
refused("the same with a symbol", "Margaret1984!", "a person's name", HOW)
refused("one word with numbers", "Christmas25", "one ordinary word", HOW)
refused("one letter many times", "aaaaaaaaaaaa", "repeats the same letters", HOW)
refused("the service's own name with a year", "Workforce2026", "the name of this service", HOW)
refused("ten characters that passed before", "Kestrel12!", HOW)
check("533: one sentence of what is wrong and one of how to make it better, not several messages",
      [choose(p)[1].count("|") for p in ("Password123!", "Margaret1984", "Kx7!pq")] == [0, 0, 0])
ok, said = choose("Kx7!pq")
check("533: too short: the length rule's words alone: %r" % said, not ok and said == "Use at least 10 characters.")
accepted("four unrelated words", "violet tractor ocean pebble")
accepted("four unrelated words with a name typed above", "violet tractor ocean pebble", name="Temitope Oyelaran")
accepted("three words", "purple teapot river")
accepted("a password manager's", "kV9-tRw2mQ_x")
accepted("a hundred characters", "violet tractor ocean pebble " * 4)
# The person's own name, which zxcvbn's lists don't have: authentik's check alone lets it through from an invitation.
check("533: (authentik's own check alone finds a rare surname with a year hard to guess)", by_itself("Oyelaran1987"))
refused("an invitation, the surname typed above it with a year", "Oyelaran1987", "it is built on your name", HOW, name="Temitope Oyelaran")
refused("the same, with a letter swapped for a number", "Oy3laran1987", "your name", name="Temitope Oyelaran")
refused("an invitation, the whole name", "Temitope.Oyelaran", "your name", name="Temitope Oyelaran")
accepted("a name among four words", "oyelaran teapot river candle", name="Temitope Oyelaran")
# What the application put in the invitation (AuthentikInvitations: fixed_data), which authentik's invitation stage
# keeps in the flow plan, under the session's own key for it.
from authentik.flows.planner import FlowPlan
from authentik.flows.views.executor import SESSION_KEY_PLAN
plan = FlowPlan(flow_pk="0" * 32)
plan.context["prompt_data"] = {"name": "Temitope Oyelaran", "email": "t.oyelaran@sunnybrae.example",
                               "username": "t.oyelaran@sunnybrae.example"}
SESSION[SESSION_KEY_PLAN] = plan
refused("an invitation to Temitope Oyelaran, another name typed", "Oyelaran1987", "your name", name="Tope")
refused("the name in the invited address with a year", "Sunnybrae2024", "your email address", name="Tope")
accepted("four unrelated words there", "violet tractor ocean pebble", name="Tope")
SESSION.clear()
tope = User(username="tope", name="Temitope Oyelaran", email="t.oyelaran@sunnybrae.example", type="internal")
refused("a reset link or the account menu: their own surname with a year", "Oyelaran1987", "your name", user=tope)
refused("the name in their email address with a year", "Sunnybrae2024", "your email address", user=tope)
accepted("their own four words", "violet tractor ocean pebble", user=tope)
check("533: a name that is only marks, or very long, stops nobody",
      [choose("violet tractor ocean pebble", name=n)[0] for n in ("-", "...", "x " * 5000, "y" * 5000)] == [True] * 4)
# The emergency administrator: a generated password passes every rule of the page, were it typed there.
generated = open("/t/admin-passwords").read().split()
check("533: 200 passwords made as install.sh and reset-admin.sh make them pass every rule, the emergency one too",
      len(generated) == 200 and all(len(p) == 24 and choose(p, user=admin, emergency=True) == (True, "") for p in generated))
check("533: and the invitation's page's", all(choose(p, name="Pat Example")[0] for p in generated))
# authentik's own change-password page (its account page) has its own rule, from its own blueprint: the same score.
class Plain(yaml.SafeLoader): pass
Plain.add_multi_constructor("!", lambda loader, tag, node: None)
own = [e["attrs"] for f in glob.glob("/blueprints/default/*.yaml") for e in yaml.load(open(f), Plain)["entries"]
       if e.get("model") == "authentik_policies_password.passwordpolicy"]
check("533: authentik's own change-password page refuses easy ones too, at the same score: %s" % own,
      [(p.get("check_zxcvbn"), p.get("zxcvbn_score_threshold"), bool(p.get("check_have_i_been_pwned"))) for p in own] == [(True, 2, False)])

# authentik's own change-password page.
r = run("wf-emergency-not-here", admin)
check("authentik's change-password page refuses admin", not r.passing and any("account menu" in m for m in r.messages))
check("and lets staff in", run("wf-emergency-not-here", pat).passing)

# The login step's own check (Workforce issues 474 and 494), through authentik's own evaluator and flow plan. The one
# query goes to a fake with the account's row; the shared code is the real one, its writer of records replaced.
import django.db
from authentik.flows.planner import FlowPlan
from authentik.policies.expression.models import ExpressionPolicy
pure = {}
exec(src["wf-password-unchanged"].split("# ---- the authentik part ----")[0], pure)
H1, H2 = "pbkdf2_sha256$1000000$one$hash", "pbkdf2_sha256$1000000$two$hash"
ROW = {"password": H1}
class Accounts:
    def using(self, alias): assert alias == "default"; return self
    def filter(self, pk): self.pk = pk; return self
    def values_list(self, *names): assert [User._meta.get_field(n).name for n in names[1:]] == ["password", "is_active"]; return self
    def first(self): return (self.pk, ROW["password"], True)
class Shared:
    def get(self, name):
        assert name == "workforce-sign-in-code"
        return type("Row", (), {"expression": src["wf-sign-in-code"] + SPY})()
SPY = """
def wf_ak_record(action, keep, address, user=None, **context):
    import django.db
    django.db.WF_RECORDS.append((action, address, user.pk, context))
"""
User.objects, ExpressionPolicy.objects = Accounts(), Shared()
class Cursor:
    def __enter__(self): return self
    def __exit__(self, *a): return False
    def execute(self, sql, args=None): pass
class Atomic(Cursor): pass
real = (django.db.connections, django.db.transaction)
def database(works):
    django.db.connections = {"default": type("C", (), {"cursor": Cursor})()} if works else real[0]
    django.db.transaction = type("T", (), {"atomic": staticmethod(lambda using=None: Atomic())}) if works else real[1]
def at_the_login(note, **kw):
    django.db.WF_RECORDS = []
    someone = User(username="pat", type="internal", is_active=True, pk=7)
    plan = FlowPlan(flow_pk="0" * 32)
    plan.context.update({"pending_user": someone, "wf_password_seen": pure["wf_password_seen"](
        7, H1, "authentik.core.auth.InbuiltBackend")})
    if note:
        plan.context["wf_signed_in"] = note
    ok = run("wf-password-unchanged", someone, context={"flow_plan": plan, **plan.context}, **kw).passing
    return ok, list(django.db.WF_RECORDS), "wf_signed_in" in plan.context
NOTE = {"pk": 7, "conn": "192.0.2.10", "address": "192.0.2.10"}
WRITTEN = [("workforce_signed_in", "192.0.2.10", 7, {"wf_user_pk": 7, "wf_conn": "192.0.2.10"})]
database(True)
got = at_the_login(NOTE)
check("the login step, the password unchanged: signs in, with one record: %r" % (got,), got == (True, WRITTEN, False))
got = at_the_login(None)
check("with nothing from 31 (admin, no code step): signs in, no record: %r" % (got,), got == (True, [], False))
ROW["password"] = H2
got = at_the_login(NOTE)
check("the password changed since the password step: nobody signed in, no record: %r" % (got,), got[:2] == (False, []))
# This container has no database, so the real connection can't be opened: the record can't be written.
database(False)
got = at_the_login(NOTE)
check("the same with the database away: %r" % (got,), got[:2] == (False, []))
ROW["password"] = H1
got = at_the_login(NOTE, errors=True)
check("the record can't be written: signs in all the same: %r" % (got,), got == (True, [], False))

print("authentik policies on the pinned image: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY

FAILN=0
chmod -R a+rX "$WORK"
RUN=(docker run --rm --network none -e AUTHENTIK_SECRET_KEY=e2e-test-only -v "$WORK:/t:ro")

"${RUN[@]}" --entrypoint python "$IMAGE" /t/policies.py > "$WORK/policies.out" 2>&1
POL_RC=$?
grep -E '^(FAIL|authentik policies|Traceback)|Error' "$WORK/policies.out" | grep -v '"level"' | tail -20
[ "$POL_RC" -eq 0 ] || FAILN=$((FAILN+1))

echo "the policies on the pinned image: ${FAILN} failed"
[ "$FAILN" -eq 0 ]
