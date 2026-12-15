#!/usr/bin/env bash
# defaults-first-test.sh — hermetic self-test of "authentik's own set-up files first, then ours" (review of Workforce issue
# 652): the wait in ansible/roles/authentik/files/defaults-first.py against a stand-in authentik with a clock of its own,
# the same functions in the appliance controller's program (controller-identity.py), and the role's tasks that run it and
# say when it isn't finished. It runs on a live authentik in bin/tests/authentik-brand-e2e.sh.
#   ./bin/tests/defaults-first-test.sh      exit 0 = all pass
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
FILES="$ROOT/ansible/roles/authentik/files"

run_py "the wait" "$FILES/defaults-first.py" "$FILES/controller-identity.py" <<'PY'
import sys
import types
from types import SimpleNamespace as Thing

failed = 0


def check(what, got, want=True):
    global failed
    print("ok " + what if got == want else "FAIL: %s: expected %r got %r" % (what, want, got))
    failed += got != want


source, controller = (open(p, encoding="utf-8").read() for p in sys.argv[1:3])


def shared(text):
    """What both files must have alike: from the line after "the same here" to the line "the same until here"."""
    return text.split("# ---- the same here and in ", 1)[1].split("\n", 1)[1].split("# ---- the same until here ----\n", 1)[0]


check("the controller's program has the same functions, letter for letter", shared(controller) == shared(source))
check("and asks them before its first blueprint", 0 < controller.index("came_first = defaults_first()\n")
      < controller.index("    for name in names:\n        apply_blueprint(name)\n    if not came_first:\n        fail("))
ns = {"__name__": "wf_defaults_first"}
exec(compile(source, sys.argv[1], "exec"), ns)
check("20 minutes at most", ns["LIMIT"], 1200)
where = ns["wf_defaults"]
F = {"default/a.yaml": "A2", "default/b.yaml": "B1"}
check("not seen yet: waiting", where(F, {}, set()), (["default/a.yaml", "default/b.yaml"], [], []))
check("applied: nothing", where(F, {"default/a.yaml": (True, "A2", False), "default/b.yaml": (True, "B1", False)}, set()), ([], [], []))
check("applied, and queued once more: waiting", where(F, {"default/a.yaml": (True, "A2", True), "default/b.yaml": (True, "B1", False)}, set()),
      (["default/a.yaml"], [], []))
check("an older one applied, nothing queued: idle", where(F, {"default/a.yaml": (True, "A1", False), "default/b.yaml": (True, "B1", False)}, set()),
      ([], ["default/a.yaml"], []))
check("the same, asked for already: failed", where(F, {"default/a.yaml": (True, "A1", False), "default/b.yaml": (True, "B1", False)},
                                                  {"default/a.yaml"}), ([], [], ["default/a.yaml"]))
check("switched off: nothing", where(F, {"default/a.yaml": (False, "A1", False), "default/b.yaml": (True, "B1", False)}, set()), ([], [], []))


