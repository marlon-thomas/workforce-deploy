// new-code-page-test.js — run by new-code-page-test.sh, which says what it is for. The page is a stand-in with just the
// elements the script looks for; time is the test's own; every email asked for is decided by wf_decide, the sign-in
// server's own rule, from the times of those already sent.
"use strict";
const fs = require("fs"), path = require("path"), vm = require("vm");
const { execFileSync } = require("child_process");
const REPO = path.join(__dirname, "..", "..");
const HTML = fs.readFileSync(path.join(REPO, "branding/authentik-templates/if/flow.html"), "utf8");
const SCRIPT = HTML.match(/<script data-id="workforce-new-code">([\s\S]*?)<\/script>/)[1];
const RULE = path.join(REPO, "ansible/roles/authentik/templates/sign-in-code-email-limit.py");

let passed = 0, failed = 0;
function check(what, got, want) {
  if (JSON.stringify(got) === JSON.stringify(want)) { passed++; return; }
  failed++;
  console.log("FAIL: " + what + ": expected " + JSON.stringify(want) + " got " + JSON.stringify(got));
}

let now = Date.parse("2026-12-14T14:00:00Z");   // milliseconds
let sends = [];                                  // the server's record: when each code email went (seconds)
let store = {};                                  // the tab's sessionStorage
const at = () => new Date(now).toISOString().slice(11, 16);
const later = (seconds) => { now += seconds * 1000; };

function rule(times) {
  return JSON.parse(execFileSync("python3", ["-I", "-c",
    "import json,sys\ng={}\nexec(open(sys.argv[1],encoding='utf-8').read(),g)\n"
    + "print(json.dumps(g['wf_decide'](json.loads(sys.argv[2]),float(sys.argv[3]))))",
    RULE, JSON.stringify(times), String(now / 1000)]).toString());
}

function element(tag) {
  return {
    tag, children: [], style: {}, hidden: false, disabled: false, textContent: "", className: "", on: {},
    setAttribute() {}, appendChild(c) { this.children.push(c); return c; }, addEventListener(n, f) { this.on[n] = f; },
    querySelector(selector) {
      for (const c of this.children) {
        if ((c.className || "").split(" ").includes(selector.slice(1))) return c;
        const deeper = c.querySelector(selector);
        if (deeper) return deeper;
      }
      return null;
    },
  };
}

// A page load. kind "code": authentik's code step, which asks the server for a code by itself when it opens. kind
// "setup": authentik's own email set-up step, whose sending the server doesn't limit.
async function open(kind) {
  const form = element("form"), timers = [];
  const root = { querySelector: (s) => (s === "form" ? form : null) };
  const tags = {
    "ak-flow-executor": { getAttribute: () => "default-authentication-flow" },
    "ak-stage-authenticator-validate-code": kind === "code" && { shadowRoot: root, deviceChallenge: { deviceClass: "email", deviceUid: "7", challenge: {} } },
    "ak-stage-authenticator-validate": kind === "code" && { challenge: { pendingUser: "sam" } },
    "ak-stage-authenticator-email": kind === "setup" && { shadowRoot: root, challenge: { pendingUser: "sam", emailRequired: false } },
  };
  const document = { cookie: "", createElement: element, querySelector: (t) => tags[t] || null, querySelectorAll: () => [] };
  const fetch = () => {
    let body = {};
    if (kind === "code") {
      const d = rule(sends);
      if (d.sent) sends.push(now / 1000);
      body = {
        device_challenges: [{ device_class: "email", device_uid: d.sent ? "7" : "-1", challenge: { workforce: {
          sent: d.sent, reason: d.reason, retry_at: Math.trunc(d.retry_at), now: Math.trunc(now / 1000), left: d.left } } }],
        response_errors: d.sent ? { non_field_errors: ["Empty response"] } : { selected_challenge: ["invalid"] },
      };
    }
    const reply = { ok: true, status: 200, clone: () => reply, json: async () => JSON.parse(JSON.stringify(body)) };
    return Promise.resolve(reply);
  };
  const window = { fetch, location: { search: "" }, setInterval: (f) => timers.push(f),
                   sessionStorage: { getItem: (k) => store[k] || null, setItem: (k, v) => { store[k] = v; } } };
  const Clock = class extends Date {
    constructor(...a) { super(...(a.length ? a : [now])); }
    static now() { return now; }
    toLocaleTimeString(_, how) { return super.toLocaleTimeString("en-GB", how); }   // whatever this machine's language is
  };
  vm.runInNewContext(SCRIPT, { document, window, Date: Clock, URLSearchParams });
  const settle = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };
  const page = {
    async look() { timers.forEach((f) => f()); await settle(); timers.forEach((f) => f()); return page.shown(); },
    shown() {
      const button = form.querySelector(".wf-new-code__button"), again = form.querySelector(".wf-new-code__again");
      return { button: button.hidden ? "gone" : button.disabled ? "waiting" : "ready", again: !again.hidden,
               says: form.querySelector(".wf-new-code__status").textContent };
    },
    async press() { form.querySelector(".wf-new-code__button").on.click(); await settle(); return page.look(); },
  };
  if (kind === "code") { window.fetch("/api/v3/flows/executor/default-authentication-flow/", { method: "POST" }); await settle(); }
  await page.look();
  return page;
}

