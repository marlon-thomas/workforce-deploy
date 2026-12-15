# Runbook — first real-server deployment (Option B test)

Takes a fresh Ubuntu 24.04 VPS from zero to `https://workforce.<your-domain>` in about
30 minutes. Written for a non-specialist; every step is copy-paste.

## 0. What you need before starting

- A VPS with **Ubuntu 24.04** (Hetzner/DO/Contabo — any provider works; the images
  are x86_64. Contabo note: use Ubuntu, not their "app templates"; install Docker in
  step 4). Contabo sizes: their cheapest Cloud VPS with 8 GB RAM is comfortable.
- A domain you control (registrar login). Two subdomains will point at the server.
- Ports **80 and 443** reachable — the installer opens the machine's own firewall;
  if your provider has a separate cloud-firewall panel, open 22/80/443 there too.
  Never open **8443** (the appliance controller's page): it is published on the server's loopback address only and
  reached through SSH (§6b).
- A **GitHub personal access token** with `read:packages` scope only, and an expiry date (classic
  tokens: Settings → Developer settings → Tokens (classic)). The container images are in a
  private GHCR registry until licensing ships; the server keeps the token to fetch updates
  ("Replacing the GitHub token" below).

## 1. Create the server + open the cloud firewall (web forms only)

1. Create the droplet/server (Ubuntu 24.04, smallest plan is fine).
2. Note the server's **IP address**.
3. In the provider's **firewall** settings (Hetzner: Firewalls; DO: Networking →
   Firewalls), allow inbound:
   - **TCP 22** (SSH)
   - **TCP 80** (web + certificate issuance)
   - **TCP 443** (web)
   Attach the firewall to the server.

> The machine's own firewall is handled by the installer (ufw/firewalld auto-detected).
> The **cloud** firewall is a separate layer only you can open — this is the step most
> often missed; the doctor's "reachability" check names it if it's wrong.
>
> **8443 is never opened**, in either firewall. It is the appliance controller's page, published on `127.0.0.1` only
> (`-p 127.0.0.1:8443:8443`) and reached through an SSH tunnel: §6b. The reason is how the controller's Docker runs,
> as root, which `install.sh --system-docker` does too: a port it publishes on every address is reachable from outside
> even when ufw or firewalld block it, because Docker's own rules come first. The usual install runs **rootless**
> Docker, which adds no such rules, so this warning isn't about it: there ufw and firewalld do block a port.

## 2. Point DNS at the server

At your registrar, create two **A records** pointing at the server IP:

| Record | Type | Value |
|---|---|---|
| `workforce.<your-domain>` | A | `<server IP>` |
| `auth.<your-domain>` | A | `<server IP>` |

DNS propagation: usually minutes. The installer waits and re-checks both for you.

## 3–5. Run the installer as root — it does the rest

Open the provider's **console** (black window in the browser) — you are root there:

```bash
git clone https://github.com/marlon-thomas/workforce-deploy.git
cd workforce-deploy
./bin/install.sh --env prod
```

(The deployment bundle is a small **public** repository — no GitHub account needed to
clone it. Only the container-image pull later requires the token.)

The installer has to know which release to install, and it stops before changing anything
when nothing names one:

| Installing | Run |
|---|---|
| An organisation's own server | `./bin/install.sh --env prod` (the release `environments/prod.env` names in `APP_VERSION`) |
| The hosted platform | `./bin/install.sh --env prod --hosted` (prod.env, with `environments/hosted.env`'s few differences on top) |
| A particular release | add `--version <release>`, e.g. `--version 0.2.130`; the release notes name the latest |
| The TEST appliance | nothing by hand: `python3 bin/deploy_to_test.py` runs `./bin/install.sh --env test` |

On a server already installed, the installer keeps the version in `.env` and refuses another one:
change versions with `./bin/update.sh <release>`.

The installer bootstraps the whole machine by itself:

1. Creates a **`workforce_app_sa` service user** (the system is never operated as
   root — it sets the login password with you) and hands over
2. Installs **Docker** if missing, adds the service user to the docker group
3. Asks for the **GitHub token** (`read:packages`) and logs in to the image registry
4. Opens the **firewall** (80/443) on the machine
5. Asks the **six questions** (hostname, email, admin password, backup target, outgoing email, alert address)
6. Starts everything and ends with the green/red health table

That's the whole deployment. The remaining manual steps are DNS (step 2) and the
cloud firewall (step 1) — layers outside the machine the installer cannot touch.

### The six questions

You need no separate `docker login`: the installer asks for the token itself (item 3 above) and
logs the service user in. The questions:

1. Your organisation's **domain** → `your-domain.co.uk` — the installer derives
   `workforce.<domain>` (staff) and `auth.<domain>` (sign-in), shows both, and
   verifies both point at this machine (waiting if not)
2. Email for certificate notices
3. Administrator password (Enter = generate one and show it once; one you type needs at least 16
   characters, see "Wrong tries and the lock"), then the emergency
   administrator's **recovery email**: an address you control that is not hosted on this server
4. Off-site backup target (Enter = local only — fine for the test). With a target, it then asks for
   the public key off-site copies are encrypted to, or generates a key pair and shows the private key
   once: store it off the server before typing `SAVED`. See "Off-site backup targets".
5. **Outgoing email**: the relay that delivers Workforce's email (reminders, invitations,
   password resets, server alerts). Pick Microsoft 365, Google Workspace, Brevo, SMTP2GO,
   Amazon SES (London), Mailgun (EU) or another provider's host and port (STARTTLS, usually 587;
   465 doesn't work), then the user name, password or SMTP key, and the From address. Enter =
   none for now (emails are only logged). Ask the provider for the sender domain's SPF and DKIM
   records, or the email lands in spam. Skipped when the environment file sets `SMTP_HOST`.
6. **Server alerts**: an address *not* hosted on this server for health alerts (§7b), and
   optionally an outside uptime check's ping URL (§7c). When both a relay and an alert address
   are set, the installer sends a test alert at the end.