# ---- the whole wait, against a stand-in authentik: its files, its records of them, its queue, and what happens when
class World:
    def __init__(self, applied=None, tenant_from=0, limit=1200):
        self.now, self.limit, self.tenant_from = 0, limit, tenant_from
        self.files = {"default/a.yaml": "A2", "default/b.yaml": "B1"}
        self.rows, self.queue, self.events, self.asked, self.said = {}, [], [], [], []
        for path, done in (applied or {}).items():
            self.seen(path, done)

    def seen(self, path, done="", on=True):
        self.rows[path] = Thing(path=path, pk="pk-" + path, enabled=on, last_applied_hash=done)

    def task(self, actor, path=None, state="queued"):
        t = Thing(actor_name=actor, rel_obj_id=path and "pk-" + path, state=state)
        self.queue.append(t)
        return t

    def at(self, when, do):
        self.events.append((when, do))

    def done(self, task, path=None):
        """An apply ends: its hash written first (path None: it couldn't be applied), then the task."""
        if path:
            self.rows[path].last_applied_hash = self.files[path]
        task.state = "done"

    def sleep(self, seconds):
        self.now += seconds
        due = sorted((e for e in self.events if e[0] <= self.now), key=lambda e: e[0])
        self.events = [e for e in self.events if e[0] > self.now]
        for _, do in due:
            do()

    def run(self, on_ask=lambda path: None):
        world = self

        class Rows(list):
            def filter(self, **kw):
                for k, v in kw.items():
                    self = Rows(t for t in self if (t.path in v if k == "path__in" else getattr(t, k) == v))
                return self

            def exclude(self, state__in):
                return Rows(t for t in self if t.state not in state__in)

            def exists(self):
                return bool(self)

            def values_list(self, field, flat):
                return [getattr(t, field) for t in self]

        class Apply:
            actor_name = "apply"

            def send_with_options(self, args, rel_obj):
                check("asked for as authentik's admin page does it", args, (rel_obj.pk,))
                world.asked.append((world.now, rel_obj.path))
                on_ask(rel_obj.path)

        class Tenant:
            def __enter__(self): return self
            def __exit__(self, *a): return False

        label = "blueprints.goauthentik.io/instantiate"
        listed = [Thing(path=p, hash=h, meta=None) for p, h in self.files.items()] + [
            Thing(path="workforce-app.yaml", hash="W", meta=None), Thing(path="workforce/webmail-app.yaml", hash="M", meta=None),
            Thing(path="example/x.yaml", hash="X", meta=Thing(labels={label: "False"}))]
        mods = {
            "time": Thing(monotonic=lambda: self.now, sleep=self.sleep),
            "authentik.blueprints.models": Thing(BlueprintInstance=Thing(objects=Thing(filter=lambda **kw: Rows(self.rows.values()).filter(**kw)))),
            "authentik.blueprints.v1.labels": Thing(LABEL_AUTHENTIK_INSTANTIATE=label),
            "authentik.blueprints.v1.tasks": Thing(apply_blueprint=Apply(), blueprints_discovery=Thing(actor_name="discover"),
                                                   blueprints_find=lambda: listed),
            "authentik.tasks.models": Thing(Task=Thing(objects=Thing(exclude=lambda **kw: Rows(self.queue).exclude(**kw)))),
            "authentik.tenants.models": Thing(Tenant=Thing(objects=Thing(filter=lambda ready: Thing(
                first=lambda: Tenant() if self.now >= self.tenant_from else None)))),
            "django_dramatiq_postgres.models": Thing(TaskState=Thing(DONE="done", REJECTED="rejected")),
        }
        before = {name: sys.modules.get(name) for name in mods}
        for name, m in mods.items():
            mod = types.ModuleType(name)
            mod.__dict__.update(m.__dict__)
            sys.modules[name] = mod
        for name in ("authentik", "authentik.blueprints", "authentik.blueprints.v1", "authentik.tasks", "authentik.tenants", "django_dramatiq_postgres"):
            sys.modules.setdefault(name, types.ModuleType(name))
        try:
            return ns["wf_defaults_first"](self.limit, self.said.append)
        finally:
            for name, m in before.items():
                if m is None:
                    del sys.modules[name]
                else:
                    sys.modules[name] = m


ALL = {"default/a.yaml": "A2", "default/b.yaml": "B1"}
w = World(ALL)
check("all applied: at once, nothing asked for", (w.run(), w.now, w.asked, w.said), ([], 0, [], ["authentik has applied its own set-up (2 files)"]))
w = World(ALL); w.task("apply", "workforce-app.yaml"); w.task("other", "default/a.yaml")
check("only ours queued, or other work: at once", (w.run(), w.now), ([], 0))

# A first install: the database is made, the worker starts, looks at its files, and applies them one by one.
w = World(tenant_from=20)
def starts():
    look = w.task("discover", state="running")
    def finds(path, then):
        w.seen(path); t = w.task("apply", path); w.at(then, lambda: w.done(t, path))
    w.at(50, lambda: (finds("default/a.yaml", 90), finds("default/b.yaml", 200), setattr(look, "state", "done")))
w.at(40, starts)
check("a first install: until the last is applied, and no longer", (w.run(), w.now, w.asked), ([], 200, []))

w = World(ALL); t = w.task("apply", "default/a.yaml"); w.at(95, lambda: w.done(t, "default/a.yaml"))
check("all applied and one queued a second time: until that has run", (w.run(), w.now, w.asked), ([], 95, []))
w = World(ALL); t = w.task("discover", state="consumed"); w.at(30, lambda: w.done(t))
check("all applied while authentik looks at its files: until it has", (w.run(), w.now), ([], 30))

# A new authentik changed a file, and nothing has queued it: asked for after a minute, once.
w = World(dict(ALL, **{"default/a.yaml": "A1"}))
def asked(path):
    t = w.task("apply", path); w.at(w.now + 15, lambda: w.done(t, path))
check("changed, and nothing queued: asked for after a minute", (w.run(asked), w.now, w.asked), ([], 75, [(60, "default/a.yaml")]))
w = World(dict(ALL, **{"default/a.yaml": "A1"}))
t = w.task("apply", "default/b.yaml"); w.at(100, lambda: w.done(t, "default/b.yaml"))
check("not while the worker is busy: a minute after that", (w.run(asked), w.asked), ([], [(155, "default/a.yaml")]))
w = World(dict(ALL, **{"default/a.yaml": "A1"}))
def refused(path):
    t = w.task("apply", path); w.at(w.now + 15, lambda: w.done(t))
check("one that can't be applied: asked for once, named, and it stops nothing", (w.run(refused), w.now, w.asked, w.said[-1]),
      ([], 75, [(60, "default/a.yaml")], "authentik can't apply these files of its own, so Workforce's set-up goes on without them: default/a.yaml"))
