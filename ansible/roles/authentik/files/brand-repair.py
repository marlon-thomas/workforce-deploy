# Workforce issue 507: two brands named authentik-default, merged into one, on the sign-in server.
#
# On a fresh install authentik's worker applies its own default-brand.yaml at the moment this role applies
# workforce-app.yaml. Neither sees the other's uncommitted brand, so there can be two, and from then on nothing that
# names that domain applies any more (authentik's check that a brand's domain is unique refuses it). The role runs this
# before each try of workforce-app.yaml, and once after it. The rules are the appliance controller's own
# (identity/brand.mjs in the Workforce source), where the controller runs:
#   - only brands whose domain is exactly authentik-default, and only when there are two or more: with one or none this
#     changes nothing. A brand of any other domain (an organisation's own) is never touched, the default one or not;
#   - the one marked default is kept. It gets the branding of the one that Workforce's set-up wrote, Workforce's
#     recovery flow, and whatever flows, certificate and application it has none of and a duplicate has; where no
#     duplicate has any of authentik's own flows either, those that exist. The duplicates are then deleted. With no
#     brand at all marked default, the kept one is made the default;
#   - all of it in one transaction that holds every brand's row: it happens whole, or not at all.
# Run by the image's own python in authentik-server, this file on stdin: `python -` (before), `python - after` (after).
# "after" looks again every 5 seconds, for 2 minutes at most, until authentik has applied its default-brand.yaml: until
# then a second brand may still come. It prints lines for the operator, "workforce-brands: …", with nothing secret.
# Exit: 0 one brand or none, or merged into one; 1 there are duplicates and they couldn't be merged, or the brands
# couldn't be read (nothing was changed).
# bin/tests/brand-repair-test.sh tests the decision; bin/tests/authentik-brand-e2e.sh runs it on a live authentik.
DOMAIN = "authentik-default"
RECOVERY = "workforce-recovery"
# What authentik's own default-brand.yaml gives the default brand.
FLOWS = {"flow_authentication": "default-authentication-flow", "flow_invalidation": "default-invalidation-flow",
         "flow_user_settings": "default-user-settings-flow", "flow_request": "default-request"}


def wf_plan(rows):
    """What to do about these brands: None (nothing), or which to keep, which one's branding it takes, whether to make it
    the default, whether to give it authentik's own flows, and which to delete. `rows`: one dict per brand, with id,
    domain, default, recovery (its recovery flow is Workforce's), branded (its title isn't authentik's) and configured
    (it has one of authentik's own flows)."""
    ours = [r for r in rows if r["domain"] == DOMAIN]
    if len(ours) < 2:
        return None
    # The best of several: the one with the recovery flow (the set-up's last write), then branded, then the default,
    # then the lowest id, so the same brands always give the same answer.
    best = sorted(ours, key=lambda r: (-4 * r["recovery"] - 2 * r["branded"] - r["default"], r["id"]))
    keep = ([r for r in best if r["default"]] or best)[0]
    promote = not keep["default"] and not any(r["default"] for r in rows)
    return {"keep": keep["id"], "promote": promote,
            "branding_from": best[0]["id"] if best[0]["id"] != keep["id"] and best[0]["branded"] else None,
            "own_flows": promote or (keep["default"] and not any(r["configured"] for r in ours)),
            "delete": sorted(r["id"] for r in ours if r["id"] != keep["id"])}


def wf_named(rows):
    """The brands named authentik-default in words, for the operator."""
    out = []
    for r in sorted((r for r in rows if r["domain"] == DOMAIN), key=lambda r: (not r["default"], r["id"])):
        title = "".join(c for c in str(r["title"])[:40] if c.isalnum() or c in " ._-")
        out.append("%s (titled %s, %s, %s recovery flow)" % (r["id"], title or "nothing", "the default" if r["default"]
                                                             else "not the default", "with the" if r["recovery"] else "without the"))
    return "; ".join(out)


