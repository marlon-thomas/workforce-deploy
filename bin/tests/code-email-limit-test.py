"""Self-test for the sign-in server's limit on code emails (Workforce issue 347, ADR-0039). Hermetic: python3 only.

Four parts:
  1. the decision (ansible/roles/authentik/templates/sign-in-code-email-limit.py), imported as a plain module;
  2. the blueprint's expression policies as authentik would run them (each wrapped in a function, as authentik's
     evaluator does), compiled, and the limit's authentik part run against stand-ins for authentik and Django:
     a shared record of codes sent, a per-person lock that really blocks, a clock that can be moved;
  3. the two checks that a code was checked, and the policy that makes the email method, against the same stand-ins;
  4. sign-in-hardening.py's removal of the sign-ins planned before this blueprint.
The stand-ins model only what the policies use; they prove the policies' own logic, not authentik's. What they rest
on in authentik 2026.8.5 is listed in bin/tests/blueprint-test.sh, which fails when the authentik version changes;
bin/tests/authentik-lock-e2e.sh runs the whole of it on that version.

  python3 -I bin/tests/code-email-limit-test.py      exit 0 = all pass
"""
import contextlib
import datetime as dt
import importlib.util
import json
import os
import re
import sys
import textwrap
import threading
import time
import types

sys.dont_write_bytecode = True   # nothing written next to the blueprint

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
TEMPLATES = os.path.join(REPO, "ansible", "roles", "authentik", "templates")
LIMIT_PY = os.path.join(TEMPLATES, "sign-in-code-email-limit.py")
BLUEPRINT = os.path.join(TEMPLATES, "workforce-app.yaml.j2")

passed = failed = 0


