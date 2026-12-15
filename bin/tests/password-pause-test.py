# Self-test for the sign-in server's wrong-password pause, connection throttle, alerts and wrong-code count (Workforce
# issue 462, contract section R of 15 November 2026): the decision in ansible/roles/authentik/templates/password-pause.py
# and code-tries.py, with python3 alone, against password-pause-vectors.json (kept here only since 15 November: the
# application asks the sign-in server instead of computing a pause); and the password re-checked before the login
# (issue 474, password-unchanged.py and its two policies' authentik parts, with fakes). The authentik part (the lock,
# the records, real requests at the same moment, the status interface, a sign-in held while the password changes) runs
# on the pinned authentik in bin/tests/authentik-lock-e2e.sh.
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TEMPLATES = os.path.join(HERE, "..", "..", "ansible", "roles", "authentik", "templates")
ns = {}
for name in ("password-pause.py", "code-tries.py"):
    src = open(os.path.join(TEMPLATES, name), encoding="utf-8").read()
    exec(compile(src, name, "exec"), ns)
g = ns.get
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: expected %r, got %r" % (name, want, got))


T = g("wf_parse_time")

# ---- the shared vectors
vectors = json.load(open(os.path.join(HERE, "password-pause-vectors.json"), encoding="utf-8"))
check("vectors: schema", vectors.get("schema"), 2)
L = g("wf_limits")
for address, key in vectors["keys"]:
    check("connection key of " + address, g("wf_connection_key")(address), key)
for address, key in vectors["networkKeys"]:
    check("network key of " + address, g("wf_network_key")(address), key)
for case in vectors["cases"]:
    events = [{"at": T(e["at"]), "kind": e["kind"], "try": e.get("try"), "account": e["account"],
               "conn": g("wf_connection_key")(e["conn"])} for e in case["events"]]
    markers = dict((k, T(v)) for k, v in case["markers"].items())
    d = g("wf_decide")(events, case["account"], case["conn"], markers, T(case["now"]), L(case.get("config", {})))
    want = case["expect"]
    check("vector: " + case["name"], (d["paused"], d["throttled"], d["until"], d["rule"]),
          (want["paused"], want["throttled"], T(want["until"]) if want["until"] else None, want.get("rule")))
    if "workplace" in want:
        check("vector: " + case["name"] + ": workplace", d["workplace"], want["workplace"])

# ---- which requests are counted: exactly those the password stage checks
pr = g("wf_password_request")
check("a POST with a password", pr("POST", {"component": "ak-stage-password", "password": "x"}), True)
check("a password of spaces is checked (no trimming)", pr("POST", {"password": "  "}), True)
check("a number is checked as text", pr("POST", {"password": 12345}), True)
check("an empty password is never checked", pr("POST", {"password": ""}), False)
check("null", pr("POST", {"password": None}), False)
check("true", pr("POST", {"password": True}), False)
check("a list", pr("POST", {"password": ["x"]}), False)
check("no password", pr("POST", {"component": "ak-stage-password"}), False)
check("a page load", pr("GET", {"password": "x"}), False)
check("another method", pr("PUT", {"password": "x"}), False)
check("data that isn't a form", pr("POST", "password=x"), False)
cr = g("wf_code_request")
check("a code for this sign-in", cr("POST", {"code": "123456"}, ["email"]), True)
check("asking for an email code isn't a code try", cr("POST", {"selected_challenge": {"device_class": "email"}}, ["email"]), False)
check("an empty code", cr("POST", {"code": ""}, ["totp"]), False)
check("a code of spaces (trimmed to blank, never checked)", cr("POST", {"code": "   "}, ["totp"]), False)
check("no method that takes codes", cr("POST", {"code": "123456"}, ["webauthn"]), False)
check("a page load", cr("GET", {"code": "123456"}, ["totp"]), False)

# ---- V5, the marker: the later of a new password and the newest unlock record; never an attribute
now = T("2026-11-14T12:00:00Z")
wm = g("wf_marker")
check("no marker", wm(None, [], now), None)
check("a password change", wm("2026-11-14T10:00:00+00:00", [], now), T("2026-11-14T10:00:00Z"))
check("an unlock record after it wins", wm("2026-11-14T10:00:00Z", ["2026-11-14T11:00:00.250000Z"], now),
      T("2026-11-14T11:00:00.25Z"))
check("a password change after the unlock wins", wm("2026-11-14T11:30:00Z", ["2026-11-14T11:00:00Z"], now),
      T("2026-11-14T11:30:00Z"))
check("the newest of several unlocks", wm(None, ["2026-11-14T09:00:00Z", "2026-11-14T11:00:00Z"], now), T("2026-11-14T11:00:00Z"))
check("one far ahead is ignored", wm(None, ["2026-11-14T13:00:00Z"], now), None)
check("an unreadable one is ignored", wm(None, ["soon", True], now), None)
check("an attribute is never a marker: password_unlocked_at set to now in attributes is ignored",
      wm(None, {"workforce": {"password_unlocked_at": "2026-11-14T12:00:00Z"}}, now), None)

# ---- names nobody has: a keyed digest, never the name
nk = g("wf_name_key")
ak = g("wf_account_key")
k1 = nk("server-secret", "PAT.SMITH@EXAMPLE.ORG")
check("it is a digest", bool(re.fullmatch(r"n:[0-9a-f]{32}", k1)), True)
check("keyed by the server's secret", k1 != nk("another-secret", "PAT.SMITH@EXAMPLE.ORG"), True)
# Review finding 1: the name is folded by the database exactly as authentik's lookup folds it (UPPER, in
# wf_ak_subject), never by Python here: Python's lower() joined spellings (the Kelvin sign K, U+212A, and k) that
# authentik's lookup keeps apart, so they shared a count only for a name nobody has.
check("the key takes the folded name as it is", nk("s", "KIM") != nk("s", "\u212aIM"), True)
check("a real account found by its username: its number", ak(7, "PAT", "PAT", "s"), "u:7")
check("with no typed name kept: its number", ak(7, None, "PAT", "s"), "u:7")
check("an unknown name: its name's key", ak(None, "PAT", "PAT", "s"), nk("s", "PAT"))
check("a real account found by its email: that name's key, as for a name nobody has",
      ak(7, "PAT@EXAMPLE.ORG", "PAT", "s"), nk("s", "PAT@EXAMPLE.ORG"))
check("so its email and an unknown email count alike", ak(7, "PAT@EXAMPLE.ORG", "PAT", "s"),
      ak(None, "PAT@EXAMPLE.ORG", "PAT@EXAMPLE.ORG", "s"))

# ---- refused requests are never recorded: a pause doesn't move while it is attacked
def tries(account, conn, *minutes, base="2026-11-14T10:00:00Z"):
    return [{"at": T(base) + 60 * m, "kind": "try", "try": "%s-%s-%s" % (account, conn, m), "account": account,
             "conn": conn} for m in minutes]

ev = tries("u:7", "203.0.113.5", 0, 1, 2, 3, 4)
for minute in (5, 10, 18.9):
    d = g("wf_decide")(ev, "u:7", "203.0.113.5", {}, T("2026-11-14T10:00:00Z") + 60 * minute)
    check("attacked at minute %s: paused until 10:19 still" % minute, (d["paused"], d["until"]), (True, T("2026-11-14T10:19:00Z")))
d = g("wf_decide")(ev, "u:7", "203.0.113.5", {}, T("2026-11-14T10:19:00Z"))
check("and it ends then", d["paused"], False)

# ---- alerts: spread over accounts, over connections, a throttle starting; never a decision
sp = g("wf_spread")
base = T("2026-11-14T10:00:00Z")
ev = [{"at": base + i, "kind": "try", "try": "t%d" % i, "account": "n:%032x" % i, "conn": "198.51.100.7"} for i in range(4)]
check("four accounts from one connection: no alert", [a["wf_kind"] for a in sp(ev, "n:x", "198.51.100.7", None, base + 10)], [])
ev.append({"at": base + 5, "kind": "try", "try": "t5", "account": "u:9", "conn": "198.51.100.7"})
alerts = sp(ev, "u:9", "198.51.100.7", 9, base + 10)
check("five: connection-spread", [a["wf_kind"] for a in alerts], ["connection-spread"])
check("naming only real accounts", alerts[0]["wf_user_pks"], [9])
check("with counts", (alerts[0]["wf_accounts"], alerts[0]["wf_wrong"]), (5, 5))
v6 = [{"at": base + i, "kind": "try", "try": "v%d" % i, "account": "n:%032x" % i, "conn": "2001:db8:7:%x::/64" % i} for i in range(5)]
alerts = sp(v6, "n:%032x" % 4, "2001:db8:7:4::/64", None, base + 10)
check("five names from five /64s of one /48: connection-spread for the /48",
      [(a["wf_kind"], a["wf_conn"], a["wf_connections"]) for a in alerts], [("connection-spread", "2001:db8:7::/48", 5)])
