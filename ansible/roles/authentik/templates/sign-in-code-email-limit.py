# Workforce issue 347 (ADR-0039, amendment of 11 November 2026): how often the sign-in server sends a person a
# sign-in code by email. The decision only: plain Python, nothing from authentik or Django, so that
# bin/tests/code-email-limit-test.sh tests it with python3 alone.
#
# workforce-app.yaml.j2 includes this file at the top of the expression policy workforce-code-email-limit, and adds
# the authentik part below it (the lock, the record of codes sent, holding back a refused one). authentik runs an
# expression as the body of a function, so this file holds only constants and functions; nothing in it runs on its
# own. It is a Jinja include: never write two braces, or a brace and a percent or hash sign, side by side here.
#
# The owner's values (11 November 2026): one minute between codes, at most 5 new codes in any 15 minutes, then 15
# minutes' wait. Every code email to the person counts, whichever sign-in or page asked for it: the first code of a
# sign-in is sent when the code page opens, so if first codes were free, starting again would be a way round the
# limit. So a person may be sent 6 codes in any 15 minutes (the first and 5 new ones), each at least a minute after
# the one before, and after the sixth nothing more for 15 minutes.
#
# Apart from the count of wrong codes (code-tries.py, Workforce issues 462 and 468): asking for a code never counts as a
# wrong one, and a wrong code never uses up an email. This file shares nothing with that one and is never loaded beside
# it: both have names like WF_WINDOW and WF_KEEP, and the limit must hold whatever happens to the other.

WF_GAP = 60                      # seconds between two code emails to one person
WF_WINDOW = 15 * 60              # the period the allowance is counted over
WF_MOST = 6                      # code emails in any WF_WINDOW: the first code and 5 new ones
WF_COOLDOWN = 15 * 60            # the wait once the allowance is used up
WF_LOOKBACK = WF_WINDOW + WF_COOLDOWN   # how far back the record of codes sent is read
WF_KEEP = 2 * WF_LOOKBACK         # the least time a record of the limit is kept, whatever the event retention

WF_SENT = "workforce_sign_in_code_email"            # authentik event (custom_...) for each code email allowed
WF_REFUSED = "workforce_sign_in_code_email_refused"  # and for a refused one (at most one a minute is recorded)
WF_LOCK = 1464225589             # first key of the per-person PostgreSQL advisory lock (the second is the user's pk)
WF_LOCK_MAILBOX = 1464225590     # first key of the per-mailbox lock (the second is from the address's digest)
WF_HELD = "-1"                   # the device id a held-back email code shows while a send is refused
WF_CHALLENGES = "goauthentik.io/stages/authenticator_validate/device_challenges"   # authentik's plan-context key


def wf_decide(sends, now):
    """May a code email go now? `sends` are the times (seconds) of the code emails already allowed for this person,
    in any order, any age; `now` is the time now (seconds). Returns a dict:
      sent      True if this one may go
      reason    what holds back the next one: "wait" (the minute between codes) or "cooldown" (the allowance is
                used up)
      retry_at  when the next one may go
      left      how many more may go in the current 15 minutes after this one (0 when refused)"""
    recent = sorted(t for t in sends if t > now - WF_LOOKBACK)
    # The allowance is used up at a send that is the WF_MOST-th within the WF_WINDOW before it (it included);
    # nothing more goes until WF_COOLDOWN after that send.
    until = None
    for i, t in enumerate(recent):
        in_window = [u for u in recent[: i + 1] if u > t - WF_WINDOW]
        if len(in_window) >= WF_MOST and (until is None or t + WF_COOLDOWN > until):
            until = t + WF_COOLDOWN
    in_window_now = [t for t in recent if t > now - WF_WINDOW]
    if len(in_window_now) >= WF_MOST:
        # Not reachable while WF_COOLDOWN >= WF_WINDOW; kept so that a shorter cooldown can never let a seventh go.
        end = max(in_window_now) + WF_COOLDOWN
        until = end if until is None or end > until else until
    if until is not None and now < until:
        return {"sent": False, "reason": "cooldown", "retry_at": until, "left": 0}
    if recent and now < recent[-1] + WF_GAP:
        return {"sent": False, "reason": "wait", "retry_at": recent[-1] + WF_GAP, "left": 0}
    left = WF_MOST - len(in_window_now) - 1
    if left <= 0:
        return {"sent": True, "reason": "cooldown", "retry_at": now + WF_COOLDOWN, "left": 0}
    return {"sent": True, "reason": "wait", "retry_at": now + WF_GAP, "left": left}


