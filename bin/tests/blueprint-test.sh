#!/usr/bin/env bash
# Self-test for the Workforce authentik blueprint's sign-in rules (ADR-0039 and its security review): plain text
# checks on the template, no authentik needed. Hermetic.
#   ./bin/tests/blueprint-test.sh      exit 0 = all pass
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$HERE/../../ansible/roles/authentik/templates/workforce-app.yaml.j2"

PY_RC=0
python3 -I - "$T" <<'PY' || PY_RC=1
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
entries = re.split(r"\n  - ", text)
passed = failed = 0

def check(name, ok):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
        print("FAIL:", name)

def binding(target, stage):
    """The text of the flowstagebinding entry for this target and stage key, or ''."""
    for e in entries:
        if "flowstagebinding" in e and target in e and ("stage: !KeyOf " + stage) in e:
            return e
        if "flowstagebinding" in e and target in e and ("[name, " + stage + "]") in e:
            return e
    return ""

def order(e):
    m = re.search(r"order:\s*(\d+)", e)
    return int(m.group(1)) if m else None

# Finding 1: neither enrolment nor a password reset signs anyone in; both go on to the ordinary sign-in.
for flow in ("wf-enrollment-flow", "wf-recovery-flow"):
    b = binding(flow, "wf-enrollment-login")
    check(flow + ": its sign-in binding is removed", "state: absent" in b)
    check(flow + ": then the ordinary sign-in", order(binding(flow, "wf-to-sign-in")) is not None)

# Finding 6: the wrong-tries lock comes before the password (20), after the account is identified (10).
lock = binding("default-authentication-flow", "wf-too-many-tries-stage")
check("the lock is before the password", lock and 10 < order(lock) < 20)
codes_lock = binding("default-authentication-flow", "wf-too-many-tries-codes")
check("and again before the code step", codes_lock and order(codes_lock) < 30)

# Workforce issue 462 review of 15 November 2026, finding 1: the password stage checks a password with exactly one
# hash for a real name and for one nobody has. authentik 2026.8.5's TokenBackend hashes again for an unknown name only
# (an oracle for which names exist), so it is never among the backends.
pw_stage = next((e for e in entries if "authentik_stages_password.passwordstage" in e
                 and "name: default-authentication-password" in e), "")
check("the password stage is restated", "authentik.core.auth.InbuiltBackend" in pw_stage)
check("without TokenBackend (an extra hash for unknown names only)",
      "authentik.core.auth.TokenBackend" not in pw_stage)

# Finding 7: the emergency administrator's skip decides alone (authentik's default policy is also bound there).
step = binding("default-authentication-flow", "default-authentication-mfa-validation")
check("the code step's policies must all pass", "policy_engine_mode: all" in step)

# Finding 31: the skip is only while the emergency administrator has no authenticator app.
skip = next((e for e in entries if "id: wf-not-emergency" in e), "")
check("the skip asks about an authenticator app", "TOTPDevice" in skip and "confirmed=True" in skip)
check("its own app page is for it alone",
      any("workforce-emergency-authenticator-app" in e and "flow" in e for e in entries)
      and any("wf-emergency-app-flow" in e and "wf-only-emergency" in e for e in entries))

# Finding 17: people can't change their own username (nor their email: ADR-0017).
settings = next((e for e in entries if "name: default-user-settings }" in e), "")
check("no username field in the user's own settings", "field-username" not in settings and "field-email" not in settings)

# Second review, finding 1: authentik's first-run page refuses everyone (and the gateway doesn't route it).
# A flow needs ANY one of its policies by default, and authentik's own first-run policy passes on a fresh install,
# so the flow itself must need a superuser and ALL of its policies (third review).
first_run_flow = next((e for e in entries if "model: authentik_flows.flow\n" in e and "slug: initial-setup" in e), "")
check("the first-run flow needs a superuser", "authentication: require_superuser" in first_run_flow)
check("and all of its policies", "policy_engine_mode: all" in first_run_flow)
check("and is made here, not found (either blueprint may run first)", "id: wf-first-run-flow" in first_run_flow
      and all(k in first_run_flow for k in ("name: default-oobe-setup", "designation: stage_configuration")))
first_run = next((e for e in entries if "policybinding" in e and "wf-no-first-run" in e), "")
check("the first-run page refuses everyone", "target: !KeyOf wf-first-run-flow" in first_run)
check("its policy says no", any("id: wf-no-first-run" in e and "return False" in e for e in entries))

# Any refusing policy we bind on a gate must not be outvoted: its target needs all of its policies to pass.
for e in entries:
    if "policybinding" in e and ("wf-no-first-run" in e or "wf-password-may-try" in e or "wf-password-unchanged" in e
                                 or "wf-code-checked" in e):
        m = re.search(r"target: !KeyOf ([\w-]+)", e)
        target = next((t for t in entries if m and ("id: " + m.group(1) + "\n") in t), "")
        check("the target of a refusing binding needs all its policies (%s)" % (m.group(1) if m else "?"),
              "policy_engine_mode: all" in target)

# Second review, finding 6, and its third review: the lock is checked on every password sent, not once per
# sign-in. The password stage runs only while the account isn't locked (re-checked on every request to it)...
pw = binding("default-authentication-flow", "default-authentication-password")
check("the password step is re-checked on every try", "re_evaluate_policies: true" in pw and order(pw) == 20)
check("all of its policies must pass", "policy_engine_mode: all" in pw)
check("one of them: may try (issue 462), a yes for go on, never negated (issue 474 review, finding 2)",
      any("policybinding" in e and "target: !KeyOf wf-password-binding" in e and "policy: !KeyOf wf-password-may-try" in e
          and "negate" not in e and "failure_result: false" in e for e in entries))
check("the old negated policy is removed (its binding goes with it)",
      any("name: workforce-password-try }" in e and "state: absent" in e for e in entries)
      and not any("id: wf-password-try\n" in e for e in entries))
# ... and nothing goes past it without a password checked in this sign-in (a skipped password step refuses).
guard = binding("default-authentication-flow", "wf-password-not-checked-stage")
check("no password checked, no further", guard and 22 < order(guard) < 25 and "re_evaluate_policies: true" in guard)
guard_policy = next((e for e in entries if "id: wf-password-not-checked\n" in e), "")
check("decided by the password stage's own record", 'plan.context.get("user_backend")' in guard_policy)
check("an error refuses too", any("target: !KeyOf wf-password-not-checked-binding" in e and "failure_result: true" in e
                                  for e in entries))
password = next((e for e in entries if "name: default-authentication-password }" in e), "")
check("a wrong password can be retyped (authentik's default)", "failed_attempts_before_cancel: 5" in password)
# Wrong codes count too; after too many, even a right code doesn't sign anyone in.
after_code = binding("default-authentication-flow", "wf-too-many-tries-after-code")
check("the lock again after the code", after_code and 30 < order(after_code) < 100 and "re_evaluate_policies: true" in after_code)
check("by the wrong codes' own count, an error refusing", any("target: !KeyOf wf-too-many-tries-after-code-binding" in e
      and "policy: !KeyOf wf-codes-paused" in e and "failure_result: true" in e for e in entries))

# Workforce issue 462 (contract 3.1): wrong passwords pause one account on one connection; codes count apart.
def bound(binding_id, policy):
    return next((e for e in entries if "policybinding" in e and "target: !KeyOf " + binding_id + "," in e
                 and "policy: !KeyOf " + policy + " " in e), "")
check("15: the source held, before the password", order(binding("default-authentication-flow", "wf-connection-throttled-stage")) == 15
      and "failure_result: true" in bound("wf-connection-throttled-binding", "wf-password-throttled"))
