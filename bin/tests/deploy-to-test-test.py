# Run by deploy-to-test-test.sh. The real bin/deploy_to_test.py, with a fake `incus` on PATH that keeps a made-up
# guest in a folder and writes down every call. The steps that reach the network or run the installer are stand-ins
# that write down that they ran.
import contextlib
import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = tempfile.mkdtemp()
STATE = os.path.join(WORK, "guest")
FAKE = os.path.join(WORK, "fake")
CALLS = os.path.join(WORK, "calls")
os.makedirs(FAKE)

# The fake. The guest is four files: state, snapshots, env (its /opt/workforce-deploy/.env), tailscale.
with open(os.path.join(FAKE, "incus"), "w") as f:
    f.write("#!%s -IB\n" % sys.executable + r'''
import os, sys
state = os.environ["FAKE_STATE"]
args = sys.argv[1:]
def path(n): return os.path.join(state, n)
def get(n): return open(path(n)).read() if os.path.exists(path(n)) else None
def put(n, v):
    if v is None:
        if os.path.exists(path(n)): os.remove(path(n))
    else: open(path(n), "w").write(v)
def log(what): open(os.environ["FAKE_CALLS"], "a").write(what + "\n")
if args[-2:-1] == ["--project"]: project, args = args[-1], args[:-2]
elif "--project" in args[:4]:
    i = args.index("--project"); project = args[i + 1]; args = args[:i] + args[i + 2:]
else: project = None
head = " ".join(args[:2])
if head == "project show": sys.exit(0)
if project != "appliance": sys.exit("Error: no such project")
if args[0] == "list":
    if get("state") is None: sys.exit(0)
    if "json" in args:
        print(get("list.json")); sys.exit(0)
    print("%s,%s" % (args[1], get("state"))); sys.exit(0)
if head == "snapshot list": print(get("snapshots")); sys.exit(0)
if head == "snapshot restore":
    log("restore " + args[3])
    if get("restore-fails"): sys.exit("Error: Failed to restore the snapshot")
    put("tailscale", None)
    put("env", get("snapshot-env") if args[3] == "blank" else "ENV_NAME=test\n")
    sys.exit(0)
if head in ("snapshot delete", "snapshot create"):
    log(head.split()[1] + " " + args[3]); sys.exit(0)
if args[0] == "start": log("start"); put("state", "RUNNING"); sys.exit(0)
if head == "network get":
    log("network get " + " ".join(args[2:]))
    if get("nat") is None: sys.exit("Error: not found")
    print(get("nat")); sys.exit(0)
if args[0] == "exec":
    cmd = args[-1]
    if cmd == "true": sys.exit(0)
    if cmd == "command -v tailscale": sys.exit(0 if get("tailscale") else 1)
    if cmd == "command -v curl": sys.exit(1 if get("no-curl") else 0)
    if cmd == "getent hosts github.com": sys.exit(1 if int(get("starting") or 0) else 0)
    if "apt-get install" in cmd: log("install curl"); put("no-curl", None); sys.exit(0)
    if "tailscale logout" in cmd:
        log("tailscale logout")
        if get("logout-fails"): print("no route to the control server"); sys.exit(1)
        sys.exit(0)
    if "ENV_NAME" in cmd:
        env = get("env")
        if env is None: print("no-suite")
        else: print("\n".join(l.replace("ENV_NAME=", "env_name=") for l in env.splitlines() if l.startswith("ENV_NAME=")))
        sys.exit(0)
    if cmd.startswith("test -f") and cmd.endswith("/.env"): sys.exit(0 if get("env") is not None else 1)
    if "github.com" in cmd:
        # `starting`: how many tries still find the network down, as just after a restore.
        left = int(get("starting") or 0)
        if left: put("starting", str(left - 1))
        print("" if left or get("no-curl") else get("internet") or "curl_exit=28"); sys.exit(0)
    log("exec " + cmd); sys.exit(0)
sys.exit("fake incus: unexpected " + " ".join(args))
''')
# The devbox's own connection works in STEP 2's comparison, unless told otherwise; anything else that would leave this
# machine doesn't.
with open(os.path.join(FAKE, "curl"), "w") as f:
    f.write("#!/bin/sh\n[ -e \"$FAKE_STATE/devbox-offline\" ] || echo 'HTTP/2 200'\n")
