# Workforce ADR-0039, second security review: settings inside authentik that a blueprint can't make, converged on
# every identity run (`ak shell`, idempotent). Prints "sign-in hardening converged" when done.
#
# 1. The first-run (OOBE) page is closed for good. On a fresh install nothing else sets authentik's Setup flag, so
#    anyone could open /setup, set akadmin's password and be the authentik superuser with no code. The blueprint
#    also refuses the flow and the gateway doesn't route it; this is the third lock.
# 2. Wrong tries keep counting. authentik stops lowering an account's score at its lower limit (-5 by default),
#    which is also where the blueprint's lock starts, and its password stage gives up only on a drop in the score,
#    which the floor capped. With the floor far below the lock, every wrong try lowers the score; the blueprint
#    checks the lock on every password sent (finding 6).
# 3. The emergency administrator's authenticator apps from before ADR-0039 (added when no code was needed) are
#    removed once; one it adds through its own page afterwards is kept and is then always asked for.
# 4. Workforce issue 347 (reviews, rounds 3 and 4): a sign-in, or an authenticator-app page, started before this
#    blueprint keeps the plan it was built with, and the limit on code emails needs the plan as this blueprint builds
#    it. A plan is left over if it still holds authentik's own email set-up step (it sends codes with no limit; the
#    blueprint no longer inserts it), or a code step (sign-in, or the app page's email code) whose policies aren't
#    re-checked on every request (an old plan of the app page: the limit would never run there), or a code step with
#    no "no code checked" guard after it. A left-over plan is removed from its session, and that sign-in or page
#    starts again from the beginning. Runs after the blueprint is applied, on every converge; finds nothing once the
#    old plans are gone. (A request in flight at that moment could write its plan back; a later converge finds it.)
from authentik.core.apps import Setup
from authentik.core.models import User
from authentik.stages.authenticator_totp.models import TOTPDevice
from authentik.tenants.utils import get_current_tenant

if not Setup.get():
    Setup.set(True)
    print("first-run page closed")

tenant = get_current_tenant()
if tenant.reputation_lower_limit > -100:
    tenant.reputation_lower_limit = -100
    tenant.save(update_fields=["reputation_lower_limit"])
    print("wrong tries keep counting below the lock")

admin = User.objects.filter(username="admin").first()
if admin is not None:
    attributes = dict(admin.attributes or {})
    workforce = dict(attributes.get("workforce") or {})
    if not workforce.get("app_reviewed"):
        removed, _ = TOTPDevice.objects.filter(user=admin).delete()
        workforce["app_reviewed"] = True
        attributes["workforce"] = workforce
        admin.attributes = attributes
        admin.save(update_fields=["attributes"])
        print(f"emergency administrator: {removed} old authenticator app(s) removed")

from django.utils.timezone import now
from authentik.core.models import Session
from authentik.core.sessions import SessionStore
from authentik.flows.markers import ReevaluateMarker
from authentik.flows.views.executor import SESSION_KEY_PLAN

EMAIL_SET_UP = "workforce-email-code"                                    # authentik's email set-up step
CODE_STEPS = ("default-authentication-mfa-validation", "workforce-confirm-by-email")
GUARD = "workforce-no-code-checked"


def left_over(plan):
    """Is this flow plan one this blueprint wouldn't build (see 4. above)? Stages are told apart by name."""
    bindings = list(getattr(plan, "bindings", None) or [])
    markers = list(getattr(plan, "markers", None) or [])
    names = [getattr(getattr(b, "stage", None), "name", "") for b in bindings]
    if EMAIL_SET_UP in names:
        return True
    for i, name in enumerate(names):
        if name in CODE_STEPS:
            if not isinstance(markers[i] if i < len(markers) else None, ReevaluateMarker):
                return True
            if GUARD not in names[i + 1:]:
                return True
    return False


codec = SessionStore()
flushed = 0
for key, raw in Session.objects.filter(expires__gt=now()).values_list("session_key", "session_data").iterator():
    try:
        data = codec.decode(raw)
        plan = data.get(SESSION_KEY_PLAN) if isinstance(data, dict) else None
        if plan is None or not left_over(plan):
            continue
    except Exception:
        continue
    data.pop(SESSION_KEY_PLAN, None)
    Session.objects.filter(session_key=key).update(session_data=codec.encode(data))
    flushed += 1
if flushed:
    print(f"{flushed} sign-in(s) or authenticator-app page(s) from before the code-email limit started again")

print("sign-in hardening converged")