check("16: the /48 tightened, before the password (contract R.6)", order(binding("default-authentication-flow",
      "wf-network-tightened-stage")) == 16 and "failure_result: true" in bound("wf-network-tightened-binding", "wf-network-tightened"))
check("17: the pair paused, before the password", order(binding("default-authentication-flow", "wf-too-many-tries-stage")) == 17
      and "failure_result: true" in bound("wf-too-many-tries-binding", "wf-password-paused"))
check("21: not checked and the source held: its words", order(binding("default-authentication-flow",
      "wf-connection-throttled-after-stage")) == 21 and bound("wf-connection-throttled-after-binding", "wf-password-not-checked-throttled"))
check("22: not checked and the /48 tightened: its words", order(binding("default-authentication-flow",
      "wf-network-tightened-after-stage")) == 22 and bound("wf-network-tightened-after-binding", "wf-password-not-checked-network"))
right = binding("default-authentication-flow", "wf-password-right-stage")
check("24: the try marked right, after the password and its guard", order(right) == 24 and "re_evaluate_policies: true" in right
      and "evaluate_on_plan: false" in right and bound("wf-password-right-binding", "wf-password-right"))
check("29: wrong codes, before the code step", "failure_result: true" in bound("wf-too-many-tries-codes-binding", "wf-codes-paused"))
check("30: each code typed recorded, never skipping the code step (it passes, an error too)",
      "failure_result: true" in bound("wf-code-step-binding", "wf-code-try"))
# Workforce issue 347: the sign-in server limits code emails. Its two policies sit on the code step, before
# workforce-code-try (3), re-checked on every request to it; their guards and bindings answer yes on an error (checked
# below for every policy), so they can never skip it. code-email-limit-test.sh tests the logic, authentik-lock-e2e.sh
# runs it all live.
ready_b, limit_b, try_b = (bound("wf-code-step-binding", k) for k in ("wf-email-code-ready", "wf-code-email-limit", "wf-code-try"))
check("347: on the code step, in this order: the email method made (1), the limit (2), the code tried recorded (3)",
      (order(ready_b), order(limit_b), order(try_b)) == (1, 2, 3))
check("347: which is re-checked on every request", order(step) == 30 and "re_evaluate_policies: true" in step
      and "evaluate_on_plan: false" in step)
limit_p = next((e for e in entries if "id: wf-code-email-limit\n" in e), "")
check("347: the limit includes its decision, and nothing else does", "{% include 'sign-in-code-email-limit.py' %}" in limit_p
      and text.count("{% include 'sign-in-code-email-limit.py' %}") == 1)
limit_ak = limit_p.split("# ---- the authentik part ----\n")[-1]
check("347: any error holds the email back before the guard answers",
      "\n            except Exception:\n                wf_hold(challenges)\n                wf_note(challenges, {\"sent\": False, "
      "\"reason\": \"error\"," in limit_ak and "\n                raise\n        except Exception as wf_error:\n" in limit_ak)
check("468: the limit and the count of wrong codes know nothing of each other: no reputation point taken or given back, no "
      "shared code", not any(w in limit_p for w in ("update_score", "eputation", "workforce-sign-in-code", "wf_code_try", "wf_shared")))
validate = next((e for e in entries if "name: default-authentication-mfa-validation }" in e), "")
check("347: authentik's own email set-up step (no limit possible) is never offered", "not_configured_action: deny" in validate)
ready_p = next((e for e in entries if "id: wf-email-code-ready\n" in e), "")
claim = next((e for e in entries if "id: workforce-invite-scope\n" in e), "")
made_here = re.search(r'made_here = "([^"]+)"', ready_p)
check("347: a method made before any code was typed is never taken for one set up by typing it",
      bool(made_here) and 'exclude(\n            name="%s")' % made_here.group(1) in claim)
check("347: it is made from the account as the primary database has it now, never as the sign-in remembers it",
      'User.objects.using("default").filter(pk=getattr(request.user, "pk", None), is_active=True)' in ready_p
      and "request.user.email" not in ready_p and ready_p.count("request.user") == 1)
confirm = next((e for e in entries if "id: wf-confirm-by-email-binding\n" in e), "")
check("347: the authenticator-app page's email code counts towards the same limit",
      order(confirm) == 10 and "re_evaluate_policies: true" in confirm and bound("wf-confirm-by-email-binding", "wf-code-email-limit"))
for flow, deny_at, gate_id, gate_at in (("default-authentication-flow", 32, "wf-login-binding", 100),
                                        ("wf-authenticator-app-flow", 15, "wf-app-qr-code-binding", 20)):
    b = binding(flow, "wf-no-code-checked-stage")
    check("347: %s: no code checked, no further: %d, with words" % (flow, deny_at), order(b) == deny_at
          and "re_evaluate_policies: true" in b and "evaluate_on_plan: false" in b)
    g = next((e for e in entries if "id: " + gate_id + "\n" in e), "")
    gb = bound(gate_id, "wf-code-checked")
    check("347: %s: and %d only with a yes" % (flow, gate_at), order(g) == gate_at and "re_evaluate_policies: true" in g
          and "evaluate_on_plan: false" in g and "failure_result: false" in gb and order(gb) == 0)
check("347: at the login, asked before the check that records a completed sign-in",
      order(bound("wf-login-binding", "wf-code-checked")) < order(bound("wf-login-binding", "wf-password-unchanged")))
for key in ("wf-no-code-checked", "wf-code-checked"):
    e = next((x for x in entries if "id: " + key + "\n" in x), "")
    check("347: " + key + ": decided by the code step's own record", '(plan.context.get("auth_method_args") or {}).get("mfa_devices")' in e)
check("347: its words", "We couldn’t check your sign-in code. Please sign in again." in
      next((e for e in entries if "id: wf-no-code-checked-stage\n" in e), ""))

check("the old locks are removed", all(any(k in e and "state: absent" in e for e in entries) for k in
      ("name: workforce-too-many-tries }", "name: workforce-too-many-tries-by-account }")))
for key in ("wf-password-paused", "wf-password-may-try", "wf-password-right", "wf-code-try", "wf-codes-paused"):
    policy = next((e for e in entries if "id: " + key + "\n" in e), "")
    body = "\n".join(l for l in policy.splitlines() if not l.strip().startswith("#"))
    check(key + ": authentik's reputation score isn't read", "Reputation" not in body and "update_score" not in body)
    check(key + ": the address is authentik's own, through wf_ak_subject", "wf_ak_subject(request)" in body
          or "wf_ak_decide(request)" in body)
try_policy = next((e for e in entries if "id: wf-password-may-try\n" in e), "")
check("a try is recorded only for a request the stage checks", "wf_password_request(http.method, http.data)" in try_policy)
check("under the try's locks (the connection's, its /48's unless proven, the pair's)",
      "wf_ak_lock(cursor, *wf_ak_try_locks(account, conn, proven))" in try_policy
      and "proven = wf_ak_proven_now(conn, cfg, timezone.now().timestamp())" in try_policy)
pp = open(sys.argv[1].replace("workforce-app.yaml.j2", "password-pause.py"), encoding="utf-8").read()
check("the /48's lock, between the connection's and the pair's (review finding 4)",
      'return (WF_LOCK_CONN, "conn:" + conn), net, (WF_LOCK_PAIR, "pair:" + account + "|" + conn)' in pp
      and 'net = (WF_LOCK_NET, "net:" + wf_network_key(conn)) if ":" in conn and not proven else None' in pp)
