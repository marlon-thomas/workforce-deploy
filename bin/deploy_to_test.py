#!/usr/bin/env python3
"""
deploy_to_test.py — deploy the workforce suite to the TEST appliance: the
Incus system container `workforce-test` (project `appliance`) on the devbox.

Incus is the ONLY supported test platform. The devbox is a VPS without
/dev/kvm, so Vagrant/libvirt VMs cannot run there; the appliance is an Incus
*container* (handover note 2026-10-11 §6, ADR-0014 topology note).

  STEP 0  host prerequisites (read-only checks; the only sudo it may run is
          the one-time trust import of the private test CA)
  STEP 1  the appliance exists and is running   (--fresh or --blank: restore a
          snapshot first, see below)
  STEP 2  the guest has outbound internet       (HTTPS probe; the bridge's NAT)
  STEP 3  Tailscale + DuckDNS                   (guest on the tailnet, both
          test names pointing at its tailnet IP — before any install, because
          the installer's OIDC discovery goes through the public hostname)
  STEP 4  install the suite if it is not there  (bootstrap.py --host <guest>
          over SSH: host key pinned from the guest itself via incus, this
          host's key authorised for root; interactive prompts on first install)
  STEP 5  converge to environments/test.env:APP_VERSION + verify
          (deploylib.converge — the SAME code deploy_to_prod.py runs; only the
          transport differs: `incus exec … sudo -u workforce_app_sa -H bash -lc`)

In STEPS 4 and 5 the guest's install.sh / update.sh use the Workforce image only by the digest
the release key signed (cosign.pub, bin/lib/signatures.sh; Workforce issue 422) and refuse one
that doesn't verify. STEP 0 stops first when this bundle has no cosign.pub.

Usage (on the devbox, from a clone of this repo):
  python3 bin/deploy_to_test.py                 # full journey (idempotent)
  python3 bin/deploy_to_test.py --check-only    # STEP 0 only
  python3 bin/deploy_to_test.py --skip-to 5     # just converge + verify
  python3 bin/deploy_to_test.py --fresh         # back to the installed suite (snapshot 'clean'), then converge
  python3 bin/deploy_to_test.py --blank         # wipe the guest (snapshot 'blank'), then install from nothing
  python3 bin/deploy_to_test.py --snapshot      # after a verified run: re-take 'clean'

The two snapshots, and which option to use (Workforce issue 612):
  'clean'  the suite INSTALLED and verified. --fresh restores it, so STEP 4 finds the suite
           there and skips the install: it is not a test of a fresh install. --snapshot
           replaces it.
  'blank'  the guest BEFORE any install (ssh and a fixed address, no suite, no Tailscale).
           --blank restores it, so STEP 4 really installs and asks its questions. It wipes
           the guest, so it names the guest and asks first, and it stops if the guest isn't
           the TEST one. Taken once, by hand (RUNBOOK.md); nothing here replaces or deletes it.

Incus access: as a member of `incus-admin`, or via passwordless `sudo incus`
(detected automatically). Creating the container itself (project, storage
pool, profile, network with its NAT) is a one-time manual step — RUNBOOK.md
"Test appliance (Incus)".

Everything the guest runs comes from the deployment bundle (cloned from
origin by bootstrap.py) — nothing is ever hand-edited in the guest.
"""

import argparse
import getpass
import json
import os
import platform
import re
import shlex
import shutil
import socket
import subprocess
import sys
import time
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import deploylib                                    # noqa: E402
ENV_DIR = os.path.normpath(os.path.join(HERE, "..", "environments"))
BOOTSTRAP = os.path.join(HERE, "bootstrap.py")

DUCKDNS_API = "https://www.duckdns.org/update"   # the DuckDNS service endpoint

# Host-side token file (outside the repo), overridable via the environment.
DUCKDNS_TOKEN_FILE = os.environ.get("DUCKDNS_TOKEN_FILE") or os.path.expanduser(
    os.path.join("~", ".config", "workforce-dev", "duckdns.env"))


def _load_test_env():
    env = {}
    path = os.path.join(ENV_DIR, "test.env")
    if os.path.isfile(path):
        with open(path) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, _, val = line.partition("=")
                env[key.strip()] = val.strip()
    return env


TEST_ENV = _load_test_env()
BASE_DOMAIN = TEST_ENV.get("BASE_DOMAIN")
APP_HOSTNAME = (f"{TEST_ENV['WF_SUBDOMAIN']}.{BASE_DOMAIN}"
                if BASE_DOMAIN and TEST_ENV.get("WF_SUBDOMAIN") else None)
AUTH_HOSTNAME = (f"{TEST_ENV['AUTH_SUBDOMAIN']}.{BASE_DOMAIN}"
                 if BASE_DOMAIN and TEST_ENV.get("AUTH_SUBDOMAIN") else None)

# The appliance (environments/test.env; defaults = the devbox as built 2026-10-11).
INSTANCE = TEST_ENV.get("INCUS_INSTANCE", "workforce-test")
PROJECT = TEST_ENV.get("INCUS_PROJECT", "appliance")
SNAPSHOT = TEST_ENV.get("INCUS_SNAPSHOT") or "clean"               # the installed, verified suite
BLANK_SNAPSHOT = TEST_ENV.get("INCUS_BLANK_SNAPSHOT") or "blank"   # the guest before any install
# The one guest --blank may wipe (project, instance). Written here as well as in test.env, so that an
# environment file edited to point at another guest can't point the wipe at it too.
BLANK_ONLY = ("appliance", "workforce-test")
TS_HOSTNAME = TEST_ENV.get("TAILSCALE_HOSTNAME", INSTANCE)
SSH_KEY = os.path.expanduser(TEST_ENV.get("GUEST_SSH_KEY", "~/.ssh/id_ed25519"))
SERVICE_USER = "workforce_app_sa"
WORKDIR = deploylib.WORKDIR