ev = tries("u:3", "203.0.113.1", 0) + tries("u:3", "203.0.113.2", 1) + tries("u:3", "203.0.113.3", 2)
alerts = sp(ev, "u:3", "203.0.113.3", 3, base + 200)
check("one account from three connections in an hour: account-spread", [a["wf_kind"] for a in alerts], ["account-spread"])
check("about that account", (alerts[0]["wf_user_pk"], alerts[0]["wf_connections"]), (3, 3))
# A person typed under their username and their email: one account for alerts (the records' wf_user_pk).
ev = tries("u:3", "203.0.113.1", 0) + tries("n:e3", "203.0.113.2", 1)
for e in ev:
    e["pk"] = 3
ev += [dict(x, pk=3) for x in tries("n:e3", "203.0.113.3", 2)]
check("one person tried under two names from three connections: account-spread",
      [a["wf_kind"] for a in sp(ev, "n:e3", "203.0.113.3", 3, base + 200)], ["account-spread"])
check("but each name keeps its own pause", (g("wf_decide")(tries("u:3", "203.0.113.1", 0, 1, 2) + tries("n:e3", "203.0.113.1", 3, 4),
      "u:3", "203.0.113.1", {}, base + 300)["paused"]), False)
check("an unknown name never raises an account alert", sp(tries("n:aa", "203.0.113.1", 0) + tries("n:aa", "203.0.113.2", 1)
      + tries("n:aa", "203.0.113.3", 2), "n:aa", "203.0.113.3", None, base + 200, {}), [])
ev = []
for h in range(20):
    ev += tries("u:4", "203.0.113.%d" % (h % 2 + 1), 70 * h)
check("twenty wrong for one account in a day: account-spread", [a["wf_kind"] for a in sp(ev, "u:4", "203.0.113.1", 4, base + 70 * 19 * 60 + 1)],
      ["account-spread"])
before = [{"at": base + i, "kind": "try", "try": "s%d" % i, "account": "n:%032x" % i, "conn": "192.0.2.9"} for i in range(9)]
after = before + [{"at": base + 9, "kind": "try", "try": "s9", "account": "n:%032x" % 9, "conn": "192.0.2.9"}]
kinds = [a["wf_kind"] for a in sp(after, "n:%032x" % 9, "192.0.2.9", None, base + 10, before=before)]
check("the tenth stranger: throttled (and a spread)", sorted(kinds), ["connection-spread", "throttled"])
more = after + [{"at": base + 11, "kind": "try", "try": "s11", "account": "n:%032x" % 11, "conn": "192.0.2.9"}]
check("the throttle is announced once, when it starts",
      [a["wf_kind"] for a in sp(more, "n:%032x" % 11, "192.0.2.9", None, base + 12, before=after) if a["wf_kind"] == "throttled"], [])
check("alert keys", (g("wf_alert_key")({"wf_kind": "account-spread", "wf_user_pk": 4}),
                     g("wf_alert_key")({"wf_kind": "throttled", "wf_conn": "192.0.2.9"})), (("wf_user_pk", 4), ("wf_conn", "192.0.2.9")))

# ---- the throttle never depends on the name: a real account, a known one and an unknown name get the same answer
ev = [{"at": base + i, "kind": "try", "try": "w%d" % i, "account": "n:%032x" % i, "conn": "192.0.2.50"} for i in range(10)]
ev += [{"at": base - 86400, "kind": "right", "try": "r1", "account": "u:1", "conn": "192.0.2.50"},
       {"at": base - 86400, "kind": "try", "try": "r1", "account": "u:1", "conn": "192.0.2.50"}]
answers = set()
for who, marker in (("u:1", None), ("u:2", base - 60), ("n:" + "e" * 32, None)):
    d = g("wf_decide")(ev, who, "192.0.2.50", {who: marker} if marker else {}, base + 20)
    answers.add((d["paused"], d["throttled"], d["until"]))
check("throttled: the same answer for a known account, one just unlocked and an unknown name", answers,
      set([(False, True, base + 9 + 900)]))
# The owner's Q3 (15 November 2026): completed sign-ins never make a workplace, however many people's; they make a
# source proven only (spared its /48's tightening), and proven never raises a cap.
for n in (1, 3, 10):
    ev2 = ev + [{"at": base - 86400, "kind": "signed", "account": "u:%d" % k, "conn": "192.0.2.50"} for k in range(1, n + 1)]
    d = g("wf_decide")(ev2, "n:" + "e" * 32, "192.0.2.50", {}, base + 20)
    check("%d accounts with a completed sign-in there: proven, no workplace, held at 10 (Q3)" % n,
          (g("wf_proven")(ev2, "192.0.2.50", L({}), base + 20), d["workplace"], d["throttled"], d["rule"]), (True, False, True, "source"))
cfg0 = L({})
check("the learned rule is gone (Q3): no WF_WORKPLACE_ACCOUNTS", "WF_WORKPLACE_ACCOUNTS" in ns, False)
check("a workplace is decided from the operator's list alone, no records read", g("wf_workplace").__code__.co_varnames[:3],
      ("key", "network", "cfg"))

# ---- the settings (contract R.3, R.4): read from the sign-in server's environment, checked again there
import ipaddress
check("defaults", (cfg0["source"], cfg0["network"], cfg0["confirmed"], cfg0["confirmed_networks"], cfg0["warnings"]),
      (50, 300, [], [], []))
c = L({"SIGN_IN_WORKPLACE_SOURCE_LIMIT": "100", "SIGN_IN_WORKPLACE_NETWORK_LIMIT": "1000"})
check("the highest allowed", (c["source"], c["network"], c["warnings"]), (100, 1000, []))
c = L({"SIGN_IN_WORKPLACE_SOURCE_LIMIT": "19", "SIGN_IN_WORKPLACE_NETWORK_LIMIT": "1001"})
check("out of range: the defaults, named", (c["source"], c["network"], c["warnings"]),
      (50, 300, ["SIGN_IN_WORKPLACE_NETWORK_LIMIT", "SIGN_IN_WORKPLACE_SOURCE_LIMIT"]))
c = L({"SIGN_IN_WORKPLACE_SOURCE_LIMIT": "100", "SIGN_IN_WORKPLACE_NETWORK_LIMIT": "100"})
check("a source limit not below the network's: both defaults (one source could tighten a /48 alone)",
      (c["source"], c["network"], len(c["warnings"])), (50, 300, 2))
c = L({"SIGN_IN_WORKPLACE_SOURCE_LIMIT": " 60 ", "SIGN_IN_WORKPLACE_NETWORK_LIMIT": "-5"})
check("spaces are trimmed; a negative isn't a number", (c["source"], c["network"]), (60, 300))
c = L({"CLIENT_ADDRESSES_CONFIRMED": "203.0.113.7, 2001:db8:1:2::/64 198.51.100.0/24,[2001:db8:9::5],::ffff:192.0.2.9,nonsense,0.0.0.0/0,::/0,10.0.0.0/7"})
check("confirmed addresses, keys and ranges as sources; nonsense named; the whole internet raises no limit",
      ([str(n) for n in c["confirmed"]], c["confirmed_networks"], c["readiness_only"], c["warnings"]),
      (["203.0.113.7/32", "2001:db8:1:2::/64", "198.51.100.0/24", "2001:db8:9::5/128", "192.0.2.9/32"], [], 3,
       ["CLIENT_ADDRESSES_CONFIRMED"]))