check("in one transaction", "transaction.atomic" in try_policy)
ident = next((e for e in entries if "name: default-authentication-identification }" in e), "")
check("a name nobody has goes on like a real one", "pretend_user_exists: true" in ident)
check("the password step shows every name as typed (review finding 1)", "show_matched_user: false" in ident)
# Fix round (contract 3.8): a pause and a throttle each have their own words, the same for any name.
pause_words = "Too many wrong passwords for this name, from this connection. Wait 15 minutes, then try again."
throttle_words = "Too many wrong passwords from this connection. Wait 15 minutes, or use another connection"
network_words = "Too many wrong passwords from this network. Wait 15 minutes, or use another connection"
for stage, words in (("wf-too-many-tries-stage", pause_words), ("wf-password-not-checked-stage", pause_words),
                     ("wf-connection-throttled-stage", throttle_words), ("wf-connection-throttled-after-stage", throttle_words),
                     ("wf-network-tightened-stage", network_words), ("wf-network-tightened-after-stage", network_words)):
    e = next((x for x in entries if "id: " + stage + "\n" in x), "")
    check(stage + ": its words", words in " ".join(e.split()))
for key in ("wf-password-throttled", "wf-password-not-checked-throttled", "wf-network-tightened", "wf-password-not-checked-network"):
    policy = next((e for e in entries if "id: " + key + "\n" in e), "")
    check(key + ": the address is authentik's own, through wf_ak_decide", "wf_ak_decide(request)" in policy)
check("the source's and the network's words win over the pair's (an unlock lifts only the pair)",
      'decision["rule"] == "network"' in next((e for e in entries if "id: wf-network-tightened\n" in e), "")
      and 'decision["source"] and' in next((e for e in entries if "id: wf-password-throttled\n" in e), ""))
# Contract R.7: the sign-in status code is bound nowhere (never part of a sign-in), logs no execution, catches every
# error, and the decisions never read an account attribute (the application's credential can write those).
status = next((e for e in entries if "id: wf-sign-in-status-code\n" in e), "")
check("the status code: present, its execution not logged", "execution_logging: false" in status
      and "return wf_ak_status_answer(request)" in status and 'return {"v": 1, "known": False, "why": "error"}' in status)
check("bound nowhere", not any("policybinding" in e and "wf-sign-in-status-code" in e for e in entries))
check("no decision reads the old unlock attribute", "password_unlocked_at" not in pp.split("# ---- the sign-in status interface")[0]
      .split("def wf_marker")[0] and "attributes" not in pp.split("def wf_ak_marker")[1].split("def ")[0])
signed = next((e for e in entries if "id: wf-codes-paused\n" in e), "")
check("a completed sign-in (password and code) is left in the plan at 31, never recorded there (contract R.2; issue 494)",
      "if marked and not paused and wf_signs_in(person, plan):" in signed
      and "plan.context[WF_PLAN_SIGNED] = wf_signed_note(pk, conn, address)" in signed and "WF_SIGNED," not in signed)
check("and only the login step's own check records one", [m.group(1) for e in entries for m in
      [re.search(r"\n    id: ([\w-]+)\n", "\n" + e)] if m and '"WF_SIGNED"]' in e] == ["wf-password-unchanged"])
# Contract 3.9: authentik's user-settings page can't write attributes.workforce (only the name and locale fields).
settings_stage = next((e for e in entries if "name: default-user-settings }" in e), "")
check("the user's own settings have only authentik's name and locale fields (attributes.settings.locale)",
      re.findall(r"\[name, (default-user-settings-field-[a-z]+)\]", settings_stage)
      == ["default-user-settings-field-name", "default-user-settings-field-locale"])
probe = next((e for e in entries if "id: wf-client-address-flow\n" in e), "")
check("the address check: a flow anyone may open, with no stages", "authentication: none" in probe
      and not any("flowstagebinding" in e and "wf-client-address-flow" in e for e in entries))
check("whose one policy always refuses with the address", bound("wf-client-address-flow", "wf-client-address-policy")
      and any("id: wf-client-address-policy" in e and "return False" in e and "workforce-client-address=" in e for e in entries))

# Workforce issue 474: a sign-in held between the password step and the login can't finish once the password changed.
seen_b = bound("wf-password-right-binding", "wf-password-seen")
check("474: 24 records what the password step saw (an error refuses there)",
      order(right) == 24 and "order: 1," in seen_b and "failure_result: true" in seen_b and "negate" not in seen_b)
check("474: before the code step, the only stage that could replace the plan's account",
      order(right) < order(binding("default-authentication-flow", "default-authentication-mfa-validation")) == 30)
seen_p = next((e for e in entries if "id: wf-password-seen\n" in e), "")
seen_ak = "\n".join(l for l in seen_p.split("---- the authentik part ----")[-1].splitlines() if not l.strip().startswith("#"))
check("474: from the flow plan's account (the backend's own, as checked), never the database",
      'person = plan.context.get("pending_user")' in seen_ak and 'getattr(person, "password", None)' in seen_ak
      and "objects" not in seen_ak)
check("474: recorded once, only once a password was checked, and it refuses only on an error",
      'not plan.context.get("user_backend") or WF_PLAN_SEEN in plan.context' in seen_ak
      and "return True" not in seen_ak.split("except Exception")[0])
replaced_p = next((e for e in entries if "id: wf-password-replaced\n" in e), "")
check("474: the check compares with the account as the primary database has it now",
      'User.objects.using("default").filter(pk=seen["pk"]).values_list("pk", "password", "is_active").first()' in replaced_p
      and "return wf_password_replaced(seen, pending_pk, current) is not None" in replaced_p)
check("474: no flow plan refuses", "if plan is None:\n                return True" in replaced_p)
for key in ("wf-password-seen", "wf-password-replaced"):
    e = next((x for x in entries if "id: " + key + "\n" in x), "")
    check("474: " + key + " includes the rule", "{% include 'password-unchanged.py' %}" in e)
deny_474 = binding("default-authentication-flow", "wf-password-replaced-stage")
check("474: 99, just before the login, re-checked when reached, an error refusing", order(deny_474) == 99
      and "re_evaluate_policies: true" in deny_474 and "evaluate_on_plan: false" in deny_474
      and "failure_result: true" in bound("wf-password-replaced-binding", "wf-password-replaced"))
login_b = binding("default-authentication-flow", "default-authentication-login")
check("474: the login step's own binding: 100, re-checked when reached, all its policies",
      order(login_b) == 100 and "re_evaluate_policies: true" in login_b and "evaluate_on_plan: false" in login_b
      and "policy_engine_mode: all" in login_b and "id: wf-login-binding\n" in login_b)
login_pb = bound("wf-login-binding", "wf-password-unchanged")
check("474: the same comparison there, as a yes for sign in, never negated (review finding 1)",
      bool(login_pb) and "negate" not in login_pb and "failure_result: false" in login_pb)
check("474: the negated binding it replaces is removed", "state: absent" in bound("wf-login-binding", "wf-password-replaced"))
unchanged_p = next((e for e in entries if "id: wf-password-unchanged\n" in e), "")
check("474: workforce-password-unchanged: the same comparison, answered the other way round",
      'User.objects.using("default").filter(pk=seen["pk"]).values_list("pk", "password", "is_active").first()' in unchanged_p
      and "return wf_password_replaced(seen, pending_pk, current) is None" in unchanged_p
      and "if not unchanged():\n                return False" in unchanged_p
      and "if plan is None:\n                return False" in unchanged_p
      and "{% include 'password-unchanged.py' %}" in unchanged_p)
check("494: the record comes after the comparison, which is made again before the sign-in goes on",
      0 < unchanged_p.find("if not unchanged():\n                return False") < unchanged_p.find('"WF_SIGNED"]')
      < unchanged_p.find("still = unchanged()") and unchanged_p.count("return True") == 1
      and "            return unchanged()\n        except Exception as wf_error:" in unchanged_p)
others = [order(e) for e in entries if "flowstagebinding" in e and "slug, default-authentication-flow]" in e
          and "state: absent" not in e and e not in (deny_474, login_b)]