# `incus` or `sudo -n incus` — decided in STEP 0 (see incus_access()).
INCUS = ["incus"]


def duckdns_name(hostname):
    if hostname and BASE_DOMAIN and hostname.endswith("." + BASE_DOMAIN):
        return hostname[:-(len(BASE_DOMAIN) + 1)]
    return hostname


def require_hostnames():
    if not (APP_HOSTNAME and AUTH_HOSTNAME):
        fail(f"hostnames could not be derived from {ENV_DIR}/test.env "
             "(needs BASE_DOMAIN, WF_SUBDOMAIN, AUTH_SUBDOMAIN).")


OS = platform.system()
DISTRO = ""
if OS == "Linux":
    try:
        with open("/etc/os-release") as f:
            DISTRO = "fedora" if "fedora" in f.read().lower() else "other"
    except OSError:
        DISTRO = "other"

MISSING = []

# Privileged fixes the script runs itself via sudo (prompt on this TTY) —
# today only the one-time import of the private test CA into the trust store.
PRIV_TASKS = []


def priv(why, cmds):
    """Register an idempotent privileged fix (deduped by first command)."""
    key = " ".join(map(str, cmds[0]))
    for t in PRIV_TASKS:
        if t["key"] == key:
            if why not in t["whys"]:
                t["whys"].append(why)
            return
    PRIV_TASKS.append({"key": key, "whys": [why], "cmds": cmds})


def say(msg=""):
    print(msg, flush=True)


def ok(msg):
    print(f"  [OK]   {msg}", flush=True)


def warn(msg):
    print(f"  [WARN] {msg}", flush=True)


def note(msg):
    print(f"  [..]   {msg}", flush=True)


def fail(msg):
    print(f"\n  [FAIL] {msg}\n", flush=True)
    sys.exit(1)


def sh(cmd, cwd=None, check=True):
    """Run a command, streaming output to the terminal (interactive prompts
    stay interactive)."""
    printable = " ".join(str(c) for c in cmd[:8])
    note(f"$ {printable}{' …' if len(cmd) > 8 else ''}")
    try:
        r = subprocess.run(cmd, cwd=cwd, check=False)
        if check and r.returncode != 0:
            fail(f"command failed (exit {r.returncode}): {printable}")
        return r
    except FileNotFoundError:
        fail(f"command not found: {cmd[0]}")


def sh_out(cmd, cwd=None, check=False):
    """Run a command CAPTURING output (for probes and value extraction).
    This is deliberately a separate function from sh() — the original
    single helper with an optional capture flag caused the probe bug where
    output printed to the terminal but stdout was None."""
    try:
        return subprocess.run(cmd, cwd=cwd, check=False,
                              capture_output=True, text=True)
    except FileNotFoundError:
        fail(f"command not found: {cmd[0]}")


def have(cmd):
    return shutil.which(cmd) is not None


def pause_for_manual(instructions):
    print()
    warn("ACTION NEEDED — run these in a terminal, then come back here:")
    for line in instructions:
        print(f"    {line}")
    try:
        input("\n  Press Enter when done… ")
    except EOFError:
        fail("no interactive terminal available — fix the items above and re-run.")



# ============================================================ incus transport

def incus(*args):
    """Run an incus command against the appliance's project, capturing output."""
    return sh_out(INCUS + list(args) + ["--project", PROJECT])


def guest(cmd, as_service_user=False):
    """Run a shell command inside the guest (as root, or as the service user
    through a login shell — the same identity the installer and update.sh use).
    Returns (returncode, combined output)."""
    # sudo -u, not -i: -i re-parses the command through the target's shell, so $vars
    # meant for an inner `sh -c '…'` (deploylib.GUARDED_PULL) were expanded one layer
    # early — the guard became a no-op and `exit $rc` always exited 0.
    inner = (["sudo", "-n", "-u", SERVICE_USER, "-H", "bash", "-lc", cmd]
             if as_service_user else ["bash", "-lc", cmd])
    r = sh_out(INCUS + ["exec", INSTANCE, "--project", PROJECT, "--"] + inner)
    return r.returncode, (r.stdout or "") + (r.stderr or "")


def incus_access():
    """Pick the incus invocation that can see the appliance's project: plain
    `incus` for incus-admin members, else passwordless `sudo -n incus`. A
    member of the restricted `incus` group only sees its own per-user project,
    which is why plain `incus list --project appliance` can look empty."""
    global INCUS
    for prefix in (["incus"], ["sudo", "-n", "incus"]):
        r = sh_out(prefix + ["project", "show", PROJECT])
        if r.returncode == 0:
            INCUS = prefix
            return True
    return False


def instance_state():
    """'RUNNING' | 'STOPPED' | … | None when the instance does not exist."""
    r = incus("list", INSTANCE, "-c", "ns", "--format", "csv")
    for line in (r.stdout or "").splitlines():
        name, _, state = line.partition(",")
        if name == INSTANCE:
            return state.strip()
    return None


def snapshot_exists(name):
    r = incus("snapshot", "list", INSTANCE, "--format", "csv", "-c", "n")
    return name in [l.strip() for l in (r.stdout or "").splitlines()]


def guest_eth0_ip():
    rc, out = guest("ip -4 -o addr show dev eth0 | awk '{print $4}' | cut -d/ -f1")
    ip = out.strip().splitlines()[-1].strip() if out.strip() else ""
    return ip if rc == 0 and re.match(r"^\d+\.\d+\.\d+\.\d+$", ip) else None



# ============================================================ STEP 0