Then it opens the firewall, generates all secrets, checks that the release is signed with the
Workforce release key and pulls the application image by that signed digest (see "Release
signatures" below; the token from item 3 authorises the pull), starts the stack, connects the
sign-in server, and finishes with a green/red health table.

The answers go into `.env` (mode 600) as soon as they are all in, so if the install stops after
that, running it again carries on with them and asks nothing. A generated administrator password
is saved in `secrets/initial-admin-password` before anything uses it, for the same reason; a password
you typed is never saved, so a resume of an install that stopped part-way asks for it again (README,
"The first administrator password").

### Replacing the GitHub token

The installer logs the service user in to the image registry with the token you give it, and Docker
keeps that login in `/home/workforce_app_sa/.docker/config.json`. Docker then warns that the
credentials are stored unencrypted: the token is only base64-encoded there, but the file is mode 600,
so only `workforce_app_sa` and root can read it, as with `secrets/`. A credential helper would need a
desktop keyring or a GPG key that a person unlocks, and updates fetch images with nobody there. So the
token gets `read:packages` and nothing else, and an expiry date. Before it expires:

1. On GitHub, make a new token (classic) with `read:packages` only and an expiry date.
2. On the server, as `workforce_app_sa`: `docker login ghcr.io -u <github-user>`, and paste the new token.
3. On GitHub, delete the old token.

If it has already expired, an update refuses the new version before it changes anything, says the registry refused
this server's login, and gives the command; so does the installer. Do the same three steps, then run it again.

### Release signatures

A registry tag can be moved by anyone who can push to the package, so the installer and
`./bin/update.sh` never trust one. For the version asked for they resolve the tag to a digest,
check with `cosign verify --key cosign.pub --insecure-ignore-tlog=true` that the release key signed
exactly that digest, pull that digest, and check that the image says it is that version. `.env`
then names the digest (`APP_DIGEST`), and that is what runs. An image that doesn't verify is
refused, and nothing is changed. `./bin/verify-image.sh <version>` makes the same check by hand.

- `cosign.pub`, at the top of this bundle, is the release key's public half: a committed copy of
  the one in the Workforce source repository, carried here by a reviewed change. It is never
  downloaded while installing or updating. Without it every Workforce image is refused ("No
  release key yet"). The key was made on 26 November 2026; releases before it (0.2.129 and
  earlier) were never signed, so they are refused too: install a release signed after that date.
- cosign runs from its official image, pinned by digest (`bin/lib/signatures.sh`); nothing is
  installed on the server. It talks to the image registry only: no transparency log or other
  public service.
- The gateway, which Workforce builds (Caddy with the DuckDNS and rate-limit plugins; every TLS mode runs it since
  Workforce issue 519, stock caddy before), runs by the digest pinned in `bin/lib/common.sh` (`GATEWAY_OWN_IMAGE`),
  never by its `latest` tag. `./bin/update.sh` moves `.env` to the bundle's pin, from stock caddy too.

**A server installed before releases were signed** (0.2.129 and earlier) runs its version by
its tag, and `./bin/doctor.sh` warns ("release signature"). That version was never signed, so
until the server moves to a signed release, everything that would use it again is refused:
re-running `./bin/install.sh`, `./bin/update.sh <running version>` (the usual way to re-apply a
setting changed in `.env`), and `./bin/recover.sh` onto another server. Update it first:

```bash
./bin/update.sh <first signed release>     # checks the signature, then runs that digest
```

From then on the same-version commands work again. Take a fresh backup after that update: a
backup made on an unsigned version can't be recovered onto a new server, which would have to
install that same unsigned version.

## 6. First sign-in

- App: `https://workforce.<your-domain>` → the onboarding wizard runs
- Sign-in server: `https://auth.<your-domain>` (user `admin`, the password from question 3 above)
- `admin` is the **emergency administrator** (setup and recovery only — no staff record, no
  mailbox). Once the organisation exists, set up your own account in Setup → Administrator
  accounts and work from that. Give the emergency account a recovery email outside this server:
  `ADMIN_RECOVERY_EMAIL` in `.env`, then `./bin/update.sh <running version>` (README → "The
  emergency administrator and its recovery email"). On a server installed before releases
  were signed, update to a signed release first ("Release signatures" above).

### Wrong passwords: the pause, the connection's limit and the network's

Workforce issue 462 (ADR-0039, amendment of 14 November 2026, revised 15 November 2026). Nothing is ever locked for
the whole account. A **connection** here is the client's internet address as the gateway decides it (§7a): an IPv4
address, or an IPv6 address's /64. It is **not** a TCP connection, a browser, a browser session, a cookie or a page:
every count is kept on the sign-in server under the address, so opening a new browser, a private window or a new page
changes nothing, and requests sent at the same moment are counted one at a time.

- **The pause (one name, one connection).** Five wrong passwords for one name from one connection within 15 minutes
  pause that name **on that connection** until 15 minutes after the fifth ("Too many wrong passwords for this name,
  from this connection…"). Requests during the pause are refused before the password is checked and aren't counted,
  so they can't stretch it. The same person can sign in at once from another connection (a phone's mobile data).
  Every account is treated alike, `admin` included, and a name nobody has gets exactly the same answers, so the page
  never tells anyone which names exist. "Name" means the name as typed, in any letter case (as the sign-in server
  matches names): a person's username and their email each count apart, as two names nobody has would.
- **The connection's limit (every name together).** Ten wrong passwords from one connection within 15 minutes,
  whatever names were typed (usernames, emails, names nobody has, any spelling), hold that connection for every name
  until 15 minutes after the tenth ("Too many wrong passwords from this connection…"). Refused requests aren't
  counted, so someone who keeps sending can't stretch it: to hold it again they need ten more counted after it ends.
  A **workplace connection** has a higher limit, never none: `SIGN_IN_WORKPLACE_SOURCE_LIMIT` wrong passwords in 15
  minutes (50 unless set; 20 to 100). A connection is a workplace one **only if you list it** in
  `CLIENT_ADDRESSES_CONFIRMED` (§7a: an address, or a range no wider than an IPv4 /24 or an IPv6 /64). Nothing else
  makes one: not staff signing in there, however many (the owner's decision of 15 November 2026), and nothing the
  browser sends (a forged forwarding header gets the forger's own address). So list your offices, or each office
  connection keeps the ordinary limit of ten. A connection where someone completed a sign-in (the right password and
  the right code) in the last 30 days is *known*, which matters only for the network's tightening below; it never
  gets the workplace limit.
- **The network's tightening (IPv6).** Thirty wrong passwords from one /48 within 15 minutes (for a workplace
  network, a /48 holding an IPv6 range of yours from a /48 to a /63 in `CLIENT_ADDRESSES_CONFIRMED`:
  `SIGN_IN_WORKPLACE_NETWORK_LIMIT`, 300 unless set; 100 to 1000; it must be above the connection limit)
  **tighten** that /48, never hold it all: connections in it where someone completed a sign-in in the last 30 days
  carry on as normal; connections nobody has signed in from (including any new /64, which is how someone rotating
  through /64s is stopped) and connections with five or more wrong passwords in their own 15 minutes are refused
  ("Too many wrong passwords from this network…"; a right password typed there excuses only a connection you
  confirmed). It ends 15 minutes after the newest counted wrong password. One connection can't cause it alone: an
  ordinary one's own limit of ten is lower, and a confirmed office's wrong passwords count toward its own limit of
  fifty only, never its /48's, so an office you list as its /64 is held at fifty, not at thirty by its /48. **Who is caught by it although they did nothing:** anyone on a /64 of that /48 nobody has
  completed a sign-in from in 30 days, typically a phone on mobile data whose /64 changes, or a new starter's home.
  They are refused for as long as the tightening lasts, and someone who keeps sending wrong passwords from fresh /64s
  can keep it going in 15-minute renewals; the way out is another connection (the workplace Wi-Fi, a home
  broadband), and once they have completed a sign-in from a /64 it carries on there. The owner accepted this on 15
  November 2026 (Workforce issue 462, Q2): it is what stops someone who rotates through /64s.
- **Codes** keep their own count: five wrong codes for an account within 15 minutes, then 15 minutes' wait from the
  fifth ("That code was wrong too many times…"). Only someone with the password reaches the code step.

**Sharing a connection.** Everyone behind one office router, café or phone network address (or one IPv6 /64) is one
connection, so one person there **can** affect the others: once ten wrong passwords (fifty at a workplace
connection) are counted from it in 15 minutes, nobody can start a password sign-in from it until 15 minutes after
the one that reached the limit. People already signed in carry on; every other connection, and the same people
elsewhere, are unaffected. The way out: another connection at once (mobile data, home), or wait. Waiting helps only
against someone who stops: a program that sends its ten wrong passwords the moment a hold ends re-holds the
connection within a second, so colleagues there practically can't sign in from it at all. While someone there
keeps sending that many wrong passwords every 15 minutes, the connection stays held for as long as they keep it up;
each hold is an alert (Today in Workforce within 5 minutes, and this server's health email), naming the connection
and the times, so the office's IT can find the device (Workforce shows a connection's address only to an
organisation whose own people completed a sign-in from it, among the 50 who did most recently; any other organisation whose people were tried is told
only that a connection tried that many of its people). Nobody, a manager or you, can lift a connection's hold early
in this release (an unlock would lift it for the attacker too); an audited control for the operator is planned
(Workforce issue 486).

**What lifts a pause:** time; a new password ("Forgot your password?" never skips the code); **Unlock sign-in** on
the person's record in Workforce (a registered manager or director; a data administrator if the organisation
switched it on), which lifts their name's pause on every connection and changes nothing else (if their connection
or its network is held, they are still refused there until that ends: use another connection); for `admin`,
its recovery (§6, "admin's way back in"), which sets a new password and lifts its pause the same way. An unlock is
recorded by the
sign-in server itself, with its own clock, and wrong passwords **after** it count again, so an old unlock can't
clear a later pause. Nothing lifts a connection's hold, a network's tightening or the codes' wait but time. Spread
attempts (one connection trying five or more names in an hour, one account tried from three or more connections in
an hour or twenty times in a day) and every hold are recorded as alerts, never locks: Workforce shows each
organisation its own on Today, and `doctor.sh` counts them ("sign-in attacks").

**A new password stops sign-ins in progress** (Workforce issue 474). A sign-in that is past the password step but
not finished yet (for staff, while they type their code) finishes only if the account's password is still the one
that was checked. If it changes in between (the person's own change, a reset link, the controller's or
`./bin/reset-admin.sh`'s recovery of `admin` (which also ends such a sign-in outright), the controller setting
`admin`'s first password, or the password disabled), that sign-in is refused with "Invalid
password. Please sign in again.", the same words as for any wrong password, and nobody is signed in; signing in again
with the new password works at once. Choosing the same password again counts as a change. Every account alike,
`admin` included. Sessions already signed in are not ended by this.

**What Workforce can see** (contract R.7): whether a person is paused, until when and on how many connections,
through a narrow status interface on the sign-in server that only Workforce's own service account may ask, about one
person at a time, and only for someone the asker may reset. Workforce shows "paused", "not paused" or "couldn't
check"; a failure is never shown as "not paused", and the sign-in decisions never depend on Workforce asking.

Because nothing adds up guesses at `admin` from many addresses, its password is what stops them. The installer's
and a recovery's are 24 random characters; one you type into the installer needs at least 16; one chosen later
("Forgot your password?", or Change password in Workforce's account menu) needs at least 16 that aren't easy to
guess. authentik's own change-password page refuses `admin`. **On a server installed or updated before this rule:**
if `admin`'s password is shorter than 16 characters, or easy to guess, change it now (Workforce's account menu, or
its recovery, below).

All of this needs the sign-in server to see each person's own address (§7a). "Sign-in limits" in Workforce's Setup
isn't ready until the health check's "client addresses" row is OK.

### Sign-in codes by email: how many a person is sent

Workforce issue 347. The sign-in server itself limits the emails, however they are asked for (the code page opening, a
reload, "Send a new code", a new sign-in, the "Use an authenticator app" page, or a program asking it directly):

- **at most one a minute, and 6 in any 15 minutes** (the first one and 5 new ones); then nothing for 15 minutes from the
  sixth. It is counted for each account, and for each email address when two accounts share one, in the sign-in
  server's database: a new browser or a restart changes nothing, and two requests at the same moment send one email;
- **a refused email changes nothing else.** The code box stays and the newest code sent still works (for 10 minutes).
  The page says when the next one can be asked for ("We can’t send you any more codes for now. You can ask for another
  at 14:20…"), and to ask the manager to check the address if none has arrived;
- **it is apart from wrong codes.** Asking for a code never counts as a wrong one, and a wrong code never uses up an
  email. Nothing lifts the limit but time, and nobody needs to: the person can still sign in with the newest code.

Each email allowed is an event in the sign-in server's own log of events (`custom_workforce_sign_in_code_email`), and so
is a refusal, at most one a minute (`custom_workforce_sign_in_code_email_refused`). `doctor.sh`'s "sign-in code emails"
row warns about emails that couldn't be sent, and about unusually many. If the limit can't be worked out (its database
query fails, say), no code is sent, the page says to try again in a minute, and `docker compose logs authentik-server`
has a line "an error in a sign-in policy" naming `workforce-code-email-limit`.

**When the version with this limit is first installed** there is nothing to do by hand. Anyone part way through signing
in (or on the "Use an authenticator app" page) at that moment starts again from the first page, because a sign-in begun
before the limit wouldn't be held to it; people already signed in notice nothing. One that was being answered at that
very second can slip through, and the next update ends it. To look for one by hand:

```bash
docker exec -i -w / workforce-deploy-authentik-server-1 ak shell -c "exec(open('/tmp/wf-sign-in-hardening.py').read())"
```

It ends with "sign-in hardening converged", and says before that how many it found and started again, if any.

### Passwords people choose

Workforce issue 533. A new password needs **at least 10 characters** and must not be **easy to guess**. The sign-in
server checks it wherever a person chooses one: the page an invitation opens, a "Forgot your password?" link, and Change
password in Workforce's account menu.

- **Refused:** common passwords (`Password123!`), a name or an ordinary word with a year or numbers (`Margaret1984`),
  keys in a row, repeats, and the person's own name, email address or the service's name with a little added.
- **Good:** three or four words that have nothing to do with each other, or what a password manager makes.
- **The page says** what is wrong and how to make it better, in one message. A line under the box says beforehand what
  works.
- **Nothing to do after the update.** A password somebody already has goes on working, easy or not, until they change it.
  To have someone choose a better one, send them a reset link from Workforce.
- **A reset link changes the password of the person it was sent to, nobody else's;** with no link, only the person
  signed in. If the sign-in server can't tell whose password to change, it changes nothing and the page says to ask for
  a new link.
- **No internet needed.** The check is the sign-in server's own (zxcvbn, with its lists of common passwords, names and
  words). It asks no outside service, and no password leaves the server. It can't know that a password was stolen
  somewhere else, unless it is a common one.

`admin`'s password has a stricter rule when somebody chooses one (at least 16 characters, above). The ones the installer,
`./bin/reset-admin.sh` and the controller's recovery make are 24 random characters. If every password is refused with
no reason given, `docker compose logs authentik-server` has a line "an error in a sign-in policy" naming
`workforce-password-hard-to-guess`.

### admin's way back in

When `admin`'s password is lost, use "Forgot your password?" on the sign-in page: it emails a link to the recovery
address (`ADMIN_RECOVERY_EMAIL`) if email works and that address is outside this server. When that can't work (the
recovery mailbox is lost too), recover the account on the server. Either way, in one transaction at the sign-in
server: a new password of 24 random characters, shown once; every other sign-in method removed (authenticator apps,
recovery codes, security keys and passkeys, email, text-message, Duo and device methods); everything signed in as it
ended (its sessions and any sign-in part way through, its tokens, links to outside sign-ins, OAuth and SAML grants);
the pause on the name `admin` lifted by an unlock record; and password resets by email held, so whoever has the lost
mailbox can't reset the account again. The sign-in server enforces that hold itself: while it is set, it makes no
reset link for `admin`, whatever Workforce asks, from the moment of the recovery (the sign-in server's cached answers
about reset links are cleared with it). `./bin/reset-admin.sh` checks that the installed sign-in set-up does this
(including that its password-reset flow needs every policy on it to pass) and says plainly if it doesn't (a set-up
older than the script, or one changed by hand: bring it up to date with `./bin/update.sh`, and until then change
`admin`'s email address in Workforce to one only your organisation reads).

A recovery lifts the pause on the **name** `admin` only. A hold on a whole **connection or network** after many wrong
passwords for any name is not lifted: it ends by itself 15 minutes after the last of those tries, or sign in from
another network.

- **Under the appliance controller:** the controller page's **Recover the emergency administrator**. Reach the page
  as §6b says (on `127.0.0.1` only, through SSH; the page refuses a recovery while 8443 is published on every
  address), check the account it shows, then read the recovery code it asks for inside the controller's container:

      docker exec workforce-controller cat /run/workforce/recovery-code

  (In Portainer: a console in the container `workforce-controller`, then `cat /run/workforce/recovery-code`.) The
  page shows the new password once and keeps it nowhere; it also ends `admin`'s sessions inside Workforce. Once the
  recovery mailbox is your organisation's again, or `ADMIN_RECOVERY_EMAIL` has been changed, press **Allow password
  reset by email again** on the overview.
- **A host install without the controller:** `./bin/reset-admin.sh` (run it bare for the verification phrase, then
  `--confirm <phrase>`). The password goes to the sign-in server on stdin only and is written to no file: save it from
  the screen. It also ends `admin`'s sessions inside Workforce, and says how many; if Workforce's database doesn't
  answer it says so, still shows the password, and says what to do. If it says it isn't known that the hold is
  enforced (the sign-in server was busy, or stopped meanwhile), or that it isn't known whether the change was made, wait
  5 minutes and run the same command again: that is always safe. Lift the hold on resets by email with
  `./bin/reset-admin.sh --allow-reset-mail` once the mailbox is safe again.

## 6a. Jobs from the app

**Start here, not with a shell.** The registered manager or a director can run the routine jobs from
Setup in Workforce, and nobody needs to sign in to the server for them:

| Job | Where | By hand, if the app can't |
|---|---|---|
| Back up now; test the off-site copy | Setup → Server health | `./bin/backup.sh`; `./bin/backup.sh --offsite-only` |
| Staff email on and off | Setup → Email | `./bin/staff-mail.sh on\|off` (top of the script) |
| Outgoing email relay, with a test send before saving | Setup → Email | `SMTP_*` in `.env`, then `docker compose up -d worker api` |
| Alert address and uptime ping address, then a test alert | Setup → Server health | §7b, §7c |

Updates, restore, the recovery address, DNS and port 25 stay outside the app (Workforce ADR-0026, ADR-0031).

**How it works.** The app has no docker socket, no shell, and no write access to `.env` or `secrets/`.
It leaves a request in `actions/requests/`; `bin/server-actions.sh`, run by cron in the `backup`
container, treats it as hostile, does only what's on its fixed list, and writes a result to
`actions/results/`. A request not picked up in 2 minutes expires and never runs later. One job at a
time, each with a time limit. Everything it does is in `logs/server-actions.log`, with secrets masked;
the app's audit trail says who asked. Changes to the relay, the alert address and staff email also
send a note to the alert address.

| Path | Owner, mode | Who |
|---|---|---|
| `actions/requests/` | uid 999 (the app), 0700; files 0600 | The app writes. The helper, root in its container, reads and deletes. A password is on disk only until the helper reads it |
| `actions/results/` | helper, 0755; files 0644 | The helper writes. Mounted read-only into `api` only. Never holds a secret |
| `actions/work/` | helper, 0700 | The lock, the file being read, requests already seen |

The helper sets those modes on every run, so `actions/requests/` can't be listed by the service account
on the host (it belongs to a mapped uid under rootless docker). Removing the whole bundle needs root.
`backup.sh` doesn't archive `actions/`, and git ignores it.

**Turning it off.** `SERVER_ACTIONS=off` in `.env` stops the helper at its next pass, needs no restart,
and doesn't rely on the app: requests get a written refusal. `WORKFORCE_SERVER_ACTIONS=false` then
`docker compose up -d api` takes the buttons away; **the hosted platform sets this**, and they're also
gone whenever `WORKFORCE_SERVER_HEALTH_VISIBLE` is false, `WORKFORCE_HOSTED` is true, or the database holds
more than one organisation.

**When the app says the helper isn't running.** `docker compose ps backup`, then
`docker compose up -d backup`. `actions/results/helper.json` is rewritten about every minute, so its
time shows whether cron is alive. `docker compose logs backup` shows a failed `apk add` (the container
installs `jq`, `curl` and the others when it starts, so it needs the network then). An older install
gets the new schedule the first time the container is recreated, which `update.sh` does.

**What it can't reach.** Port 25 and DNS. Inside a container the helper can't see the host's
`net.ipv4.ip_unprivileged_port_start`, so "staff email on" finds out when the mail server fails to
start: it puts the settings back and says to run, once, as root,
`sysctl -w net.ipv4.ip_unprivileged_port_start=25`.

**Relay passwords.** Stored in `.env` in single quotes. Refused: a single quote, a backslash (compose
reads `\'` as not closing the quote, so a value ending in one stops the whole stack), non-ASCII, `${`
and `#{` (the app's settings resolve placeholders), and fewer than 6 characters. The installer now
refuses a password ending in a backslash too.

**Changing `.env` by hand.** Docker Compose and the scripts both read it, so put a value that isn't a plain word in
single quotes, or in double quotes if it has an apostrophe in it, and keep it on one line. Running the installer again
keeps every setting. It stops, with `.env` as it was, and names the setting when a value runs over more than one line,
ends in a backslash, or has an apostrophe together with a `"`, `$`, `` ` `` or `\`: no quoting holds those for both.

**Test appliance.** `SERVER_ACTIONS_PLAIN_RELAY=mailpit:1025` lets that one relay be saved without
STARTTLS. It's only read from `.env`, so the app can't ask for it. **Never set it in production.**

## 6b. The appliance controller's page (port 8443)

The controller's page (setup, updates, recovery from a copy, `admin`'s recovery) has its own one-time access code and
doesn't depend on the sign-in server or Workforce. It is never put on the internet (Workforce issue 488): publish it
on the server's loopback address only, and reach it through SSH.

1. **Check how it is published:** `docker port workforce-controller`. `127.0.0.1:8443` (or nothing) is right.
   `0.0.0.0:8443` or `[::]:8443` is every address, reachable from outside even through ufw or firewalld: start it again
   on loopback, with the image digest it runs now (`docker inspect -f '{{.Config.Image}}' workforce-controller`); its
   data is in its volume, so nothing is lost (let an update or recovery from a copy finish first):

       docker rm -f workforce-controller
       docker run -d --name workforce-controller --restart unless-stopped \
         -p 127.0.0.1:8443:8443 \
         --security-opt no-new-privileges=true --tmpfs /run \
         -v /var/run/docker.sock:/var/run/docker.sock \
         -v workforce-controller:/var/lib/workforce \
         ghcr.io/marlon-thomas/workforce-controller@sha256:<the same digest>

   (In Portainer: set the container's or stack's port to `127.0.0.1:8443:8443` and redeploy it.)
2. **Reach it through SSH**, from your own computer: `ssh -N -L 8443:127.0.0.1:8443 <you>@<server>`, then open
   `https://localhost:8443`. Nothing else is opened.
3. **Check the certificate.** The browser warns, because the certificate is the controller's own: compare its
   fingerprint with the one in the controller's log, `docker logs workforce-controller 2>&1 | grep fingerprint`.
4. **Sign in with the access code**, read on the server: `docker exec workforce-controller cat /run/workforce/access-code`
   (in Portainer: a console in `workforce-controller`, then `cat /run/workforce/access-code`). Each code works once,
   for 15 minutes; the page makes a new one when asked.

## 7. When something looks wrong

```bash
./bin/doctor.sh
```
Paste the output to support. The "reachability" row failing almost always means the
**cloud firewall** (step 1) is missing 80/443, or DNS (step 2) isn't propagated.

`./bin/doctor.sh --plain` prints the same rows without colour, one per line
(`STATUS<TAB>check<TAB>detail`) for scripts. Install, update and restore run it as
`./bin/doctor.sh --gate`: the operational checks (backup age, disk, staff mail,
notifications, alerting) then report at most WARN, so they never fail an install or roll
back a good update. Run it by hand without `--gate` to see them as FAILs.

## 7a. Client addresses

Wrong passwords pause one person on one **connection** (§6), and the audit and signature certificates record the
address, so the sign-in server must see each client's own address, and nothing a browser sends may choose it.

**How the address is decided.** The gateway alone decides it, once, and sends exactly that one address on to the
sign-in server, the application and webmail (`X-Forwarded-For` and `X-Real-IP`), removing every other header that
could name a client (`Forwarded`, `True-Client-IP`, `CF-Connecting-IP`, authentik's own `X-authentik-remote-ip`, …)
or change the address a page thinks it has (`X-Forwarded-Prefix`, `X-Forwarded-Port`, `X-Forwarded-Ssl`).
With nothing in front of the gateway the address is the connection's own, and forged headers are ignored. The
sign-in server takes `X-Forwarded-For` only from the stack's own private networks
(`AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS` in `compose.yaml`), which only the stack's own containers join.

**What keeps real addresses:**

- Rootless Docker with the `slirp4netns` port driver (the installer's default; how to switch an older server is
  below). The default `builtin` driver shows every client as the Docker gateway (`172.x.0.1`): not supported.
- System (rootful) Docker publishing with iptables. With the userland proxy and Compose networks without IPv6, every
  IPv6 client arrives as the bridge's IPv4 gateway: give the networks IPv6, or publish only on IPv4 (no AAAA record).
- The appliance controller (the same rules for its Docker).
- **Your own load balancer or reverse proxy** in front of the gateway: supported only when it sets
  `X-Forwarded-For` and is named in `GATEWAY_TRUSTED_PROXIES` in `.env` (its addresses or CIDRs, **separated by
  spaces, the whole value in single quotes**, e.g. `GATEWAY_TRUSTED_PROXIES='203.0.113.10/32 203.0.113.11/32'`:
  without the quotes the scripts can't read `.env`, and `update.sh`, `doctor.sh` and the backup refuse to run until
  it's fixed), then `./bin/update.sh <running version>`. Name **every** proxy or CDN in front, including all of a CDN's outgoing ranges. The gateway then reads
  `X-Forwarded-For` right to left and takes the first address that isn't one of them, so a forged left-hand entry
  can't choose it. `install.sh` and `update.sh` refuse a value that names everyone, loopback, link-local, the
  rootless network's `10.0.2.0/24` or one of this stack's Docker networks (IPv4 or IPv6). Before the first install
  those networks don't exist yet, so `install.sh` also refuses anything in Docker's default pools (`172.17.0.0/16`
  to `172.31.0.0/16`, `192.168.0.0/16`): name a proxy there after the first install, with `./bin/update.sh`.
- Not supported: a TCP pass-through that translates addresses, and the PROXY protocol (a later issue if needed).

**Your offices.** When most sign-ins come through one or two internet addresses, that looks exactly like a proxy
nobody named, so the check asks you to say which it is. If they are your offices' own connections, list them in
`CLIENT_ADDRESSES_CONFIRMED` in `.env`, the whole value in single quotes, separated by spaces (commas work too; the
controller's "Sign-in addresses" card writes spaces): an IPv6 connection as the check names it, e.g.
`2001:db8:1:2::/64`; a range such as `203.0.113.0/29` confirms every address in it for the check; nothing wider than
an IPv4 /8 or an IPv6 /32. Since 15 November 2026 the sign-in server reads it too, more narrowly, and only your own
offices belong here: an IPv4 address or range of a /24 or narrower, or an IPv6 address or /64, is a **workplace
connection** (§6: 50 wrong passwords in 15 minutes before it is held, instead of 10, or
`SIGN_IN_WORKPLACE_SOURCE_LIMIT`), and a right password typed there excuses it in a tightened network; an IPv6 range
from a /48 to a /63 makes its /48 a **workplace network** (the higher network limit) but none of its /64s a workplace
connection; anything wider confirms the check only and raises no limit (a provider's whole range would otherwise give
everyone in it the higher limit). This list is the only thing that makes a workplace connection or network: staff
signing in somewhere never does. `update.sh` says how many entries set the limits, and the "sign-in limits" row
lists them. It never lets anyone in. The gateway's per-address flood limits (below) don't count workplace connections
at all, so a whole office behind one address isn't throttled as one visitor. Change these settings in `.env`, then
`./bin/update.sh <running version>`, which refuses a value out of range. The TEST appliance confirms its tailnet (`100.64.0.0/10`,
`environments/test.env`) for the check only, so testers signing in as several people from one device don't turn the
row red, while each device keeps the ordinary limits; on an existing TEST box, `./bin/update.sh` adds it.

**The check** (`./bin/doctor.sh`, row "client addresses"). Workforce's Setup shows it as **Sign-in limits**. Until
someone has signed in, Setup says "Not yet" and there is nothing to do: the check runs by itself, and Setup has its
answer within about 15 minutes of a sign-in. After that, only OK counts as ready. What it looks at:

- **The probe.** After every install and update (and daily under the controller; on the host `doctor.sh` runs it
  when its record is a day old), a request with forged headers goes to the sign-in server through the gateway, as an
  outside request does. It must come back with the probe's own address. Kept in `status/client-address.json`; older
  than 8 days counts as not checked.
- **Where sign-ins came from** in the last 7 days, as the sign-in server recorded them (addresses only, no names):
  - FAIL when any came from the server's own networks (the Docker networks, `10.0.2.0/24`, loopback) or from a
    proxy named in `GATEWAY_TRUSTED_PROXIES`;
  - with 3 or more people over 2 or more days, when one or two addresses carry 80% or more of them and aren't in
    `CLIENT_ADDRESSES_CONFIRMED`: WARN for one public address, FAIL otherwise (two, or a private one);
  - FAIL when more than half of the people signed in through something that forwards addresses (a CDN or proxy)
    which `GATEWAY_TRUSTED_PROXIES` doesn't name (the gateway marks such requests);
  - SKIP ("Not checked yet") until someone has signed in from outside: sign in to Workforce from your own computer,
    then look again.
- WARN, FAIL and SKIP are all "not ready" in Setup. The row names the address it saw and what to do.

Rootless Docker's default port driver shows every client as the Docker gateway (`172.x`). New installs use the
`slirp4netns` driver, which keeps the real address (it's a little slower, which doesn't matter here).
`./bin/doctor.sh` shows it as "port driver" (FAIL when the client-address check fails too). To change one, as root,
once (the stack restarts, about a minute of downtime):

```bash
apt-get install -y slirp4netns
d=/home/workforce_app_sa/.config/systemd/user/docker.service.d; mkdir -p "$d"
printf '[Service]\nEnvironment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns\nEnvironment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=slirp4netns\n' > "$d/source-ip.conf"
chown -R workforce_app_sa: "$d"
sudo -u workforce_app_sa XDG_RUNTIME_DIR=/run/user/$(id -u workforce_app_sa) systemctl --user daemon-reload
sudo -u workforce_app_sa XDG_RUNTIME_DIR=/run/user/$(id -u workforce_app_sa) systemctl --user restart docker
```

### Flood limits at the gateway

Workforce issue 519. The gateway limits how long a connection may hold it, how large a request may be and, behind a
switch, how many requests one address may send. Two kinds of limit:

**Always on** (every Caddyfile, every site, port 80 too, whatever the switch below):

| Limit | Value | Over it |
| --- | --- | --- |
| Time to send a request's headers | 10 seconds | connection closed |
| Time to send the whole request, body included | 10 minutes (webmail's 25 MB attachment on a 0.35 Mbit/s link, the application's 12 MB on 0.17 Mbit/s) | connection closed |
| Time to answer, from the end of the headers (an upload's own time counts too) | 20 minutes: above the application's longest request, an assistant answer (up to 8 model calls of up to 2 minutes each, 16 minutes) | connection closed |
| A kept-alive connection with nothing to do | 2 minutes | closed |
| A request's headers, cookies included | 32 KB | 431 |
| Requests to the application | 13 MiB (its largest upload is 12 MiB) | 413, with a line of words |
| The application's public pages (`/api/public/*`) and the sign-in routes | 256 KiB (small forms only, never a file) | 413, with a line of words |
| Other requests to the sign-in server | 13 MiB | 413, with a line of words |
| Webmail | 26 MiB (above PHP's own 25 MiB, so webmail itself says when an attachment is too large) | 413, with a line of words |

Port 80 only sends everyone to HTTPS (each gateway file's own `http://` site, so it takes the limits above; Let's
Encrypt's HTTP-01 challenge is still answered there first).

**What these don't stop.** They bound the gateway's own connections, not the application's worker threads. A slow or
withheld upload holds one of the application's 200 worker threads for as long as the body may take (10 minutes): a
few requests a second from one address, sending headers and then nothing, can still tie them all up, and the
per-address limits below count requests, not requests in progress, so they don't prevent it. A shorter body limit
would cut off real uploads on slow links; holding bodies back at the gateway until they have arrived would let a few
hundred such connections exhaust the gateway's memory instead. Only the application can stop a waiting upload from
costing a worker thread: that is the application's part of the work (Workforce issue 579), not something to tune
here. Nor do these limit the number of connections the gateway accepts (Workforce issue 580).

**Per address, behind a switch** (the `caddy-ratelimit` plugin of Workforce's own gateway image). Each address is
counted across the whole server; over a limit the answer is `429 Too Many Requests` with `Retry-After` (seconds) and a
line of words:

| Requests from one address | Default | `.env` setting (range) |
| --- | --- | --- |
| to the sign-in routes (`/api/v3/flows/executor/*`, `/application/o/*`, `/oauth2/*`, `/login/*`) in any 20 seconds; one sign-in takes 6 to 10 | 20 | `GATEWAY_LIMIT_SIGN_IN_PER_20S` (10 to 200) |
| to the application's public pages (`/api/public/*`: forgotten password, signing a contract, a new starter's form, PDF links, calendar feeds) in any 20 seconds | 10 | `GATEWAY_LIMIT_PUBLIC_PER_20S` (5 to 200) |
| everything else, in any 5 seconds (one page load takes 20 to 40) | 150 | `GATEWAY_LIMIT_OTHER_PER_5S` (50 to 500) |

- The address is the one the gateway decided (above): a forged `X-Forwarded-For` can't choose the bucket it is
  counted in, and behind a proxy named in `GATEWAY_TRUSTED_PROXIES` each visitor is counted, not the proxy.
- An IPv6 address counts as its /64, as the sign-in server counts it: one host can take any address in its /64, and
  counting each would let it step around every limit.
- Never counted: private addresses (`10/8`, `172.16/12`, `192.168/16`, loopback, `fd00::/8`). This server's own
  containers reach the sign-in server through the gateway (the application and webmail turning sign-ins into tokens,
  the health check), and would otherwise share one count. Staff on a private office network aren't counted either:
  the limits are for the internet.
- Never counted either: your offices, the **workplace connections** of `CLIENT_ADDRESSES_CONFIRMED` (above: an IPv4
  address or range of a /24 or narrower, an IPv6 address or /64). `./bin/gateway-limits.sh` writes them into `.env`
  as `GATEWAY_LIMIT_EXEMPT` (nothing else writes it) and gives them to the gateway. Wider entries, such as the TEST
  appliance's tailnet, don't: there each device is counted on its own.
- Any other address several people share (a small office you haven't confirmed, a café) shares one count: confirm
  your offices, or raise the settings in `.env`, then `./bin/update.sh <running version>`, which refuses a value out of
  range.
- **Memory.** For each address it has seen, the plugin keeps room for every request its limits allow until the
  address has been quiet for the limit's window plus 10 seconds: about 5 KB for an address seen in all three at the
  defaults, 22 KB at the highest settings, forgotten within 30 seconds. The windows are short so that this stays small:
  to fill the gateway's 256 MB a flood would need about 40,000 different addresses (IPv6: /64s) within half a minute
  at the defaults, about 9,000 at the highest settings. Hence the upper bounds; they aren't to be lifted without
  raising the gateway's memory with them (`compose.yaml`).

**The switch.** On a server where every visitor reaches the gateway as one internal address (rootless Docker's default
port driver, a load balancer nobody named), per-address limits would throttle everyone together. So
`./bin/gateway-limits.sh` switches them on only while the health check's **client addresses** row (above) is OK and the
gateway image has the plugin, and off otherwise. It writes the result into `.env` as `GATEWAY_PER_ADDRESS_LIMITS`
(`on` or `off`; nothing else writes it) and, when that changes (or, while on, the offices do), recreates the gateway
with it (a second or two without the gateway); if the gateway doesn't come back with them on, they go off again.
`install.sh` and `update.sh` run it after their address check, and so does a deploy that changes no version. A first
install has no sign-ins yet, so the limits stay off until the next `./bin/update.sh` (or `./bin/gateway-limits.sh`)
after people have signed in.

- `./bin/gateway-limits.sh --show` says what it would do and changes nothing.
- `GATEWAY_RATE_LIMITS=off` in `.env` keeps the per-address limits off whatever the check says (`auto`, the default,
  lets the check decide); then `./bin/gateway-limits.sh`.
- `./bin/doctor.sh`, row **gateway limits**: OK when they are on (with the numbers, and how many office addresses
  aren't counted); WARN when they are off though the check is OK, or switched off in `.env`; SKIP while the client
  addresses row isn't OK yet, or while the gateway image has no rate-limit plugin (a server still on an older gateway:
  `./bin/update.sh` brings today's); FAIL when they are on while that row isn't OK (they may be throttling everyone:
  `./bin/gateway-limits.sh` switches them off), or when a setting is out of range.
- The appliance controller doesn't switch them yet: under it they stay off, and the row says so.
- Later (ADR-0047, proposed): live screen updates over Server-Sent Events will need the 20-minute answer limit lifted
  on their one route.

### What the gateway keeps inside, and the headers it sets

Workforce issue 523. The same in every Caddyfile (`bin/ci-validate.sh` refuses one that differs):

- **The application's health check** (`/actuator` and everything below it) is "404 Not Found" from outside. The
  containers' own health checks ask it inside the container, so nothing changes for them. A monitor outside asks
  `/api/v1/build-meta` (§7c); if yours asks `/actuator/health`, change it before you update. To read it yourself, on
  the server: `docker compose exec api curl -s http://localhost:8080/actuator/health`.
- **The application** can't be shown inside another site's page. Its Content-Security-Policy is the gateway's, which
  replaces the one the application sends: no plug-in content, no other base address, and forms only to itself and the
  sign-in host (signing out is a form that goes on to there). Its Permissions-Policy switches the browser's camera,
  microphone, payment and USB access off and leaves location on, for clocking in. Choosing or taking a photo to
  upload isn't affected: that is the phone's own camera app.
- **The sign-in server and webmail** can be shown inside their own pages (webmail works that way) and in no other site's. The
  gateway adds that policy beside any they send themselves, never in its place: webmail sends one with each HTML
  attachment, so no script in it runs.

If something stops working in a browser after a change here, its developer tools (Console) name the policy that
refused it.

## 7b. Server alerts (health watch)

So that someone **outside** the server hears about a problem — even when the app, or the
server's own mail server, is what broke.

**What runs.** The `backup` container runs `./bin/healthwatch.sh` every 15 minutes
(next to the 02:00 nightly backup). It runs `./bin/doctor.sh` and emails
`OPS_ALERT_EMAIL` when:

| When | Subject |
|---|---|
| a check newly FAILs (also a WARN turning into a FAIL) | `[Workforce prod workforce.example.com] 2 checks failing: last backup, mail sync` |
| something is still failing, at most once a day | `[…] reminder: 2 checks still failing: …` |
| every FAIL has cleared | `[…] resolved: no checks failing` |

The email lists the failing and warning rows, the server, the time and the command to
investigate (`cd /opt/workforce-deploy && ./bin/doctor.sh`). WARNs alone never send email.
Each run logs one line to `logs/healthwatch.log`; what was failing is kept in
`state/healthwatch.state` (delete it to start afresh). A send that fails is logged and
tried again 15 minutes later.

**Under the appliance controller** (Workforce ADR-0032, issue 447) the watch is one of the
controller's jobs and holds no mail password: it leaves each email for the controller
(`alerts/request.json`), which sends it with the relay settings it holds, to `OPS_ALERT_EMAIL`
only — each one once, at most 4 an hour and 12 a day; one held back by those limits waits for
them — and says what became of it (`alerts-status/result.json`). Until the controller says it
sent an alert, the watch keeps it pending, and asks again if the controller gave up on it. The
helper's own notices (a changed alert address or relay, the test alert) still go straight to
the relay. The doctor's database queries run as `workforce_health`, a role with SELECT on only
the columns they read and nothing else, which the `health-db-init` and `ak-health-db-init`
one-shots make afresh at every start (password: `secrets/health_db_password`, generated by
install and update). Its sessions are read-only by default, but that is a setting it could
change, and the database trusts its own local socket: what holds it is that it has no other
privilege, and that the controller runs only fixed queries as it. The last backup and off-site rows come from
`backup-status/last.json`, which `backup.sh` writes there.

**What it watches** — every doctor row, including the ones that exist for it:

| Row | FAIL when | WARN when |
|---|---|---|
| `service …`, `database`, `sign-in server`, … | a container is down, the app or sign-in is not answering | — |
| `last backup` | the newest archive in `backups/` is over 26 h old (or there is none, 26 h after install) | none yet on a new install |
| `off-site backup` | a target with no usable `BACKUP_ENCRYPT_RECIPIENT`, so nothing is going off-site (at most WARN under `--gate`) | no `BACKUP_TARGET`, or the last off-site copy failed |
| `disk space`, `disk space (docker)` | under 5 % free | under 15 % free |
| `mail server`, `mail sync` (staff email on) | the mail server is down/unhealthy, an organisation's mail sync fails, or every mailbox fails to sync | some mailboxes have a sync error |
| `notifications` | 3 or more emails failed in 24 h and none were sent | any email failed in 24 h (people without an address are not counted) |
| `ops alerts` | — | `OPS_ALERT_EMAIL` empty (production), an address on this server's own domain, no `SMTP_HOST`, or the watch has not run for an hour |

The database rows read the app database read-only. Inside the container the gateway is
checked at its private address, so "reachability" there means "the gateway answers", not
"the internet can reach the server".

**Where alerts go, and how.** Straight to `SMTP_HOST:SMTP_PORT` with curl (port 465:
implicit TLS; `SMTP_STARTTLS=true`: STARTTLS required; `SMTP_USERNAME` set: login, with the
password in a private temporary file, never on a command line) — never through Workforce and
never through the server's own mail server. So:

- `OPS_ALERT_EMAIL` must be an address **not hosted on this server** (not the staff mail
  domain): the operator's own provider, a phone's email, a support mailbox elsewhere.
  Comma-separated, no spaces.
- `SMTP_HOST` must be an outside relay (not `mail`, the server's own mail server). Without
  `SMTP_HOST`, problems are only logged.
- `OPS_ALERT_FROM` sets the sender (a plain address); empty = `SMTP_FROM`.

Test appliance: `environments/test.env` sets `OPS_ALERT_EMAIL=ops-alerts@example.test`, which
mailpit catches (`http://127.0.0.1:8025` on the box).

**Change the address** from Setup → Server health, which sends a test alert (§6a). By hand:

```bash
./bin/healthwatch.sh --test      # sends a test alert now — check it arrives
./bin/healthwatch.sh --dry-run   # runs the checks, prints what it would send; sends and saves nothing
```

Run on the server, both hand themselves to the backup container, so they use the same network
and tools as the 15-minute schedule (`--here` runs on the host instead). Exit codes: 0 all
passing, 1 something failing, 2 configuration problem (e.g. `OPS_ALERT_EMAIL` empty for
`--test`), 3 the email could not be sent.

**Switching it on for an existing installation, by hand.** Setup → Server health is the first
choice. Without it: `update.sh` does not rewrite `.env` (only the installer does), so add the
setting by hand, then recreate the backup container so it runs the new schedule:

```bash
cd /opt/workforce-deploy
echo 'OPS_ALERT_EMAIL=you@your-own-provider.example' >> .env   # comma-separated, no spaces
# echo 'OPS_ALERT_FROM=alerts@your-domain.example' >> .env     # optional
docker compose up -d backup
./bin/healthwatch.sh --test
```

(The bundle must be at a version that has `bin/healthwatch.sh`; any `update.sh` run after that
recreates the backup container itself.) The watch reads `.env` at every run, so later changes
to `OPS_ALERT_EMAIL` need no restart. New installs take it from `environments/<env>.env`.

**Sign-in rows.** "client addresses" (§7a) is a FAIL that emails like any other (at most WARN during an install or
update, so neither is failed or rolled back by it); Workforce's Setup treats anything but OK there as "not ready".
"sign-in attacks" counts the sign-in server's alerts of the last day (connections trying many names, accounts tried
from many places, connections held, workplace connections held, IPv6 networks tightened): a WARN, never a lock, which
this email carries to you; Workforce shows each organisation its own on Today. "sign-in limits" warns when
`SIGN_IN_WORKPLACE_SOURCE_LIMIT`, `SIGN_IN_WORKPLACE_NETWORK_LIMIT` or `CLIENT_ADDRESSES_CONFIRMED` holds a value the
sign-in server can't use (it then uses its default), and otherwise says how many confirmed entries set the limits.

**What it cannot do.** A server that is off, or has lost its network, cannot send email about
it. That is what the outside uptime check (§7c) is for.

**What the app sees.** Each run also replaces `status/health.json` (temp file + rename), which is
what Setup → Server health and the server items in Setup status read:

```json
{
  "schema": 1,
  "checkedAt": "2026-11-02T10:15:03Z",
  "version": { "running": "0.2.98", "configured": "0.2.98" },
  "checks": [ { "status": "OK", "check": "database", "detail": "accepting connections" } ],
  "backup": { "lastAt": "2026-11-02T02:00:41Z", "sizeBytes": 73741824, "kept": 9,
              "offsite": { "configured": true, "kind": "S3", "encrypted": true, "lastCopy": "OK" } }
}
```

- **Masked.** The rows are doctor's, with these hidden wherever they appear: the relay's user name
  and password, the uptime ping URL, `BACKUP_TARGET` and its keys, the contents of the small files
  in `secrets/`, a URL's login, anything after `password=`, `token:` and the like, and long tokens.
  Email addresses keep their first letter and domain. If doctor stopped early, the file says so
  without its last words; the email and `logs/healthwatch.log` still have them. Emails to
  `OPS_ALERT_EMAIL` are not masked: they go to you, not to people using the app.
- **Permissions.** The folder is 0755 and the file 0644, set on every run whatever the umask,
  because the app runs as uid 999. A file it can't read shows as a problem on the page, never as
  a green one. The folder is mounted read-only into the `api` container only, as a folder because
  a mounted file would keep pointing at the old copy after a rename.
- **Failure.** A write that fails is logged (`status file NOT written`) and changes nothing else:
  the alert and the heartbeat have already gone by then. The page reports that the watch hasn't
  been heard from once the file is over an hour old, or that it hasn't reported at all.
- **Who sees it.** The registered manager, director and data administrator, and only on a server an
  organisation runs for itself. **On the hosted platform `WORKFORCE_HOSTED=true` hides it** (set by
  `environments/hosted.env`; each organisation has its own database there, so the app can't tell), and
  **where one database holds more than one organisation the app hides it by itself** (Workforce issue
  341), because a tenant must not see server details. Set
  `WORKFORCE_SERVER_HEALTH_VISIBLE=false` in `.env` and run `docker compose up -d api` to turn the
  page off on a one-organisation server too and have Setup status say only what is configured.
- **The off-site result** comes from the newest run in `backups/cron.log`: the nightly one, a backup or
  off-site test started from the app, or an rsync copy an update sent from the backup container, which log
  there too. A copy made by running `./bin/backup.sh` by hand doesn't change it. `encrypted` is true when
  there's a target and a usable recipient. A target without one sends nothing, so `lastCopy` is then
  `FAILED` whatever an older run logged, and the `off-site backup` row says why.

## 7c. Outside uptime check

Two free outside services cover "the whole server is gone". Both are accounts the operator
creates; both email the same outside address as §7b.

1. **Heartbeat (works for every server, including the tailnet-only test appliance).** The health
   watch pings a URL every 15 minutes; the outside service emails you when the pings stop —
   server off, out of disk, network down, or the watch itself broken.
   - Create a free account at [Healthchecks.io](https://healthchecks.io) (any service with
     "cron job" / "heartbeat" checks works), add a check with **period 15 minutes** and **grace
     15 minutes**, and set its email to your alert address.
   - Copy the check's **ping URL** into `OPS_HEARTBEAT_URL` (the installer asks for it after the
     alert address). It is sent to curl on stdin and never written to logs; treat it like a
     password, since anyone holding it can ping on your behalf.
   - Existing installation: `echo 'OPS_HEARTBEAT_URL=https://hc-ping.com/<your-uuid>' >> .env` —
     the next watch run pings it (no restart). `./bin/doctor.sh` shows "uptime check".
2. **Outside monitor of the public address (production only — the test appliance is not
   reachable from the internet).** A free monitor such as [UptimeRobot](https://uptimerobot.com)
   requests the site every 5 minutes from outside and emails you when it fails:
   - `https://<app host>/api/v1/build-meta` — the app is up (answers JSON with the version);
   - `https://<auth host>/-/health/live/` — sign-in is up.
   This also catches DNS, certificate and firewall problems the server can't see from inside.

## 8. Finished testing?

```bash
./bin/uninstall.sh     # stops everything, keeps a final backup, data kept unless you type DELETE-DATA (not offered if that backup failed)
```
Then destroy the VPS at the provider. Total cost: pennies of hourly billing.

## Test appliance (Incus)

The TEST environment is the Incus **container** `workforce-test` in project
`appliance` on the devbox — the only supported test platform (the VPS has no
`/dev/kvm`: containers only, no Vagrant/libvirt VMs). Names live in
`environments/test.env` (`INCUS_*`, `TAILSCALE_HOSTNAME`, `GUEST_SSH_KEY`).

Day to day, from a clone of this repo on the devbox:

```bash
python3 bin/deploy_to_test.py --skip-to 5   # converge to test.env:APP_VERSION + verify
python3 bin/deploy_to_test.py --fresh       # back to the installed suite (snapshot 'clean'), then converge
python3 bin/deploy_to_test.py --blank       # wipe the guest (snapshot 'blank'), then install from nothing
python3 bin/deploy_to_test.py --snapshot    # after a verified run: re-take 'clean'
```

**Two snapshots, and they aren't interchangeable** (Workforce issue 612):

| Snapshot | What it holds | Put back by | Made by |
|---|---|---|---|
| `blank` | The guest **before any install**: ssh and a fixed address; no suite, no Tailscale | `--blank`: STEP 4 really installs and asks its questions. Use it to test a fresh install | You, once, by hand (step 6 below). The script never replaces or deletes it |
| `clean` | The suite **installed and verified** | `--fresh`: STEP 4 finds the suite and installs nothing. Use it to get back to a good state quickly | `--snapshot`, after a good run; each time replaces the one before |

`--blank` wipes the guest: its databases, files, mail, settings and passwords are gone for good. So it names the
guest and goes on only when you type that name, and it stops, with nothing changed, if test.env names any guest but
`workforce-test` in project `appliance`, if the suite on it isn't the test environment's, or if there is no `blank`
snapshot. It signs the guest out of Tailscale first, because the blank guest joins as a new device: have a login or
an auth key ready for STEP 3, and remove the old device in Tailscale's admin page if it is still listed. The `clean`
snapshot holds that old device, so a later `--fresh` asks for a login too, until you take `clean` again. If a later
step stops, fix it and run again **without** `--blank`.

Incus access: `incus-admin` membership or passwordless `sudo incus` (the
restricted `incus` group only sees its own per-user project). The deployer never
creates or destroys the container. Creating it is a one-time manual job,
recorded here as it was done on 2026-10-11, with what a rebuild on 1 December 2026
found missing from the first record (Workforce issue 547). Below, `<guest-ip>` is a free
address in the bridge's network and `<bridge-ip>` the bridge's own address
(`sudo incus network get testbr0 ipv4.address --project appliance`, without the `/24`).

1. A project with its own storage pool, profile (root disk + network) and a
   bridge, `testbr0`, on a private `/24`. Then the container, with the settings the appliance needs:

   ```bash
   sudo incus launch images:ubuntu/24.04 workforce-test --project appliance \
     -c security.nesting=true -c security.privileged=true \
     -c limits.cpu=4 -c limits.memory=10GiB -c boot.autostart=true
   ```

   `security.nesting` lets rootless Docker run inside. `security.privileged` (the first container
   had it too) makes the guest's root the host's root, so keep it to this test appliance, never
   anything holding real data. `boot.autostart` starts it again when the devbox restarts.
2. A fixed address, before anything needs the network: `testbr0` hands out no DHCP addresses, so
   without this the container never gets one and apt hangs. In the guest
   (`sudo incus exec workforce-test --project appliance -- bash`), write
   `/etc/systemd/network/99-static.network`:

   ```ini
   [Match]
   Name=eth0

   [Network]
   Address=<guest-ip>/24
   Gateway=<bridge-ip>
   DNS=1.1.1.1
   DNS=8.8.8.8
   ```

   then remove Ubuntu's DHCP settings and restart the network:

   ```bash
   rm -f /etc/netplan/10-lxc.yaml /run/systemd/network/10-netplan-eth0.network
   systemctl restart systemd-networkd
   ip -4 addr show eth0          # shows <guest-ip>
   ```
3. The guest's way out to the internet: Incus's own NAT on the bridge, `ipv4.nat=true`. Check it, and turn it
   on if it says anything else:

   ```bash
   sudo incus network get testbr0 ipv4.nat --project appliance        # true
   sudo incus network set testbr0 ipv4.nat=true --project appliance
   ```

   Incus keeps the setting and applies it again after a restart, so no service or script of our own is needed (an
   earlier version of this step had one, `incus-nat.service`; Workforce issue 613). If the NAT is on and the guest
   still has no internet, look at the devbox's firewall next: ufw can drop what the guest sends through the host
   (`sudo ufw status verbose`, "routed"), and `sudo ufw route allow in on testbr0` lets it through.
4. Guest DNS: the two `DNS=` lines in step 2. systemd-resolved passes them on, so
   `/etc/resolv.conf` stays as Ubuntu ships it. (The first container had a hand-written
   `/etc/resolv.conf` with the same two servers, the systemd-resolved symlink removed; either works.)
5. `openssh-server` in the guest (`apt-get update && apt-get install -y openssh-server`;
   bootstrap.py connects over SSH; the deployer authorises your key for root and pins the
   host key via `incus exec`). Ubuntu 24.04 starts ssh from `ssh.socket`, so
   `systemctl is-active ssh` says `inactive` even though port 22 is listening:
   `systemctl is-active ssh.socket` or `ss -tln | grep ':22 '` shows it is.
6. The `blank` snapshot, **now**, before the first deploy puts Tailscale or the suite on the guest:

   ```bash
   sudo incus exec workforce-test --project appliance -- ls /opt/workforce-deploy   # No such file or directory
   sudo incus snapshot create workforce-test blank --project appliance
   ```

   It is what `--blank` goes back to, so take it again by hand whenever steps 1 to 5 change.
7. `python3 bin/deploy_to_test.py` — Tailscale + DuckDNS, the interactive
   install, converge, verify — then `--snapshot` for the `clean` baseline.

## Cutting a production release

Production runs this repo at a release tag, never at `main`: `bin/deploy_to_prod.py` refuses
to start without `DEPLOY_REF` in `environments/prod.env`, installs with `bootstrap.py --ref`, and
on every update checks the box's bundle out at exactly that tag before `update.sh` runs.

1. Deploy the app version to the TEST appliance first and check it there (the test pin).
2. On a branch, set `APP_VERSION` (the app release) and `DEPLOY_REF` (the tag about to be
   made, `vMAJOR.MINOR.PATCH`) in `environments/prod.env`. Merge it once CI is green.
3. Tag that merge commit and push the tag: `git tag v1.0.0 && git push origin v1.0.0`.
4. `git checkout v1.0.0 && python3 bin/deploy_to_prod.py` — it checks the tag is on origin,
   asks you to type the version, then converges and verifies the live app.

Rolling back the apparatus is the same steps with the previous tag; rolling back the app data
is `restore.sh` on the box (see "Upgrading authentik" for the sign-in database).

## Upgrading authentik (the sign-in server)

authentik cannot skip versions or go back. `compose.yaml` pins the version to end on, and
`bin/upgrade-authentik.sh` walks every minor line in between, one healthy step at a time, after
taking a backup. `update.sh` runs it automatically when a new bundle pins a newer authentik.
To move the pin, append the new version to `LADDER` in that script, then run
`./bin/tests/authentik-policies-e2e.sh` (the sign-in policies that use authentik's own code, on the new image) and
`./bin/tests/authentik-lock-e2e.sh` (the whole sign-in on a live authentik, `reset-admin.sh` included), and set each
one's `VERIFIED_AUTHENTIK` to the new version once it passes: `bin/tests/blueprint-test.sh` fails until you do. An
error in a sign-in policy refuses the sign-in (every policy's guard), so a broken one would refuse every sign-in.
Run `./bin/tests/authentik-brand-e2e.sh` too (GitHub also runs it on a branch that moves the pin): every install and
update repairs authentik's default brand with the program it tests (`ansible/roles/authentik/files/brand-repair.py`),
and waits for authentik's own set-up files with another (`defaults-first.py`, beside it).

**authentik's own set-up goes first.** authentik's worker applies about thirty set-up files of its own at its first
start, and again when a new version changes them. One applied after ours undoes part of it (the sign-in page then says
"Welcome to authentik!"), so every install, update and upgrade waits for them before it applies ours: a few seconds
normally, some minutes on a new server or a new authentik version. If they still aren't all applied after 20 minutes,
ours is applied anyway, so people can sign in, and the install or update then stops with "The sign-in set-up
(workforce-app.yaml) is not finished". Nearly always the worker isn't running: look with `docker compose ps
authentik-worker` and `docker compose logs authentik-worker`, then run the same command again.

If a step fails, fix the cause and re-run the script: it resumes from the version that is running.
To go back instead, read `authentik_version` from the `pre-authentik-upgrade` backup's `MANIFEST`,
then run `./bin/upgrade-authentik.sh --hold <that version>` and `./bin/restore.sh <that backup>`.
`restore.sh` refuses a sign-in database from a different authentik version.

**The limit on sign-in code emails** (Workforce issue 347; §6, "Sign-in codes by email") rests on how authentik's code
step works in the version it was checked against, so `bin/tests/blueprint-test.sh` fails when the pin moves. Check the
list beside `LOCK_VERIFIED` in that test against the new version's source before running `authentik-lock-e2e.sh`.

## Updating PostgreSQL

Both databases (the application's, with staff mail's in it, and the sign-in server's) and the one-shots that work on them
run one PostgreSQL, pinned in `compose.yaml`. The version after 0.2.133 moved it from 16.4 to 16.16.

**On a server there is nothing to do.** `./bin/update.sh` makes its backup first, then restarts both databases on the new
version (pages can fail to load for about half a minute). A minor version (16.4 to 16.16) opens the files as they are, and the
earlier one opens them again if you go back to the bundle of before. Backups made on either restore on the new one.

PostgreSQL's notes for 16.5 to 16.16 ask some installations to build certain indexes again. The application's and the
sign-in server's databases have none of those. Staff mail's search does: if a search in the mailbox misses a message that is
there, or finds one that doesn't match, build its indexes again (safe to run again; mail waits until it is done):

```bash
docker compose exec postgres sh -c 'reindexdb -U "$POSTGRES_USER" -d stalwart'
```

The sign-in server's database starts with `jit=off` (its `command` in `compose.yaml`; Workforce issue 652), the
application's with PostgreSQL's own settings. `jit` compiles a query before running it, which pays off only for long ones.
The sign-in server asks one large query for every rule of its set-up; PostgreSQL expects billions of rows from it, gets 75,
and compiled it for about 3.6 seconds each time: 72 times in one set-up.

To move the pin (whoever maintains this bundle):

1. Take the newest 16.x from <https://www.postgresql.org/support/versioning/>, and read "Migration to Version" in the
   release notes of every version in between: they say when an index has to be built again.
2. Put `postgres:16.<minor>-bookworm@sha256:<digest>` at every PostgreSQL in `compose.yaml` (the digest:
   `docker buildx imagetools inspect postgres:16.<minor>-bookworm`), and regenerate `images.lock` (`bin/images-lock.py`).
   **Keep `-bookworm`.** The tag without it is built on a newer Debian, which sorts text in another order than the one
   existing indexes were built in: searches and unique rules would miss rows until every index on text is built again,
   and a restore couldn't create its database at all.
   `bin/ci-validate.sh` refuses any other tag, and any other major version, which needs a migration of its own.
3. Run `./bin/tests/postgres-update-e2e.sh` (databases made by 16.4 opened by the new version, a backup and a restore, and
   back again), `./bin/tests/health-db-role-e2e.sh`, `./bin/tests/reset-admin-e2e.sh`, `./bin/tests/authentik-brand-e2e.sh`
   and `./bin/tests/authentik-lock-e2e.sh`.

## Restore drill (deployment-spec D-DEP9)

Prove a backup restores — on an operator machine with Incus, never on the
appliance. Copy an archive off the box (or from the off-site target), then:

    GHCR_TOKEN_FILE=~/.config/workforce-dev/ghcr-read.token \
      ./bin/restore-drill.sh backups/<archive>.tar.gz

An encrypted off-site copy also needs its private key, in a file on the machine running the drill (a file with
several keys is fine: the one that opens the copy is used). It reaches the drill container through stdin only;
delete that file afterwards:

    GHCR_TOKEN_FILE=~/.config/workforce-dev/ghcr-read.token BACKUP_IDENTITY_FILE=<key file> \
      ./bin/restore-drill.sh <archive>.tar.gz.age

How it ends:

| Exit code and last line | What it means |
|---|---|
| 0, "RESTORE DRILL PASSED" | the backup restores, and everything in it landed |
| 1, "the backup is NOT restorable" | about the backup: it doesn't restore. Don't rely on it |
| 1, "RESTORE DRILL FAILED" | about the backup: it restores, but what the lines marked FAIL name is missing (no sign-in accounts, fewer evidence files than it should have, say). Don't rely on it until a drill of it passes |
| 6 | the key isn't the one the copy was made for, or can't be read: nothing was tested, and it says nothing about the backup. The drill says so as soon as the copy is there |
| anything else | the drill itself couldn't run (its message says why): nothing was tested |

On the devbox, the drill needs an Incus project that allows nesting and a fixed address, because the
bridges there don't hand out DHCP addresses:

```bash
DRILL_INCUS="sudo -n incus --project appliance" DRILL_ADDRESS=10.230.4.57/24 DRILL_GATEWAY=10.230.4.1 \
  GHCR_TOKEN_FILE=~/.config/workforce-dev/ghcr-read.token BACKUP_IDENTITY_FILE=<private key file> \
  ./bin/restore-drill.sh <archive>.tar.gz.age
```

An evidence count of 0 passes only because there was nothing to restore: if the server holds no evidence
files, that part of the restore hasn't been tested. The drill doesn't check what landed in the mail
database, or start the app on the restored data.

It restores into a throw-away container with `bin/restore.sh --data-only`
and checks app DB, sign-in DB and evidence object counts; exit 0 = PASS. It proves the data, not
the settings and secrets a copy also holds: `./bin/recover.sh --check` looks at those, and
"Recovering onto a new server" is the whole thing.
Not yet scheduled — run it at least monthly (nightly once automated).

## Hardening notes (for production, not the test)

- ~~Rootless Docker~~ — **implemented**: the daemon runs as the `workforce_app_sa` user by default (no root-equivalent daemon). `--system-docker` reverts for hosts without userns.
- The installer creates a user-level deployment; nothing it installs runs as root
- Least privilege per service (Workforce issue 53; `compose.yaml` says why beside each): every service has its own
  unprivileged user, a read-only root file system with sized tmpfs folders, every capability dropped and only the
  ones it can't start without added back, `no-new-privileges`, only the networks it talks on (Gotenberg on an
  internal network, ClamAV on its own), and memory and process limits. Started as root: the api, worker and migrate
  (their entrypoint becomes the app user before java starts), backup (it holds the docker socket) and the
  `volume-owners` one-shot. Not read-only: init, backup and webmail. `bin/check-hardening.py` fails CI if any of
  this is lost, and on an image not pinned by digest; `bin/digest-check.py` checks every pin daily.
- The Workforce app's sign-in service account (its token is `secrets/ak_invite_token`, read by the app): it can change
  accounts (invitations, resets, where codes go) and ask the sign-in status interface about one person at a time
  (paused or not, unlock, attack alerts: counts only). It **cannot** read authentik's events (since 15 November 2026
  the converge revokes `authentik_events.view_event`, which an earlier build granted, and stops if anything still
  gives it): authentik keeps the body of each email it sends, live sign-in codes and reset links included, in its
  `email_sent` event. Its power to change accounts still makes a leaked token a takeover (it can set where a
  person's codes go, and make a reset link); treat it as the most sensitive secret on the server after the
  database's. The status interface is a property mapping of authentik's own base kind
  (`workforce-sign-in-status`); authentik's admin page "Property Mappings" can't list that kind and shows an error
  while it exists (Workforce never needs that page).
- Seccomp and AppArmor: the TEST appliance's rootless Docker (inside an unprivileged Incus container) applies
  neither, so a problem either would cause can't show there (Workforce issue 414).
- Off-site backups: provide an S3/rsync target at install time, and keep the private key off the server
- License enforcement arrives with deployment-spec backlog #5

## Off-site backup targets

`BACKUP_TARGET` in `.env` is `s3://bucket/path` or an rsync target (`user@host:path`). For S3, also put
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_DEFAULT_REGION` in `.env`. For rsync over SSH, put a private
key allowed on the target in `secrets/backup_ssh_key` (the nightly job runs in a container with no SSH agent); the
target's host key is remembered on first use. The target needs `rsync`. Restrict the key to writing, so that someone who
takes over this server can't read or delete your older backups: in the target account's `authorized_keys`, put
`command="/usr/bin/rrsync -wo /srv/backups",restrict ssh-ed25519 AAAA…` (`rrsync` also needs `python3`). Then
`BACKUP_TARGET=user@host:`; copies land in `/srv/backups/backups/`. Nothing prunes the target, so it keeps growing
until you remove old copies there. After changing either, use **Test the off-site copy** on Setup → Server
health (or `./bin/backup.sh --offsite-only`), which sends the newest archive by the same code as the nightly run.

The backup that `./bin/update.sh`, `./bin/upgrade-authentik.sh` and `./bin/uninstall.sh` start with goes off-site too. For an
rsync target the backup container sends it, since the server itself has no rsync. If that copy fails, the script says so
and carries on with the backup that is on the server. When there is no backup at all, an update and an authentik upgrade
stop before they change anything; `uninstall.sh` still stops the system, but won't delete its data.

### Encryption

Off-site copies hold database dumps, evidence files and mail, so staff and care records, and the server's `.env` and
`secrets/`, so that a copy is enough to rebuild the server (see "Recovering onto a new server"). They're encrypted with
[age](https://age-encryption.org) before they leave the server and arrive as `<name>.tar.gz.age`. This server holds only
the public key (the recipient), as `BACKUP_ENCRYPT_RECIPIENT=age1…` in `.env`. The private key that opens them is never
on it.

- **The private key opens every secret as well as the data.** Whoever has it and a copy has the database passwords, the
  sign-in server's secret, the mail and backup credentials, and all the staff and care records. Guard it accordingly.
- **Old copies hold the secrets of their day.** A password you've since changed, or a key you've since rotated, is still
  in every older copy. If a secret was exposed, change it, and remember those copies still hold the old one, which is one
  more reason to remove old copies from the target. Recovering from an old copy also brings back its old secrets, so
  anything changed since at the far end (a relay password, S3 credentials) may need setting again.

- **What this protects against.** Anyone who gets at the target, or a stolen copy of it, or who takes over this server,
  can't read the off-site copies. Neither can this server. The copies in `backups/` here stay unencrypted, because they
  sit on the same disk as the live data they copy. They're protected by the server's own access, not by this, and they
  never hold `.env` or `secrets/`.
- **No recipient means no off-site copy.** With a target and no usable recipient, nothing leaves the server and nothing
  is ever sent as plaintext. `backups/cron.log` says why, the `off-site backup` row of `./bin/doctor.sh` FAILS, the health
  watch emails `OPS_ALERT_EMAIL`, and Setup → Server health shows it. Backups carry on here.
- **Losing the private key loses the off-site backups.** Nobody can recover it for you. Keep it in a password manager
  **and** a printed copy somewhere safe, both off this server.
- **Disk.** S3 copies are streamed. rsync can only send a file, so an rsync copy briefly needs free space the size of the
  archive, for an encrypted file in `backups/.offsite-send/` that goes as soon as the copy ends.

**On a new installation,** question 4 asks for it. Paste a public key you made yourself, or press Enter to generate a pair:
the private key is shown once, and only on the screen. Store it, then type `SAVED`.

**On an existing installation,** on a computer of your own with [age installed](https://age-encryption.org) (or, on the
server, `docker run --rm --log-driver none alpine:3.20 sh -c 'apk add -q age && age-keygen'`, which keeps nothing), make
a pair:

    age-keygen -o workforce-backup-key.txt     # prints "Public key: age1…"

Store that file off the server as above. Then, on the server:

    printf 'BACKUP_ENCRYPT_RECIPIENT=age1…\n' >> .env     # the public key, and nothing else from that file
    docker compose up -d backup                           # adds age to the backup container
    ./bin/backup.sh --verify-key -                         # paste the private key; proves it matches
    ./bin/backup.sh --offsite-only                         # sends the newest backup, encrypted

**Older copies on the target** that aren't encrypted stay readable by anyone who can reach them. Remove them yourself once
an encrypted copy is there (a name ending `.tar.gz` without `.age`); nothing here deletes them, and a write-only key
couldn't.

**Check the key once a year, without a restore:**

    ./bin/backup.sh --verify-key -                                  # paste it when asked; or give a file instead of -
    ./bin/backup.sh --verify-key - <a copy fetched from the target>  # and that this copy opens with it

The key is read from stdin or a file, never the command line, and never kept. It encrypts a test blob to the recipient and
opens it with the key, which proves the pair. It then decrypts the first bytes of a real copy, if there is one to reach: the
newest on an S3 target whose credentials can read it, or one you fetched and named. A write-only rsync key can't read
back, so fetch one with your own access to the target. Exit 0 = they match, 6 = they don't, 1 = it couldn't check. Off the
server, `age-keygen -y <key file>` prints the public key, to compare with `.env` by eye.

**Rotating the key** (it may have been exposed, or someone who knew it has left): make a new pair, store it, replace the
line in `.env`, run `./bin/backup.sh --verify-key -`, then `./bin/backup.sh --offsite-only`. No restart is needed, since `.env`
is read at every run. Copies already on the target stay encrypted to the older key, so keep that key for as long as you keep
those copies. If it was exposed, remove them from the target once new copies are there.

**Restoring from an off-site copy.** Fetch it from the target with your own access (a write-only key can't), then:

    ./bin/restore.sh --identity - <archive>.tar.gz.age       # paste the key when asked, or pipe it in
    ./bin/restore.sh --identity <key file> <archive>.tar.gz.age

Neither `--identity` nor anything else ever takes the key itself on the command line, and it isn't logged. On a server, prefer
`-`, so that the key never lands on its disk. No `age` needs installing: without it, a throw-away container decrypts, with
the key held in memory. It verifies the decrypted archive exactly as it does a plain one. The wrong key is refused before
anything changes, as is a damaged file. To prove a copy restores without touching a live system, see "Restore drill".

`restore.sh` only ever puts the data back: it reads no further than the data in a copy, and leaves this server's `.env` and
`secrets/` as they are. To put those back too, on a new server, see "Recovering onto a new server".

### By hand

A copy is two gzip parts: the data, then the settings and secrets. Plain tar stops at the end of the first. You should only
need this if `restore.sh` says a copy's data looks whole but what follows it is damaged, and there's no earlier copy. Decrypt
it into `secrets/`, the one closed folder, because the file holds every secret, and restore that:

    age -d -i <key file> -o secrets/unpacked.tar.gz <copy>.tar.gz.age
    ./bin/restore.sh secrets/unpacked.tar.gz
    rm secrets/unpacked.tar.gz

`age` may report an error at the end of a damaged copy, and the file still holds what came before it. `restore.sh` then checks
the data against its checksums, so bad data is still refused. This brings back the data only. The settings and secrets are
what's damaged, so treat it as "If the copy has no settings and secrets", under "Recovering onto a new server".

## Recovering onto a new server

For when the server is gone: a dead disk, a provider failure, a break-in. It takes a new server with nothing on it, and
puts back Workforce as it was when the copy was made. Anything entered after that copy is lost.

### What you must already have, kept somewhere other than the server

- **The private key** that opens the off-site copies (`AGE-SECRET-KEY-1…`). Without it the copies can't be opened by anyone.
- **Your own access to the off-site target**, to fetch a copy. The server's own key can only write there.
- **A GitHub token with `read:packages`**, to pull the images. A new one will do: Settings → Developer settings → Tokens (classic).
- **Control of your DNS**, to point the names at the new server.

Everything else, including the settings you gave the installer and every password, is inside the copy.

### The steps

1. **Start the clock**, and write down the time (see "How long it took", below).
2. **Create a new server** with Ubuntu 24.04, at least as big as the old one, as in steps 0 and 1 at the top of this
   runbook. Open 22, 80 and 443 in the provider's firewall, and 25 if staff email was on. Use a new server: this replaces
   the secrets, and it refuses to run on one that's already set up.
3. **If the old server could still be running, turn it off**, so that the two don't both send reminders and mail.
4. **Point DNS at the new server.** At your domain provider, change the A records for the app and sign-in names
   (`workforce.<your-domain>`, `auth.<your-domain>`) to the new address. If staff email was on, change the webmail and mail
   names too, and the rest under "If staff email was on" below. Security certificates can't be issued until these point
   at the new server, so the recovery waits up to 15 minutes for them, then stops and says so. Keeping those records' TTL
   low, say 5 minutes, makes this quicker on the day.
5. **Fetch the newest copy** with your own access to the target, then put it on the new server, for example
   `scp <name>.tar.gz.age root@<new address>:/root/`. **After a break-in, don't use the newest. Use one from before the
   break-in.** Anyone can encrypt a file to your public key, and the old server could write to the target, so someone who
   had that server could have left a copy of their own there, and it would open and restore like any other.
6. **Run the recovery** as root on the new server:

   ```bash
   git clone https://github.com/marlon-thomas/workforce-deploy.git /opt/workforce-deploy
   cd /opt/workforce-deploy
   ./bin/recover.sh --identity - /root/<name>.tar.gz.age
   ```

   Clone it to exactly that place: the recovery refuses to run from anywhere else, so that nothing lying beside a clone gets
   copied in. When asked, paste just the line starting `AGE-SECRET-KEY-1` from the key file, then the GitHub token, and leave it
   to run: it asks nothing else. Neither is shown. The
   key is never written down, and the token is kept in the service account's Docker login, as on any install. It installs Docker and every service using the secrets from the copy, then
   restores the data, and tells you how long that took. Expect a good half hour, more with a lot of evidence.

   - The token can come from a file: `--registry-token-file <file>`. Delete the file afterwards.
   - On a machine that can't run rootless Docker, add `--system-docker`, as for the installer.
   - **If it stops,** fix what it says and run the same command again, with the same copy. It carries on from where it got
     to, and refuses a different copy, because the secrets already in place only go with that copy's data. To use another,
     start again on a new, empty server.
   - **If it stops after saying the data is back,** the data won't be replaced again, even if you run this again, as people may
     be using it by now. Fix what the health check says. Running the same command again then only repeats the check, and
     finishes. The `recovery` row of `./bin/doctor.sh` is a reminder until you do.
   - **Backups wait for it.** Until the data is back the server holds an empty install, so backups stand down rather than send
     that off-site as your newest copy.
   - **If it says the backup's sign-in database is from another authentik version,** do what it says as `workforce_app_sa`:
     `./bin/upgrade-authentik.sh --hold <version>`. Run the recovery again as root, then `./bin/upgrade-authentik.sh`.
7. **Remove the copy** from `/root` when you've finished checking. It's encrypted, so this is only about disk space.

### What a person should then check

The machine's own checks can't tell you these. Go through them in a browser:

- **Sign in with your real account**, not `admin`. This is the check that matters most: a problem with sign-in can leave
  every health check green.
- **People** shows your staff.
- **The training matrix** shows what you expect.
- **Open an evidence file.**
- **Webmail**, if staff email was on: sign in and read a message.
- **Setup → Server health** is green, or says plainly what isn't. It can take 15 minutes to catch up.
- **A new backup reaches the off-site target.** As `workforce_app_sa`, in `/opt/workforce-deploy`, run
  `docker compose exec -T -w /opt/workforce-deploy backup ./bin/backup.sh`, then look for the new file on the target. Run it
  in the backup container, as the nightly job does: the host has no rsync, so a run there keeps the copy local. This is what puts you back to being protected. An rsync target's address will be
  trusted afresh on first use.

Then, as root, `passwd workforce_app_sa` if you want a password on the service account: the recovery doesn't set one.
If you're here because of a break-in, change the secrets too: they're the same ones the old server had. Make a new age key
pair ("Rotating the key"), and change the passwords you hold elsewhere (relay, S3, GitHub token).

### If staff email was on

As well as the names above, point the MX record's mail host at the new address, update the address in your SPF record if it
names the old one, and ask the provider to set reverse DNS on the new address. Mail arriving while the old server was
gone waits at the sender for a few days, then bounces.

### How long it took

Keep these from every recovery and every practice run, because they're what you'd tell your organisation to expect:

- **Time to recover**: from the time in step 1 until the checks above pass. `recover.sh` prints how long its last run took.
- **Data lost**: from the time the copy was made (it's in the file's name) until the server was lost. A nightly backup means up to a
  day.

Practise before you need it. A full practice needs the names in the copy to point at the practice server, so it means a
planned outage, or a test installation's own copy. In between, at least once a year, run "Restore drill" for the data, and
this for the rest. It proves a copy holds what a recovery needs, every file matching its checksum, without changing anything.
It reads the whole copy, writes none of it down, and works on any Linux computer with this repository, GNU tar, and either
`age` or Docker:

    ./bin/recover.sh --check --identity - <name>.tar.gz.age

Exit 0 = yes, 3 = it's an older copy with data only, 6 = the wrong key, 1 = it's damaged.

### If the copy has no settings and secrets

Copies made before this was added hold only the data, and `recover.sh` says so and stops. Backups from a server's own
`backups/` folder never hold them. Those can still be restored, with more work and more lost:

    ./bin/install.sh --env prod                       # answer the questions as for a new server, with the same names
    ./bin/restore.sh --identity - <name>.tar.gz.age   # or ./bin/restore.sh <name>.tar.gz, for a plain one

`restore.sh` makes signing in work again by itself: it takes the sign-in key from the restored database, and restarts the
application to trust it. If the health check's `sign-in key` row ever fails, `./bin/refresh-signing-key.sh` does the same.
What did not survive, and what to do:

- **Passwords.** Everyone signs in with the password they had at the time of the backup, including `admin`. The password the
  new install made up opens nothing, so `secrets/initial-admin-password` is removed. If nobody knows the `admin` password,
  use "Forgot your password?" on the sign-in page with the recovery address (`ADMIN_RECOVERY_EMAIL`), which emails a link
  if email is working and the address is outside the server. If that can't work, recover it (§6, "admin's way back in").
- **Organisations' own AI keys.** They were encrypted with the old `secrets/ai_credential_key`, so enter them again in Setup → AI assistant.
- **Phone and browser notifications.** Each device has to switch them on again, because the push keys are new.
- **Staff email.** Its settings were in the old `.env`: switch it on again in Setup → Email. Its database is restored only
  if the mail server is set up first, so if mail matters, do that before the restore.
- **Everything else in the old `.env`**: the relay, alerts, feedback. Set them again, from your own notes or the installer's questions.
- **The off-site target's key** (`secrets/backup_ssh_key`), for rsync: put one back and allow it on the target.