check("474: nothing else between the check and the login", bool(others) and max(others) < 99)
words_474 = " ".join(next((x for x in entries if "id: wf-password-replaced-stage\n" in x), "").split())
check("474: authentik's own words for a wrong password, whatever the reason",
      "deny_message: >- Invalid password. Please sign in again." in words_474
      and not any(w in words_474.lower() for w in ("changed", "account", "admin", "exist", "reset")))
check("474: no other flow here signs anyone in (enrolment and reset links don't)",
      not any("flowstagebinding" in e and "state: absent" not in e and "slug, default-authentication-flow]" not in e
              and any(s in e for s in ("wf-enrollment-login", "default-authentication-login", "userloginstage"))
              for e in entries))

# Second review of the controller bundle, findings 1 and 6: whoever chooses the emergency administrator's password
# (a reset link, the change-password page) needs at least 16 characters zxcvbn rates hard to guess; authentik's own
# change-password page, with authentik's 8-character rule, refuses that account.
strong = next((e for e in entries if "id: wf-emergency-password\n" in e), "")
check("the emergency password rule: at least 16 characters", "len(password) < 16" in strong)
check("and zxcvbn's score of 3 or more", '["score"] < 3' in strong)
prompt = next((e for e in entries if "id: wf-new-password-prompt" in e), "")
check("on the reset and change-password pages", "- !KeyOf wf-emergency-password" in prompt
      and any("id: wf-recovery-flow" in e for e in entries) and binding("wf-recovery-flow", "wf-new-password-prompt")
      and binding("wf-password-change-flow", "wf-new-password-prompt"))
check("authentik's own change-password page refuses it", any("policybinding" in e and "target: !KeyOf wf-default-password-change" in e
                                                           and "policy: !KeyOf wf-emergency-not-here" in e for e in entries)
      and any("id: wf-default-password-change\n" in e and "slug: default-password-change }" in e and "state: created" in e
              for e in entries))

# Workforce issue 533: a new password that is easy to guess is refused, not only a short one, wherever a person chooses
# one here; nothing asks the internet, and a password in use is never looked at. What the rules answer is tried on the
# pinned image (bin/tests/authentik-policies-e2e.sh) and on the live pages (bin/tests/authentik-lock-e2e.sh, 9b).
rule = next((e for e in entries if "id: wf-password-policy\n" in e), "")
rule_set = dict(re.findall(r"\n      (\w+): ([^\n]+)", rule))
check("533: authentik's own strength check is on", rule_set.get("check_zxcvbn") == "true")
check("533: its threshold is 2: authentik passes only a score above it, so 3 or 4 of 4", rule_set.get("zxcvbn_score_threshold") == "2")
check("533: today's length rule stays: at least 10 characters, in the same words", rule_set.get("check_static_rules") == "true"
      and rule_set.get("length_min") == "10" and rule_set.get("error_message") == "Use at least 10 characters.")
check("533: haveibeenpwned stays off, in every password rule here (a server may have no internet)",
      re.findall(r"check_have_i_been_pwned: (\w+)", text) == ["false"] and not re.search(r"https?://[^\s{]*pwned", text))
why = next((e for e in entries if "id: wf-password-hard-to-guess\n" in e), "")
check("533: the pages' rule asks that policy, and accepts only what it accepts, with the person known at the same score",
      'rule = PasswordPolicy.objects.get(name="workforce-password-policy")\n            answer = rule.passes(request)\n' in why
      and 'if answer.passing and found["score"] > rule.zxcvbn_score_threshold:\n                return True' in why
      and why.count("return True") == 1)
check("533: a short one gets the length rule's own words", "if len(password) < rule.length_min:\n"
      "                ak_message(rule.error_message)\n                return False" in why)
check("533: it knows the name typed on the page, the invitation's name and email, the account's name, sign-in name and "
      "email, and the page's title",
      all(x in why for x in ('typed.get("name")', 'invited.get("name")', 'invited.get("email")', 'request.user, "name"',
                             'request.user, "username"', 'request.user, "email"', 'brand, "branding_title"')))
said = re.findall(r'": ([^"]+)"', why)
check("533: one thing said: what is wrong and how to make it better, never a score or the tool's name",
      why.count("ak_message(") == 2 and len(said) >= 8 and "Try three or four words that have nothing to do with you or with each other." in why
      and not any(re.search(r"score|zxcvbn|entropy|dictionary|/4|out of", x) for x in said))
chosen_on = [e for e in entries if "promptstage" in e.split("\n")[0] and "- !KeyOf wf-prompt-password\n" in e]
check("533: both pages where a person chooses a password (an invitation's; a reset link's and the account menu's) ask it first",
      len(chosen_on) == 2 and all("validation_policies:\n        - !KeyOf wf-password-hard-to-guess" in e for e in chosen_on))
check("533: and nothing else does: no sign-in looks at the password somebody already has",
      [e for e in entries if re.search(r"!KeyOf wf-password-(policy|hard-to-guess)\b", e)] == chosen_on
      and not any("policybinding" in e and re.search(r"workforce-password-(policy|hard-to-guess)", e) for e in entries))
asked = next((e for e in entries if "id: wf-prompt-password\n" in e), "")
check("533: the page says beforehand what works", "sub_text: At least %s characters, and hard to guess. Three or four words" % rule_set.get("length_min") in asked)

# Workforce issue 474 review, findings 1 and 2: in authentik 2026.8.5 an ordinary error in an expression policy is
# "fails" (failure_result covers PolicyException only) and a negated binding turns that into "passes". So: no binding
# is negated, and every policy bound here (or checking a typed password) keeps its own code in one guard whose except
# answers, written out, the value that refuses on every binding it has: True on a deny stage's binding or the code
# step's (a step that must run), False on a gate (a flow, the password and login steps) or a password check. Each of
# its bindings' failure_result says the same.
check("no binding is negated", not any("policybinding" in e and "negate:" in e for e in entries))
ids = {}
for e in entries:
    m = re.search(r"\n    id: ([\w-]+)\n", "\n" + e)
    if m:
        ids[m.group(1)] = e
deny_stages = set(k for k, e in ids.items() if e.startswith("model: authentik_stages_deny.denystage"))
MUST_RUN = {"wf-code-step-binding", "wf-confirm-by-email-binding"}
def refusing_for_target(key):
    e = ids.get(key, "")
    m = re.search(r"stage: !KeyOf ([\w-]+)", e)
    if "flowstagebinding" in e and m and m.group(1) in deny_stages:
        return True
    return key in MUST_RUN
want = {}   # policy key or name -> the refusing value
for e in entries:
    if "policybinding" in e and "state: absent" not in e:
        tm, pm = re.search(r"target: !KeyOf ([\w-]+)", e), re.search(r"policy: !KeyOf ([\w-]+)", e)
        if not (tm and pm):
            check("a binding names its target and policy by key: " + e.split("\n")[0], False)
            continue
        v = refusing_for_target(tm.group(1))
        check("%s on %s: one refusing value for all its bindings" % (pm.group(1), tm.group(1)), want.setdefault(pm.group(1), v) == v)
        fr = re.search(r"failure_result: (true|false)", e)
        check("%s on %s: failure_result says the same as its guard" % (pm.group(1), tm.group(1)),
              (fr.group(1) == "true" if fr else False) == v)
for e in entries:
    for m in re.finditer(r"- !KeyOf ([\w-]+)", e.split("validation_policies:")[1] if "validation_policies:" in e else ""):
        want.setdefault(m.group(1), False)
# authentik's own policies on the password and code steps (its default flow binds them; restated here by name).
for name in ("default-authentication-flow-password-stage", "default-authentication-flow-authenticator-validate-stage"):
    want[name] = True