wc = g("wf_confirmed")
wpl = g("wf_workplace")
check("an address in a confirmed range is confirmed", wc("198.51.100.77", c["confirmed"]), True)
check("one outside isn't", wc("203.0.113.200", c["confirmed"]), False)
check("a /64 holding a confirmed address is", wc("2001:db8:9::/64", c["confirmed"]), True)
# Review of 15 November 2026, findings 3 and 17: an entry raises a limit only where it is no wider than what it makes a
# workplace. A confirmed address or /64 never makes its whole /48 a workplace network; an entry from a /48 to a /63
# makes its /48 one and nothing more; wider ones (and IPv4 wider than a /24) are for the readiness check only.
check("a confirmed address doesn't make its /48 a workplace network", wpl("2001:db8:9::/48", True, c), False)
c = L({"CLIENT_ADDRESSES_CONFIRMED": "2001:db8:a::/48 2001:db8:b:100::/56,2001:db8::/32 198.18.0.0/16 10.0.0.0/8 198.18.7.0/24"})
check("a /48 and a /56 confirm networks; a /32 and IPv4 wider than a /24 confirm the readiness check only",
      ([str(n) for n in c["confirmed"]], [str(n) for n in c["confirmed_networks"]], c["readiness_only"], c["warnings"]),
      (["198.18.7.0/24"], ["2001:db8:a::/48", "2001:db8:b:100::/56"], 3, []))
check("a confirmed /48 is a workplace network", wpl("2001:db8:a::/48", True, c), True)
check("and so is the /48 holding a confirmed /56", wpl("2001:db8:b::/48", True, c), True)
check("but none of their /64s is a workplace source", [wpl(k, False, c) for k in ("2001:db8:a:1::/64", "2001:db8:b:100::/64")],
      [False, False])
check("nor proven", g("wf_proven")([], "2001:db8:a:1::/64", c, base), False)
check("an address in a confirmed /16 is no workplace source", wpl("198.18.8.1", False, c), False)
check("one in a confirmed /24 is", wpl("198.18.7.200", False, c), True)
check("an IPv4 range never confirms an IPv6 source", wc("::ffff:0:0/96", c["confirmed"]), False)
check("nothing that isn't an address", wc("nonsense", c["confirmed"]), False)

# ---- alerts when a hold begins (contract R.3, R.6.6): which kind, and the affected accounts
before = [{"at": base + i, "kind": "try", "try": "o%d" % i, "account": "n:%032x" % i, "conn": "203.0.113.70"} for i in range(49)]
office_cfg = L({"CLIENT_ADDRESSES_CONFIRMED": "203.0.113.64/28"})
signed = [{"at": base - 3600, "kind": "signed", "account": "u:%d" % k, "conn": "203.0.113.70"} for k in (31, 32)]
after = signed + before + [{"at": base + 49, "kind": "try", "try": "o49", "account": "n:%032x" % 49, "conn": "203.0.113.70"}]
al = [a for a in sp(after, "n:%032x" % 49, "203.0.113.70", None, base + 50, before=signed + before, cfg=office_cfg)
      if a["wf_kind"] != "connection-spread"]
check("the 50th at a workplace source: workplace-throttled, naming the people who sign in there",
      [(a["wf_kind"], a["wf_workplace"], a["wf_affected_pks"], a["wf_wrong"]) for a in al], [("workplace-throttled", True, [31, 32], 50)])
check("no alert before it", [a["wf_kind"] for a in sp(signed + before, "n:%032x" % 48, "203.0.113.70", None, base + 49,
      before=signed + before[:-1], cfg=office_cfg) if a["wf_kind"] != "connection-spread"], [])
v6 = [{"at": base + i, "kind": "try", "try": "z%d" % i, "account": "n:%032x" % i, "conn": "2001:db8:7:%x::/64" % (i + 1)} for i in range(29)]
proven6 = [{"at": base - 3600, "kind": "signed", "account": "u:51", "conn": "2001:db8:7:a0::/64"}]
last = {"at": base + 29, "kind": "try", "try": "z29", "account": "n:%032x" % 29, "conn": "2001:db8:7:ff::/64"}
al = [a for a in sp(proven6 + v6 + [last], "n:%032x" % 29, "2001:db8:7:ff::/64", None, base + 30, before=proven6 + v6)
      if a["wf_kind"] == "network-tightened"]
check("the 30th wrong in an ordinary /48: network-tightened for the /48, naming who signs in there",
      [(a["wf_conn"], a["wf_workplace"], a["wf_affected_pks"], a["wf_wrong"], a["wf_connections"]) for a in al],
      [("2001:db8:7::/48", False, [51], 30, 30)])
# The owner's Q5: every alert about a source or a /48 names the accounts with a completed sign-in from there (the
# application shows the address only to an organisation with one of its own people among them); a plain source's too.
plain = [{"at": base + i, "kind": "try", "try": "q%d" % i, "account": "n:%032x" % i, "conn": "198.51.100.60"} for i in range(10)]
seen_there = [{"at": base - 3600, "kind": "signed", "account": "u:%d" % k, "conn": "198.51.100.60"} for k in (61, 62, 63)]
al = sp(seen_there + plain, "n:%032x" % 9, "198.51.100.60", None, base + 10, before=seen_there + plain[:-1])
check("Q5: the 10th at a source where three people completed sign-ins: throttled (no workplace, Q3), naming them",
      sorted((a["wf_kind"], a["wf_workplace"], a["wf_affected_pks"]) for a in al),
      [("connection-spread", False, [61, 62, 63]), ("throttled", False, [61, 62, 63])])
al = sp(plain, "n:%032x" % 9, "198.51.100.60", None, base + 10, before=plain[:-1])
check("Q5: and where nobody did, nobody", sorted((a["wf_kind"], a["wf_affected_pks"]) for a in al),
      [("connection-spread", []), ("throttled", [])])
other = [{"at": base - 3600, "kind": "signed", "account": "u:64", "conn": "198.51.100.61"}]
al = sp(other + plain, "n:%032x" % 9, "198.51.100.60", None, base + 10, before=other + plain[:-1])
check("Q5: sign-ins from another source don't count", [a["wf_affected_pks"] for a in al], [[], []])
check("every alert has the same keys", sorted(al[0].keys()), sorted(["wf_kind", "wf_conn", "wf_user_pk", "wf_user_pks", "wf_accounts",
      "wf_connections", "wf_wrong", "wf_window", "wf_workplace", "wf_affected_pks"]))
# Review of the Q1 to Q5 build, finding 2: at a busy place, the alert names the accounts that signed in there most
# recently (at most WF_ALERT_MOST_PKS), never an arbitrary or alphabetical few, so which organisations see its address
# doesn't change from one read to the next.
busy = [{"at": base - 86400 + 60 * k, "kind": "signed", "account": "u:%d" % (100 + k), "conn": "198.51.100.62"} for k in range(60)]
plain62 = [dict(e, conn="198.51.100.62", **{"try": "b" + e["try"]}) for e in plain]
al = [a for a in sp(busy + plain62, "n:%032x" % 9, "198.51.100.62", None, base + 10, before=busy + plain62[:-1]) if a["wf_kind"] == "throttled"]
check("Q5: a busy source's alert names the 50 who signed in there most recently", [a["wf_affected_pks"] for a in al],
      [list(range(110, 160))])


class FakeRows:
    """authentik's Event rows, grouped per account as wf_ak_signed_rows asks, stored oldest first: what an unordered
    read may return."""

    def __init__(self, rows):
        self.rows = rows

    def db_manager(self, _):
        return self

    def including_expired(self):
        return self

    def filter(self, *a, **k):
        return self

    exclude = extra = values = annotate = filter

    def order_by(self, *keys):
        rows = list(self.rows)
        for key in reversed(keys):
            rows.sort(key=lambda r: r[key.lstrip("-")], reverse=key.startswith("-"))
        return FakeRows(rows)

    def __getitem__(self, cut):
        return self.rows[cut]


import datetime as _dt
import types as _types
_old = {m: sys.modules.get(m) for m in ("django", "django.db", "django.db.models", "authentik", "authentik.events",
                                        "authentik.events.models")}
_when = lambda k: _dt.datetime(2026, 11, 14, 9, 0, k, tzinfo=_dt.timezone.utc)
_fake_rows = FakeRows([{"context__wf_user_pk": 100 + k, "newest": _when(k)} for k in range(60)])
for _m in _old:
    sys.modules[_m] = _types.ModuleType(_m)
sys.modules["django.db.models"].Max = lambda field: field
sys.modules["authentik.events.models"].Event = type("Event", (), {"objects": _fake_rows})
try:
    got = g("wf_ak_signed_rows")(_when(0), 3, wf_conn="198.51.100.62")
finally:
    for _m, _v in _old.items():
        if _v is None:
            sys.modules.pop(_m, None)
        else:
            sys.modules[_m] = _v
check("Q5: the sign-in server reads the accounts that signed in there most recently", [pk for _, pk in got], [159, 158, 157])