def step0(attempts=0, check_only=False):
    say("\n───────── STEP 0: host prerequisites ─────────")
    MISSING.clear()
    PRIV_TASKS.clear()

    if OS != "Linux":
        fail("the TEST appliance runs in Incus on the devbox — run this script "
             "there (it is Linux-only).")

    # Workforce issue 422: the guest's install.sh / update.sh use an image only by the digest the
    # release key signed, checked against the bundle's cosign.pub. Without the key every deploy would
    # be refused there, so say so before anything is touched.
    key_problem = deploylib.release_key_problem(os.path.join(HERE, ".."))
    if key_problem and check_only:
        MISSING.append(key_problem)
    elif key_problem:
        fail(key_problem)
    else:
        ok("cosign.pub present: the guest checks each image's signature before using it")

    if not have("incus"):
        MISSING.append("incus CLI — the devbox runs Incus (zabbly repo); this "
                       "host is not the appliance host")
    elif incus_access():
        how = "incus-admin" if INCUS == ["incus"] else "passwordless sudo"
        ok(f"incus can manage project '{PROJECT}' (via {how})")
        state = instance_state()
        if state is None:
            MISSING.append(f"Incus instance '{INSTANCE}' not found in project "
                           f"'{PROJECT}' — create it once by hand (RUNBOOK.md, "
                           "'Test appliance (Incus)'); this script never creates "
                           "or destroys the container")
        else:
            ok(f"appliance '{INSTANCE}' exists ({state})")
    else:
        user = os.environ.get("USER") or os.environ.get("LOGNAME", "")
        MISSING.append(
            f"no admin access to Incus project '{PROJECT}' — either  sudo usermod "
            f"-aG incus-admin {user}  (then log out & back in) or allow "
            "passwordless sudo for incus")

    for tool in ("ssh-keygen", "curl"):
        if not have(tool):
            MISSING.append(f"{tool} — install it (apt-get install openssh-client curl)")
    if not os.path.isfile(SSH_KEY) or not os.path.isfile(SSH_KEY + ".pub"):
        MISSING.append(f"SSH key pair {SSH_KEY}(.pub) — bootstrap.py authenticates "
                       "to the guest's root with it (GUEST_SSH_KEY in test.env)")
    else:
        ok(f"SSH key for the guest: {SSH_KEY}")

    # paramiko (bootstrap.py talks SSH through it)
    try:
        import paramiko  # noqa: F401
        ok("paramiko (python SSH)")
    except ImportError:
        note("installing paramiko…")
        sh([sys.executable, "-m", "pip", "install", "--user", "paramiko"])
        try:
            import paramiko  # noqa: F401
            ok("paramiko (installed just now)")
        except ImportError:
            MISSING.append(f"paramiko — run:  {sys.executable} "
                           "-m pip install --user paramiko")

    # TLS material for the test environment's mode (the env file decides; we
    # just honour it). certs mode: a workstation private CA must exist AND be
    # trusted here. Fully idempotent — "already done" states are detected and
    # skipped; only the one-time sudo trust import is ever escalated.
    tenv = _load_test_env()
    if tenv.get("TLS_MODE") == "certs":
        if not have("openssl"):
            MISSING.append("openssl — needed for the private test CA "
                           "(dnf/apt install openssl)")
        else:
            ca_dir = os.path.expanduser(
                tenv.get("TLS_CA_DIR", "~/.config/workforce-dev/testca"))
            want_hosts = {f"{tenv.get('WF_SUBDOMAIN')}.{tenv.get('BASE_DOMAIN')}",
                          f"{tenv.get('AUTH_SUBDOMAIN')}.{tenv.get('BASE_DOMAIN')}",
                          # staff webmail under the app's name (bin/staff-mail.sh --private-ca)
                          f"*.{tenv.get('WF_SUBDOMAIN')}.{tenv.get('BASE_DOMAIN')}"}
            leaf = os.path.join(ca_dir, "tls.crt")

            def _san_hosts():
                """DNS names on the leaf's SAN (set), or None when unreadable."""
                r = sh_out(["openssl", "x509", "-in", leaf, "-noout",
                            "-ext", "subjectAltName"])
                if r.returncode != 0:
                    return None
                return set(re.findall(r"DNS:([^,\s]+)", r.stdout or ""))

            def _ready():
                return all(os.path.isfile(os.path.join(ca_dir, n))
                           for n in ("tls.crt", "tls.key", "ca.crt")) \
                    and _san_hosts() == want_hosts

            if _ready():
                ok(f"test CA leaf matches this environment's hostnames ({ca_dir})")
            else:
                note("private test CA missing or stale for these hostnames — "
                     "generating (root reused if it already exists)…")
                try:
                    sh(["bash", os.path.join(HERE, "gen-test-ca.sh"), "test"])
                except SystemExit:
                    pass
                ok("test CA + leaf generated") if _ready() else MISSING.append(
                    "gen-test-ca.sh failed — run manually:  "
                    "bash deploy/bin/gen-test-ca.sh test")

            if _ready():
                # Is the root ACTUALLY trusted on this machine? The definitive
                # check verifies the leaf against the system default store
                # (distro-agnostic; 'OK' only after a real import).
                v = sh_out(["openssl", "verify", leaf])
                if v.returncode == 0:
                    ok("test root CA trusted by this machine (system store)")
                else:
                    anchor = ("/etc/pki/ca-trust/source/anchors/care-angels-testca.crt"
                              if DISTRO == "fedora" else
                              "/usr/local/share/ca-certificates/care-angels-testca.crt")
                    refresh = ("update-ca-trust" if DISTRO == "fedora"
                               else "update-ca-certificates")
                    priv("import the test root CA into this machine's "
                         "trust store",
                         [["sudo", "cp", os.path.join(ca_dir, "ca.crt"), anchor],
                          ["sudo", refresh]])

    # Privileged fixes we CAN take ourselves: run them via sudo now (the
    # password prompt lands on this TTY) and re-probe, instead of pushing a
    # "run this in another terminal" errand on the human. If sudo fails or
    # there is no TTY, the item degrades to the manual list.
    if PRIV_TASKS and check_only:
        # --check-only never changes anything: report, don't run.
        for t in PRIV_TASKS:
            MISSING.append(t["whys"][0] + " — a full run does this via sudo:  "
                           + " &&  ".join(" ".join(map(str, c)) for c in t["cmds"]))
        PRIV_TASKS.clear()
    if check_only:
        if MISSING:
            warn("would need attention before a deploy:")
            for m in MISSING:
                print(f"    - {m}")
        else:
            say("  All prerequisites satisfied.")
        return
    if PRIV_TASKS:
        if attempts >= 2:
            for t in PRIV_TASKS:
                MISSING.append(t["whys"][0] + " — manual:  "
                               + " &&  ".join(" ".join(c) for c in t["cmds"]))
            PRIV_TASKS.clear()
        else:
            say("Privileged host fixes available — running them now via "
                "sudo (a password prompt may appear):")
            for t in PRIV_TASKS:
                for w in t["whys"]:
                    print(f"    - {w}")
            failed = []
            for t in PRIV_TASKS:
                for c in t["cmds"]:
                    try:
                        rc = subprocess.run(c).returncode
                    except Exception:
                        rc = 127
                    if rc != 0:
                        failed.append((t, c))
                        break
            PRIV_TASKS.clear()
            for t, c in failed:
                MISSING.append(t["whys"][0] + " — auto-fix failed; run:  "
                               + " ".join(map(str, c)))
            return step0(attempts + 1, check_only)

    if MISSING:
        if attempts >= 2:
            fail("prerequisites still missing after 3 rounds — fix manually "
                 "and re-run.")
        pause_for_manual(MISSING)
        return step0(attempts + 1, check_only)

    say("  All prerequisites satisfied.")