CONSTANT = {"wf-no-first-run"}   # "return False" and nothing else: nothing to fail
guarded = 0
for e in entries:
    if "authentik_policies_expression.expressionpolicy" not in e or "state: absent" in e:
        continue
    key = (re.search(r"\n    id: ([\w-]+)\n", "\n" + e) or [None, None])[1]
    name = re.search(r"\n      name: ([\w-]+)\n", e).group(1)
    if key in ("wf-sign-in-status-code", "wf-sign-in-code"):
        continue   # bound nowhere (checked above and below); the status code has its own try/except, the shared code none
    if key in CONSTANT:
        check(key + ": a constant refusal", e.rstrip().endswith("expression: |\n        return False"))
        continue
    v = want.get(key, want.get(name))
    check(name + ": bound or used, with a refusing value", v is not None)
    body = e.split("expression: |\n", 1)[1]
    own = body.split("# ---- the authentik part ----\n", 1)[-1]
    lines = []
    for l in own.split("\n"):
        if l and not l.startswith("        "):
            break   # the entry's own end (a comment or the next key follows)
        lines.append(l)
    while lines and lines[-1] == "":
        lines.pop()
    check(name + ": its own code is one guard", lines[0] == "        try:"
          and all(l == "" or l.startswith("            ") for l in lines[1:-7]) and lines[-7] == "        except Exception as wf_error:"
          and sum(1 for l in lines if l.startswith("        ") and not l.startswith("         ")) == 2)
    check(name + ": whose except answers the refusing value (%s), whatever its log line does" % v,
          lines[-6:] == ["            try:",
                         '                ak_logger.warning("workforce: an error in a sign-in policy, so it refuses", policy="%s",' % name,
                         # Final review, finding 7: the kind of error only, never its text (which may quote values).
                         '                                  error=type(wf_error).__name__)',
                         "            except Exception:", "                pass", "            return %s" % v])
    guarded += 1
check("every guarded policy counted (30)", guarded == 30)
# Review of issue 533, defence in depth: a reset link sets the password of its own person only (the template says how).
def bound(step, policy):
    """The policy is bound to that step of the recovery flow, which runs its policies on every request and needs them all."""
    return ("re_evaluate_policies: true, policy_engine_mode: all" in ids.get(step, "") and "target: !KeyOf wf-recovery-flow" in ids.get(step, "")
            and [e for e in entries if "policybinding" in e and "target: !KeyOf %s, policy: !KeyOf %s }" % (step, policy) in e and "state: absent" not in e] != [])
check("reset link: its own person is set before the page asks for a password", bound("wf-reset-prompt-binding", "wf-reset-link-person")
      and "stage: !KeyOf wf-new-password-prompt" in ids["wf-reset-prompt-binding"])
check("reset link: and checked again before the password is written", bound("wf-reset-write-binding", "wf-reset-own-account")
      and "stage: !KeyOf wf-password-write" in ids["wf-reset-write-binding"])
check("reset link, and Change password: a new password is accepted only for the right account",
      re.search(r"- !KeyOf wf-reset-own-account$", ids["wf-new-password-prompt"].split("validation_policies:")[1], re.M) is not None)
check("no guard logs an error's text (finding 7)", "str(wf_error)" not in text)

# Final review of the controller bundle, findings 1 and 5: authentik 2026.8.5 runs each policy of a binding in the
# request's own thread and sends its result (a pickled PolicyResult, which carries the binding and with it the policy's
# whole expression) down a pipe before anything reads it, so a result over 64 KiB blocks that thread for good: a hung
# sign-in, and enough of them leave authentik answering nobody. Every expression is measured here as Ansible's Jinja
# renders it (its includes put in); each must stay at 32 KiB or less, leaving the rest of the pipe for the binding, the
# messages and the log lines (about 1.5 to 3 KB measured live). authentik-lock-e2e.sh measures the pickled results.
import os
TEMPLATES = os.path.dirname(sys.argv[1])
def rendered_expression(e):
    """The expression of this entry as authentik holds it (YAML's indent removed, the includes put in)."""
    out = []
    for l in e.split("expression: |\n", 1)[1].split("\n"):
        inc = re.match(r"\{% include '([\w.-]+)' %\}$", l)
        if inc:
            out.extend(open(os.path.join(TEMPLATES, inc.group(1)), encoding="utf-8").read().rstrip("\n").split("\n"))
        elif l.startswith("{%"):
            continue
        elif l.startswith("        ") or l == "":
            out.append(l[8:])
        else:
            break
    return "\n".join(out).rstrip("\n") + "\n"
LIMIT = 32 * 1024
SHARED = "wf-sign-in-code"
sizes = {}
for e in entries:
    if "authentik_policies_expression.expressionpolicy" in e and "state: absent" not in e:
        key = (re.search(r"\n    id: ([\w-]+)\n", "\n" + e) or [None, None])[1] \
            or re.search(r"\n      name: ([\w-]+)\n", e).group(1)
        sizes[key] = len(rendered_expression(e).encode("utf-8"))
print("expression sizes (bytes, largest first):", sorted(sizes.items(), key=lambda kv: -kv[1])[:4])
for key, size in sorted(sizes.items()):
    if key != SHARED:
        check("%s: its expression is %d bytes, at most %d (the 64 KiB pipe, findings 1 and 5)" % (key, size, LIMIT), size <= LIMIT)
# The shared code is kept once, in a policy that is never bound (so never run as a policy, and never sent down a
# pipe): every policy that needs it loads it by name, inside its guard (an error there refuses like any other).
shared = ids.get(SHARED, "")
check("the shared sign-in code is kept once, in workforce-sign-in-code", "name: workforce-sign-in-code\n" in shared
      and "execution_logging: false" in shared and "{% include 'password-pause.py' %}\n{% include 'code-tries.py' %}\n" in shared
      and "# ---- the authentik part" not in shared)
check("which is bound nowhere", not any("policybinding" in e and SHARED in e for e in entries)
      and not any(SHARED in e for e in entries if "validation_policies:" in e))
check("and no other entry includes password-pause.py or code-tries.py", [k for k, e in ids.items() if k != SHARED
      and ("include 'password-pause.py'" in e or "include 'code-tries.py'" in e)] == [])
LOAD = ('''            from authentik.policies.expression.models import ExpressionPolicy as WfShared
            wf_shared = dict()
            exec(WfShared.objects.get(name="workforce-sign-in-code").expression, wf_shared)
            globals().update((k, v) for k, v in wf_shared.items() if k[:3] in ("wf_", "WF_"))
''')
loaders = sorted(k for k, e in ids.items() if LOAD in e)
check("the policies that use it load it, as the first thing inside their guard: %s" % loaders,
      loaders == sorted(["wf-password-throttled", "wf-network-tightened", "wf-password-paused", "wf-password-may-try",
                         "wf-password-right", "wf-password-not-checked-throttled", "wf-password-not-checked-network",
                         "wf-client-address-policy", "wf-sign-in-status-code", "wf-code-try", "wf-codes-paused"])
      and all(("        try:\n" + LOAD) in re.sub(r"\n            # [^\n]*", "", ids[k]) for k in loaders))

# Workforce issue 502: the brand is made authentik's default one, only when no brand is the default yet (authentik refuses
# a second default brand, which fails the whole blueprint where an organisation made its own the default); every brand
# entry finds it by its (unique) domain alone, never by `default` too, which fails the whole blueprint where the brand
# was made first and not the default.
brands = [e for e in entries if e.startswith("model: authentik_brands.brand")]
check("three brand entries, all found by domain authentik-default alone",
      len(brands) == 3 and all(re.search(r"identifiers:\n      domain: authentik-default\n    (attrs|conditions):", e) for e in brands))