# ---- V6, the status interface's answers (contract R.7): the pair rule over every name tied to the person
st = g("wf_status")
pt = lambda account, conn, minutes, pk=7: [{"at": base + 60 * m, "kind": "try", "try": "%s%s%d" % (account, conn, m), "account": account,
                                           "conn": conn, "pk": pk} for m in minutes]
check("five under the username from one source: paused there", st(pt("u:7", "203.0.113.1", range(5)), 7, None, base + 300),
      {"paused": True, "pausedSources": 1, "until": base + 240 + 900})
check("five under the email from another: two sources, the latest end",
      st(pt("u:7", "203.0.113.1", range(5)) + pt("n:" + "e" * 32, "203.0.113.2", range(2, 7)), 7, None, base + 400),
      {"paused": True, "pausedSources": 2, "until": base + 360 + 900})
check("three and three: not paused", st(pt("u:7", "203.0.113.1", range(3)) + pt("n:" + "e" * 32, "203.0.113.1", range(3, 6)), 7, None, base + 400),
      {"paused": False, "pausedSources": 0, "until": None})
check("someone else's tries never count", st(pt("u:8", "203.0.113.1", range(5), pk=8), 7, None, base + 300)["paused"], False)
check("after the marker: lifted", st(pt("u:7", "203.0.113.1", range(5)), 7, base + 250, base + 300)["paused"], False)
check("an old marker: a later pause stands", st(pt("u:7", "203.0.113.1", range(5, 10)), 7, base + 250, base + 600)["paused"], True)

# ---- the unlock: authorisation is the caller's (authentik part); here replay, staleness and acknowledgement (R.7.4)
ud = g("wf_unlock_decide")
us = g("wf_unlock_status_decide")
uid = "0b6f1d2a-3c4d-4e5f-8a9b-0c1d2e3f4a5b"
iso_now = "2026-11-14T10:00:00Z"
check("a fresh id, the time right: apply", ud([], False, uid, 7, iso_now, base), ("apply", None))
check("119 seconds off: still", ud([], False, uid, 7, "2026-11-14T10:01:59Z", base)[0], "apply")
check("121 seconds off: stale", ud([], False, uid, 7, "2026-11-14T09:57:59Z", base)[1]["why"], "stale")
check("no time: stale", ud([], False, uid, 7, None, base)[1]["why"], "stale")
check("not a random UUID: invalid", [ud([], False, x, 7, iso_now, base)[1]["why"] for x in
      ("", None, uid.upper(), "0b6f1d2a-3c4d-1e5f-8a9b-0c1d2e3f4a5b", uid + "0")], ["invalid"] * 5)
first = ud([(base - 30, 7, True)], False, uid, 7, "2026-11-14T08:00:00Z", base)
check("the same id for the same person again: the first answer and time, nothing new, however late",
      (first[0], first[1]["applied"], first[1]["at"], first[1]["wasPaused"]), ("answer", True, "2026-11-14T09:59:30.000000Z", True))
check("the same id for another person: reused", ud([(base - 30, 7, True)], False, uid, 8, iso_now, base)[1], {"v": 1, "op": "unlock", "applied": False, "why": "reused"})
check("a voided id: reused, never applied", ud([], True, uid, 7, iso_now, base)[1]["why"], "reused")
check("asked about before it was applied: void it", us([], False, uid, 7)[0], "void")
check("then: voided", us([], True, uid, 7)[1]["voided"], True)
check("applied: its server time", us([(base, 7, False)], False, uid, 7)[1], {"v": 1, "op": "unlock-status", "applied": True, "id": uid,
      "at": "2026-11-14T10:00:00.000000Z"})
check("another person's id: reused", us([(base, 8, False)], False, uid, 7)[1]["why"], "reused")

# ---- the alerts' answer: counts, keys and numbers, nothing else
ao = g("wf_alert_out")
out = ao("e4b9c1d2-0000-4000-8000-000000000001", base, {"wf_kind": "network-tightened", "wf_conn": "2001:db8:7::/48",
         "wf_user_pk": None, "wf_user_pks": [3, "x", True], "wf_accounts": 4, "wf_connections": 30, "wf_wrong": 30,
         "wf_window": 900, "wf_workplace": False, "wf_affected_pks": [51], "secret": "never"})
check("an alert's answer", out, {"id": "e4b9c1d2-0000-4000-8000-000000000001", "at": "2026-11-14T10:00:00.000000Z",
      "kind": "network-tightened", "scope": "network", "source": "2001:db8:7::/48", "workplace": False, "accounts": 4,
      "sources": 30, "wrong": 30, "window": 900, "userPks": [3], "affectedPks": [51]})
check("account-spread is about an account", ao("x", base, {"wf_kind": "account-spread"})["scope"], "account")
check("a /48's connection-spread is about a network", ao("x", base, {"wf_kind": "connection-spread", "wf_conn": "2001:db8::/48"})["scope"], "network")
ac = g("wf_alert_cursor")
check("a cursor", ac("2026-11-14T10:00:00.000001Z|e4b9c1d2-0000-4000-8000-000000000001"),
      (base + 0.000001, "e4b9c1d2-0000-4000-8000-000000000001"))
check("no cursor", [ac(x) for x in (None, "", "x|y", "2026-11-14T10:00:00Z|' or 1=1")], [None] * 4)

# ---- a completed sign-in counts only for an active internal account whose password was checked (R.2)
class Plan:
    def __init__(self, ctx):
        self.context = ctx
class Person:
    def __init__(self, active=True, kind="internal"):
        self.is_active, self.type = active, kind
si = g("wf_signs_in")
check("staff, password checked: counts", si(Person(), Plan({"user_backend": "x"})), True)
check("no password checked: doesn't", si(Person(), Plan({})), False)
check("a service account doesn't", si(Person(kind="service_account"), Plan({"user_backend": "x"})), False)
check("an inactive one doesn't", si(Person(active=False), Plan({"user_backend": "x"})), False)
check("nobody doesn't", si(None, Plan({"user_backend": "x"})), False)

# ---- wrong codes: their own count, by account
cp = g("wf_codes_paused")
codes = [(base + 60 * i, "c%d" % i) for i in range(5)]
check("five wrong codes: paused until 15 minutes after the fifth", cp(codes, set(), base + 300), base + 240 + 900)
check("four are not", cp(codes[:4], set(), base + 300), None)
check("a right one doesn't count", cp(codes, {"c2"}, base + 300), None)
check("over after 15 minutes", cp(codes, set(), base + 240 + 900), None)

# ---- Workforce issue 474: a sign-in can't outlive a password change (password-unchanged.py), on its own: it is
# included alone in its two policies, so it is loaded alone here too.
un = {}
exec(compile(open(os.path.join(TEMPLATES, "password-unchanged.py"), encoding="utf-8").read(), "password-unchanged.py",
             "exec"), un)
INBUILT, LDAP = "authentik.core.auth.InbuiltBackend", "authentik.sources.ldap.auth.LDAPBackend"
H1 = "argon2$argon2id$v=19$m=65536,t=3,p=4$c2FsdDE$aGFzaDE"     # stored hashes as authentik keeps them (fakes)
H1_RESALTED = "argon2$argon2id$v=19$m=65536,t=3,p=4$c2FsdDI$aGFzaDI"  # the same password chosen again: a new salt
NO_PW = "!Xk3b9QmB0t1c7aPz2LrVw8sYdE5fGhJ4nM6qU1o"           # authentik's "no usable password"
dg, seen_of, why = un["wf_password_digest"], un["wf_password_seen"], un["wf_password_replaced"]
check("474: the digest is a sha256 hex", (len(dg(H1)), dg(H1) == dg(H1)), (64, True))
check("474: the digest isn't the hash", H1 in dg(H1), False)
check("474: the same password chosen again is another digest", dg(H1) == dg(H1_RESALTED), False)
check("474: no hash, and an empty one, are one digest, and not a real one's", (dg(None) == dg(""), dg("") == dg(H1)),
      (True, False))
check("474: usable", [un["wf_password_usable"](x) for x in (H1, NO_PW, "", None, "!")], [True, False, False, False, False])
s7 = seen_of(7, H1, INBUILT)
check("474: what the password step saw", s7, {"pk": 7, "digest": dg(H1), "backend": INBUILT, "usable": True})
check("474: an unsaved account (pretend_user_exists) records nothing", [seen_of(x, H1, INBUILT) for x in (None, True, "7")],
      [None, None, None])
