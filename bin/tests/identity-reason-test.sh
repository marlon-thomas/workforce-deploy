#!/usr/bin/env bash
# identity-reason-test.sh — hermetic self-test: when the app's sign-in service account can't be set up, the operator
# reads why (Workforce issue 482), and never the account's token. The task that makes it is no_log, so its rescue says
# the script's own sentence: this renders that rescue as ansible does, over outputs that hold the token in every way
# they could, and checks that each sentence the script can stop with is one the rescue lets through.
# bin/tests/ansible-syntax-ubuntu.sh runs the same task on the real Ansible.
#   ./bin/tests/identity-reason-test.sh      exit 0 = all pass
# The rendering needs python3 with jinja2 and yaml, as Ansible does; without them it is SKIPPED. No Docker, no network.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
LEAK="workforce-invites: it may read every authentik event (a role or group gives it): remove that, then run this again"
SAID="The sign-in service account (workforce-invites) is not set up: "

# --- update.sh and staff-mail.sh read it from ansible's log: the one sentence, whatever else is there
{ printf 'TASK [authentik : invite service account converged] ****\n'
  printf 'fatal: [localhost]: FAILED! => {"censored": "the output has been hidden due to the fact that '"'no_log: true'"' was specified for this result", "changed": false}\n'
  printf 'TASK [authentik : why the invite service account is not set up] ****\n'
  printf 'fatal: [localhost]: FAILED! => {"changed": false, "msg": "%s%s"}\n\nPLAY RECAP ****\n' "$SAID" "$LEAK"; } > "$WORK/log"
check "the reason is read from ansible's log" "$(identity_converge_reason "$WORK/log")" "$SAID$LEAK"
printf 'fatal: [localhost]: FAILED! => {"changed": false, "msg": "something else"}\n' > "$WORK/other"
check "another failure: nothing is made up" "$(identity_converge_reason "$WORK/other")" ""
check "no log: nothing, and no error" "$(identity_converge_reason "$WORK/absent" 2>&1; echo "$?")" 0
check "update.sh says it" "$(grep -c 'IDENTITY_WHY="$(identity_converge_reason backups/identity-converge.log)"' "$ROOT/bin/update.sh"):$(grep -c '^    fail "Identity converge failed .*${IDENTITY_WHY}' "$ROOT/bin/update.sh")" 1:1

check "staff-mail.sh, which runs the same converge, says it too" "$(grep -c 'why="$(identity_converge_reason backups/identity-converge.log)"' "$ROOT/bin/staff-mail.sh"):$(grep -c '^      fail "Sign-in setup failed.*${why}' "$ROOT/bin/staff-mail.sh")" 1:1

if ! python3 -c 'import jinja2, yaml' 2>/dev/null; then
  echo "identity reason self-test: ${PASS} passed, ${FAILN} failed; the rendering SKIPPED (no python3 jinja2 and yaml)"
  [ "$FAILN" -eq 0 ]; exit
fi

out="$(python3 -I - "$ROOT/ansible/roles/authentik/tasks/main.yml" "$ROOT/ansible/roles/authentik/files/invite-service-account.py" "$SAID" "$LEAK" <<'PY'
import ast
import re
import sys

import jinja2
import jinja2.nativetypes
import yaml

role, script, said, leak = sys.argv[1:5]
failed = 0


def check(what, ok, got=""):
    global failed
    print(("ok " if ok else "FAIL: ") + what + ("" if ok else ": " + str(got)))
    failed += 0 if ok else 1


block = next(t for t in yaml.safe_load(open(role, encoding="utf-8")) if t.get("name") == "invite service account")
[make], [why] = block["block"], block["rescue"]
check("the task that is given the token is still no_log", make.get("no_log") is True and "ak_invite_token" in make["args"]["stdin"])
check("the rescue still says something", not why.get("no_log") and set(why) == {"name", "vars", "ansible.builtin.fail"}, why)

# Ansible's own tests and filter, as far as the rescue uses them.
env = jinja2.Environment(undefined=jinja2.StrictUndefined)
env.tests["match"] = lambda value, pattern: re.match(pattern, value) is not None
env.tests["search"] = lambda value, pattern: re.search(pattern, value) is not None
env.filters["regex_escape"] = re.escape
native = jinja2.nativetypes.NativeEnvironment(undefined=jinja2.StrictUndefined)
native.tests.update(env.tests)
native.filters.update(env.filters)
TOKEN = "Fictitious.Token+With$igns" + "x" * 30


def rescue(token=TOKEN, **result):
    values = {"ak_invite_token": token, "ak_invite_sa": result}
    values["ak_invite_reasons"] = native.from_string(why["vars"]["ak_invite_reasons"]).render(**values)
    values["ak_invite_no_reason"] = env.from_string(why["vars"]["ak_invite_no_reason"]).render(**values)
    return env.from_string(why["ansible.builtin.fail"]["msg"]).render(**values)


noise = '### authentik shell\n{"event": "key %s"}\nworkforce-invites: %s\n' % (TOKEN, TOKEN)
got = rescue(rc=1, stdout=noise, stderr=noise + leak + "\n" + TOKEN)
check("a refusal is said in the script's own words, and nothing else", got == said + leak, got)
got = rescue(rc=1, stdout=leak + "\n" + noise, stderr="")
check("the same on standard output", got == said + leak, got)
for label, result in (("noise that holds the token", {"rc": 1, "stdout": noise, "stderr": "Traceback %s" % TOKEN}),
                      ("nothing at all", {"rc": 126, "stdout": "", "stderr": ""}), ("no result", {})):
    got = rescue(**result)
    check(label + ": no reason is made up, no token shown", got.startswith(said + "its script stopped (exit ") and TOKEN not in got, got)
    check(label + ": says what to look at", "docker compose ps authentik-server" in got, got)
got = rescue(token="", rc=1, stdout="", stderr="invite token key missing or too short")
check("an empty token file: the script's reason still shows", got == said + "invite token key missing or too short", got)

# Every sentence the script stops with: its first literal words are ones the rescue lets through.
sentences = []
for node in ast.walk(ast.parse(open(script, encoding="utf-8").read())):
    if isinstance(node, ast.Raise) and getattr(getattr(node.exc, "func", None), "id", "") == "SystemExit":
        text = node.exc.args[0]
        while isinstance(text, ast.BinOp):
            text = text.left
        sentences.append(text.value if isinstance(text, ast.Constant) else "(not a literal)")
check("the script's refusals are found", len(sentences) >= 6, sentences)
for s in sentences:
    got = rescue(rc=1, stdout="", stderr=s + "x")
    check("let through: " + s, got == said + s + "x", got)
sys.exit(1 if failed else 0)
PY
)"; rc=$?
check "the rescue, rendered as ansible does" "$rc" 0
printf '%s\n' "$out" | grep '^FAIL' || true
PASS=$((PASS + $(printf '%s\n' "$out" | grep -c '^ok ')))
echo "identity reason self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
