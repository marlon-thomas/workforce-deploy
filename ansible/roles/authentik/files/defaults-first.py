# authentik's own sign-in set-up first, then Workforce's (review of Workforce issue 652).
#
# authentik ships about thirty set-up files of its own (/blueprints/default and others). Its worker applies them at its
# first start, and again when a new authentik changes them, one by one and in its own time. workforce-app.yaml changes
# things those files make. One of them applied after ours puts its own values back: the sign-in page is titled
# "Welcome to authentik!", the password step checks one more kind of password (which shows by its timing which usernames
# exist, issue 462), authentik's own rules on the password and code steps lose the guard that refuses on an error, and
# people can change their own email address. authentik looks at a file again only when it changes, so that would last
# until the next update. On a new server it happened in three first installs of seven.
#
# So the role runs this before it applies ours: it waits until the worker has applied every one of them and has none
# queued (the same file can be queued twice). One that isn't applied although nothing is queued for a minute is asked
# for, once, as authentik's admin page does it: authentik's worker tries a file it couldn't apply again within the hour,
# which would come after ours. One that can't be applied at all is named, and stops nothing. It changes nothing else, so
# it is safe to run again; on a server where they are all applied it takes a few seconds.
# Run by the image's own python in authentik-server, this file on stdin: `python -`. It prints lines for the operator,
# "workforce-defaults: …", with nothing secret. Exit: 0 ours can go next; 3 still not after 20 minutes (its worker isn't
# running, say); anything else: authentik or its database isn't ready for the question yet.
# The appliance controller's identity-setup (controller-identity.py) does the same with the same functions.
# bin/tests/defaults-first-test.sh tests the decision; bin/tests/authentik-brand-e2e.sh runs it on a live authentik.
LIMIT = 20 * 60


# ---- the same here and in controller-identity.py (bin/tests/defaults-first-test.sh compares them) ----
WF_OURS = ("workforce-app.yaml", "webmail-app.yaml")


def wf_defaults(files, rows, asked):
    """Where authentik is with its own set-up files. `files`: {path: the file's hash}; `rows`: authentik's record of each,
    {path: (switched on, the hash last applied, whether an apply of it is queued or running)}; `asked`: the paths asked
    for here. Three lists of paths: waiting (an apply is to come, or authentik hasn't seen the file yet), idle (not
    applied, and nothing is to come), failed (the same, after it was asked for)."""
    waiting, idle, failed = [], [], []
    for path, now in sorted(files.items()):
        switched_on, applied, coming = rows.get(path, (True, None, True))
        if coming:
            waiting.append(path)
        elif switched_on and applied != now:
            (failed if path in asked else idle).append(path)
    return waiting, idle, failed


def wf_defaults_first(limit, say, pause=5, patience=60):
    """Waits until authentik has applied its own set-up files, `limit` seconds at most. The paths still to come then: none
    when it has (or when one can't be applied, which is said)."""
    import time

    from authentik.blueprints.models import BlueprintInstance
    from authentik.blueprints.v1.labels import LABEL_AUTHENTIK_INSTANTIATE
    from authentik.blueprints.v1.tasks import apply_blueprint, blueprints_discovery, blueprints_find
    from authentik.tasks.models import Task
    from authentik.tenants.models import Tenant
    from django_dramatiq_postgres.models import TaskState

    # The files authentik's own discovery applies, less ours (which its worker finds there too, with the same content).
    files = {f.path: f.hash for f in blueprints_find() if f.path.rpartition("/")[2] not in WF_OURS
             and not (f.meta and f.meta.labels.get(LABEL_AUTHENTIK_INSTANTIATE, "").lower() == "false")}
    start = quiet = time.monotonic()
    asked, told = set(), 0
    while True:
        tenant = Tenant.objects.filter(ready=True).first()
        waiting, idle, failed = sorted(files), [], []
        if tenant is not None:
            with tenant:
                # In this order: a discovery queues before it ends, and an apply writes its hash before it ends, so what
                # ends between two of these questions is seen by the next one.
                to_come = Task.objects.exclude(state__in=(TaskState.DONE, TaskState.REJECTED))
                looking = to_come.filter(actor_name=blueprints_discovery.actor_name).exists()
                queued = set(to_come.filter(actor_name=apply_blueprint.actor_name).values_list("rel_obj_id", flat=True))
                found = {b.path: b for b in BlueprintInstance.objects.filter(path__in=list(files))}
                rows = {path: (b.enabled, b.last_applied_hash, str(b.pk) in queued) for path, b in found.items()}
                waiting, idle, failed = wf_defaults(files, rows, asked)
                if not (looking or waiting or idle):
                    if failed:
                        say("authentik can't apply these files of its own, so Workforce's set-up goes on without them: "
                            + ", ".join(failed))
                    else:
                        say("authentik has applied its own set-up (%d files)" % len(files))
                    return []
                if looking or queued:
                    quiet = time.monotonic()
                elif idle and time.monotonic() - quiet >= patience:
                    for path in idle:
                        apply_blueprint.send_with_options(args=(found[path].pk,), rel_obj=found[path])
                        asked.add(path)
        left = waiting + idle
        if time.monotonic() - start >= limit:
            say("authentik still hasn't applied its own set-up: " + (", ".join(left) or "it is looking at its files"))
            return left or ["its files"]
        if time.monotonic() - start >= told:
            say("waiting for authentik to apply its own set-up (%d files to go)" % len(left))
            told += 60
        time.sleep(pause)
# ---- the same until here ----


if __name__ == "__main__":
    import os
    import sys

    sys.path.insert(0, "/authentik")
    os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")
    import django

    django.setup()
    sys.exit(3 if wf_defaults_first(LIMIT, lambda said: print("workforce-defaults: " + said, flush=True)) else 0)