check("474: unchanged: signs in", why(s7, 7, (7, H1, True)), None)
check("474: changed: refused", why(s7, 7, (7, H1_RESALTED, True)), "changed")
check("474: password disabled since: refused", why(s7, 7, (7, NO_PW, True)), "no-usable-password")
check("474: no hash at all now: refused", why(s7, 7, (7, None, True)), "no-usable-password")
check("474: deactivated since: refused", why(s7, 7, (7, H1, False)), "inactive")
check("474: is_active must be exactly true", why(s7, 7, (7, H1, 1)), "inactive")
check("474: deleted since: refused", why(s7, 7, None), "gone")
check("474: another account's row: refused", why(s7, 7, (8, H1, True)), "gone")
check("474: the plan now names another account: refused", why(s7, 8, (7, H1, True)), "other-account")
check("474: nothing recorded (an error at 24, or no password checked): refused", why(None, 7, (7, H1, True)), "not-seen")
check("474: a damaged record: refused", [why(x, 7, (7, H1, True)) for x in (
    {}, {"pk": "7", "digest": dg(H1)}, {"pk": True, "digest": dg(H1)}, {"pk": 7}, {"pk": 7, "digest": "x"}, [7, dg(H1)])],
    ["not-seen"] * 6)
# The emergency administrator: the same rule (its first password, reset-admin.sh, a reset link are all changes).
sa = seen_of(1, H1, INBUILT)
check("474: admin, unchanged: signs in", why(sa, 1, (1, H1, True)), None)
check("474: admin, reset by reset-admin.sh or the controller meanwhile: refused", why(sa, 1, (1, H1_RESALTED, True)),
      "changed")
# No usable password, consistently: authentik's own backend never accepts one, so a record of one is refused; another
# backend (LDAP, Kerberos) doesn't use the local hash, and finishes while that local value is unchanged.
check("474: inbuilt, no usable password seen: refused", why(seen_of(7, NO_PW, INBUILT), 7, (7, NO_PW, True)),
      "no-usable-password")
check("474: another backend, local value unchanged: signs in", why(seen_of(7, NO_PW, LDAP), 7, (7, NO_PW, True)), None)
check("474: another backend, local value changed: refused", why(seen_of(7, NO_PW, LDAP), 7, (7, H1, True)), "changed")
check("474: disabled twice is two values (each a new random one)", why(seen_of(7, NO_PW, LDAP), 7,
      (7, "!" + NO_PW[1:][::-1], True)), "changed")

# The two policies' authentik parts, taken from the blueprint and run as authentik runs an expression (the body of a
# function of `request`), with fakes for the flow plan, the account and the database.
import types
bp_text = open(os.path.join(TEMPLATES, "workforce-app.yaml.j2"), encoding="utf-8").read()
def policy_body(name):
    m = re.search(r"\n      name: " + name + r"\n      expression: \|\n\{% filter indent\(8, true\) %\}\n"
                  r"\{% include 'password-unchanged.py' %\}\n\{% endfilter %\}\n(.*?)\n  - model:", bp_text, re.S)
    if not m:
        return None
    lines = m.group(1).split("\n")
    return "\n".join(l[8:] if l.startswith("        ") else l for l in lines)
DB = {}
class Rows:
    def __init__(self, rows): self.rows = rows
    def first(self): return self.rows[0] if self.rows else None
class Query:
    def using(self, alias):
        check("474: the check reads the primary database", alias, "default")
        return self
    def filter(self, pk):
        self.pk = pk
        return self
    def values_list(self, *fields):
        row = DB.get(self.pk)
        return Rows([tuple(row[f] for f in fields)] if row else [])
fake_models = types.ModuleType("authentik.core.models")
fake_models.User = type("User", (), {"objects": Query()})
for mod in ("authentik", "authentik.core"):
    sys.modules.setdefault(mod, types.ModuleType(mod))
sys.modules["authentik.core.models"] = fake_models
def compiled(name):
    body = policy_body(name)
    if body is None:
        check("474: " + name + " is in the blueprint, including password-unchanged.py", False, True)
        return lambda request: None
    src = open(os.path.join(TEMPLATES, "password-unchanged.py"), encoding="utf-8").read() + "\n" + body
    code = "def policy(request, ak_logger=None):\n" + "\n".join("    " + l for l in src.split("\n"))
    scope = {}
    exec(compile(code, name, "exec"), scope)
    return scope["policy"]
seen_policy, replaced_only = compiled("workforce-password-seen"), compiled("workforce-password-replaced")
# 100's own policy (workforce-password-unchanged, review finding 1: not 99's negated) answers the other way round,
# every time 99's is asked below.
unchanged_policy = compiled("workforce-password-unchanged")
def replaced_policy(req):
    refused = replaced_only(req)
    check("474 policy: 100 answers the other way round from 99 (%r)" % refused, unchanged_policy(req), not refused)
    return refused
class Person:
    def __init__(self, pk, password):
        self.pk, self.password = pk, password
class Req:
    def __init__(self, plan): self.context = {"flow_plan": plan}
def sign_in(pk, at_check, backend=INBUILT):
    """A plan just past the password step: the backend's account (its hash as it was checked) and the backend."""
    return Plan({"pending_user": Person(pk, at_check), "user_backend": backend})
DB.clear(); DB[7] = {"pk": 7, "password": H1, "is_active": True}; DB[1] = {"pk": 1, "password": H1, "is_active": True}
p = sign_in(7, H1)
check("474 policy: 24 always fails (its deny stage never shows)", seen_policy(Req(p)), False)
check("474 policy: and records what the step saw", p.context.get("wf_password_seen"), seen_of(7, H1, INBUILT))
check("474 policy: unchanged: 99 lets it through", replaced_policy(Req(p)), False)
DB[7]["password"] = H1_RESALTED
check("474 policy: changed after 24: 99 refuses", replaced_policy(Req(p)), True)
# The race itself: the password changes after the password step but before 24 runs (the next request). 24 records the
# plan's copy, not the database, so 99 still refuses.
p = sign_in(7, H1)
seen_policy(Req(p))
check("474 policy: changed before 24 ran: recorded from the plan's copy", p.context["wf_password_seen"]["digest"], dg(H1))
check("474 policy: and refused at 99", replaced_policy(Req(p)), True)
# Recorded once: a later stage that replaced the plan's account with a fresh copy (a security key at the code step)
# doesn't move the record.
p.context["pending_user"] = Person(7, H1_RESALTED)
seen_policy(Req(p))
check("474 policy: the record isn't overwritten", p.context["wf_password_seen"]["digest"], dg(H1))
check("474 policy: still refused", replaced_policy(Req(p)), True)
# A hash upgrade during the check: the backend's account carries the upgraded hash, saved too: not a change.
DB[7]["password"] = H1_RESALTED
p = sign_in(7, H1_RESALTED)
seen_policy(Req(p))
check("474 policy: a hash upgrade at the check isn't a change", replaced_policy(Req(p)), False)
p = Plan({"pending_user": Person(7, H1_RESALTED)})
check("474 policy: no password checked: nothing recorded", (seen_policy(Req(p)), "wf_password_seen" in p.context), (False, False))
check("474 policy: and 99 refuses", replaced_policy(Req(p)), True)
check("474 policy: no flow plan: refused", replaced_policy(Req(None)), True)
check("474 policy: no flow plan: nothing recorded, and no error", seen_policy(Req(None)), False)
p = sign_in(None, H1)
seen_policy(Req(p))
check("474 policy: an unsaved account: nothing recorded, refused", ("wf_password_seen" in p.context, replaced_policy(Req(p))),
      (False, True))
p = sign_in(1, H1)
seen_policy(Req(p))
check("474 policy: the emergency administrator, unchanged: through", replaced_policy(Req(p)), False)
DB[1]["password"] = H1_RESALTED
check("474 policy: and refused once its password is set meanwhile", replaced_policy(Req(p)), True)
DB[7]["password"] = H1; p = sign_in(7, H1); seen_policy(Req(p))
DB[7]["is_active"] = False
check("474 policy: deactivated meanwhile: refused", replaced_policy(Req(p)), True)
del DB[7]
check("474 policy: deleted meanwhile: refused", replaced_policy(Req(p)), True)