def wf_main(after):
    import os
    import signal
    import sys
    import time

    class TookTooLong(BaseException):
        """The time limit: no "except Exception" on its way can swallow it."""

    def late(*_):
        raise TookTooLong()

    signal.signal(signal.SIGALRM, late)
    sys.path.insert(0, "/authentik")
    os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")
    import django
    django.setup()
    from django.db import connection, transaction
    from authentik.blueprints.models import BlueprintInstance
    from authentik.brands.models import Brand
    from authentik.flows.models import Flow

    untitled = Brand._meta.get_field("branding_title").default

    def row(b):
        return {"id": str(b.pk), "domain": b.domain, "default": bool(b.default), "title": b.branding_title,
                "recovery": bool(b.flow_recovery_id) and b.flow_recovery.slug == RECOVERY,
                "branded": b.branding_title != untitled, "configured": any(getattr(b, f + "_id") is not None for f in FLOWS)}

    def merge(plan, brands):
        keep, gone = brands[plan["keep"]], [brands[i] for i in plan["delete"]]
        if plan["branding_from"]:
            src = brands[plan["branding_from"]]
            for f in Brand._meta.concrete_fields:
                if f.name.startswith("branding_"):
                    setattr(keep, f.name, getattr(src, f.name))
            keep.attributes = {**(keep.attributes or {}), **(src.attributes or {})}
        joined = {}
        for dup in gone:
            for f in Brand._meta.concrete_fields:      # its flows, certificate and application
                if f.many_to_one and getattr(keep, f.attname) is None:
                    setattr(keep, f.attname, getattr(dup, f.attname))
            for f in Brand._meta.many_to_many:
                joined.setdefault(f.name, []).extend(getattr(dup, f.name).all())
            dup.delete()
        if plan["promote"]:
            keep.default = True
        keep.flow_recovery = Flow.objects.filter(slug=RECOVERY).first() or keep.flow_recovery
        for field, slug in FLOWS.items() if plan["own_flows"] else ():
            if getattr(keep, field + "_id") is None:
                setattr(keep, field, Flow.objects.filter(slug=slug).first())
        keep.save()
        for name, more in joined.items():
            getattr(keep, name).add(*more)

    def settled():
        """Whether authentik's default-brand.yaml can no longer make a second one: applied at least once, with any
        outcome, or switched off, or not there while a default brand exists (it makes one only when none does)."""
        own = BlueprintInstance.objects.filter(path="default/default-brand.yaml").first()
        return (own.status != "unknown" or not own.enabled) if own else Brand.objects.filter(default=True).exists()

    def one_pass():
        """Looks, and merges what there is to merge: whether that went well, what to say, and whether no second brand can
        come any more (asked first: then the brands looked at after it are all there will be). 60 seconds at most."""
        rows, last = [], False
        signal.alarm(60)
        try:
            try:
                last = settled()
                rows = [row(b) for b in Brand.objects.select_related("flow_recovery")]
                if wf_plan(rows) is None:
                    n = sum(r["domain"] == DOMAIN for r in rows)
                    return True, "%s named %s, nothing to merge" % ("one" if n else "none", DOMAIN), last
                with transaction.atomic():
                    with connection.cursor() as cursor:
                        cursor.execute("SET LOCAL lock_timeout = '20s'")
                        cursor.execute("SET LOCAL statement_timeout = '30s'")
                    brands = {str(b.pk): b for b in Brand.objects.select_for_update().order_by("pk")}
                    rows = [row(b) for b in brands.values()]
                    plan = wf_plan(rows)       # decided again, from the rows now held
                    if plan is not None:
                        merge(plan, brands)
                return True, "merged into one, from " + wf_named(rows), last
            finally:
                signal.alarm(0)
        except (Exception, TookTooLong) as e:
            return False, (wf_named(rows) + " couldn't be merged into one (%s)" if wf_plan(rows) else
                           "the brands couldn't be checked (%s)") % type(e).__name__, last

    until = time.monotonic() + (120 if after else 0)
    while True:
        ok, said, last = one_pass()
        print("workforce-brands: " + said, flush=True)
        if not ok or last or not after:
            return 0 if ok else 1
        if time.monotonic() > until:
            print("workforce-brands: authentik still hasn't applied its own default brand after 2 minutes; going on without it")
            return 0
        time.sleep(5)


if __name__ == "__main__":
    import sys
    sys.exit(wf_main(sys.argv[1:] == ["after"]))