# ============================================================ STEP 1

def start_guest():
    """Start the appliance if it isn't running, and wait until `incus exec` answers."""
    state = instance_state()
    if state != "RUNNING":
        note(f"starting '{INSTANCE}' (was {state})…")
        r = incus("start", INSTANCE)
        if r.returncode != 0:
            fail("could not start the appliance: " + (r.stderr or r.stdout or "").strip())
    for _ in range(30):
        rc, _out = guest("true")
        if rc == 0:
            break
        time.sleep(2)
    else:
        fail("the appliance is running but `incus exec` does not answer.")


def require_test_name():
    """--blank wipes the guest, so it must be the TEST one by name, before anything else is done to it…"""
    if (PROJECT, INSTANCE) != BLANK_ONLY:
        fail(f"--blank only ever wipes the TEST guest '{BLANK_ONLY[1]}' in project '{BLANK_ONLY[0]}', and "
             f"environments/test.env names '{INSTANCE}' in project '{PROJECT}'. Nothing was changed.")


def require_test_suite():
    """…and by what is installed on it. Any doubt stops here, with nothing changed."""
    rc, out = guest(f"if [ -e {WORKDIR}/.env ]; then sed -n 's/^ENV_NAME=/env_name=/p' {WORKDIR}/.env | "
                    "tail -n 1; else echo no-suite; fi")
    said = out.strip()
    if rc == 0 and said in ("no-suite", "env_name=test"):
        return
    fail(f"--blank stopped: the suite on '{INSTANCE}' doesn't say it is the test environment "
         f"({WORKDIR}/.env: {said or 'no ENV_NAME, or it could not be read'}), so this may not be the TEST guest. "
         "Nothing was changed. Look at what it holds before doing anything else.")


def confirm_blank():
    """Name the guest, say what is lost, and take only its name as a yes."""
    say(f"\n  --blank WIPES the guest '{INSTANCE}' (Incus project '{PROJECT}') and puts back its snapshot")
    say(f"  '{BLANK_SNAPSHOT}', from before anything was installed. Everything on it now is gone for good: the")
    say("  databases, uploaded files, staff mail, settings, passwords and local backups.")
    if snapshot_exists(SNAPSHOT):
        say(f"  The snapshot '{SNAPSHOT}' stays, so --fresh can still bring back the suite as it was when that was taken;")
        say("  STEP 3 then asks for a new Tailscale login, because this signs the guest's old device out.")
    else:
        say(f"  There is no '{SNAPSHOT}' snapshot, so nothing here can bring back the suite that is on it now.")
    try:
        answer = input(f"\n  Type {INSTANCE} to wipe it, or press Enter to stop: ").strip()
    except EOFError:
        fail("--blank asks before it wipes the guest, and there is nobody here to ask: run it in a terminal. "
             "Nothing was changed.")
    if answer != INSTANCE:
        fail(f"--blank stopped: '{INSTANCE}' wasn't typed. Nothing was changed.")


def leave_tailnet():
    """Sign the guest out of Tailscale before it is wiped. The blank guest joins as a new device, and the old
    one would otherwise stay signed in on the list with a key nobody holds any more. --fresh doesn't do this:
    its snapshot holds the device's own state. Returns True when the guest was signed out."""
    rc, _ = guest("command -v tailscale")
    if rc != 0:
        return False
    rc, out = guest("timeout 30 tailscale logout")
    if rc != 0:
        warn("couldn't sign the guest out of Tailscale (" + ((out.strip().splitlines() or ["no detail"])[-1])
             + "): remove its old device by hand in Tailscale's admin page.")
        return False
    ok("guest signed out of Tailscale (if its old entry is still listed in Tailscale's admin page, remove it "
       "there so the new one can have its name)")
    return True