# ---- Workforce issue 474 review, findings 1 and 2: an error refuses, in every policy the blueprint binds. authentik
# 2026.8.5 turns an ordinary error in an expression policy into "fails" (failure_result covers PolicyException only), so
# each policy's guard must answer the refusing value itself. Each is taken from the blueprint, its includes put in as
# Ansible's Jinja would, and run as authentik runs an expression (the body of a function); first with an error raised
# inside its guard, then with a request whose every attribute raises and a logger that raises too.
REFUSING = {  # the answer that refuses, by where it is bound (deny stage or a step that must run: True; a gate: False)
    "workforce-recovery-staff-only": False, "workforce-emergency-password": False, "workforce-password-hard-to-guess": False,
    "workforce-not-the-emergency-administrator": True, "default-authentication-flow-authenticator-validate-stage": True,
    "workforce-codes-not-ready": True, "workforce-password-throttled": True, "workforce-network-tightened": True,
    "workforce-password-paused": True, "workforce-password-may-try": False, "default-authentication-flow-password-stage": True,
    "workforce-password-right": True, "workforce-password-not-checked-throttled": True,
    "workforce-password-not-checked-network": True, "workforce-password-not-checked": True,
    "workforce-client-address": False, "workforce-nobody": False, "workforce-emergency-password-not-here": False,
    "workforce-only-the-emergency-administrator": False, "workforce-code-try": True, "workforce-codes-paused": True,
    "workforce-password-seen": True, "workforce-password-replaced": True, "workforce-password-unchanged": False,
    "workforce-email-code-ready": True, "workforce-code-email-limit": True, "workforce-no-code-checked": True,
    "workforce-code-checked": False, "workforce-reset-link-person": False, "workforce-reset-own-account": False,
}
def rendered_policies():
    """{name: source} for every expression policy in the blueprint that isn't removed, as authentik would hold it."""
    out, lines, i = {}, bp_text.split("\n"), 0
    while i < len(lines):
        m = re.match(r"      name: ([\w-]+)$", lines[i])
        j = i + 1
        while m and j < len(lines) and (lines[j].startswith("      # ") or lines[j].startswith("      execution_logging")):
            j += 1
        if not m or j >= len(lines) or lines[j] != "      expression: |":
            i += 1
            continue
        i, body = j + 1, []
        while i < len(lines) and (lines[i].startswith("        ") or lines[i].startswith("{%") or lines[i] == ""):
            inc = re.match(r"\{% include '([\w.-]+)' %\}$", lines[i])
            if inc:
                body.extend(("        " + l) if l else l for l in
                            open(os.path.join(TEMPLATES, inc.group(1)), encoding="utf-8").read().rstrip("\n").split("\n"))
            elif not lines[i].startswith("{%"):
                body.append(lines[i])
            i += 1
        out[m.group(1)] = "\n".join(l[8:] for l in body).rstrip("\n") + "\n"
    return out
class Raises:
    def __getattr__(self, name):
        raise RuntimeError("injected: " + name)
    def __call__(self, *a, **kw):
        raise RuntimeError("injected call")
def as_authentik(name, src):
    code = "def handler(request, context, ak_message, ak_logger, ak_is_group_member):\n" + \
        "\n".join("    " + l for l in src.split("\n"))
    scope = {}
    exec(compile(code, name, "exec"), scope)
    return scope["handler"]
class Logger:
    def __init__(self): self.lines = []
    def warning(self, msg, **kw): self.lines.append((msg, kw))
policies = rendered_policies()
SHARED_CODE = policies.pop("workforce-sign-in-code", None)   # bound nowhere: loaded by name (below)
STATUS_CODE = policies.pop("workforce-sign-in-status-code", None)   # bound nowhere; its own try/except (blueprint-test.sh)
# The shared code as the policies load it (final review of the controller bundle, findings 1 and 5): a fake of
# authentik's ExpressionPolicy model that answers workforce-sign-in-code with the blueprint's own copy.
class SharedCode:
    missing = False
    def get(self, name):
        check("the shared code is loaded by its name", name, "workforce-sign-in-code")
        if self.missing:
            raise LookupError("ExpressionPolicy matching query does not exist.")
        return types.SimpleNamespace(expression=SHARED_CODE)
for mod in ("authentik.policies", "authentik.policies.expression"):
    sys.modules.setdefault(mod, types.ModuleType(mod))
fake_policies = types.ModuleType("authentik.policies.expression.models")
fake_policies.ExpressionPolicy = type("ExpressionPolicy", (), {"objects": SharedCode()})
sys.modules["authentik.policies.expression.models"] = fake_policies
policies.pop("workforce-no-first-run-page", None)      # "return False" alone

# ---- Workforce issue 494: a completed sign-in is recorded by the login step's own check (100), once the comparison of
# the password says go on, from what 31 left in the flow plan; never before 99 and 100 have had their say. The two
# policies as authentik holds them, with the shared code's own functions, except the four that reach authentik.
check("494: one name for the plan's entry in both files", un.get("WF_PLAN_SIGNED"), g("WF_PLAN_SIGNED"))
BOOK = {"records": [], "tries": [], "right": [], "fails": None, "during": None, "open": 0, "undone": 0}
class Atomic:
    """transaction.atomic: what was recorded inside goes again after an error or set_rollback."""
    def __enter__(self):
        self.before, BOOK["rollback"] = len(BOOK["records"]), False
        BOOK["open"] += 1
    def __exit__(self, kind, value, tb):
        BOOK["open"] -= 1
        if kind is not None or BOOK["rollback"]:
            BOOK["undone"] += len(BOOK["records"]) - self.before
            del BOOK["records"][self.before:]
        return False
class Cursor:
    def __enter__(self): return self
    def __exit__(self, *a): return False
    def execute(self, sql, args=None): check("494: only this transaction's limits are set", "SET LOCAL " in sql, True)
def fake_record(action, keep, address, user=None, **context):
    if BOOK["fails"]:
        raise BOOK["fails"]
    BOOK["records"].append((action, address, getattr(user, "pk", None), context))
    if action == "workforce_code_right":
        BOOK["right"].append(context["wf_try"])
    if BOOK["during"]:
        BOOK["during"]()
fake_db = types.ModuleType("django.db")
fake_db.connections = {"default": types.SimpleNamespace(cursor=Cursor)}
def rollback(on, using=None):
    check("494: rolled back on the primary database, inside the transaction", (on, using, BOOK["open"]), (True, "default", 1))
    BOOK["rollback"] = True
fake_db.transaction = types.SimpleNamespace(atomic=lambda using=None: Atomic(), set_rollback=rollback)
fake_tz = types.ModuleType("django.utils.timezone")
import datetime as dt
fake_tz.now = lambda: dt.datetime.fromtimestamp(base, dt.timezone.utc)
fake_utils = types.ModuleType("django.utils"); fake_utils.timezone = fake_tz
wf_fake = types.ModuleType("wf_fake")
wf_fake.wf_ak_subject = lambda request: (None, request.user, "u:7", "192.0.2.9", "192.0.2.9")
wf_fake.wf_ak_lock = lambda cursor, *locks: None
wf_fake.wf_ak_rows = lambda action, since, within=None, most=None, **context: [
    (base - 5, {"wf_try": t}) for t in (BOOK["tries"] if action == "workforce_code_try" else BOOK["right"])]
wf_fake.wf_ak_record = fake_record
for name, mod in (("django", types.ModuleType("django")), ("django.db", fake_db), ("django.utils", fake_utils),
                  ("django.utils.timezone", fake_tz), ("wf_fake", wf_fake)):
    sys.modules[name] = mod
REAL_SHARED = SHARED_CODE
SHARED_CODE = REAL_SHARED + "\nfrom wf_fake import wf_ak_subject, wf_ak_lock, wf_ak_rows, wf_ak_record\n"
at_31, at_99, at_100 = (as_authentik(n, policies[n]) for n in
                        ("workforce-codes-paused", "workforce-password-replaced", "workforce-password-unchanged"))
class Staff:
    def __init__(self, pk, password):
        self.pk, self.password, self.username, self.is_active, self.type = pk, password, "pat", True, "internal"
def ask(policy, plan):
    req, log = Req(plan), Logger()
    req.user = plan.context.get("pending_user")
    return policy(req, {}, None, log, None), [kw.get("error") for m, kw in log.lines]
def held_at_the_code(tid="t1", wrong=0):
    """A staff sign-in whose code the code step has just accepted: its try recorded, the password seen at 24."""
    DB.clear(); DB[7] = {"pk": 7, "password": H1, "is_active": True}
    BOOK.update(records=[], tries=["w%d" % i for i in range(wrong)] + [tid], right=[], fails=None, during=None, undone=0)
    return Plan({"pending_user": Staff(7, H1), "user_backend": INBUILT, "wf_password_seen": seen_of(7, H1, INBUILT),
                 "wf_code_try": tid})