for name in ("sudo", "systemctl"):
    with open(os.path.join(FAKE, name), "w") as f:
        f.write('#!/bin/sh\necho "%s $*" >> "$FAKE_CALLS"\nexit 1\n' % name)
for name in os.listdir(FAKE):
    os.chmod(os.path.join(FAKE, name), 0o755)
os.environ.update(PATH=FAKE + os.pathsep + os.environ["PATH"], FAKE_STATE=STATE, FAKE_CALLS=CALLS)

spec = importlib.util.spec_from_file_location("dtt", os.path.join(HERE, "..", "deploy_to_test.py"))
dtt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dtt)

passed = failed = 0


def check(name, good, detail=""):
    global passed, failed
    if good:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s%s" % (name, ": " + str(detail) if detail != "" else ""))


def log(what):
    with open(CALLS, "a") as f:
        f.write(what + "\n")


dtt.step0 = lambda attempts=0, check_only=False: dtt.incus_access()
dtt.step3_tailnet = lambda: log("step 3")
dtt.ensure_guest_dns = lambda: None
dtt.step5_version = lambda: log("step 5")
dtt.step6_test_inbox = lambda: log("step 6")
dtt.authorise_host_key = lambda: None
dtt.guest_eth0_ip = lambda: "192.0.2.10"
dtt.guest_host_key_fingerprint = lambda: "SHA256:fictitious"
dtt.restore_terminal = lambda: None
dtt.sh = lambda cmd, cwd=None, check=True: log("installer" if dtt.BOOTSTRAP in cmd else "ran " + " ".join(cmd))
slept = []
dtt.time.sleep = slept.append


def guest(env="ENV_NAME=test\n", snapshots="blank\nclean", state="RUNNING", tailscale="yes", **more):
    """A made-up guest: what it holds, unless told otherwise, is the installed TEST suite with both snapshots."""
    shutil.rmtree(STATE, ignore_errors=True)
    os.makedirs(STATE)
    net = more.pop("device", {"type": "nic", "network": "testbr0"})
    files = {"env": env, "snapshots": snapshots, "state": state, "tailscale": tailscale,
             "internet": "HTTP/2 200", "nat": "true", **more}
    files["list.json"] = json.dumps([{"name": "workforce-test", "expanded_devices": {"eth0": net}}])
    for name, value in files.items():
        if value is not None:
            with open(os.path.join(STATE, name.replace("_", "-")), "w") as f:
                f.write(value)


def run(*argv, typed=None):
    """(exit code, output, calls that did something). `typed` is the answer to the question; None: nobody there."""
    open(CALLS, "w").close()
    asked = []

    def answer(prompt=""):
        asked.append(prompt)
        print(prompt)
        if typed is None:
            raise EOFError
        return typed
    dtt.input = answer
    out = io.StringIO()
    sys.argv = ["deploy_to_test.py"] + list(argv)
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        try:
            dtt.main()
            rc = 0
        except SystemExit as e:
            rc = e.code if isinstance(e.code, int) else 0 if e.code is None else 1
    run.asked = len(asked)
    return rc, out.getvalue(), [l for l in open(CALLS).read().splitlines() if l]


NAME = "workforce-test"

# --- what goes together
guest()
for argv, words in ((["--blank", "--fresh"], "can't be used together"),
                    (["--blank", "--skip-to", "2"], "can't be used with --skip-to 2"),
                    (["--blank", "--skip-to", "5"], "can't be used with --skip-to 5")):
    rc, out, calls = run(*argv, typed=NAME)
    check("%s is refused" % " ".join(argv), rc == 2 and words in out, (rc, out[-200:]))
    check("%s touches nothing" % " ".join(argv), calls == [], calls)

# --- the whole run, in order
guest()
rc, out, calls = run("--blank", typed=NAME)
check("--blank: works", rc == 0, (rc, out[-300:]))
check("--blank: signs out of Tailscale, restores blank, then every step with a real install", calls ==
      ["tailscale logout", "restore blank", "step 3", "installer", "step 5", "step 6"], calls)