def restore_snapshot(name, extra=""):
    r = incus("snapshot", "restore", INSTANCE, name)
    if r.returncode != 0:
        fail("snapshot restore failed: " + (r.stderr or r.stdout or "").strip() + extra)
    ok(f"restored '{name}'")


def step1(fresh, blank=False):
    say("\n───────── STEP 1: the appliance ─────────")
    if blank:
        require_test_name()
    if instance_state() is None:
        fail(f"instance '{INSTANCE}' is gone from project '{PROJECT}' — recreate "
             "it per RUNBOOK.md 'Test appliance (Incus)', then re-run.")
    if fresh:
        if not snapshot_exists(SNAPSHOT):
            fail(f"--fresh needs snapshot '{SNAPSHOT}', which does not exist yet "
                 "— run once without --fresh, then --snapshot.")
        note(f"restoring snapshot '{SNAPSHOT}' (the installed, verified baseline)…")
        # No tailscale logout first: the snapshot holds the node's own state,
        # so the restored guest comes back as the same tailnet device.
        restore_snapshot(SNAPSHOT)
    if blank:
        if not snapshot_exists(BLANK_SNAPSHOT):
            fail(f"--blank needs snapshot '{BLANK_SNAPSHOT}' (the guest before any install), which does not exist. "
                 "Nothing was changed. It is taken once, by hand, on a guest with no suite: RUNBOOK.md, "
                 "'Test appliance (Incus)', step 6. This script never makes it, because an installed guest "
                 "isn't blank.")
        start_guest()                  # what is on it decides whether it may be wiped
        require_test_suite()
        confirm_blank()
        signed_out = leave_tailnet()
        note(f"restoring snapshot '{BLANK_SNAPSHOT}' (no suite)…")
        restore_snapshot(BLANK_SNAPSHOT, "\n  The guest is signed out of Tailscale now: run again without --blank "
                                         "to put it back on the tailnet." if signed_out else "")
    start_guest()
    if blank and installed():
        fail(f"snapshot '{BLANK_SNAPSHOT}' holds an installed suite ({WORKDIR}/.env is there), so this can't test a "
             "fresh install. Make a new blank one by hand: RUNBOOK.md, 'Test appliance (Incus)'.")
    if blank:
        ok(f"'{INSTANCE}' is blank: STEP 4 installs from nothing. If a later step stops, fix it and run again "
           "WITHOUT --blank; it carries on from there.")
    have_snaps = [f"'{n}' for {opt}" for n, opt in ((SNAPSHOT, "--fresh"), (BLANK_SNAPSHOT, "--blank"))
                  if snapshot_exists(n)]
    ok(f"'{INSTANCE}' is running" + (f" (snapshots: {', '.join(have_snaps)})" if have_snaps else ""))


# ============================================================ STEP 2

PROBE_CMD = "curl -4 -m 8 -sI https://github.com | head -1"


def guest_internet_ok():
    """HTTPS deliberately: some networks blackhole plain-HTTP to Ubuntu
    mirrors while everything else works."""
    rc, out = guest(PROBE_CMD)
    return any(code in out for code in ("200", "301", "302")), out


# A guest that has just started (after --fresh, --blank or a stop) answers `incus exec` before its network and
# DNS are up, so the first try can fail with nothing wrong.
NET_TRIES, NET_WAIT = 10, 3


def guest_internet():
    """(works, what the last try printed), given the time a guest needs to start. A devbox without internet of
    its own stops it after the first try."""
    for attempt in range(NET_TRIES):
        # A blank guest may have no curl yet, which would look like no internet (and STEP 3 needs it too). Only once
        # names resolve: before that apt could only fail.
        if guest("command -v curl")[0] != 0 and guest("getent hosts github.com")[0] == 0:
            note("installing curl in the guest…")
            guest("export DEBIAN_FRONTEND=noninteractive; timeout 180 sh -c "
                  "'apt-get update -qq && apt-get install -y -qq curl ca-certificates'")
        good, out = guest_internet_ok()
        if good:
            return True, out
        if attempt == 0:
            host = sh_out(["curl", "-4", "-m", "8", "-sI", "https://github.com"])
            if not (host.stdout or "").upper().lstrip().startswith("HTTP"):
                fail("the devbox itself has no outbound internet — fix that first.")
            note("the guest has no internet yet; it may still be starting, so trying again for up to two minutes…")
        if attempt + 1 < NET_TRIES:
            time.sleep(NET_WAIT)
    return False, out


def bridge_nat():
    """(bridge, its ipv4.nat) as Incus has them: the network the guest's eth0 is on, from the instance or its
    profile. None for either that can't be read."""
    r = incus("list", INSTANCE, "--format", "json")
    try:
        inst = [i for i in json.loads(r.stdout or "[]") if i.get("name") == INSTANCE][0]
        eth0 = inst["expanded_devices"]["eth0"]
        bridge = eth0.get("network") or eth0.get("parent")
    except (ValueError, LookupError, TypeError, AttributeError):
        return None, None
    if not bridge:
        return None, None
    r = incus("network", "get", bridge, "ipv4.nat")
    return bridge, ((r.stdout or "").strip() or "not set") if r.returncode == 0 else None