check("only the second sets default, and only when no brand is the default yet",
      [("default: true" in e) for e in brands] == [False, True, False]
      and "conditions:\n      # The condition default-brand.yaml uses: only when no brand is the default yet.\n"
          "      - !Condition [NOR, !Find [authentik_brands.brand, [default, True]]]\n    attrs:\n      default: true" in brands[1]
      and brands[1].rstrip().endswith("default: true"))
check("the recovery flow is set on it after the flow is defined",
      "flow_recovery: !KeyOf wf-recovery-flow" in brands[2] and text.index("id: wf-recovery-flow") < text.index(brands[2]))

print("blueprint self-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY

# Outside the blueprint: the gateway, the converge and the operator's recovery (second review).
REPO="$HERE/../.."
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
for f in "$REPO"/gateway/Caddyfile "$REPO"/gateway/Caddyfile.duckdns "$REPO"/gateway/Caddyfile.localca; do
  auth="$(awk '/^\{\$AUTH_HOSTNAME\}/{on=1} on{print} on&&/^\}/{exit}' "$f")"
  check "$(basename "$f"): code methods can't be changed from outside (finding 14)" "$(printf '%s' "$auth" | grep -c 'path /api/v3/authenticators/\*')" 1
  check "$(basename "$f"): only reading them" "$(printf '%s' "$auth" | grep -c 'not method GET HEAD')" 1
  check "$(basename "$f"): no first-run page (finding 1)" "$(printf '%s' "$auth" | grep -c 'respond /if/flow/initial-setup\* 404')" 1
done
check "the converge closes the first-run page" "$(grep -c 'Setup.set(True)' "$REPO/ansible/roles/authentik/files/sign-in-hardening.py")" 1
check "and moves the score's floor below the lock" "$(grep -c 'reputation_lower_limit = -100' "$REPO/ansible/roles/authentik/files/sign-in-hardening.py")" 1
check "it starts again any sign-in or app page planned before the code-email limit (issue 347; code-email-limit-test.sh, section 4)" \
  "$(grep -c '^def left_over(plan):' "$REPO/ansible/roles/authentik/files/sign-in-hardening.py")" 1
check "the converge runs it" "$(grep -c "ak shell -c \"exec(open(./tmp/wf-sign-in-hardening.py.)" "$REPO/ansible/roles/authentik/tasks/main.yml")" 1
RESET="$REPO/bin/reset-admin.sh"
check "the operator's recovery removes every sign-in method of every class authentik has (new problem 6, issue 487)" \
  "$(grep -c 'for m in device_classes():' "$RESET")/$(grep -c 'removed\[m._meta.label\] = m.objects.filter(user=u).count()' "$RESET")" 1/1
check "and lifts its wrong-password pause by an unlock record (issue 462, contract R.7.4), not an attribute or by deleting records" \
  "$(grep -c 'record("workforce_password_unlock", u, at, wf_unlock_id=rid' "$RESET")/$(grep -c 'wf\["password_unlocked_at"\] = \|Reputation' "$RESET")" 1/0
check "and ends its sessions, held sign-ins, tokens and grants (issue 487)" "$(grep -c 'ended = end_sign_ins(u)' "$RESET")" 1
check "all of it in one transaction, under issue 462's lock on the account" \
  "$(grep -c 'with transaction.atomic():' "$RESET")/$(grep -c 'pg_advisory_xact_lock(%s, %s)", \[WF_LOCK_ACCOUNT' "$RESET")" 2/2
check "and holds password resets by email until --allow-reset-mail" \
  "$(grep -c 'wf\["recovery_mail_held"\] = {"recovery": rid' "$RESET")/$(grep -c -- '--allow-reset-mail)\|"--allow-reset-mail" \]' "$RESET")" 1/1
# Final review of the controller bundle, findings 2 and 6: the hold is enforced by the sign-in server itself (the recovery
# flow's policy refuses a link while it is set), and the script says the hold is in force only when it finds that.
BP="$REPO/ansible/roles/authentik/templates/workforce-app.yaml.j2"
check "the recovery flow's policy refuses a reset link while resets by email are held" \
  "$(awk '/name: workforce-recovery-staff-only$/{on=1} on && /if isinstance\(wf, dict\) and wf.get\("recovery_mail_held"\) is not None:/{print "yes"; exit}' "$BP")" yes
check "reset-admin.sh looks for exactly that check on the recovery flow" \
  "$(grep -c "expression__contains='wf.get(\"recovery_mail_held\") is not None')" "$RESET")" 1
check "and says the hold is in force only when it finds it" \
  "$(grep -c "^  HOLD=\"Password resets by email$" "$RESET")/$(grep -c "^if said_line 'mail hold: enforced'; then$" "$RESET")/$(grep -A 2 "^if said_line 'mail hold: enforced'; then$" "$RESET" | grep -c "are held:")/$(grep -c "^for 'admin' are held: " "$RESET")" 4/1/1/1
# Live run and review of 497af97, finding 1: authentik keeps a policy's answer per account for up to 300 s and forgets
# it when a policy or binding changes, never an account; so after the hold is set or lifted the script drops the cached
# answers of the recovery flows' bindings, after the commit (and again while it looks for requests under way), and says
# "enforced" only when that worked. Finding 2: "held" means the same as in the policy (present and not null), and the
# lift removes whatever is there. Finding 3: the recovery flow needs every binding to pass, and the script checks that.
check "the recovery flow needs every binding to pass (finding 3)" \
  "$(awk '/id: wf-recovery-flow$/{on=1; next} on && /^  - /{exit} on && /^      policy_engine_mode: all$/{print "yes"; exit}' "$BP")" yes
check "reset-admin.sh drops authentik's cached answers of the recovery bindings, as authentik's own signal does" \
  "$(grep -c 'cache.keys(f"{CACHE_PREFIX}{b.policy_binding_uuid.hex}_\*")' "$RESET")" 1
# Workforce issue 495: what comes after the commit waits for no lock for long (authentik's worker holds those cached rows
# for minutes while it applies a blueprint), so the script never hangs once the password has changed; and the time limit
# can't be swallowed by an "except Exception".
check "after each commit and on each look for requests under way, every statement bounded" \
  "$(grep -c '^ *\(forgot = \)\?forgotten()$' "$RESET")/$(grep -c '^ *bounded_after()$' "$RESET")/$(grep -c "\"SET lock_timeout = '5s'\"\|\"SET statement_timeout = '10s'\"" "$RESET")/$(grep -c '^ *signal.alarm(45)$' "$RESET")" 3/2/2/2
check "and its time limit is no ordinary error" "$(grep -c '^class TookTooLong(BaseException):$' "$RESET")/$(grep -c 'raise TookTooLong(' "$RESET")" 1/1
check "and says enforced only when that worked and the flow needs every binding to pass" \
  "$(grep -c '"not enforced" if enforces is False else "enforced" if forgot and enforces else "unknown"' "$RESET")/$(grep -c 'f.policy_engine_mode == PolicyEngineMode.MODE_ALL' "$RESET")" 1/1
check "held means present and not null everywhere (finding 2)" \
  "$(grep -c 'if not wf.get("recovery_mail_held")\|wf.get("recovery_mail_held") or' "$RESET")/$(grep -c 'def mail_held(wf):' "$RESET")" 0/1
check "the new password: on stdin only, never on disk, in the environment or on a command line (issue 487)" \
  "$(grep -c 'secrets/\|WF_NEW_PW\| -e ' "$RESET")/$(grep -c "printf 'reset\\\\n%s\\\\n%s\\\\n' \"\$NEW_PW\" \"\$RID\" | run_py" "$RESET")" 0/1