def signed_records():
    return [r for r in BOOK["records"] if r[0] == "workforce_signed_in"]
ONE = [("workforce_signed_in", "192.0.2.9", 7, {"wf_user_pk": 7, "wf_conn": "192.0.2.9"})]

p = held_at_the_code()
check("494: 31 lets a right code through", ask(at_31, p), (False, []))
check("494: and has marked the code right, but recorded no completed sign-in", [r[0] for r in BOOK["records"]], ["workforce_code_right"])
check("494: 99 and 100 let it through", (ask(at_99, p), ask(at_100, p)), ((False, []), (True, [])))
check("494: one completed sign-in recorded, for this account, source and address", signed_records(), ONE)
check("494: nothing left in the plan; asked again, 100 says yes and records nothing more",
      ("wf_signed_in" in p.context, ask(at_100, p), signed_records()), (False, (True, []), ONE))
# The issue itself: held past the password step, the password replaced meanwhile.
p = held_at_the_code(); DB[7]["password"] = H1_RESALTED
check("494: the password changed while it was held: 31 goes on, 99 refuses", (ask(at_31, p), ask(at_99, p)), ((False, []), (True, [])))
check("494: 100 refuses too (were 99 not there), and no completed sign-in is recorded", (ask(at_100, p), signed_records()), ((False, []), []))
p = held_at_the_code(); ask(at_31, p); ask(at_99, p); DB[7]["password"] = H1_RESALTED
check("494: changed between 99 and 100: refused, no record", (ask(at_100, p), signed_records()), ((False, []), []))
# Changed while 100 writes the record: the comparison made again refuses, and takes the record with it.
p = held_at_the_code(); ask(at_31, p); BOOK["during"] = lambda: DB[7].update(password=H1_RESALTED)
check("494: changed while the record is written: refused, the record undone", (ask(at_100, p), signed_records(), BOOK["undone"]), ((False, []), [], 1))
# A record that can't be written neither refuses the sign-in nor lets one through.
p = held_at_the_code(); ask(at_31, p); BOOK["fails"] = RuntimeError("the events table is full of secrets")
check("494: the record can't be written: signed in, no record, the kind of error logged", (ask(at_100, p), signed_records()), ((True, ["RuntimeError"]), []))
def lost():
    DB[7].update(password=H1_RESALTED)
    raise RuntimeError("lost")
p = held_at_the_code(); ask(at_31, p); BOOK["during"] = lost
check("494: it can't be written and the password changed meanwhile: refused", (ask(at_100, p), signed_records()), ((False, ["RuntimeError"]), []))
p = held_at_the_code(); ask(at_31, p); SharedCode.missing = True
check("494: the shared code is gone: signed in, no record", (ask(at_100, p), signed_records()), ((True, ["LookupError"]), []))
check("494: at 31 the same refuses (nobody gets past the codes' check without it)", ask(at_31, held_at_the_code()), (True, ["LookupError"]))
# The emergency administrator, who has no code step: no entry, so no record, and the shared code isn't even loaded.
DB[1] = {"pk": 1, "password": H1, "is_active": True}
p = Plan({"pending_user": Staff(1, H1), "user_backend": INBUILT, "wf_password_seen": seen_of(1, H1, INBUILT)})
check("494: the emergency administrator signs in with no record, without the shared code", (ask(at_100, p), signed_records()), ((True, []), []))
SharedCode.missing = False
# Never an entry 31 didn't just leave: paused codes, a code that isn't this request's, a service account, someone else's.
p = held_at_the_code(wrong=5); p.context["wf_signed_in"] = {"pk": 7, "conn": "192.0.2.9", "address": "192.0.2.9"}
check("494: codes paused: refused at 31, the entry gone", (ask(at_31, p), "wf_signed_in" in p.context, signed_records()), ((True, []), False, []))
p = held_at_the_code(); BOOK["tries"] = []
check("494: no code try of this request: no entry", (ask(at_31, p), "wf_signed_in" in p.context), ((False, []), False))
p = held_at_the_code(); p.context["pending_user"].type = "service_account"
check("494: a service account: no entry", (ask(at_31, p), "wf_signed_in" in p.context), ((False, []), False))
due = un["wf_signed_due"]
check("494: an entry that is another account's, or damaged, isn't recorded", [due(x, Staff(7, H1)) for x in (
    {"pk": 8, "conn": "c", "address": "a"}, {"pk": 7, "conn": "c"}, {"pk": 7, "conn": "", "address": "a"}, {"pk": True}, [7], None)]
    + [due({"pk": 7, "conn": "c", "address": "a"}, None)], [False] * 7)
SHARED_CODE = REAL_SHARED
for mod in ("django", "django.db", "django.utils", "django.utils.timezone", "wf_fake"):
    del sys.modules[mod]
check("474 errors: every policy the blueprint binds has a refusing value here", sorted(policies), sorted(REFUSING))
for name, src in sorted(policies.items()):
    want = REFUSING.get(name)
    # One guard, and no other "try:" at its level in the whole policy (authentik-lock-e2e.sh injects an error there).
    check(name + ": one guard", ("\n" + src).count("\ntry:\n"), 1)
    injected = src.replace("\ntry:\n", "\ntry:\n    raise RuntimeError('injected inside the guard')\n") \
        if not src.startswith("try:\n") else "try:\n    raise RuntimeError('injected inside the guard')\n" + src[5:]
    log = Logger()
    check(name + ": an error inside its guard refuses (" + str(want) + ")",
          as_authentik(name, injected)(Req(None), {}, lambda m: None, log, lambda *a, **k: False), want)
    check(name + ": and says so in the log, by name, without values", [(kw.get("policy"), kw.get("error")) for m, kw in log.lines],
          [(name, "RuntimeError")])   # the kind of error only: its text may quote values (final review, finding 7)
    check(name + ": a request that raises everywhere, and a logger that raises too: refuses (" + str(want) + ")",
          as_authentik(name, src)(Raises(), Raises(), Raises(), Raises(), Raises()), want)
    # The guard is what makes the difference: without it the same error leaves the policy, which authentik answers
    # with "fails" (False), whatever the binding.
    try:
        marker = "# ---- the authentik part ----\n"
        bare = (src.split(marker)[0] + marker if marker in src else "") + "raise RuntimeError('injected outside the guard')\n"
        as_authentik(name, bare)(Req(None), {}, lambda m: None, Logger(), lambda *a, **k: False)
        escaped = False
    except RuntimeError:
        escaped = True
    check(name + ": (outside a guard the error escapes, which authentik answers with fails)", escaped, True)

# ---- review of issue 533: the reset policies use the link's own person, and refuse a plan whose person isn't the link's
class Link:
    def __init__(self, user_id): self.user_id = user_id
class Who:
    def __init__(self, pk): self.pk, self.is_authenticated = pk, pk is not None
class Browser:
    def __init__(self, signed_in=None, plan=None): self.user, self.session = Who(signed_in), {"authentik/flows/plan": plan}
class Accounts:
    active = {5: Person(5, "five"), 7: Person(7, "seven")}
    @classmethod
    def filter(cls, pk, is_active):
        cls.found = cls.active.get(pk) if is_active else None
        return cls
    @classmethod
    def first(cls): return cls.found
import types
for mod in ("authentik", "authentik.core", "authentik.core.models"):
    sys.modules.setdefault(mod, types.ModuleType(mod))
had = getattr(sys.modules["authentik.core.models"], "User", None)
sys.modules["authentik.core.models"].User = type("User", (), {"objects": Accounts})
def reset_step(name, plan, signed_in=None, typing=False):
    """The policy's answer and what it says, as the step's policy, or (typing) as the prompt's check of what was typed."""
    r, said = Req(plan), []
    r.http_request = Browser(signed_in, plan)
    if typing:
        r.context = {"prompt_data": {"password": "x"}}
    return as_authentik(name, policies[name])(r, r.context, said.append, Logger(), lambda *a, **k: False), len(said)