def wf_decide_all(histories, now):
    """The limit for every key a code email is counted under (the account, and the mailbox it goes to: two accounts
    may share an address). It goes only if every key allows it; refused, the latest time any key allows; sent, the
    nearest limit of any key."""
    decisions = [wf_decide(h, now) for h in histories] or [wf_decide([], now)]
    refused = [d for d in decisions if not d["sent"]]
    if refused:
        return max(refused, key=lambda d: (d["retry_at"], d["reason"] == "cooldown"))
    return min(decisions, key=lambda d: (d["left"], -d["retry_at"]))


def wf_mailbox(address):
    """The key of a mailbox: its address, trimmed and lower-cased (the address itself is not recorded, only a digest
    of it, in wf_mailbox_key)."""
    return str(address or "").strip().lower()


def wf_mailbox_key(address):
    """(digest for the record, second key of the advisory lock) for a mailbox, or None for no address."""
    box = wf_mailbox(address)
    if not box:
        return None
    import hashlib
    digest = hashlib.sha256(("workforce-code-mailbox:" + box).encode("utf-8")).hexdigest()
    return (digest[:32], int(digest[:8], 16) - 2 ** 31)


def wf_send_request(method, data, chosen, email_uids):
    """Would authentik's code step email a code for this request? True for a POST (the only method that reaches the
    step's answer handling) whose choice of method, as authentik's own DeviceChallenge serializer validated it
    (`chosen`: its validated data, or None if it refused it), is the email method with this sign-in's email device
    (`email_uids`, from authentik's own list of methods for the person): exactly when authentik sends one, whether or
    not the same request also carries a code to check.
    `data` is the request as authentik's code step itself reads it: Django REST framework's parsed `request.data`, the
    one parse the step uses too (authentik's flow executor keeps one request object; review, round 2). Never the raw
    body: a second reading of the bytes (another charset, another JSON parser) could see something else. Any other
    method (GET, HEAD, PUT, PATCH, DELETE, OPTIONS) never reaches the step's answer handling, so it sends and counts
    nothing (review, round 3)."""
    return (str(method or "").upper() == "POST" and isinstance(data, dict) and isinstance(chosen, dict)
            and chosen.get("device_class") == "email" and str(chosen.get("device_uid")) in email_uids)


def wf_email_uids(challenges):
    """The device ids of this sign-in's email method (normally one), as authentik listed them."""
    return [str(c.get("device_uid")) for c in wf_email_challenges(challenges) if c.get("device_uid") is not None]


def wf_email_challenges(challenges):
    """The email entries of authentik's list of code methods for this sign-in (plan context)."""
    if not isinstance(challenges, list):
        return []
    return [c for c in challenges if isinstance(c, dict) and c.get("device_class") == "email"]


def wf_restore(challenges):
    """Undo wf_hold and drop the last note: every request starts from the real email method, and a note is only on the
    reply to the request it decided (a stale one would make the page start its wait again)."""
    for c in wf_email_challenges(challenges):
        if "workforce_held_uid" in c:
            c["device_uid"] = c.pop("workforce_held_uid")
        if isinstance(c.get("challenge"), dict):
            c["challenge"].pop("workforce", None)


def wf_hold(challenges):
    """Hold back a refused code email for this request. authentik sends one only for a method on this list with the
    device id asked for, so the email entry shows a device id no device has; a code typed in is still checked
    (authentik checks a code against the person's own devices, by class), so refusing an email never skips or
    weakens the code step."""
    for c in wf_email_challenges(challenges):
        if "workforce_held_uid" not in c:
            c["workforce_held_uid"] = c.get("device_uid")
            c["device_uid"] = WF_HELD


def wf_note(challenges, decision, now):
    """Tell the sign-in page what was decided, in the email entry's challenge (authentik returns it with its reply):
    the page shows when the next code can be asked for. Times are seconds; `now` lets the page allow for its own
    clock being wrong."""
    note = {
        "sent": bool(decision.get("sent")),
        "reason": str(decision.get("reason") or ""),
        "retry_at": int(decision.get("retry_at") or now),
        "now": int(now),
        "left": int(decision.get("left") or 0),
    }
    for c in wf_email_challenges(challenges):
        inner = c.get("challenge")
        if not isinstance(inner, dict):
            inner = {}
        inner["workforce"] = note
        c["challenge"] = inner