# Workforce issue 462 (contract R.8): the application's service account gets no event access, and loses any it had.
INVITE="$REPO/ansible/roles/authentik/files/invite-service-account.py"
check "invite-service-account.py grants no view_event" "$(python3 -I -c 'import re,sys; t=open(sys.argv[1]).read(); m=re.search(r"for perm in \((.*?)\):\n    assign\(perm\)", t, re.S); print(int("view_event" in m.group(1)) if m else "no list")' "$INVITE")" 0
check "and revokes it (globally and on objects), then fails if anything still gives it" \
  "$(grep -c 'RoleModelPermission.objects.filter(role=r, permission=VIEW_EVENT).delete()\|RoleObjectPermission.objects.filter(role=r, permission=VIEW_EVENT).delete()\|fresh.has_perm("authentik_events.view_event")\|raise SystemExit("workforce-invites: "' "$INVITE")" 4
# Review of 497af97: a role that may change any policy or binding (globally or on one object) could change the shared
# sign-in code or unbind the hold, so the application's account must have none.
check "invite-service-account.py fails if the account may add, change or delete a policy or binding" \
  "$(grep -c 'raise SystemExit("workforce-invites: it may add, change or delete' "$INVITE")" 1
check "the status interface: object permissions on that one mapping only" \
  "$(grep -c 'role.assign_perms(\["authentik_core.view_propertymapping", "authentik_core.add_propertymapping"\], mapping)' "$INVITE")" 1
check "and the old unlock attribute is removed from every account" "$(grep -c 'wf.pop("password_unlocked_at", None)' "$INVITE")" 1
# Second review of the controller bundle, finding 4: the lock's policy reads authentik's own models, so a new authentik
# pin needs bin/tests/authentik-policies-e2e.sh run against it (reset-admin.sh's program: authentik-lock-e2e.sh, section 9).
VERIFIED="$(sed -n 's/^VERIFIED_AUTHENTIK=//p' "$HERE/authentik-policies-e2e.sh")"
check "authentik-policies-e2e.sh was run on the pinned authentik (set VERIFIED_AUTHENTIK once it passes)" \
  "$(grep -c "image: ghcr.io/goauthentik/server:${VERIFIED}@sha256:" "$REPO/compose.yaml")" 2
# Workforce issue 462: the pause relies on how the pinned authentik runs a sign-in. On a new pin, check again in its
# source, then run bin/tests/authentik-lock-e2e.sh on it and set its VERIFIED_AUTHENTIK: (1) the server (Rust,
# ak-axum, in 2026.8) takes the client's address from X-Forwarded-For only from AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS
# and hands Python exactly that address; (2) ClientIPMiddleware reads the first X-Forwarded-For entry, and
# X-authentik-remote-ip only with an internal service account's token; (3) pretend_user_exists gives an unsaved
# pending user; (4) the password stage's field is "password" (CharField, not trimmed) and its binding's policies run
# on every request to it (ReevaluateMarker, cache off); (5) a policy's write to the flow plan is saved with stage_ok;
# (6) a flow's refusing policy's message reaches the access-denied answer; (7) the events API filters by action and
# orders by -created; (8) no other place checks a password (the OAuth token endpoint takes app-password tokens only).
# The limit on code emails (issue 347) relies on more, so check these too; section 20 of that test runs the limit:
# (9) the code step emails a code only for a POST whose selected_challenge, validated by its DeviceChallenge serializer,
#     has the device_class and device_uid of an entry of the plan's "goauthentik.io/stages/authenticator_validate/
#     device_challenges", and checks a typed code by device class only (stages/authenticator_validate/stage.py:
#     validate_selected_challenge, _challenge_allowed), so a held-back email never stops a code being checked;
# (10) its policies run in the web process, for every method, before the step, with the flow plan itself in
#      request.context["flow_plan"] and the step's own request (REST framework's, parsed once) in request.http_request;
# (11) a reply to a request with no code renders that list again, so the page sees our note (challenge_invalid);
# (12) a checked code's method is recorded in plan.context["auth_method_args"]["mfa_devices"] (validate), which also puts
#      "mfa" in the ID token's amr;
# (13) no other step in our flows emails a code: authentik's email set-up stage does, on GET and on a POST without a
#      code, with no binding of its own, so "not configured" must refuse and never insert it;
# (14) Event.objects hides expired events (lib/models.py ExpiringManager); including_expired() doesn't;
# (15) sessions are rows of authentik.core.models.Session whose session_data SessionStore.decode/encode read and write,
#      the plan under "authentik/flows/plan" (sign-in-hardening.py removes left-over plans);
# (16) authentik's code page asks for a code when it opens, in a request of its own whose reply it ignores (our flow.html
#      reads it), and never sends selected_challenge with a typed code, so it never sees a held-back method in its list.
# A reset link setting only its own person's password (review of issue 533) relies on these authentik internals; re-check
# them when the pin moves:
# (17) while the recovery flow runs, the "is_restored" plan-context key carries the link's FlowToken, and a recovery
#      link's token has its person as "user" (core/api/users.py, _create_recovery_link); the two reset policies read both;
# (18) a step's policies are looked up in the database when the step runs, so a link made before a policy was bound is
#      still held to it.
LOCK_VERIFIED="$(sed -n 's/^VERIFIED_AUTHENTIK=//p' "$HERE/authentik-lock-e2e.sh")"
check "authentik-lock-e2e.sh was run on the pinned authentik (issue 462; set its VERIFIED_AUTHENTIK once it passes)" \
  "$(grep -c "image: ghcr.io/goauthentik/server:${LOCK_VERIFIED}@sha256:" "$REPO/compose.yaml")" 2
check "reset-admin.sh and doctor.sh find authentik's python on its PATH, not by a fixed venv path (finding 2)" \
  "$(grep -c '/ak-root/' "$REPO/bin/reset-admin.sh" "$REPO/bin/doctor.sh" | awk -F: '{s+=$2} END {print s}')" 0