def check(name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
        print("FAIL:", name, detail)


spec = importlib.util.spec_from_file_location("limit", LIMIT_PY)
L = importlib.util.module_from_spec(spec)
spec.loader.exec_module(L)

# ---------------------------------------------------------------- 1. the decision
check("the owner's values", (L.WF_GAP, L.WF_WINDOW, L.WF_MOST, L.WF_COOLDOWN) == (60, 900, 6, 900))
d = L.wf_decide([], 1000)
check("the first code goes", d["sent"] and d["reason"] == "wait" and d["retry_at"] == 1060 and d["left"] == 5, d)
d = L.wf_decide([1000], 1059)
check("not twice in a minute", not d["sent"] and d["reason"] == "wait" and d["retry_at"] == 1060, d)
check("a minute later, yes", L.wf_decide([1000], 1060)["sent"])
check("a code recorded a little in the future (another worker's clock) still holds the next back",
      not L.wf_decide([1005], 1000)["sent"])

sends, t = [], 0
for i in range(6):
    d = L.wf_decide(sends, t)
    check("code %d of 6, a minute apart, goes" % (i + 1), d["sent"], d)
    sends.append(t)
    t += 60
check("after the sixth (the first and 5 new ones), the next is the cooldown",
      d["reason"] == "cooldown" and d["left"] == 0 and d["retry_at"] == 300 + 900, d)
d = L.wf_decide(sends, 360)
check("a seventh in 15 minutes is refused", not d["sent"] and d["reason"] == "cooldown" and d["retry_at"] == 1200, d)
check("still refused a second before the cooldown ends", not L.wf_decide(sends, 1199)["sent"])
d = L.wf_decide(sends, 1200)
check("15 minutes after the sixth, a code goes again", d["sent"] and d["left"] == 5, d)

# "at most 5 new codes in any 15 minutes": counted over a sliding 15 minutes, not per sign-in.
sends = [0, 100, 200, 300, 400]
d = L.wf_decide(sends, 899)
check("the sixth within 15 minutes goes, and starts the cooldown", d["sent"] and d["reason"] == "cooldown", d)
sends.append(899)
check("then nothing", not L.wf_decide(sends, 1000)["sent"])
check("until 15 minutes after the sixth", not L.wf_decide(sends, 1798)["sent"] and L.wf_decide(sends, 1799)["sent"])
sends = [0, 300, 600, 900, 1200]       # never 6 within 15 minutes
d = L.wf_decide(sends, 1500)
check("codes spread out are never stopped", d["sent"] and d["reason"] == "wait", d)
check("a code sent exactly 15 minutes ago no longer counts",
      L.wf_decide([0, 100, 200, 300, 400], 900)["left"] == 1 and L.wf_decide([0, 100, 200, 300, 400], 899)["left"] == 0)
check("the cooldown ends on time", L.wf_decide([0, 60, 120, 180, 240, 300], 1200)["sent"])
check("the record before the look-back is ignored", L.wf_decide([0, 1, 2, 3, 4, 5], 5 + 1800)["sent"])
# The decision has no notion of who is asking: an unknown identifier (no account) and a real one with the same
# record get the same answer and the same words. (Codes are only ever sent after the password step, so an unknown
# identifier never reaches it at all: see the ADR.)
check("the answer depends on the record only", L.wf_decide([10, 70], 100) == L.wf_decide([10, 70], 100))

# Which requests would send a code: decided on the request as authentik's code step reads it (REST framework's parsed
# request.data, the same object; review, round 2), on its choice as authentik's own DeviceChallenge serializer
# validates it, and only for a POST (review, round 3).
DEVICE_CLASSES = ("static", "totp", "webauthn", "duo", "sms", "email")


def drf_device_challenge(raw):
    """A stand-in for authentik 2026.8.5's DeviceChallenge serializer (REST framework rules): device_class a
    ChoiceField (str(value) must be a choice; no trimming), device_uid a CharField (text or a number, trimmed, not
    blank), challenge a dict, last_used required, null or a date-time. Returns its validated data, or None."""
    if not isinstance(raw, dict):
        return None
    if "device_class" not in raw or isinstance(raw["device_class"], (dict, list)) \
            or str(raw["device_class"]) not in DEVICE_CLASSES:
        return None
    uid = raw.get("device_uid")
    if isinstance(uid, bool) or not isinstance(uid, (str, int, float)) or not str(uid).strip():
        return None
    if not isinstance(raw.get("challenge"), dict) or "last_used" not in raw:
        return None
    last = raw["last_used"]
    if last is not None:
        try:
            last = dt.datetime.fromisoformat(str(last).replace("Z", "+00:00"))
        except ValueError:
            return None
    return {"device_class": str(raw["device_class"]), "device_uid": str(uid).strip(), "challenge": raw["challenge"],
            "last_used": last}


def would(method, data, uids=("7",)):
    raw = data.get("selected_challenge") if isinstance(data, dict) else None
    return L.wf_send_request(method, data, drf_device_challenge(raw), list(uids))


E7 = {"device_class": "email", "device_uid": "7", "challenge": {}, "last_used": None}
check("choosing this sign-in's email method sends", would(
    "POST", {"component": "ak-stage-authenticator-validate", "selected_challenge": E7}) is True)
check("as authentik reads it: a number id, spaces trimmed from the id", would(
    "POST", {"selected_challenge": dict(E7, device_uid=" 7 ")}) is True
      and would("POST", {"selected_challenge": dict(E7, device_uid=7)}) is True)
check("a last-used date is fine", would("POST", {"selected_challenge": dict(E7, last_used="2026-11-12T09:00:00Z")}) is True)
for method in ("GET", "HEAD", "PUT", "PATCH", "DELETE", "OPTIONS", "post-ish", None):
    check("%s never reaches the step's answer: counts nothing" % method,
          would(method, {"selected_challenge": E7}) is False)
check("lower-case post is still POST (Django gives it upper-case anyway)", would("post", {"selected_challenge": E7}) is True)
for label, bad in (("no challenge", {k: v for k, v in E7.items() if k != "challenge"}),
                   ("a challenge that isn't a dict", dict(E7, challenge=[1])),
                   ("no last_used", {k: v for k, v in E7.items() if k != "last_used"}),
                   ("a last_used that isn't a date", dict(E7, last_used="yesterday")),
                   ("the class with spaces (a choice isn't trimmed)", dict(E7, device_class=" email ")),
                   ("a blank id", dict(E7, device_uid="  ")),
                   ("true as the id", dict(E7, device_uid=True))):
    check("authentik's serializer refuses it (%s): counts nothing" % label,
          would("POST", {"selected_challenge": bad}) is False)
check("a choice with a code sends too, so it counts (issue 468: the code is counted by the code step's own count)", would(
    "POST", {"selected_challenge": E7, "code": "123456"}) is True)
check("a code alone sends nothing", would("POST", {"code": "123456"}) is False)
check("choosing the app sends nothing", would(
    "POST", {"selected_challenge": dict(E7, device_class="totp", device_uid="3")}) is False)
check("another device id sends nothing (authentik refuses it), so it uses up nothing", would(
    "POST", {"selected_challenge": dict(E7, device_uid="8")}) is False)
check("someone with only an app has no email method here: nothing counts", would(
    "POST", {"selected_challenge": E7}, uids=()) is False)
check("a list, an empty parse or nothing sends nothing", all(would("POST", d) is False
                                                           for d in ([1], {}, None, "x")))
check("duplicate keys: decided on what the parser kept", would("POST", json.loads(
    '{"selected_challenge": {"device_class": "totp"}, "selected_challenge": '
    '{"device_class": "email", "device_uid": "7", "challenge": {}, "last_used": null}}')) is True)
check("the email method's ids, as authentik listed them", L.wf_email_uids(
    [{"device_class": "email", "device_uid": "7"}, {"device_class": "totp", "device_uid": "3"}, "junk"]) == ["7"])
check("the decision file reads no raw body, header or charset", not any(
    w in open(LIMIT_PY, encoding="utf-8").read() for w in ("json.loads", ".body", "CONTENT_TYPE", "charset=")))

# Per account and per mailbox (review, round 3): both limits apply.
check("a mailbox is its address, trimmed and lower-cased", L.wf_mailbox_key(" P@Example.Invalid ")
      == L.wf_mailbox_key("p@example.invalid") and L.wf_mailbox_key("") is None)
k = L.wf_mailbox_key("p@example.invalid")
check("its lock key fits PostgreSQL's int", -2 ** 31 <= k[1] < 2 ** 31 and len(k[0]) == 32)
check("both keys free: it goes", L.wf_decide_all([[], []], 1000)["sent"])
check("the mailbox has had a code a moment ago: refused, though the account hasn't",
      not L.wf_decide_all([[], [990]], 1000)["sent"])
d = L.wf_decide_all([[0, 60, 120, 180, 240, 300], [990]], 1000)
check("both refuse: the later time", not d["sent"] and d["retry_at"] == 1200 and d["reason"] == "cooldown", d)
d = L.wf_decide_all([[0], [0, 100, 200, 300, 400]], 600)
check("both allow: the nearer limit", d["sent"] and d["left"] == 0 and d["reason"] == "cooldown", d)

# Holding a refused email back, for that request only.
ch = [{"device_class": "email", "device_uid": "7", "challenge": {"email": "p***@e***"}},
      {"device_class": "totp", "device_uid": "3", "challenge": {}}]
L.wf_hold(ch)
check("a refused email's method shows a device id no device has", ch[0]["device_uid"] == L.WF_HELD)
check("it is still the email method (a code typed in is still checked)", ch[0]["device_class"] == "email")
check("the app's method is untouched", ch[1]["device_uid"] == "3")
L.wf_hold(ch)
L.wf_restore(ch)
check("the next request starts from the real one", ch[0]["device_uid"] == "7" and "workforce_held_uid" not in ch[0])
L.wf_note(ch, {"sent": False, "reason": "cooldown", "retry_at": 2000, "left": 0}, 1100)
check("the page is told when", ch[0]["challenge"]["workforce"] == {
    "sent": False, "reason": "cooldown", "retry_at": 2000, "now": 1100, "left": 0}
      and ch[0]["challenge"]["email"] == "p***@e***")
L.wf_restore(ch)
check("the next request's reply carries no stale note (review, round 3)", "workforce" not in ch[0]["challenge"]
      and ch[0]["challenge"]["email"] == "p***@e***")
L.wf_hold(None)
L.wf_restore("not a list")
check("nothing to hold is fine", True)

# Wrong codes and resends keep separate counts (issues 462 and 468): a request that only asks for a code is never a code
# try, one that types a code never asks for an email, and neither count reads the other's records.
TRIES = {}
for name in ("password-pause.py", "code-tries.py"):
    exec(compile(open(os.path.join(TEMPLATES, name), encoding="utf-8").read(), name, "exec"), TRIES)
check("asking for a code is never a wrong code", TRIES["wf_code_request"]("POST", {"selected_challenge": E7}, ["email"])
      is False and would("POST", {"selected_challenge": E7}) is True)
check("a typed code never uses up an email", TRIES["wf_code_request"]("POST", {"code": "123456"}, ["email"]) is True
      and would("POST", {"code": "123456"}) is False)
check("the two counts keep different records, under different locks",
      not {L.WF_SENT, L.WF_REFUSED} & {v for k, v in TRIES.items() if k[:3] == "WF_" and isinstance(v, str)}
      and not {L.WF_LOCK, L.WF_LOCK_MAILBOX} & {v for k, v in TRIES.items() if k[:7] == "WF_LOCK"})

src = open(LIMIT_PY, encoding="utf-8").read()
check("the decision file is safe to include in a Jinja template",
      not any(s in src for s in ("{{", "{%", "{#", "}}", "%}", "#}")))

# ---------------------------------------------------------------- 2. the blueprint's policies, as authentik runs them
text = open(BLUEPRINT, encoding="utf-8").read()
INCLUDE = re.compile(r"^\{% filter indent\(8, true\) %\}\n\{% include '([\w.-]+)' %\}\n\{% endfilter %\}\n", re.M)


def render_includes(t):
    def one(m):
        body = open(os.path.join(TEMPLATES, m.group(1)), encoding="utf-8").read()
        return "".join(("        " + line) if line.strip() else line for line in body.splitlines(True))
    return INCLUDE.sub(one, t)


rendered = render_includes(text)
check("the limit's include is there, once", INCLUDE.findall(text).count("sign-in-code-email-limit.py") == 1)
try:
    import jinja2  # Ansible renders the blueprint with Jinja (trim_blocks on): the include must come out the same.
    env = jinja2.Environment(loader=jinja2.FileSystemLoader(TEMPLATES), trim_blocks=True, keep_trailing_newline=True,
                             undefined=jinja2.ChainableUndefined)
    by_jinja = env.get_template("workforce-app.yaml.j2").render(app_hostname="app.ci.invalid",
                                                               auth_hostname="auth.ci.invalid",
                                                               oidc_client_id="x", oidc_client_secret="x")
    a = by_jinja.split("workforce-code-email-limit\n      expression: |\n")[1].split("\n  - model:")[0]
    b = rendered.split("workforce-code-email-limit\n      expression: |\n")[1].split("\n  - model:")[0]
    check("Jinja renders the include as the test reads it", a == b)
except ImportError:
    print("note: jinja2 not installed; the Jinja rendering check is skipped")


def expressions(t):
    """name -> expression text of every expression policy in the (rendered) blueprint."""
    out, name, lines = {}, None, t.split("\n")
    for i, line in enumerate(lines):
        m = re.match(r"^      name: ([\w-]+)$", line) or re.match(r"^    identifiers: \{ name: ([\w-]+) \}$", line)
        if m:
            name = m.group(1)
        if line.startswith("  - model:"):
            name = "expression at line %d" % (i + 1)
        if line == "      expression: |":
            block = []
            for nxt in lines[i + 1:]:
                if nxt.strip() and not nxt.startswith("        "):
                    break
                block.append(nxt)
            out[name] = textwrap.dedent("\n".join(block)).rstrip() + "\n"
    return out


EXPR = expressions(rendered)
OURS = ("workforce-code-email-limit", "workforce-email-code-ready", "workforce-no-code-checked", "workforce-code-checked")
for want in OURS:
    check("found the policy " + want, want in EXPR)
ARGS = "request, ak_is_group_member, ak_message, ak_logger"


def wrap(expression):
    # What authentik's evaluator does: the expression is the body of a function, called with its context.
    return "def handler(%s):\n%s\nresult = handler(%s)" % (ARGS, textwrap.indent(expression, "    "), ARGS)


for name in OURS:      # (password-pause-test.py compiles and runs every policy there is, with an error injected)
    try:
        compile(wrap(EXPR[name]), name, "exec")
        check("compiles as authentik runs it: " + name, True)
    except SyntaxError as exc:
        check("compiles as authentik runs it: " + name, False, exc)


# Stand-ins for what the policies import.
class Clock:
    t = dt.datetime(2026, 11, 12, 9, 0, 0, tzinfo=dt.timezone.utc)


class Store:
    """The authentik event table, as far as the limit uses it, shared by every request and 'restart'."""
    def __init__(self):
        self.rows = []
        self.slow = 0.0          # widens a race: time spent between reading the record and writing to it


STORE = Store()
LOCKS = {}
LOCKS_GUARD = threading.Lock()


class Query:
    def __init__(self, rows):
        self.rows = rows

    def using(self, alias):
        return self

    def filter(self, **kw):
        rows = self.rows
        for key, value in kw.items():
            if key == "action":
                rows = [r for r in rows if r["action"] == value]
            elif key == "created__gte":
                rows = [r for r in rows if r["created"] >= value]
            elif key == "context__workforce_user":
                rows = [r for r in rows if r["context"].get("workforce_user") == value]
            elif key == "context__workforce_mailbox":
                rows = [r for r in rows if r["context"].get("workforce_mailbox") == value]
            else:
                raise AssertionError("unexpected filter " + key)
        return Query(rows)

    def values_list(self, field, flat=False):
        time.sleep(STORE.slow)
        return [r[field] for r in self.rows]

    def exists(self):
        return bool(self.rows)


RETENTION = {"seconds": 365 * 86400}     # authentik's event retention (an administrator can shorten it)


class Event:
    objects = None

    def __init__(self, action, context):
        self.action, self.context = action, context
        self.expires = Clock.t + dt.timedelta(seconds=RETENTION["seconds"])

    @staticmethod
    def new(action, app=None, **kw):
        return Event("custom_" + action, dict(kw))

    def from_http(self, http, user=None):
        STORE.rows.append({"action": self.action, "context": self.context, "created": Clock.t,
                           "expires": self.expires, "user": getattr(user, "pk", None), "ip": http.ip})
        return self


class _Manager:
    """authentik's ExpiringManager: hides events past their expiry unless asked for them."""
    def including_expired(self):
        return Query(STORE.rows)

    def filter(self, **kw):
        return Query([r for r in STORE.rows if r["expires"] >= Clock.t]).filter(**kw)


class _Objects:
    def db_manager(self, alias):
        assert alias == "default"
        return _Manager()


Event.objects = _Objects()


class Tx:
    """transaction.atomic: the advisory locks taken inside are held until it ends, as PostgreSQL's xact locks are;
    SET LOCAL lasts until then too."""
    local = threading.local()

    def __init__(self, using=None):
        pass

    def __enter__(self):
        Tx.local.held = []
        Tx.local.settings = {}
        return self

    def __exit__(self, *exc):
        for lock in getattr(Tx.local, "held", []):
            lock.release()
        Tx.local.held = []
        Tx.local.settings = {}
        return False


class OperationalError(Exception):
    pass


LOCK_TIMEOUT_SCALE = 0.04          # the test waits 0.04 s for each second of lock_timeout


class Cursor:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def execute(self, sql, params=None):
        m = re.match(r"^SET LOCAL (lock_timeout|statement_timeout) = '(\d+)s'$", sql)
        if m:
            Tx.local.settings[m.group(1)] = int(m.group(2))
            return
        assert sql == "SELECT pg_advisory_xact_lock(%s, %s)", sql
        assert "lock_timeout" in Tx.local.settings and "statement_timeout" in Tx.local.settings, "no timeouts set"
        with LOCKS_GUARD:
            lock = LOCKS.setdefault(tuple(params), threading.Lock())
        if not lock.acquire(timeout=Tx.local.settings["lock_timeout"] * LOCK_TIMEOUT_SCALE):
            raise OperationalError("canceling statement due to lock timeout")
        Tx.local.held.append(lock)


MAILBOXES = {}     # account pk -> the address its email device sends to


class Devices:
    """EmailDevice.objects, as far as the limit uses it: the address of this person's device."""
    def using(self, alias):
        assert alias == "default"
        return self

    def filter(self, pk=None, user=None):
        found = [MAILBOXES[user.pk]] if user is not None and user.pk in MAILBOXES and pk == 7 else []
        return types.SimpleNamespace(values_list=lambda *a, **k: types.SimpleNamespace(
            first=lambda: found[0] if found else None))


class DeviceChallenge:
    """authentik's serializer for a chosen method (the stand-in follows its REST framework rules: drf_device_challenge)."""
    def __init__(self, data):
        self._out = drf_device_challenge(data)

    def is_valid(self):
        return self._out is not None

    @property
    def validated_data(self):
        assert self._out is not None
        return self._out


def stub_modules():
    mods = {
        "django": types.ModuleType("django"),
        "django.db": types.ModuleType("django.db"),
        "django.utils": types.ModuleType("django.utils"),
        "django.utils.timezone": types.ModuleType("django.utils.timezone"),
        "authentik": types.ModuleType("authentik"),
        "authentik.events": types.ModuleType("authentik.events"),
        "authentik.events.models": types.ModuleType("authentik.events.models"),
    }
    mods["django.db"].transaction = types.SimpleNamespace(atomic=Tx)
    mods["django.db"].connections = {"default": types.SimpleNamespace(cursor=Cursor)}
    mods["django.utils.timezone"].now = lambda: Clock.t
    mods["django.utils"].timezone = mods["django.utils.timezone"]
    mods["authentik.events.models"].Event = Event
    for name in ("authentik.stages", "authentik.stages.authenticator_email", "authentik.stages.authenticator_email.models",
                 "authentik.stages.authenticator_validate", "authentik.stages.authenticator_validate.challenge"):
        mods[name] = types.ModuleType(name)
    mods["authentik.stages.authenticator_email.models"].EmailDevice = types.SimpleNamespace(objects=Devices())
    mods["authentik.stages.authenticator_validate.challenge"].DeviceChallenge = DeviceChallenge
    sys.modules.update(mods)


stub_modules()
LIMIT = compile(wrap(EXPR["workforce-code-email-limit"]), "workforce-code-email-limit", "exec")


class ParseError(Exception):
    """REST framework's: the body isn't JSON its parser (msgspec) accepts (NaN, Infinity, 1e999, a charset that
    doesn't decode it, ...)."""


class UnsupportedMediaType(Exception):
    """REST framework's: not JSON (a form, multipart): authentik has no parser for it."""


class Http:
    """authentik's request object (REST framework's; the flow executor keeps one per request, so the code step reads
    the same parsed data). The raw body and the headers raise if the limit reads them: in a signed-in session the CSRF
    check has already parsed the body (Django then refuses .body), and reading the bytes again, with another charset
    or another JSON parser, could see something other than the step does."""
    def __init__(self, data, fail=None, ip="192.0.2.10", method="POST"):
        self._data, self._fail, self.ip, self.method = data, fail, ip, method

    @property
    def data(self):
        if self._fail is not None:
            raise self._fail
        return self._data

    @property
    def body(self):
        raise AssertionError("the limit read the raw body (RawPostDataException in a signed-in session)")

    @property
    def META(self):
        raise AssertionError("the limit read the request's headers")


class Plan:
    """A sign-in (a flow plan): its own list of code methods, as authentik keeps it in the plan's context."""
    def __init__(self, uid="7"):
        self.context = {L.WF_CHALLENGES: [{"device_class": "email", "device_uid": uid, "challenge": {"email": "x"}}]}

    def email(self):
        return self.context[L.WF_CHALLENGES][0]


ASK = {"component": "ak-stage-authenticator-validate",
       "selected_challenge": {"device_class": "email", "device_uid": "7", "challenge": {"email": "x"}, "last_used": None}}


ANSWERS = []      # what the policy answered each time: always yes, so the code step is never skipped


class Log:
    """authentik's ak_logger: the guard's one line, with the kind of error and never its text."""
    lines = []

    @staticmethod
    def warning(event, **kw):
        Log.lines.append((event, kw))


def ask(user, plan, data=ASK, fail=None, ip="192.0.2.10", method="POST"):
    """One request to the code step: runs the limit as authentik would, then reports whether authentik's step would
    email a code (it does only when the chosen class and device id match an entry of the plan's list), the note for the
    page, and the kind of error the policy's guard logged (None: no error)."""
    request = types.SimpleNamespace(user=user, http_request=Http(data, fail=fail, ip=ip, method=method),
                                    context={"flow_plan": plan})
    Log.lines = []
    scope = {"request": request, "ak_is_group_member": None, "ak_message": None, "ak_logger": Log}
    exec(LIMIT, {}, scope)
    ANSWERS.append(scope["result"])
    # authentik's step: only a POST reaches it (any other method is answered before it, or by the challenge page);
    # it sends when the chosen method validates and matches an entry of the plan's list.
    chosen = drf_device_challenge(data.get("selected_challenge")) if (
        method == "POST" and fail is None and isinstance(data, dict)) else None
    would_send = (chosen is not None and chosen["device_class"] == "email"
                  and plan.email()["device_uid"] == chosen["device_uid"])
    return would_send, plan.email()["challenge"].get("workforce"), Log.lines[0][1].get("error") if Log.lines else None


def at(minutes, seconds=0):
    Clock.t = dt.datetime(2026, 11, 12, 9, 0, 0, tzinfo=dt.timezone.utc) + dt.timedelta(minutes=minutes, seconds=seconds)


def acct(pk, address, mailbox=None):
    """A test account; its email device sends to `mailbox` (its own address unless given)."""
    MAILBOXES[pk] = mailbox or address
    return types.SimpleNamespace(pk=pk, username=address, email=address)


def sends_of(pk):
    return [r for r in STORE.rows if r["action"] == "custom_" + L.WF_SENT and r["context"].get("workforce_user") == pk]


alice = acct(11, "alice@example.invalid")
bob = acct(12, "bob@example.invalid")

at(0)
sent, note, err = ask(alice, Plan())
check("glue: the first code goes", sent and note["sent"] and err is None, (sent, note, err))
check("glue: and is recorded for the person", [r["context"].get("workforce_user") for r in STORE.rows] == [11])
at(0, 30)
plan = Plan()
sent, note, err = ask(alice, plan)
check("glue: a reload 30 seconds later sends nothing", not sent and note["reason"] == "wait" and not note["sent"])
check("glue: and says when", note["retry_at"] - note["now"] == 30, note)
sent, note, err = ask(alice, plan, data={"code": "123456"})
check("glue: a code typed in is untouched by a held-back email (the step checks it)",
      plan.email()["device_class"] == "email" and plan.email()["device_uid"] == "7")
at(0, 45)
sent, note, err = ask(alice, Plan())
check("glue: a new sign-in doesn't start the count again", not sent and note["reason"] == "wait")
sent, note, err = ask(bob, Plan(), ip="192.0.2.10")
check("glue: someone else on the same connection is not held back", sent and note["sent"])
for minute in range(1, 6):
    at(minute)
    sent, note, err = ask(alice, Plan())
    check("glue: new code %d of 5, a minute apart, goes" % minute, sent and note["sent"], note)
check("glue: the fifth new code starts the cooldown", note["reason"] == "cooldown" and note["left"] == 0)
at(6)
sent, note, err = ask(alice, Plan())
check("glue: a sixth new code in 15 minutes is refused", not sent and note["reason"] == "cooldown")
check("glue: with when it can be asked for: 15 minutes after the fifth",
      note["retry_at"] - note["now"] == 14 * 60, note)
refused = [r for r in STORE.rows if r["action"] == "custom_" + L.WF_REFUSED]
check("glue: the refusal is recorded", len(refused) >= 1)
n_refused = len(refused)
at(6, 10)
ask(alice, Plan())
check("glue: but not every refusal (one a minute)",
      len([r for r in STORE.rows if r["action"] == "custom_" + L.WF_REFUSED]) == n_refused)
# A restart of authentik: nothing is kept in a worker; the record is the database's.
LIMIT = compile(wrap(EXPR["workforce-code-email-limit"]), "workforce-code-email-limit", "exec")
at(19, 59)
sent, note, err = ask(alice, Plan())
check("glue: after a restart, still refused", not sent and note["reason"] == "cooldown")
at(20)
sent, note, err = ask(alice, Plan())
check("glue: 15 minutes after the fifth new code, codes go again", sent and note["sent"])
at(25)
before = len(STORE.rows)
ask(alice, Plan(), data={"selected_challenge": dict(ASK["selected_challenge"], device_class="totp", device_uid="3")})
check("glue: choosing the app counts nothing", len(STORE.rows) == before)
ask(alice, Plan(), data={"selected_challenge": dict(ASK["selected_challenge"], device_uid="999")})
check("glue: a device id that isn't this sign-in's counts nothing (authentik sends nothing)", len(STORE.rows) == before)
at(30)
before = len(sends_of(11))
sent, note, err = ask(alice, Plan(), data=dict(ASK, code="1"))
check("glue: a choice that carries a code sends, so it counts", sent and len(sends_of(11)) == before + 1)
anon = types.SimpleNamespace(pk=None, username="", email="")
at(40)
before = len(STORE.rows)
sent, note, err = ask(anon, Plan())
check("glue: no account, nothing recorded (authentik has no device to send to)", len(STORE.rows) == before)

# Signed-in sessions (review, round 2): an ADR-0031 fresh sign-in, a returning person whose Workforce session ended
# while authentik's lasts, and My Hub's authenticator-app page. There the CSRF check has parsed the body already, so
# Django refuses the raw body: the limit reads the parsed data like the step (the stand-in raises on .body).
carol = acct(13, "carol@example.invalid")
at(50)
fresh = Plan()
sent, note, err = ask(carol, fresh)
check("signed in: a fresh sign-in's code goes", sent and note["sent"] and err is None, err)
for code in ("111111", "222222"):
    ask(carol, fresh, data={"code": code})
check("signed in: typed codes are not counted as emails", len(sends_of(13)) == 1)
at(51)
app_page = Plan()          # the authenticator-app page's email code: the same person, the same limit
sent, note, err = ask(carol, app_page)
check("signed in: the app page's code goes a minute later", sent and note["sent"] and err is None, err)
at(51, 20)
sent, note, err = ask(carol, Plan())
check("signed in: and counts towards the sign-in's limit", not sent and note["reason"] == "wait")

# Requests authentik reads differently from Python's json (review, round 2): whatever the bytes and headers, the limit
# decides on authentik's own parse, so they can't hide a choice from it. The stand-in raises if headers or body are read.
dave = acct(14, "dave@example.invalid")
at(60)
ask(dave, Plan())
for label in ("application/json; charset=utf-7; x=\"a;charset=utf-8\"", "application/json; charset*=utf-8''utf-7",
              "application/json; charset=utf-16", "application/json; charset=utf-8; charset=utf-7"):
    sent, note, err = ask(dave, Plan())        # authentik parsed it as choosing the email method
    check("charset trick (%s): still the limit's" % label, not sent and note["reason"] == "wait" and err is None, err)
check("charset tricks: one email in all", len(sends_of(14)) == 1)
for label in ("NaN", "Infinity", "1e999", "a lone surrogate", "utf-16 on an ASCII body"):
    plan = Plan()
    before = len(STORE.rows)
    sent, note, err = ask(dave, plan, fail=ParseError(label))
    check("unparseable (%s): authentik sends nothing, nothing counted" % label,
          not sent and len(STORE.rows) == before and err is None)
for label in ("a form", "multipart"):
    sent, note, err = ask(dave, Plan(), fail=UnsupportedMediaType(label))
    check("not JSON (%s): authentik sends nothing, nothing counted" % label, not sent and err is None)

# Wrong codes between asks change nothing about the codes' allowance (issue 468): the same person, six codes, with two
# wrong codes typed after each.
gail = acct(20, "gail@example.invalid")
lefts = []
for minute in range(200, 206):
    at(minute)
    page = Plan()
    sent, note, err = ask(gail, page)
    lefts.append((sent, note["left"]))
    for code in ("000000", "000001"):
        ask(gail, page, data={"code": code})
check("wrong codes between asks use up no email", lefts == [(True, 5), (True, 4), (True, 3), (True, 2), (True, 1), (True, 0)], lefts)
check("and leave no record of their own in this count", len(sends_of(20)) == 6
      and len([r for r in STORE.rows if r["context"].get("workforce_user") == 20]) == 6)

# The record outlives a short event retention (an administrator can change it).
erin = acct(15, "erin@example.invalid")
RETENTION["seconds"] = 60
for minute in range(70, 76):
    at(minute)
    ask(erin, Plan())
check("retention: six codes went", len(sends_of(15)) == 6)
check("retention: each kept at least as long as the limit looks back",
      all(r["expires"] >= r["created"] + dt.timedelta(seconds=L.WF_LOOKBACK) for r in sends_of(15)))
for r in sends_of(15):
    r["expires"] = r["created"]          # as if expired by retention anyway
at(80)
sent, note, err = ask(erin, Plan())
check("retention: expired records still count (authentik's manager would hide them)", not sent
      and note["reason"] == "cooldown")
RETENTION["seconds"] = 365 * 86400

# Other methods (review, round 3): authentik runs the step's policies for every method, and REST framework parses a
# JSON body whatever the method, but only a POST reaches the step's answer handling. Nothing else counts (no "sent"
# record without an email). Neither authentik nor Django honours a method-override header: the method is the request's
# own.
fay = acct(16, "fay@example.invalid")
at(130)
for method in ("PUT", "PATCH", "DELETE", "OPTIONS", "GET", "HEAD"):
    before = len(STORE.rows)
    sent, note, err = ask(fay, Plan(), method=method)
    check("%s with a body choosing email: nothing sent, counted or recorded" % method,
          not sent and note is None and len(STORE.rows) == before and err is None, (sent, note, err))
sent, note, err = ask(fay, Plan())
check("and the person's allowance is untouched: the first POST goes", sent and note["sent"] and note["left"] == 5, note)

# A choice authentik's own serializer refuses sends nothing, so it uses up nothing.
before = len(sends_of(16))
at(132)
for label, bad in (("no last_used", {k: v for k, v in ASK["selected_challenge"].items() if k != "last_used"}),
                   ("no challenge", {k: v for k, v in ASK["selected_challenge"].items() if k != "challenge"})):
    sent, note, err = ask(fay, Plan(), data={"selected_challenge": bad})
    check("serializer refuses it (%s): nothing counted" % label, not sent and len(sends_of(16)) == before)

# The note is only on the reply to the request it decided (review, round 3).
at(132, 10)
plan = Plan()
ask(fay, plan)                                      # refused: a code went 10 seconds ago
sent, note, err = ask(fay, plan, data={"code": "000000"})
check("a wrong code's reply carries no stale note", note is None)

# One mailbox, two accounts (review, round 3): the limit is per mailbox as well as per account.
gus = acct(17, "gus@example.invalid", mailbox="shared@example.invalid")
hal = acct(18, "hal@example.invalid", mailbox=" Shared@Example.invalid ")
at(140)
sent, note, err = ask(gus, Plan())
check("shared mailbox: the first account's code goes", sent and note["sent"])
sent, note, err = ask(hal, Plan())
check("shared mailbox: the second account can't send to it within the minute", not sent and note["reason"] == "wait")
for minute in range(1, 6):
    at(140 + minute)
    ask(gus if minute % 2 else hal, Plan())
at(146)
sent, note, err = ask(hal, Plan())
check("shared mailbox: 6 codes in all to the mailbox, then its cooldown", not sent and note["reason"] == "cooldown",
      note)
check("shared mailbox: the records name the mailbox by a digest, not the address",
      all("shared" not in json.dumps(r["context"]) for r in STORE.rows))

# A failure anywhere, even importing what the policy needs, holds the email back (review, round 3).
at(170)
for module in ("django.db", "authentik.events.models", "authentik.stages.authenticator_validate.challenge"):
    saved = sys.modules[module]
    sys.modules[module] = None
    plan = Plan()
    before = len(STORE.rows)
    sent, note, err = ask(fay, plan)
    sys.modules[module] = saved
    check("an import failing (%s) holds the email back" % module, not sent and note["reason"] == "error"
          and err == "ModuleNotFoundError" and len(STORE.rows) == before, (sent, note, err))
check("its log line names the kind of error and the policy only", Log.lines == [(
    "workforce: an error in a sign-in policy, so it refuses",
    {"policy": "workforce-code-email-limit", "error": "ModuleNotFoundError"})], Log.lines)

# The method has gone since the page opened (a reset, a new address): nothing to send, so nothing counted.
at(175)
box = MAILBOXES.pop(16)
before = len(STORE.rows)
sent, note, err = ask(fay, Plan())
check("no such method any more: held back, not counted", not sent and note is None and err is None and len(STORE.rows) == before)
MAILBOXES[16] = box

# Two requests at once, from one person: decided one after the other, so only one goes.
STORE.slow = 0.05
at(100)
results = []
barrier = threading.Barrier(2)


def racer():
    plan = Plan()
    barrier.wait()
    results.append(ask(alice, plan)[0])


threads = [threading.Thread(target=racer) for _ in range(2)]
for th in threads:
    th.start()
for th in threads:
    th.join()
check("glue: two requests at once: exactly one code goes", sorted(results) == [False, True], results)
STORE.slow = 0.0

# A lock held too long (lock_timeout): fail closed; the code step still runs.
at(110)
with LOCKS_GUARD:
    held = LOCKS.setdefault((L.WF_LOCK, 11), threading.Lock())
held.acquire()
plan = Plan()
before = len(STORE.rows)
sent, note, err = ask(alice, plan)
held.release()
check("lock timeout: the email is held back", not sent and note["reason"] == "error" and err == "OperationalError", err)
check("lock timeout: nothing recorded", len(STORE.rows) == before)

# Anything going wrong holds the email back, even once it was allowed (the record couldn't be written), and the code step
# still runs (the policy answers yes).
at(120)
real_new = Event.new
Event.new = staticmethod(lambda *a, **k: (_ for _ in ()).throw(RuntimeError("database gone")))
plan = Plan()
sent, note, err = ask(alice, plan)
check("glue: an error holds the email back", not sent and note["reason"] == "error" and err == "RuntimeError", (sent, note, err))
Event.new = staticmethod(real_new)
ask(alice, plan, data={"code": "1"})
check("glue: and the next request starts from the real method", plan.email()["device_uid"] == "7")
check("the policy always answers yes: it can never skip the code step", ANSWERS and set(ANSWERS) == {True})

# ---------------------------------------------------------------- 3. was a code checked; the email method
class Manager:
    """A Django manager, as far as these policies use one. `rows` is the table, shared by every query on it."""
    def __init__(self, rows, keep=lambda r: True):
        self.rows, self.keep, self.locked = rows, keep, []

    def using(self, alias):
        assert alias == "default", alias
        return self

    def _more(self, test):
        m = Manager(self.rows, lambda r, old=self.keep: old(r) and test(r))
        m.locked = self.locked
        return m

    @staticmethod
    def _same(row, kw):
        return all((getattr(row, k).pk == v.pk if k == "user" else getattr(row, k) == v) for k, v in kw.items())

    def filter(self, **kw):
        return self._more(lambda r: self._same(r, kw))

    def exclude(self, **kw):
        return self._more(lambda r: not self._same(r, kw))

    def select_for_update(self, no_key=False):
        assert no_key and hasattr(Tx.local, "held") and "lock_timeout" in Tx.local.settings, "locked outside a transaction with a timeout"
        self.locked.append(True)
        return self

    def __iter__(self):
        return iter([r for r in self.rows if self.keep(r)])

    def exists(self):
        return any(self)

    def first(self):
        return next(iter(self), None)

    def get(self, **kw):
        (row,) = self.filter(**kw)
        return row

    def delete(self):
        self.rows[:] = [r for r in self.rows if not self.keep(r)]

    def update_or_create(self, defaults=None, **kw):
        row = self.filter(**kw).first()
        if row is None:
            row = types.SimpleNamespace(**kw)
            self.rows.append(row)
        row.__dict__.update(defaults or {})
        return row, True


TOTP, EMAIL, ACCOUNTS = Manager([]), Manager([]), Manager([])
STAGES = Manager([types.SimpleNamespace(name="workforce-email-code")])
for name, attrs in {
    "authentik.core": {}, "authentik.core.models": {"User": types.SimpleNamespace(objects=ACCOUNTS)},
    "authentik.stages": {},
    "authentik.stages.authenticator_totp": {},
    "authentik.stages.authenticator_totp.models": {"TOTPDevice": types.SimpleNamespace(objects=TOTP)},
    "authentik.stages.authenticator_email": {},
    "authentik.stages.authenticator_email.models": {
        "EmailDevice": types.SimpleNamespace(objects=EMAIL),
        "AuthenticatorEmailStage": types.SimpleNamespace(objects=STAGES)},
}.items():
    m = types.ModuleType(name)
    m.__dict__.update(attrs)
    sys.modules[name] = m


def run(policy, user, plan=None, groups=()):
    request = types.SimpleNamespace(user=user, context={"flow_plan": plan} if plan is not None else {})
    Log.lines = []
    scope = {"request": request, "ak_is_group_member": lambda u, name: name in groups, "ak_message": None,
             "ak_logger": Log}
    exec(compile(wrap(EXPR[policy]), policy, "exec"), {}, scope)
    return scope["result"]


def person(pk, username, email="p@example.invalid", stamp=None, kind="internal", superuser=False, active=True):
    """An account, as the database has it. (A sign-in's plan holds a copy of it from when the password was typed.)"""
    who = types.SimpleNamespace(pk=pk, username=username, email=email, type=kind, is_superuser=superuser, is_active=active,
                                attributes={"workforce": {"codes": email if stamp is None else stamp}})
    ACCOUNTS.rows[:] = [a for a in ACCOUNTS.rows if a.pk != pk] + [who]
    return who


def context(**kw):
    return types.SimpleNamespace(context=dict(kw))


staff = person(21, "staff@example.invalid")
admin = person(1, "admin", email="", stamp="")
CHECKED = {"mfa_devices": ["device"]}
# The two ask the same question in opposite words: 32's deny stage (a yes refuses) and the login step's gate (a yes signs in).
for label, who, plan, groups, checked in (
        ("no code checked in this sign-in", staff, lambda: context(), (), False),
        ("an empty record", staff, lambda: context(auth_method_args={"mfa_devices": []}), (), False),
        ("a code checked", staff, lambda: context(auth_method_args=CHECKED), (), True),
        ("no sign-in record at all", staff, lambda: None, (), False),
        ("nobody", types.SimpleNamespace(pk=None), lambda: context(), (), False),
        ("the emergency administrator without an app (ADR-0039 §5)", admin, lambda: context(), (), True),
        ("an account named admin in authentik's admin group", person(2, "admin", email=""), lambda: context(),
         ("authentik Admins",), False),
        ("a superuser named admin", person(3, "admin", superuser=True), lambda: context(), (), False)):
    check("32: %s: %s" % (label, "goes on" if checked else "refused"),
          run("workforce-no-code-checked", who, plan(), groups) is (not checked) and Log.lines == [], Log.lines)
    check("100: %s: %s" % (label, "goes on" if checked else "refused"),
          run("workforce-code-checked", who, plan(), groups) is checked and Log.lines == [], Log.lines)
TOTP.rows.append(types.SimpleNamespace(user=admin, confirmed=True))
check("but not the emergency administrator once it has an app", run("workforce-no-code-checked", admin, context()) is True
      and run("workforce-code-checked", admin, context()) is False)
check("which it then signs in with", run("workforce-no-code-checked", admin, context(auth_method_args=CHECKED)) is False
      and run("workforce-code-checked", admin, context(auth_method_args=CHECKED)) is True)
# The note of a completed sign-in (issue 494) is taken away from a sign-in the gate refuses, so none is recorded for it.
check("the note's name is the one 31 leaves and the login step reads", TRIES["WF_PLAN_SIGNED"] == "wf_signed_in"
      and EXPR["workforce-code-checked"].count('"wf_signed_in"') == 2)
kept, gone = context(auth_method_args=CHECKED, wf_signed_in={"pk": 21}), context(wf_signed_in={"pk": 21})
run("workforce-code-checked", staff, kept)
run("workforce-code-checked", staff, gone)
check("a completed sign-in's note stays only with a yes", kept.context.get("wf_signed_in") == {"pk": 21}
      and "wf_signed_in" not in gone.context)

R, MADE = "workforce-email-code-ready", "Code by email"


def methods(pk=None):
    return [(d.user.pk, d.email, d.confirmed, d.name) for d in EMAIL.rows if pk in (None, d.user.pk)]


def ready(who):
    """The policy always answers yes (never skipping the code step), and here never by way of its guard."""
    return run(R, who) is True and Log.lines == []


check("ready: makes the email method for someone with none", ready(staff)
      and methods() == [(21, "p@example.invalid", True, MADE)] and EMAIL.rows[0].stage is STAGES.rows[0], (methods(), Log.lines))
check("ready: under the account's row lock", ACCOUNTS.locked == [True])
check("ready: once", ready(staff) and len(EMAIL.rows) == 1 and ACCOUNTS.locked == [True])
app_user = person(22, "app@example.invalid")
TOTP.rows.append(types.SimpleNamespace(user=app_user, confirmed=True))
check("ready: not for someone using an authenticator app", ready(app_user) and methods(22) == [])
check("ready: not without the address Workforce checked", ready(person(23, "nostamp@example.invalid", stamp="")) and methods(23) == [])
check("ready: not when the address isn't the one Workforce stamped",
      ready(person(24, "other@example.invalid", stamp="someone-else@example.invalid")) and methods(24) == [])
check("ready: never for the emergency administrator", ready(admin) and methods(1) == [])
check("ready: not for an account switched off since", ready(person(25, "off@example.invalid", active=False)) and methods(25) == [])
check("ready: nobody is no error", ready(types.SimpleNamespace(pk=None)) and ready(None))
# A method authentik's own set-up made stays as it is, whatever its address.
eve = person(26, "eve@example.invalid", email="eve@example.invalid")
EMAIL.rows.append(types.SimpleNamespace(user=eve, email="EVE@example.invalid", confirmed=True, name="Email Device"))
check("ready: an existing method is left alone", ready(eve) and methods(26) == [(26, "EVE@example.invalid", True, "Email Device")])
# The address changed while the code page was open (issue 347's review for 0.2.134): HR's change removes the method and
# stamps the new address. The sign-in's plan still holds the account as it was.
asis = person(27, "fern@example.invalid", email="old@example.invalid")
check("ready: first, at the address then", ready(asis) and methods(27) == [(27, "old@example.invalid", True, MADE)])
EMAIL.rows[:] = [d for d in EMAIL.rows if d.user.pk != 27]
person(27, "fern@example.invalid", email="new@example.invalid")
check("ready: made again at the address the database has now, not the one the sign-in remembers",
      ready(asis) and methods(27) == [(27, "new@example.invalid", True, MADE)], methods(27))
EMAIL.rows[:] = [d for d in EMAIL.rows if d.user.pk != 27] + [
    types.SimpleNamespace(user=asis, email="old@example.invalid", confirmed=True, name=MADE)]
check("ready: one it made between the two halves of that change is replaced, so no code keeps going to the old address",
      ready(asis) and methods(27) == [(27, "new@example.invalid", True, MADE)], methods(27))
# One left half made (never confirmed) can't lock anyone out: it is taken over.
half = person(28, "half@example.invalid", email="half@example.invalid")
EMAIL.rows.append(types.SimpleNamespace(user=half, email="half@example.invalid", confirmed=False, name="Email Device"))
check("ready: an unconfirmed one at the address is taken over", ready(half)
      and methods(28) == [(28, "half@example.invalid", True, MADE)], methods(28))
STAGES.rows[0].name = "gone"
lost = person(29, "lost@example.invalid")
check("ready: an error still answers yes (the code step then has no method, and refuses)", run(R, lost) is True
      and len(Log.lines) == 1 and methods(29) == [], Log.lines)
STAGES.rows[0].name = "workforce-email-code"

# The claim Workforce counts as "a code was typed" (workforce_email_code_set_up) never comes from a method made
# beforehand: only authentik's own set-up step, which no sign-in uses any more, made one by having its code typed.
claim = rendered.split("      name: Workforce invite claim\n      scope_name: workforce\n")[1].split("\n  - ")[0]
check("the claim leaves out the methods made beforehand", '.exclude(\n            name="%s").order_by("-created").first()' % MADE in claim
      and 'made_here = "%s"' % MADE in EXPR[R], claim)

# ---------------------------------------------------------------- 4. plans from before this blueprint (review, round 4)
# sign-in-hardening.py, run by the converge after the blueprint is applied, removes from their sessions the flow plans
# this blueprint wouldn't build. Run here against stand-ins for its imports.
HARDENING = os.path.join(REPO, "ansible", "roles", "authentik", "files", "sign-in-hardening.py")


class StageMarker:
    pass


class ReevaluateMarker(StageMarker):
    pass


def binding(name):
    return types.SimpleNamespace(stage=types.SimpleNamespace(name=name))


def plan_of(*steps):
    """steps: (stage name, re-checked?)"""
    return types.SimpleNamespace(bindings=[binding(n) for n, _ in steps],
                                 markers=[ReevaluateMarker() if r else StageMarker() for _, r in steps])


SIGN_IN_NOW = [("default-authentication-mfa-validation", True), ("workforce-too-many-tries-after-code", True),
               ("workforce-no-code-checked", True), ("default-authentication-login", False)]
SESSIONS = {
    "current-sign-in": {"authentik/flows/plan": plan_of(*SIGN_IN_NOW)},
    "current-app-page": {"authentik/flows/plan": plan_of(("workforce-confirm-by-email", True),
                                                         ("workforce-no-code-checked", True),
                                                         ("workforce-authenticator-app", False))},
    "past-the-code": {"authentik/flows/plan": plan_of(("default-authentication-login", False))},
    "no-plan": {"other": 1},
    "old-email-set-up": {"authentik/flows/plan": plan_of(("workforce-email-code", False), *SIGN_IN_NOW)},
    "old-app-page": {"authentik/flows/plan": plan_of(("workforce-confirm-by-email", False),
                                                     ("workforce-authenticator-app", False))},
    "not-re-checked": {"authentik/flows/plan": plan_of(("workforce-confirm-by-email", False),
                                                       ("workforce-no-code-checked", True))},
    "old-sign-in-no-guard": {"authentik/flows/plan": plan_of(("default-authentication-mfa-validation", True),
                                                             ("default-authentication-login", False))},
    "unreadable": "not a session",
}
WRITES = {}


class Sessions:
    def filter(self, **kw):
        if "session_key" in kw:
            return types.SimpleNamespace(update=lambda session_data: WRITES.__setitem__(kw["session_key"], session_data))
        assert "expires__gt" in kw
        return types.SimpleNamespace(values_list=lambda *a: types.SimpleNamespace(
            iterator=lambda: iter(list(SESSIONS.items()))))


class Codec:
    def decode(self, raw):
        if not isinstance(raw, dict):
            raise ValueError("unreadable")
        return dict(raw)

    def encode(self, data):
        return data


for name, attrs in {
    "authentik.core": {}, "authentik.core.apps": {"Setup": types.SimpleNamespace(get=lambda: True)},
    "authentik.core.models": {"User": types.SimpleNamespace(objects=types.SimpleNamespace(
        filter=lambda **kw: types.SimpleNamespace(first=lambda: None))), "Session": types.SimpleNamespace(objects=Sessions())},
    "authentik.core.sessions": {"SessionStore": Codec},
    "authentik.tenants": {}, "authentik.tenants.utils": {
        "get_current_tenant": lambda: types.SimpleNamespace(reputation_lower_limit=-100)},
    "authentik.flows": {}, "authentik.flows.markers": {"ReevaluateMarker": ReevaluateMarker},
    "authentik.flows.views": {}, "authentik.flows.views.executor": {"SESSION_KEY_PLAN": "authentik/flows/plan"},
}.items():
    m = types.ModuleType(name)
    m.__dict__.update(attrs)
    sys.modules[name] = m
import io  # noqa: E402
out = io.StringIO()
with contextlib.redirect_stdout(out):
    exec(compile(open(HARDENING, encoding="utf-8").read(), HARDENING, "exec"), {"__name__": "hardening"})
check("plans: the current sign-in and app page are kept", "current-sign-in" not in WRITES and "current-app-page" not in WRITES)
check("plans: one past the code step is kept, and a session without a plan", "past-the-code" not in WRITES
      and "no-plan" not in WRITES)
check("plans: one holding authentik's email set-up step is removed",
      "authentik/flows/plan" not in WRITES.get("old-email-set-up", {"authentik/flows/plan": 1}))
check("plans: an old app page (its email code not re-checked) is removed",
      "authentik/flows/plan" not in WRITES.get("old-app-page", {"authentik/flows/plan": 1}))
check("plans: an old sign-in without the guard after the code step is removed",
      "authentik/flows/plan" not in WRITES.get("old-sign-in-no-guard", {"authentik/flows/plan": 1}))
check("plans: a code step not re-checked on every request is removed, guard or not",
      "authentik/flows/plan" not in WRITES.get("not-re-checked", {"authentik/flows/plan": 1}))
check("plans: the rest of a session is kept",
      set(WRITES) == {"old-email-set-up", "old-app-page", "not-re-checked", "old-sign-in-no-guard"})
check("plans: an unreadable session is left alone, and the converge still finishes",
      "unreadable" not in WRITES and "sign-in hardening converged" in out.getvalue())
check("plans: it says how many", "4 sign-in(s) or authenticator-app page(s)" in out.getvalue(), out.getvalue())

print("code-email-limit self-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