w = World(dict(ALL, **{"default/a.yaml": "A1"})); w.rows["default/a.yaml"].enabled = False
check("one switched off isn't waited for", (w.run(), w.now, w.asked), ([], 0, []))

# The worker never runs: the time limit, and what is left is named.
w = World({"default/b.yaml": "B1"})
check("the worker never runs on a new server: until the limit", (w.run(), w.now, w.asked), (["default/a.yaml"], 1200, []))
check("and what is left is named", w.said[-1], "authentik still hasn't applied its own set-up: default/a.yaml")
check("it says how far it is, once a minute", len(w.said), 21)
w = World(dict(ALL, **{"default/a.yaml": "A1"}))
check("asked for, and the worker never runs: until the limit", (w.run(lambda path: w.task("apply", path)), w.now, w.asked),
      (["default/a.yaml"], 1200, [(60, "default/a.yaml")]))
w = World(ALL, limit=0); w.task("discover")
check("no time at all and it isn't known: not said to be done", w.run(), ["its files"])
w = World(ALL, tenant_from=10 ** 6)
check("the database never ready: until the limit", (w.run(), w.now), (["default/a.yaml", "default/b.yaml"], 1200))
sys.exit(1 if failed else 0)
PY

# --- update.sh and staff-mail.sh read the reason from ansible's log
SAID="The sign-in set-up (workforce-app.yaml) is not finished: it applied, but the sign-in server hasn't applied all of its own set-up yet"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
printf 'fatal: [localhost]: FAILED! => {"changed": false, "msg": "%s"}\n\nPLAY RECAP ****\n' "$SAID" > "$WORK/log"
check "the reason is read from ansible's log" "$(identity_converge_reason "$WORK/log")" "$SAID"
# upgrade-authentik.sh applies our set-up itself, right after a new authentik started.
check "upgrade-authentik.sh waits the same way before it applies ours" \
  "$(awk '/ansible\/roles\/authentik\/files\/defaults-first.py/ && !w {w=NR} /manage.py apply_blueprint/ && !a {a=NR} END {print (w && a && w < a) ? "yes" : "no"}' "$ROOT/bin/upgrade-authentik.sh")" yes

if ! python3 -c 'import jinja2, yaml' 2>/dev/null; then
  echo "authentik's own set-up first, self-test: ${PASS} passed, ${FAILN} failed; the role's part SKIPPED (no python3 jinja2 and yaml)"
  [ "$FAILN" -eq 0 ]; exit
fi
run_py "the role" "$ROOT/ansible/roles/authentik/tasks/main.yml" "$SAID" <<'PY'
import sys

import jinja2
import jinja2.nativetypes
import yaml

failed = 0


def check(what, ok, got=""):
    global failed
    print(("ok " if ok else "FAIL: ") + what + ("" if ok else ": " + str(got)))
    failed += 0 if ok else 1


tasks = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
names = [t.get("name") for t in tasks]
i = names.index("authentik's own set-up applied")
wait, late = tasks[i], tasks[names.index("authentik's own set-up came first")]
check("the wait is the step just before ours is applied", names[i + 1] == "blueprint applied", names[i:i + 2])
check("after the containers are started again for a changed set-up", names.index("rebind blueprint mount") < i, names)
check("it runs the program in the sign-in server", wait["ansible.builtin.shell"] ==
      "docker exec -i -w / workforce-deploy-authentik-server-1 python - < {{ role_path }}/files/defaults-first.py", wait)
check("tried again until it has an answer", (wait["until"], wait["retries"], wait["delay"]) == ("(ak_defaults.rc | default(1)) in [0, 3]", 40, 10), wait)
check("and never stops the play itself: ours is applied all the same", wait.get("ignore_errors") is True, wait)
check("what it found is said after ours applied and the password left the file", names.index("blueprint applied")
      < names.index("first administrator password out of the applied blueprint") < names.index("authentik's own set-up came first"), names)
native = jinja2.nativetypes.NativeEnvironment(undefined=jinja2.StrictUndefined)
when = native.from_string("{{ " + late["when"] + " }}")
check("only when it isn't known to be applied", [when.render(ak_defaults=r) for r in ({"rc": 0}, {"rc": 3}, {"rc": 1}, {})] ==
      [False, True, True, True], late["when"])
said = late["ansible.builtin.fail"]["msg"]
check("in one line update.sh can pass on, with what to do", said.startswith(sys.argv[2]) and said.endswith("then run this again")
      and "docker compose ps authentik-worker" in said and not set('"\\\n') & set(said), said)
sys.exit(1 if failed else 0)
PY
echo "authentik's own set-up first, self-test: ${PASS} passed, ${FAILN} failed"
[ "$FAILN" -eq 0 ]