def step2():
    say("\n───────── STEP 2: verify guest internet ─────────")
    good, out = guest_internet()
    if good:
        ok(f"guest has outbound internet ({out.strip().splitlines()[-1] if out.strip() else 'probe'})")
        return
    # The guest's way out is Incus's own NAT on its bridge (ipv4.nat=true). Read here and named below, never
    # changed: it is the devbox's network, not this deploy's (Workforce issue 613).
    bridge, nat = bridge_nat()
    net = bridge or "<the guest's bridge>"
    if bridge and nat is not None and nat != "true":
        why = (f"The bridge '{bridge}' has ipv4.nat={nat}, so nothing carries the guest's traffic out. Turn it on:\n"
               f"    sudo incus network set {bridge} ipv4.nat=true --project {PROJECT}\n  then run this again.")
    else:
        why = ((f"The bridge '{bridge}' has ipv4.nat=true, as it should." if nat else
                f"Couldn't read the bridge's NAT setting. It must be true:  sudo incus network get {net} ipv4.nat "
                f"--project {PROJECT}")
               + "\n  Next: the devbox's firewall. With ufw on, the guest's forwarded traffic must be let through:\n"
                 f"    sudo ufw status verbose          (see 'routed')\n"
                 f"    sudo ufw route allow in on {net}\n"
                 "  and the guest's DNS, which must be 1.1.1.1 and 8.8.8.8.")
    _rc, diag = guest("ip -4 -o addr show dev eth0; ip route; cat /etc/resolv.conf; "
                      + PROBE_CMD + "; echo curl_exit=$?")
    fail("the guest has no outbound internet although the host does. Guest state:\n    "
         + diag.strip().replace("\n", "\n    ")
         + "\n  " + why + "\n  RUNBOOK.md, 'Test appliance (Incus)', steps 2 to 4.")


# ============================================================ STEP 3 (tailnet+DNS)

def restore_terminal():
    """bootstrap drives the local terminal in raw mode for the remote PTY
    session. If it dies mid-session (interrupt, connection drop), the
    terminal can stay raw — no echo, broken newlines — which feels like
    the script 'didn't return control'. Restore unconditionally."""
    if OS != "Windows":
        subprocess.run(["stty", "sane"], check=False)
        print()


def read_duckdns_token():
    if os.path.isfile(DUCKDNS_TOKEN_FILE):
        with open(DUCKDNS_TOKEN_FILE) as f:
            for line in f:
                if line.startswith("DUCKDNS_TOKEN="):
                    return line.split("=", 1)[1].strip()
    say(f"  No token file at {DUCKDNS_TOKEN_FILE}")
    return getpass.getpass("  DuckDNS token (input hidden): ").strip()


def ensure_guest_dns():
    """Public names must resolve inside the guest (image pulls, mail relays, AI providers). Tailscale
    must not own its DNS: with MagicDNS on and no tailnet-wide resolvers it answered SERVFAIL for every
    public name (8 November 2026). Idempotent, so it runs on every deploy, --skip-to 5 included."""
    rc, _ = guest("command -v tailscale >/dev/null && tailscale set --accept-dns=false")
    rc, _ = guest('test "$(readlink /etc/resolv.conf)" = /run/systemd/resolve/stub-resolv.conf')
    if rc != 0:
        note("pointing the guest's resolv.conf back at systemd-resolved…")
        guest("cp -a /etc/resolv.conf /root/resolv.conf.before-$(date +%F) 2>/dev/null; "
              "ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf && "
              "systemctl restart systemd-resolved")
    rc, _ = guest("for i in 1 2 3 4 5; do getent hosts ghcr.io >/dev/null && exit 0; sleep 2; done; exit 1")
    if rc != 0:
        fail("the guest can't resolve public names (ghcr.io). Check `resolvectl status` inside it.")
    ok("guest resolves public names")


def step3_tailnet():
    """Put the guest on the tailnet and point DuckDNS at it BEFORE any install:
    the playbook's OIDC discovery check resolves the public hostname, which
    must already reach this guest."""
    say("\n───────── STEP 3: Tailscale + DuckDNS ─────────")
    require_hostnames()
    rc, out = guest("tailscale ip -4 2>/dev/null")
    ip = out.strip().splitlines()[0].strip() if rc == 0 and out.strip() else ""
    if ip.startswith("100."):
        ok(f"guest already on the tailnet: {ip}")
    else:
        rc, _ = guest("command -v tailscale")
        if rc != 0:
            note("installing Tailscale inside the guest (one-time)…")
            rc, out = guest("curl -fsSL https://tailscale.com/install.sh | sh")
            if rc != 0:
                fail("Tailscale install failed in the guest:\n" + out[-800:])
        # --accept-dns=false: the guest is reached over the tailnet but never needs its names; letting
        # Tailscale own resolv.conf broke every public lookup (ghcr.io, mail relays) on 8 November 2026.
        join = f"tailscale up --hostname={shlex.quote(TS_HOSTNAME)} --accept-dns=false"
        if getattr(main, "ts_auth_key", None):
            join += f" --auth-key={shlex.quote(main.ts_auth_key)}"
            note("joining the tailnet with the provided auth key…")
        else:
            say("  A login URL will appear — open it in a browser and approve the device.")
        # Interactive: stream it (the login URL must reach the operator).
        sh(INCUS + ["exec", INSTANCE, "--project", PROJECT, "--", "bash", "-lc", join],
           check=False)
        rc, out = guest("tailscale ip -4")
        ip = out.strip().splitlines()[0].strip() if rc == 0 and out.strip() else ""
        if not ip.startswith("100."):
            fail(f"could not read the guest's tailnet IP (got: {ip!r}).")
        ok(f"guest tailnet IP: {ip}")

    token = read_duckdns_token()
    qs = urllib.parse.urlencode({
        "domains": ",".join(n for n in (duckdns_name(APP_HOSTNAME),
                                        duckdns_name(AUTH_HOSTNAME)) if n),
        "token": token, "ip": ip, "verbose": "true"})
    try:
        with urllib.request.urlopen(f"{DUCKDNS_API}?{qs}", timeout=30) as resp:
            body = resp.read().decode().strip()
    except Exception as exc:
        fail(f"DuckDNS update failed: {exc}")
    if not body.upper().startswith("OK"):
        fail(f"DuckDNS rejected the update (response: {body[:200]!r}). "
             "Check the token, then re-run with --skip-to 3.")
    ok("DuckDNS records updated.")

    for host in (APP_HOSTNAME, AUTH_HOSTNAME):
        resolved = ""
        for _ in range(6):
            try:
                resolved = socket.gethostbyname(host)
                if resolved == ip:
                    break
            except socket.gaierror:
                pass
            time.sleep(5)
        if resolved == ip:
            ok(f"{host} → {resolved}")
        else:
            warn(f"{host} → {resolved or 'unresolved'} (expected {ip}); "
                 f"DNS caching — retry shortly or:  echo '{ip} {host}' | sudo tee -a /etc/hosts")