check "a typed emergency password is at least 16 characters (finding 1)" \
  "$(grep -c '"${#ADMIN_PASSWORD}" -lt 16' "$REPO/bin/install.sh")" 1
check "the staff relay's password reaches authentik only without a sign-in route (new problem 8)" \
  "$(grep -c 'SMTP_PASSWORD: ${SIGNIN_SMTP_HOST:-${SMTP_PASSWORD:-}}' "$REPO/compose.yaml")" 1
# Issue 299: ending a person's sessions at the sign-in server revokes all their tokens only while no app is given a
# refresh token; authentik gives one only with the offline_access scope, so neither provider may map it.
for t in workforce-app webmail-app; do
  check "$t: no refresh tokens (no offline_access scope)" \
    "$(grep -v '^ *#' "$REPO/ansible/roles/authentik/templates/$t.yaml.j2" | grep -c 'offline_access')" 0
done
# Workforce issue 556: a provider a blueprint creates has no grant types, so it must name the ones its app uses.
check "workforce-app: the provider allows the authorization-code grant, and only that" \
  "$(grep -c '^      grant_types: \[authorization_code\]$' "$REPO/ansible/roles/authentik/templates/workforce-app.yaml.j2")" 1
check "webmail-app: the provider allows the authorization-code grant" \
  "$(grep -c '^      grant_types: \[authorization_code[],]' "$REPO/ansible/roles/authentik/templates/webmail-app.yaml.j2")" 1
# Issue 299: the emergency administrator can't remove its own app on authentik's page: the delete button is hidden there.
check "authentik's MFA page offers no delete" "$(grep -c '^ak-user-settings-mfa ak-forms-delete-bulk' "$REPO/branding/authentik-custom.css")" 1
# Issue 290: the sign-in page with "Send a new code": authentik's own page, extended, from its custom-template folder.
FLOW="$REPO/branding/authentik-templates/if/flow.html"
check "the sign-in page extends authentik's own" "$(head -1 "$FLOW")" '{% extends "if/flow.html" %}'
check "and adds only its script" "$(grep -c '{% block scripts %}' "$FLOW")" 1
# What the button does is tried in bin/tests/new-code-page-test.sh: the server's answers end it, never a count of the page's own.
check "it keeps no limit of its own on them (issue 347; only on authentik's set-up step, which the server doesn't limit)" \
  "$(grep -cE '\bMOST\b' "$FLOW")/$(grep -c 's.count >=' "$FLOW")/$(grep -c 'p.kind === "setup" && s.count >= SETUP_MOST' "$FLOW")" 0/1/1
check "a minute between them, the first included" "$(grep -cE 'var (FIRST_WAIT|WAIT) = 60;' "$FLOW")" 2
LIMIT_PY="$REPO/ansible/roles/authentik/templates/sign-in-code-email-limit.py"
check "(the server's own values: a minute, the first and 5 new ones)" \
  "$(grep -cE '^WF_GAP = 60 |^WF_MOST = 6 |^WF_WINDOW = 15 \* 60 |^WF_COOLDOWN = 15 \* 60 ' "$LIMIT_PY")" 4
check "it shows what the server decided" "$(grep -c 'c.challenge && c.challenge.workforce' "$FLOW")" 1
check "and asks for the manager during the server's wait (and after the set-up step's 5)" "$(grep -c 'ask your manager to check your email address' "$FLOW")" 2
check "what it hides is really gone (authentik's own button style would keep it on the page)" \
  "$(grep -cE '\.hidden = ' "$FLOW")/$(grep -c 'el.style.display = yes ? "none" : "";' "$FLOW")/$(grep -cE '^ +hide\((button|link), (true|false)\);' "$FLOW")" 1/1/9
check "authentik's server reads it" "$(grep -c '\./branding/authentik-templates:/templates:ro' "$REPO/compose.yaml")" 2
check "the code email is still there" "$(test -f "$REPO/branding/authentik-templates/workforce-sign-in-code.html" && echo yes)" yes
if command -v node >/dev/null 2>&1; then
  JS_DIR="$(mktemp -d)"; JS="$JS_DIR/new-code.js"   # a .js name: node refuses mktemp's own suffix
  python3 -I -c 'import re, sys; t = open(sys.argv[1], encoding="utf-8").read(); m = re.search(r"<script data-id=\"workforce-new-code\">(.*?)</script>", t, re.S); sys.stdout.write(m.group(1) if m and "{{" not in m.group(1) and "{%" not in m.group(1) else "(")' "$FLOW" > "$JS"
  if node --check "$JS"; then check "its script is valid JavaScript, with no template tags in it" ok ok
  else check "its script is valid JavaScript, with no template tags in it" bad ok; fi
  rm -rf "$JS_DIR"
fi
# Issue 290: the mail server's reports reach the api, inside.
check "the api and the worker tell the mail server where to report" "$(grep -c 'MAIL_EVENTS_URL: http://api:8080/api/public/mail/events' "$REPO/compose.yaml")" 2
for f in "$REPO"/gateway/Caddyfile "$REPO"/gateway/Caddyfile.duckdns "$REPO"/gateway/Caddyfile.localca; do
  check "$(basename "$f"): the reports' address isn't reachable from outside" "$(grep -c 'respond /api/public/mail/\* 404' "$f")" 1
done
# Review of Workforce issue 554: the first administrator's password leaves the blueprint file once it is applied (the
# file is readable by every account on the host). The role's own regexp, on a plain rendering of the template (the
# forms bin/check-identity-templates.py allows) with and without a password: it takes out that line and nothing else,
# leaving what update.sh renders.
SCRUB_OUT="$(python3 -I - "$REPO/ansible/roles/authentik/tasks/main.yml" "$T" <<'SCRUB'
import re
import sys
from pathlib import Path

PW = "Fictitious-Admin-Pass-0123"
role = open(sys.argv[1], encoding="utf-8").read()
tpl = Path(sys.argv[2])
tasks = re.split(r"\n(?=- name: )", role)
names = [re.match(r"- name: (.*)", s).group(1) if s.startswith("- name: ") else "" for s in tasks]
if "blueprint applied" not in names or "first administrator password out of the applied blueprint" not in names:
    print("tasks missing")
    sys.exit(0)
i_apply = names.index("blueprint applied")
i_scrub = names.index("first administrator password out of the applied blueprint")
scrub = tasks[i_scrub]
# The next task, and the apply alone in its block: a step added in there would come before this one, and if it failed
# the file would keep the password of an account that is live.
print("after-apply", i_scrub == i_apply + 1 and re.findall(r"\n    - name: (.*)", tasks[i_apply].split("\n  rescue:")[0]) == ["workforce blueprint applied"])
print("lineinfile", "ansible.builtin.lineinfile:" in scrub and "\n    state: absent\n" in scrub
      and "\n    path: /opt/workforce-deploy/blueprints/workforce-app.yaml\n" in scrub)
print("no_log", "\n  no_log: true" in scrub)
m = re.search(r"\n    regexp: '([^']*)'\n", scrub)
if not m:
    print("regexp none")
    sys.exit(0)
rx = re.compile(m.group(1))


def render(path, password, indent=0):
    """As Ansible's template module renders it: block tags on lines of their own vanish (trim_blocks), includes are
    indented by their filter, and every value is a plain placeholder."""
    out, skip, ind = [], [], indent
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        mi = re.fullmatch(r"\{% if ([a-z_]+) \| default\(''\) \| length (> 0|== 0) %\}", s)
        if mi:
            empty = mi.group(1) == "ak_admin_password" and not password
            skip.append(empty if mi.group(2) == "> 0" else not empty)
            continue
        if s == "{% else %}":
            skip[-1] = not skip[-1]
            continue
        if s == "{% endif %}":
            skip.pop()
            continue
        mf = re.fullmatch(r"\{% filter indent\((\d+), true\) %\}", s)
        if mf:
            ind = indent + int(mf.group(1))
            continue
        if s == "{% endfilter %}":
            ind = indent
            continue
        mn = re.fullmatch(r"\{% include '([^']+)' %\}", s)
        if mn:
            if not any(skip):
                out += render(path.parent / mn.group(1), password, ind)
            continue
        if re.fullmatch(r"\{% (for .*|endfor) %\}", s) or any(skip):
            continue
        line = line.replace("{{ ak_admin_password }}", PW)
        line = re.sub(r"\{\{ ([a-z_]+) \}\}", r"value-of-\1", line)
        out.append((" " * ind + line) if line else line)
    return out


with_pw, without_pw = render(tpl, True), render(tpl, False)
hits = [line for line in with_pw if rx.search(line)]
kept = [line for line in with_pw if not rx.search(line)]
print("hits", len(hits), int(bool(hits) and PW in hits[0]))
print("no-pw-left", int(not any(PW in line for line in kept)))
print("same-as-update", kept == without_pw)
SCRUB
)"
check "554: a task takes the password out right after the blueprint is applied" "$(printf '%s\n' "$SCRUB_OUT" | grep -c '^after-apply True$')" 1
check "554: it removes lines from that file" "$(printf '%s\n' "$SCRUB_OUT" | grep -c '^lineinfile True$')" 1
check "554: it logs nothing" "$(printf '%s\n' "$SCRUB_OUT" | grep -c '^no_log True$')" 1
check "554: its pattern matches the password line and nothing else" "$(printf '%s\n' "$SCRUB_OUT" | grep '^hits ')" "hits 1 1"
check "554: no password is left after it" "$(printf '%s\n' "$SCRUB_OUT" | grep '^no-pw-left ')" "no-pw-left 1"
check "554: what is left is what update.sh renders" "$(printf '%s\n' "$SCRUB_OUT" | grep '^same-as-update ')" "same-as-update True"
echo "gateway and converge self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ] && [ "$PY_RC" -eq 0 ]
