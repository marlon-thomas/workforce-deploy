#!/usr/bin/env bash
# brand-repair-test.sh — hermetic self-test of Workforce issue 507's repair of two sign-in brands named authentik-default
# on the ansible path: the decision in ansible/roles/authentik/files/brand-repair.py (which brand is kept, what it
# takes from the others, which are deleted), the role's tasks that run it, and what the operator reads when it can't be
# done. It runs on a live authentik in bin/tests/authentik-brand-e2e.sh.
#   ./bin/tests/brand-repair-test.sh      exit 0 = all pass
# The role's part needs python3 with jinja2 and yaml, as Ansible does; without them it is SKIPPED. No Docker.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
run_py() { # run_py <label> <script> [argument…]: a python check that prints "ok …" and "FAIL: …" lines, all counted
  local label="$1" out rc; shift
  out="$(python3 -I - "$@")"; rc=$?
  check "$label" "$rc" 0
  printf '%s\n' "$out" | grep '^FAIL' || true
  PASS=$((PASS + $(printf '%s\n' "$out" | grep -c '^ok ')))
}

run_py "the decision" "$ROOT/ansible/roles/authentik/files/brand-repair.py" <<'PY'
import itertools
import sys
ns = {"__name__": "wf_brand_repair"}
exec(compile(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1], "exec"), ns)
plan, failed = ns["wf_plan"], 0


def check(what, got, want):
    global failed
    print("ok " + what if got == want else "FAIL: %s: expected %r got %r" % (what, want, got))
    failed += got != want


def brand(id, domain="authentik-default", default=False, recovery=False, branded=False, configured=False):
    return {"id": id, "domain": domain, "default": default, "recovery": recovery, "branded": branded,
            "configured": configured, "title": "Workforce" if branded else "authentik"}


def every_order(rows):
    """The plan, which must not depend on the order the brands come in."""
    plans = [plan(list(p)) for p in itertools.permutations(rows)]
    assert all(p == plans[0] for p in plans), rows
    return plans[0]


AK = brand("a1", default=True, configured=True)                       # authentik's own, from its default-brand.yaml
WF = brand("b2", recovery=True, branded=True)                         # Workforce's, made at the same moment
ORG = brand("c3", domain="org.example.test", default=True, branded=True)
check("no brand: nothing", every_order([]), None)
check("one brand: nothing, whatever it lacks", [every_order([b]) for b in (AK, WF, brand("x"))], [None] * 3)
check("one, and an organisation's own: nothing", every_order([WF, ORG]), None)
check("two of another domain: nothing", every_order([ORG, brand("d4", domain="org.example.test"), AK]), None)
check("a domain that only looks like it: nothing", every_order([AK, brand("e", domain="authentik-default.example.test"),
                                                                brand("f", domain="Authentik-Default")]), None)
check("the collision: authentik's default one kept, with Workforce's branding; the other deleted", every_order([AK, WF]),
      {"keep": "a1", "promote": False, "branding_from": "b2", "own_flows": False, "delete": ["b2"]})
check("Workforce's made the default meanwhile: it is kept", every_order([brand("a1", configured=True), brand("b2", default=True, recovery=True, branded=True)]),
      {"keep": "b2", "promote": False, "branding_from": None, "own_flows": False, "delete": ["a1"]})
check("two, neither the default: Workforce's kept and made the default", every_order([brand("a1"), WF]),
      {"keep": "b2", "promote": True, "branding_from": None, "own_flows": True, "delete": ["a1"]})
check("an organisation's own brand is the default: the two merged, not made the default", every_order([brand("a1"), WF, ORG]),
      {"keep": "b2", "promote": False, "branding_from": None, "own_flows": False, "delete": ["a1"]})
check("three: one kept", every_order([AK, WF, brand("z9")]),
      {"keep": "a1", "promote": False, "branding_from": "b2", "own_flows": False, "delete": ["b2", "z9"]})
check("the default one, and none has authentik's own flows: they are given", every_order([brand("a1", default=True), WF])["own_flows"], True)
check("two alike: always the same one", every_order([brand("b"), brand("a")])["keep"], "a")
named = ns["wf_named"]([dict(AK, title='au"then\\tik\n; x'), WF, ORG])
check("named for the operator: ours only, no quote or backslash from a title", named,
      "a1 (titled authentik x, the default, without the recovery flow); b2 (titled Workforce, not the default, with the recovery flow)")
sys.exit(1 if failed else 0)
PY

# --- update.sh and staff-mail.sh read the reason from ansible's log
SAID="The sign-in set-up (workforce-app.yaml) did not apply: "
TWO="workforce-brands: a1 (titled authentik, the default, without the recovery flow); b2 (titled Workforce, not the default, with the recovery flow) couldn't be merged into one (OperationalError)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
printf 'fatal: [localhost]: FAILED! => {"changed": false, "msg": "%s%s"}\n\nPLAY RECAP ****\n' "$SAID" "there is more than one" > "$WORK/log"
check "the reason is read from ansible's log" "$(identity_converge_reason "$WORK/log")" "${SAID}there is more than one"
LEFT="The sign-in set-up (workforce-app.yaml) is not finished: "
printf 'fatal: [localhost]: FAILED! => {"changed": false, "msg": "%s%s"}\n\nPLAY RECAP ****\n' "$LEFT" "it applied, but" > "$WORK/log"
check "and so is the one for the check after it" "$(identity_converge_reason "$WORK/log")" "${LEFT}it applied, but"