check("--blank: asks once", run.asked == 1, run.asked)
check("--blank: the question names the guest", "Type workforce-test to wipe it" in out, out[:900])
check("--blank: says what is lost", "gone for good" in out and "databases" in out)
check("--blank: says the installed baseline stays", "The snapshot 'clean' stays" in out)
check("the last screen says which option does what", "--fresh   back to the installed, verified suite (snapshot 'clean')" in out
      and "--blank   wipe the guest and install from nothing (snapshot 'blank')" in out, out[-600:])
guest(state="STOPPED")
rc, out, calls = run("--blank", "--skip-to", "1", typed=NAME)
check("--blank --skip-to 1: a stopped guest is started first, to look at what it holds", rc == 0 and calls[:3] ==
      ["start", "tailscale logout", "restore blank"], (rc, calls))

# --- a guest with nothing on it yet, and no Tailscale
guest(env=None, tailscale=None, snapshots="blank")
rc, out, calls = run("--blank", typed=NAME)
check("--blank on a blank guest: works, no Tailscale to sign out of", rc == 0 and calls[:2] == ["restore blank", "step 3"], (rc, calls))
check("--blank without a clean snapshot: says nothing can bring the suite back", "nothing here can bring back" in out, out[:900])

# --- it asks, and only the guest's name is a yes
for typed, label in ((None, "nobody to ask"), ("", "just Enter"), ("yes", "'yes'"), ("workforce-test-prev", "another name")):
    guest()
    rc, out, calls = run("--blank", typed=typed)
    check("--blank, %s: stops" % label, rc == 1 and "Nothing was changed" in out, (rc, out[-200:]))
    check("--blank, %s: touches nothing" % label, calls == [], calls)

# --- not the TEST guest
for attr, value in (("INSTANCE", "workforce-test-prev"), ("PROJECT", "default")):
    guest(state="STOPPED")             # and it isn't even started, to look at it
    was = getattr(dtt, attr)
    setattr(dtt, attr, value)
    rc, out, calls = run("--blank", typed=value)
    check("--blank, %s %s: refused" % (attr.lower(), value), rc == 1 and "only ever wipes the TEST guest 'workforce-test'" in out, (rc, out[-300:]))
    check("--blank, %s %s: touches nothing, doesn't ask" % (attr.lower(), value), calls == [] and run.asked == 0, calls)
    setattr(dtt, attr, was)
for env, label in (("ENV_NAME=prod\n", "a production suite"), ("APP_VERSION=1\n", "a suite that doesn't say")):
    guest(env=env)
    rc, out, calls = run("--blank", typed=NAME)
    check("--blank, %s on it: refused" % label, rc == 1 and "may not be the TEST guest" in out, (rc, out[-300:]))
    check("--blank, %s on it: touches nothing, doesn't ask" % label, calls == [] and run.asked == 0, calls)

# --- no blank snapshot, or one that isn't blank
guest(snapshots="clean")
rc, out, calls = run("--blank", typed=NAME)
check("no blank snapshot: says so and where to look", rc == 1 and "needs snapshot 'blank'" in out and "RUNBOOK.md" in out, (rc, out[-300:]))
check("no blank snapshot: touches nothing, doesn't ask", calls == [] and run.asked == 0, calls)
guest(snapshot_env="ENV_NAME=test\n")
rc, out, calls = run("--blank", typed=NAME)
check("a 'blank' that holds a suite: stops before anything is installed", rc == 1 and "can't test a fresh install" in out.replace("\n", " ")
      and "installer" not in calls and "step 3" not in calls, (rc, calls, out[-300:]))

# --- things that go wrong on the way
guest(restore_fails="yes")
rc, out, calls = run("--blank", typed=NAME)
check("the restore fails: stops, and says how to get the guest back on the tailnet", rc == 1 and "Failed to restore" in out
      and "again without --blank" in out and "step 3" not in calls, (rc, calls, out[-300:]))
guest(logout_fails="yes")
rc, out, calls = run("--blank", typed=NAME)
check("Tailscale won't sign out: says to remove the device, and carries on", rc == 0 and "remove its old device by hand" in out
      and "restore blank" in calls, (rc, calls))