const MANAGER = "If none has arrived, ask your manager to check your email address on your staff record.";
const SENT = "We’ve sent a new code. Use the newest one. You can ask for another in 60 seconds.";

(async () => {
  // Slow email: a new code every 4 minutes is never more than the server allows, however many there are.
  let page = await open("code");
  check("the page opens: a minute's wait", page.shown(), { button: "waiting", again: false, says: "You can ask for a new code in 60 seconds." });
  const states = [], said = [];
  for (let i = 0; i < 12; i++) {
    later(240);
    states.push((await page.look()).button);
    said.push((await page.press()).says);
  }
  check("a code every 4 minutes for 48: the button is there each time", states, Array(12).fill("ready"));
  check("each is sent, and the page says when the next can be asked for", said, Array(12).fill(SENT));
  check("the server sent them all: the first and 12 new ones", sends.length, 13);
  // Another sign-in in the same tab goes on the same way: what this tab asked for before takes nothing away.
  later(900);
  page = await open("code");
  later(61);
  check("the next sign-in in the same tab: the button comes back after a minute", (await page.look()).button, "ready");

  // As fast as the server allows: after the fifth new code it sends no more for 15 minutes, and the page says until when.
  later(3600); sends = []; store = {};
  page = await open("code");
  for (let i = 0; i < 4; i++) { later(61); await page.look(); await page.press(); }
  check("four new codes a minute apart: the button is still there", page.shown(), { button: "waiting", again: false, says: SENT });
  later(61); await page.look();
  const last = await page.press();
  later(15 * 60); const until = at(); later(-15 * 60);
  check("the fifth: sent, the button gone, and the page says from when another can be asked for", last, { button: "gone", again: false,
    says: "We’ve sent a new code. Use the newest one. We can’t send you any more codes for now. You can ask for another at " + until + ". " + MANAGER });
  later(300);
  page = await open("code");
  check("the page loaded again in between: the same time, and nothing sent", [page.shown(), sends.length], [{ button: "gone", again: false,
    says: "We can’t send you any more codes for now. You can ask for another at " + until + ". " + MANAGER }, 6]);
  later(601);
  check("at that time the button is back by itself", [(await page.look()).button, at()], ["ready", until]);
  check("and the server sends another", [(await page.press()).says, sends.length], [SENT, 7]);

  // Less than a minute after a code (the page loaded again): refused, and the page says so.
  later(20);
  page = await open("code");
  check("loaded again 20 seconds after a code: no other is sent, and why", [page.shown(), sends.length], [{ button: "waiting", again: false,
    says: "A code was sent less than a minute ago. If it hasn’t arrived, or you’ve already used it, ask for a new one when the button is ready. You can ask for another in 40 seconds." }, 7]);

  // authentik's own set-up step, which the server doesn't limit: the page's own 5, then a fresh start, never a dead end.
  later(3600); store = {};
  page = await open("setup");
  for (let i = 0; i < 4; i++) { later(61); await page.look(); await page.press(); }
  check("set-up: the same code again, counted", page.shown().says, "We’ve sent the code again (4 of 5). You can ask for another in 60 seconds.");
  later(61); await page.look();
  check("set-up: after 5 no more", await page.press(), { button: "gone", again: false, says: "We’ve sent you the code 5 more times. " + MANAGER });
  later(300);
  check("set-up: once the code has run out, signing in can be started again", await page.look(), { button: "gone", again: true,
    says: "That code has run out. Start signing in again and we’ll send you a new one." });

  console.log("new code page self-test: " + passed + " passed, " + failed + " failed");
  process.exit(failed ? 1 : 0);
})();