if ! python3 -c 'import jinja2, yaml' 2>/dev/null; then
  echo "brand repair self-test: ${PASS} passed, ${FAILN} failed; the role's part SKIPPED (no python3 jinja2 and yaml)"
  [ "$FAILN" -eq 0 ]; exit
fi
run_py "the role" "$ROOT/ansible/roles/authentik/tasks/main.yml" "$SAID" "$TWO" "$LEFT" <<'PY'
import re
import sys

import jinja2
import jinja2.nativetypes
import yaml

role, said, two, left = sys.argv[1:5]
failed = 0


def check(what, ok, got=""):
    global failed
    print(("ok " if ok else "FAIL: ") + what + ("" if ok else ": " + str(got)))
    failed += 0 if ok else 1


tasks = yaml.safe_load(open(role, encoding="utf-8"))
i = next(i for i, t in enumerate(tasks) if t.get("name") == "blueprint applied")
# The password comes out of the file as soon as the blueprint has applied: before the look afterwards, which may fail.
check("the apply alone, then the password out of the file, then the look afterwards",
      [(t["name"], [s["name"] for s in t.get("block", [])]) for t in tasks[i:i + 3]] == [
          ("blueprint applied", ["workforce blueprint applied"]),
          ("first administrator password out of the applied blueprint", []),
          ("one sign-in brand checked", ["one sign-in brand"])], [t.get("name") for t in tasks[i:i + 3]])
[make], [why] = tasks[i]["block"], tasks[i]["rescue"]
[after], [why_after] = tasks[i + 2]["block"], tasks[i + 2]["rescue"]
REPAIR = "docker exec -i -w / workforce-deploy-authentik-server-1 python -%s < {{ role_path }}/files/brand-repair.py"
APPLY = "docker exec -w / workforce-deploy-authentik-server-1 python /manage.py apply_blueprint /blueprints/workforce-app.yaml"
check("each try merges duplicates first, and then applies whatever that said", make["ansible.builtin.shell"] == REPAIR % "" + " ; " + APPLY,
      make["ansible.builtin.shell"])
check("the same tries as before", (make["retries"], make["delay"], make["until"]) == (
    40, 10, "(ak_bp.rc | default(1)) == 0 and 'Blueprint invalid' not in (ak_bp.stdout | default(''))"), make)
check("and once more after it, until that worked", after["ansible.builtin.shell"] == REPAIR % " after"
      and after["until"] == "(ak_brands.rc | default(1)) == 0" and "failed_when" not in after, after)
native = jinja2.nativetypes.NativeEnvironment(undefined=jinja2.StrictUndefined)
native.tests["match"] = lambda value, pattern: re.match(pattern, value) is not None


def rescue(why, **registered):
    values = dict(registered)
    for k, v in why["vars"].items():
        values[k] = native.from_string(v).render(**values)
    return native.from_string(why["ansible.builtin.fail"]["msg"]).render(**values)


noise = '{"event": "noise"}\nBlueprint invalid\n'
for label, start, got in (("every try", said, rescue(why, ak_bp={"rc": 1, "stdout": two + "\n" + noise})),
                          ("after it", left + "it applied, but ", rescue(why_after, ak_brands={"rc": 1, "stdout": two}))):
    check("duplicates that can't be merged (%s): each is named, and what to do" % label,
          got.startswith(start + "there is more than one sign-in brand named authentik-default: a1 (titled authentik, the default,")
          and "; b2 (titled Workforce" in got and "(OperationalError). Run this again" in got and "under Brands" in got, got)
    check("%s: one line update.sh can pass on" % label, '"' not in got and "\\" not in got and "\n" not in got, got)
for label, r in (("one brand", {"rc": 1, "stdout": "workforce-brands: one named authentik-default, nothing to merge\n" + noise}),
                 ("merged, yet refused", {"rc": 1, "stdout": two.replace(" couldn't be merged into one (OperationalError)", "").replace("brands: ", "brands: merged into one, from ")}),
                 ("no answer at all", {"rc": 126, "stdout": ""}), ("no result", {})):
    got = rescue(why, ak_bp=r)
    check("%s: no brand is blamed" % label, got.startswith(said + "authentik refused it") and "Brands" not in got
          and "docker compose ps authentik-server" in got, got)
for label, r in (("the brands couldn't be read", {"rc": 1, "stdout": "workforce-brands: the brands couldn't be checked (OperationalError)"}),
                 ("no answer at all", {"rc": 137, "stdout": ""}), ("no result", {})):
    got = rescue(why_after, ak_brands=r)
    check("after it, %s: said to have applied, no brand blamed" % label, got.startswith(left + "it applied, but its brands couldn't be checked")
          and "Brands" not in got and "did not apply" not in got and "refused" not in got and "then run this again" in got
          and '"' not in got and "\n" not in got, got)
sys.exit(1 if failed else 0)
PY
echo "brand repair self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