# --- --fresh and --snapshot as before, and the blank snapshot is never replaced
guest()
rc, out, calls = run("--fresh")
check("--fresh: restores the installed suite, asks nothing, signs out of nothing, installs nothing", rc == 0 and run.asked == 0
      and calls == ["restore clean", "step 3", "step 5", "step 6"], (rc, calls))
guest()
rc, out, calls = run("--snapshot")
check("--snapshot: replaces only 'clean'", rc == 0 and calls[-2:] == ["delete clean", "create clean"]
      and not any("blank" in c for c in calls), calls)
guest()
rc, out, calls = run("--blank", "--snapshot", typed=NAME)
check("--blank --snapshot: 'blank' is restored, never deleted or taken", rc == 0
      and [c for c in calls if "blank" in c] == ["restore blank"] and calls[-2:] == ["delete clean", "create clean"], calls)
was = dtt.SNAPSHOT
dtt.SNAPSHOT = dtt.BLANK_SNAPSHOT
for opt in ("--snapshot", "--blank", "--fresh"):
    guest()
    rc, out, calls = run(opt, typed=NAME)
    check("%s, both snapshots given one name: refused, nothing touched" % opt, rc == 2 and "the same name" in out and calls == [], (rc, calls))
dtt.SNAPSHOT = was

# --- STEP 2: a guest just restored answers `incus exec` before its network is up, which isn't "no internet"
for argv, restored in ((["--fresh"], ["restore clean"]), (["--blank"], ["tailscale logout", "restore blank"])):
    guest(starting="4")
    slept.clear()
    rc, out, calls = run(*argv, typed=NAME)
    check("%s, the network up after a while: carries on" % argv[0], rc == 0 and calls[:len(restored)] == restored
          and "step 3" in calls, (rc, calls, out[-300:]))
    check("%s, the network up after a while: waited, and said so" % argv[0], slept == [dtt.NET_WAIT] * 4
          and "may still be starting" in out, (slept, out[-300:]))
    check("%s, the network up after a while: no word of the firewall" % argv[0], "ufw" not in out and
          not any(c.startswith("network get") for c in calls), calls)
guest(starting="2", no_curl="yes")
rc, out, calls = run("--blank", typed=NAME)
check("a blank guest without curl: installed once names resolve, and it carries on", rc == 0
      and calls.count("install curl") == 1 and "step 3" in calls, (rc, calls, out[-300:]))
check("the wait covers a slow start: 25 seconds or more", (dtt.NET_TRIES - 1) * dtt.NET_WAIT >= 25)
guest(internet="", devbox_offline="yes")
slept.clear()
rc, out, calls = run("--skip-to", "2")
check("the devbox has no internet either: says that at once", rc == 1 and "the devbox itself has no outbound internet" in out
      and slept == [], (rc, slept, out[-300:]))

# --- STEP 2: no way out to the internet (issue 613)
guest(internet="", nat="false")
rc, out, calls = run("--skip-to", "2")
check("bridge NAT off: stops and gives the command", rc == 1 and "testbr0' has ipv4.nat=false" in out
      and "sudo incus network set testbr0 ipv4.nat=true --project appliance" in out, (rc, out[-900:]))
check("bridge NAT off: only read, nothing restarted or changed", calls == ["network get testbr0 ipv4.nat"], calls)
guest(internet="", nat="")
rc, out, calls = run("--skip-to", "2")
check("bridge NAT not set: the same", rc == 1 and "ipv4.nat=not set" in out, out[-900:])
guest(internet="")
rc, out, calls = run("--skip-to", "2")
check("bridge NAT on: says so, and looks at the firewall next", rc == 1 and "ipv4.nat=true, as it should" in out
      and "ufw route allow in on testbr0" in out and "network set" not in out, out[-900:])
guest(internet="", device={"type": "nic"})
rc, out, calls = run("--skip-to", "2")
check("the bridge can't be read: says so", rc == 1 and "Couldn't read the bridge's NAT setting" in out, out[-900:])
check("no sudo, no systemctl", not any(c.startswith(("sudo", "systemctl", "ran")) for c in calls), calls)
check("the old service isn't named any more", "incus-nat" not in out)

shutil.rmtree(WORK, ignore_errors=True)
print("deploy-to-test self-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