PUT_BACK, OWN = "workforce-reset-link-person", "workforce-reset-own-account"
link, old = Link(5), Person(5, "as it was when the link was made")
p = Plan({"pending_user": old, "is_restored": link})
check("reset link: an ordinary one goes on", (reset_step(PUT_BACK, p)[0], p.context), (True, {"is_restored": link, "pending_user": Accounts.active[5]}))
check("reset link: for the account as it is now", p.context["pending_user"] is Accounts.active[5], True)
check("reset link: its person may choose a password, and it is written", [reset_step(OWN, p, typing=True), reset_step(OWN, p)], [(True, 0)] * 2)
foreign = lambda: Plan({"pending_user": Person(7, "seven"), "extra": 1, "is_restored": link})
p = foreign()
check("reset link: a plan whose person isn't the link's, before the first policy runs: the second refuses, with words, typed or written",
      [reset_step(OWN, p, typing=True), reset_step(OWN, p)], [(False, 1)] * 2)
check("reset link: the first policy sets the link's own person and leaves nothing else",
      (reset_step(PUT_BACK, p)[0], p.context), (True, {"is_restored": link, "pending_user": Accounts.active[5]}))
check("reset link: and then it goes on", [reset_step(OWN, p, typing=True), reset_step(OWN, p)], [(True, 0)] * 2)
p = foreign()
check("reset link: the same with another account signed in, which is ignored", (reset_step(PUT_BACK, p, signed_in=7)[0], p.context["pending_user"].pk,
      reset_step(OWN, p, signed_in=7, typing=True)), (True, 5, (True, 0)))
gone = Accounts.active.pop(5)
check("reset link: a closed or deleted account: nobody, so refused", (reset_step(PUT_BACK, p)[0], "pending_user" in p.context,
      reset_step(OWN, p, typing=True), reset_step(OWN, p, signed_in=7)), (True, False, (False, 1), (False, 1)))
Accounts.active[5] = gone
p = Plan({"pending_user": Person(None, ""), "is_restored": Link(None)})
check("reset link: one with no person of its own is refused", (reset_step(PUT_BACK, p)[0], reset_step(OWN, p)), (True, (False, 1)))
p = Plan({"prompt_data": {"password": "x"}})
check("Change password: the person signed in, and nothing is taken away", (reset_step(PUT_BACK, p, signed_in=7)[0], p.context,
      reset_step(OWN, p, signed_in=7, typing=True)), (True, {"prompt_data": {"password": "x"}}, (True, 0)))
p = Plan({"pending_user": Person(7, "seven")})
check("Change password: the person signed in, named", reset_step(OWN, p, signed_in=7, typing=True), (True, 0))
check("Change password: another account, or nobody signed in: refused", [reset_step(OWN, p, signed_in=5, typing=True),
      reset_step(OWN, p, typing=True), reset_step(OWN, Plan({}), typing=True)], [(False, 1)] * 3)
if had is None:
    del sys.modules["authentik.core.models"].User
else:
    sys.modules["authentik.core.models"].User = had

# ---- the files are Jinja includes: nothing that Jinja would read as its own
for name in ("password-pause.py", "code-tries.py", "password-unchanged.py", "sign-in-code-email-limit.py"):
    src = open(os.path.join(TEMPLATES, name), encoding="utf-8").read()
    check(name + " has no Jinja delimiters", re.findall(r"\{\{|\}\}|\{%|%\}|\{#|#\}", src), [])
bp = open(os.path.join(TEMPLATES, "workforce-app.yaml.j2"), encoding="utf-8").read()
# ---- final review of the controller bundle, findings 1 and 5: the shared code kept once, loaded by name
import symtable, builtins
check("the shared code holds password-pause.py and code-tries.py, and nothing else", SHARED_CODE,
      "".join(open(os.path.join(TEMPLATES, n), encoding="utf-8").read().rstrip("\n") + "\n"
              for n in ("password-pause.py", "code-tries.py")))
LOAD = 'globals().update((k, v) for k, v in wf_shared.items() if k[:3] in ("wf_", "WF_"))\n'
EVALUATOR = {"ak_logger", "ak_message", "ak_is_group_member", "ak_call_policy", "ak_create_event", "ak_user_by",
             "ak_user_has_authenticator", "ak_send_email", "ip_address", "ip_network", "regex_match", "regex_replace",
             "request", "context"}
shared_ns = {}
exec(compile(SHARED_CODE, "workforce-sign-in-code", "exec"), shared_ns)
loading = dict(STATUS_CODE and {"workforce-sign-in-status-code": STATUS_CODE} or {},
               **{k: v for k, v in policies.items() if LOAD in v})
check("the policies that load it", sorted(loading), sorted([
    "workforce-password-throttled", "workforce-network-tightened", "workforce-password-paused", "workforce-password-may-try",
    "workforce-password-right", "workforce-password-not-checked-throttled", "workforce-password-not-checked-network",
    "workforce-client-address", "workforce-sign-in-status-code", "workforce-code-try", "workforce-codes-paused"]))
for name, src in sorted(loading.items()):
    # Every name the policy reads that it doesn't set itself: authentik's, Python's, or the shared code's.
    table = symtable.symtable("def handler(request, context, ak_message, ak_logger, ak_is_group_member):\n"
                              + "\n".join("    " + l for l in src.split("\n")), name, "exec")
    wanted = set()
    def walk(t):
        for c in t.get_children():
            wanted.update(x.get_name() for x in c.get_symbols() if x.is_global())
            walk(c)
    walk(table)
    unknown = sorted(n for n in wanted if n not in EVALUATOR and not hasattr(builtins, n) and n not in shared_ns)
    check(name + ": every name it reads is authentik's, Python's or the shared code's", unknown, [])
    needed = sorted(n for n in wanted if n in shared_ns)
    # Run as authentik runs it, stopped just after the load: each of those names is there.
    probe = src.replace(LOAD, LOAD + "    return [n for n in %r if n not in globals()]\n" % needed, 1)
    check(name + ": once loaded, every shared name it uses is there (%d)" % len(needed),
          as_authentik(name, probe)(Req(None), {}, lambda m: None, Logger(), lambda *a, **k: False), [])
SharedCode.missing = True
for name, want in (("workforce-password-may-try", False), ("workforce-password-paused", True), ("workforce-code-try", True)):
    log = Logger()
    check(name + ": the shared code missing: refuses (" + str(want) + ")",
          as_authentik(name, policies[name])(Req(None), {}, lambda m: None, log, lambda *a, **k: False), want)
    check(name + ": and logs the kind of error", [kw.get("error") for m, kw in log.lines], ["LookupError"])
SharedCode.missing = False

# ---- final review of the controller bundle, findings 2 and 6: while attributes.workforce.recovery_mail_held is set
# (reset-admin.sh, or the controller's recovery, after admin's password and recovery mailbox were both lost), the
# sign-in server itself makes no reset link for the account: the recovery flow's policy refuses it, whatever the
# application's version. Anything there but an absent or null value holds, as the application's own check
# (AuthentikRecovery.mailResetHeld); a "workforce" attribute that isn't a mapping holds nothing.
def recovery_link_for(attributes, username="admin", superuser=False, admins=False, kind="internal"):
    user = types.SimpleNamespace(username=username, type=kind, is_superuser=superuser, attributes=attributes)
    req = types.SimpleNamespace(user=user, context={})
    log = Logger()
    got = as_authentik("workforce-recovery-staff-only", policies["workforce-recovery-staff-only"])(
        req, {}, lambda m: None, log, lambda u, name=None: admins)
    return got, [kw.get("error") for m, kw in log.lines]
HELD = {"recovery": "0b8f9c1e-3d0a-4c55-9a43-7f1d2e6b5a10", "at": "2026-11-15T10:00:00.000000Z"}
check("recovery link: an ordinary account", recovery_link_for({}), (True, []))
check("recovery link: admin, no hold", recovery_link_for({"workforce": {"phone": "x"}}), (True, []))
check("recovery link: admin while resets by email are held: refused", recovery_link_for({"workforce": {"recovery_mail_held": HELD}}),
      (False, []))
check("recovery link: any value but null holds", recovery_link_for({"workforce": {"recovery_mail_held": False}}), (False, []))
check("recovery link: null holds nothing", recovery_link_for({"workforce": {"recovery_mail_held": None}}), (True, []))
check("recovery link: a workforce attribute that isn't a mapping holds nothing", recovery_link_for({"workforce": "x"}), (True, []))
check("recovery link: no attributes at all", recovery_link_for(None), (True, []))
check("recovery link: still never for authentik's admins", recovery_link_for({}, admins=True), (False, []))
check("recovery link: or a superuser", recovery_link_for({}, superuser=True), (False, []))

print("password pause self-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