# ============================================================ STEP 4 (installer)

def installed():
    rc, _ = guest(f"test -f {WORKDIR}/.env")
    return rc == 0


def authorise_host_key():
    """Make sure this host's public key may log in as root in the guest (the
    guest's root password is locked). incus exec is the trusted channel."""
    with open(SSH_KEY + ".pub") as f:
        pub = f.read().strip()
    rc, _ = guest("install -d -m 700 /root/.ssh && touch /root/.ssh/authorized_keys && "
                  "chmod 600 /root/.ssh/authorized_keys && grep -qxF "
                  + shlex.quote(pub) + " /root/.ssh/authorized_keys || echo "
                  + shlex.quote(pub) + " >> /root/.ssh/authorized_keys")
    if rc != 0:
        fail("could not authorise this host's SSH key for root in the guest.")


def guest_host_key_fingerprint():
    """The guest's ED25519 host-key fingerprint, read through incus — so
    bootstrap.py can PIN it instead of trusting first contact over the network."""
    rc, out = guest("ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
    m = re.search(r"(SHA256:\S+)", out)
    if rc != 0 or not m:
        fail("could not read the guest's SSH host key (is openssh-server installed?).")
    return m.group(1)


def step4(reinstall):
    say("\n───────── STEP 4: install the suite ─────────")
    if installed() and not reinstall:
        ok(f"suite already installed in the guest ({WORKDIR}/.env present) — "
           "version changes happen in STEP 5")
        return
    ip = guest_eth0_ip()
    if not ip:
        fail("could not read the guest's eth0 address.")
    authorise_host_key()
    fp = guest_host_key_fingerprint()
    ok(f"guest {ip}, host key pinned {fp}")
    say("  First install: the installer asks for the service-user password, a")
    say("  GitHub PAT (read:packages), admin password and backup target, here in")
    say("  this terminal. The test-CA leaf is shipped automatically.")
    cmd = [sys.executable, BOOTSTRAP, "--host", ip, "--user", "root",
           "--keyfile", SSH_KEY, "--host-key-fingerprint", fp, "--env", "test"]
    try:
        sh(cmd)
    except KeyboardInterrupt:
        restore_terminal()
        say("\n  (interrupted — the installer is resumable; rerun this "
            "script with --skip-to 4 --reinstall)")
        raise SystemExit(130)
    finally:
        restore_terminal()


# ============================================================ STEP 5 (version)

def step5_version():
    """Shared converge+verify: identical code path to deploy_to_prod's.
    Only the transport differs — incus exec as the service user."""
    say("\n───────── STEP 5: converge to pinned version + verify ─────────")
    target = TEST_ENV.get("APP_VERSION")
    if not target:
        fail("environments/test.env has no APP_VERSION pin")

    def run(cmd):
        rc, out = guest(cmd, as_service_user=True)
        if rc != 0:
            say(out)                       # show what went wrong, not just rc
        return rc, out

    current = deploylib.box_version(run)
    if not current:
        fail(f"cannot read APP_VERSION from {WORKDIR}/.env in the guest "
             "(install failed?)")
    if current == target:
        ok(f"appliance already on the pinned version {target}")
        deploylib.reload_gateway(run)      # update.sh does this itself on a version change
    else:
        deploylib.converge(run, target)
    ca = os.path.expanduser(
        TEST_ENV.get("TLS_CA_DIR", "~/.config/workforce-dev/testca") + "/ca.crt")
    require_hostnames()
    deploylib.verify_buildmeta(f"https://{APP_HOSTNAME}/api/v1/build-meta",
                               target, cafile=ca, insecure=True)
    # #15: remind the operator while the one-time admin password record is still on the box
    # (only installs that auto-generated it). The value itself is never printed: deploy output
    # ends up in logs, CI artefacts and pasted transcripts.
    rc, _ = guest(f"test -s {WORKDIR}/secrets/initial-admin-password")
    if rc == 0:
        warn(f"the auto-generated admin password is still on the box: {WORKDIR}/secrets/initial-admin-password")
        say(f"  read it with: sudo incus exec --project {PROJECT} {INSTANCE} -- cat "
            f"{WORKDIR}/secrets/initial-admin-password")
        say("  then store it in your password manager, change it after first sign-in, and delete the file")


def step6_test_inbox():
    """The test inbox (owner, 8 November 2026), when environments/test.env says TEST_INBOX=on: mailpit's web UI
    at https://testmail.<app host>, behind its own password. bin/test-inbox.sh makes the password on the box and
    keeps it only in its .env; it is handed back once, the first time, for the summary. Returns (url, new
    password or None), or None when it's off."""
    if (TEST_ENV.get("TEST_INBOX") or "").strip().lower() != "on":
        return None
    say("\n───────── STEP 6: test inbox ─────────")
    rc, out = guest(f"cd {WORKDIR} && ./bin/test-inbox.sh on", as_service_user=True)
    if rc != 0:
        warn("the test inbox didn't start: " + (out.strip().splitlines() or ["no detail"])[-1])
        return None
    url = new = None
    for line in out.splitlines():
        if line.startswith("TEST_INBOX_URL="):
            url = line.split("=", 1)[1].strip()
        elif line.startswith("TEST_INBOX_NEW_PASSWORD="):
            new = line.split("=", 1)[1].strip()
    ok(f"test inbox at {url}")
    return url, new


def take_snapshot():
    """(Re)take the baseline snapshot --fresh restores. Only after a verified run. Never the blank one."""
    if snapshot_exists(SNAPSHOT):
        r = incus("snapshot", "delete", INSTANCE, SNAPSHOT)
        if r.returncode != 0:
            fail("could not replace the old snapshot: " + (r.stderr or "").strip())
    r = incus("snapshot", "create", INSTANCE, SNAPSHOT)
    if r.returncode != 0:
        fail("snapshot failed: " + (r.stderr or r.stdout or "").strip())
    ok(f"snapshot '{SNAPSHOT}' taken — `--fresh` now resets to this state")


# ============================================================ main

def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--fresh", action="store_true",
                    help=f"restore snapshot '{SNAPSHOT}' (the suite installed and verified) first, then run the "
                         "journey; not a fresh install")
    ap.add_argument("--blank", action="store_true",
                    help=f"WIPE the guest: restore snapshot '{BLANK_SNAPSHOT}' (no suite) first, then install from "
                         "nothing; names the guest and asks before it does it")
    ap.add_argument("--check-only", action="store_true",
                    help="run STEP 0 (prerequisite report) and exit")
    ap.add_argument("--skip-to", type=int, default=0, choices=[0, 1, 2, 3, 4, 5],
                    help="resume at step N (runs that step and everything after): "
                         "0 prereqs, 1 appliance, 2 guest-internet, "
                         "3 Tailscale+DuckDNS, 4 install, 5 version converge")
    ap.add_argument("--reinstall", action="store_true",
                    help="STEP 4 runs bootstrap.py even when the suite is installed "
                         "(the installer resumes/re-converges)")
    ap.add_argument("--snapshot", action="store_true",
                    help=f"after a successful verify, (re)take snapshot '{SNAPSHOT}' (never '{BLANK_SNAPSHOT}')")
    ap.add_argument("--tailscale-auth-key",
                    help="join the tailnet unattended (else a login URL is shown)")
    args = ap.parse_args()
    if args.blank and args.fresh:
        ap.error(f"--blank and --fresh can't be used together: --blank wipes the guest and installs from nothing "
                 f"(snapshot '{BLANK_SNAPSHOT}'); --fresh goes back to the installed suite (snapshot '{SNAPSHOT}').")
    if args.blank and args.skip_to > 1:
        ap.error(f"--blank can't be used with --skip-to {args.skip_to}: the guest is wiped in step 1, and everything "
                 "after it has to run again. Leave --skip-to out.")
    if SNAPSHOT == BLANK_SNAPSHOT and (args.blank or args.fresh or args.snapshot):
        ap.error(f"environments/test.env gives INCUS_SNAPSHOT and INCUS_BLANK_SNAPSHOT the same name ('{SNAPSHOT}'), "
                 "so an installed suite would replace the blank guest. Give them different names.")

    say("═══════════════════════════════════════════════════════")
    say(f"  Workforce Suite → TEST appliance (Incus: {PROJECT}/{INSTANCE})")
    say("═══════════════════════════════════════════════════════")

    main.ts_auth_key = args.tailscale_auth_key
    step0(check_only=args.check_only)   # always: it also decides how incus is invoked
    if args.check_only:
        say("\nCheck complete — nothing was changed.")
        return

    if args.skip_to <= 1:
        step1(args.fresh, args.blank)
    if args.skip_to <= 2:
        step2()
    if args.skip_to <= 3:
        step3_tailnet()
    ensure_guest_dns()   # every run: public DNS must work in the guest before anything is pulled
    if args.skip_to <= 4:
        step4(args.reinstall)
    if args.skip_to <= 5:
        step5_version()
    inbox = step6_test_inbox()
    if args.snapshot:
        take_snapshot()

    require_hostnames()
    say("\n═══════════════════════════════════════════════════════")
    say("  TEST appliance deployed.")
    say(f"    App:     https://{APP_HOSTNAME}")
    say(f"    Sign-in: https://{AUTH_HOSTNAME}   (user: admin)")
    if inbox:
        say(f"    Test inbox: {inbox[0]}   (user: test)")
        if inbox[1]:
            # Shown this once, like the sign-in line: the owner reads test codes and emails here.
            say(f"      password: {inbox[1]}")
            say(f"      shown only now; kept in {WORKDIR}/.env (TEST_INBOX_PASSWORD) on the test box only")
        else:
            say(f"      password: in {WORKDIR}/.env on the test box (TEST_INBOX_PASSWORD); read it with")
            say(f"      sudo incus exec --project {PROJECT} {INSTANCE} -- grep TEST_INBOX_PASSWORD {WORKDIR}/.env")
    say("  Reachable from any device on your tailnet (test-CA root installed).")
    say("  To start again, deploy_to_test.py with:")
    say(f"    --fresh   back to the installed, verified suite (snapshot '{SNAPSHOT}'); no install is tested")
    say(f"    --blank   wipe the guest and install from nothing (snapshot '{BLANK_SNAPSHOT}'); asks first")
    say("═══════════════════════════════════════════════════════")


if __name__ == "__main__":
    main()
