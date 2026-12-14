# Workforce — Deployment Machinery

**Public, single source of the deployment apparatus** (ADR-0010). Everything
needed to install, update, heal and operate a Workforce appliance lives in
this repository. The application source is closed: **versioned images are
published to GHCR** and require a GitHub `read:packages` PAT — the same token
the installer prompts for, and the licensing control point for customers.

You do NOT need the private source repo to deploy or operate the product.

## Layout

| Path | What |
|---|---|
| `bin/bootstrap.py` | first-command runner: preps a fresh box over SSH (root password or key), ships out-of-band host files, runs the installer |
| `bin/install.sh` | the appliance installer (service user → rootless Docker → prompts → Ansible) |
| `bin/update.sh` / `doctor.sh` / `backup.sh` / `smoke.sh` | versioned updates with rollback, health check, backups, OIDC-less smoke run |
| `bin/healthwatch.sh` | every 15 min (backup container): runs `doctor.sh`, emails `OPS_ALERT_EMAIL` outside the server when checks fail, remind daily, resolved; pings `OPS_HEARTBEAT_URL` for the outside uptime check; leaves `status/health.json` (masked, read-only to the `api` container) for the app's Setup → Server health page (RUNBOOK.md §7b, §7c) |
| `bin/gateway-reload.sh` | run by install, `update.sh` and both deployers: when the bundle's Caddyfile differs from what the gateway runs (compared by config hash), `caddy reload` with no downtime (recreate as the fallback), then checks it answers and serves the new config; a gateway change never needs a restart by hand |
| `bin/gateway-limits.sh` | run by install, `update.sh` and a deploy that changes no version: the gateway's per-address rate limits on while the health check's "client addresses" row is OK (and the gateway image has the plugin), off otherwise; `--show` changes nothing (RUNBOOK §7a, "Flood limits at the gateway") |
| `bin/tests/` | hermetic shell self-tests, run by `ci-validate.sh` |
| `bin/restore.sh` / `restore-drill.sh` | restore an archive (app DB + sign-in DB + evidence), plain or an encrypted off-site copy; prove an archive restores in a scratch Incus container (operator machine only) |
| `bin/recover.sh` | rebuild a brand-new server from one encrypted off-site copy, with no installer questions (RUNBOOK.md, "Recovering onto a new server") |
| `bin/refresh-signing-key.sh` | make the application trust the key the sign-in server signs with, when `doctor.sh`'s `sign-in key` row fails |
| `bin/ci-validate.sh` | static checks run by `.github/workflows/validate.yml` (bash -n, python, `docker compose config`) — run before pushing |
| `bin/lib/common.sh` | shared helpers: the ONE Docker-socket discovery (`docker_socket`) and the backup/restore data-plane functions |
| `bin/deploy_to_test.py` | devbox orchestrator for the TEST appliance — the Incus container `workforce-test` (Tailscale + DuckDNS + installer + version converge) |
| `bin/gen-test-ca.sh` | workstation-only: private test CA (TLS for the test env never touches a public CA) |
| `compose.yaml` + `gateway/` `blueprints/` `ansible/` | the declarative stack: Caddy (TLS), authentik (OIDC), the suite |
| `environments/*.env` | per-environment names/TLS mode + the **pinned app version** |
| `RUNBOOK.md` | day-2 operations |

## Quick start

**Test appliance (the Incus container on the devbox — the only supported test platform;
the devbox VPS has no `/dev/kvm`, so there are no Vagrant/libvirt VMs):**
```bash
bin/gen-test-ca.sh test               # once per machine (prints the trust-import line)
python3 bin/deploy_to_test.py         # appliance → Tailscale/DuckDNS → install if needed → converge + verify
python3 bin/deploy_to_test.py --skip-to 5   # day-to-day: converge to environments/test.env:APP_VERSION
python3 bin/deploy_to_test.py --fresh       # back to the installed, verified suite (snapshot 'clean'), then converge
python3 bin/deploy_to_test.py --blank       # WIPE the guest (snapshot 'blank', no suite) and install from nothing; asks first
```
Only `--blank` tests a fresh install: `--fresh` finds the suite already there and installs nothing.
The container itself is created once by hand, and its `blank` snapshot with it (RUNBOOK.md, "Test appliance (Incus)").
Then browse `https://workforce-test.duckdns.org` (sign-in served at
`…-auth.duckdns.org`); the first account to sign in creates the organisation
through the first-run wizard and becomes its administrator.

**Production VPS:**
```bash
python3 bin/bootstrap.py --host <ip> --env prod \
  --host-key-fingerprint SHA256:...   # from the provider console: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```
Without `--host-key-fingerprint` the first contact is accepted and recorded
in `~/.ssh/known_hosts` (accept-new); a changed host key is always refused.
(prod uses real Let's Encrypt via HTTP-01; `test` never issues public certificates.)

## Credentials & secrets

Nothing secret is committed here. Out-of-band files the deploy expects on the
workstation: `~/.config/workforce-dev/duckdns.env` (test DNS records) and
`~/.config/workforce-dev/testca/` (test CA material, generated by
`gen-test-ca.sh`). GHCR pull credentials and the appliance's own secrets live
on the target machine (service user's `~/.docker/config.json`,
`secrets/`) — never in git.

### The first administrator password (fresh installs)

Installer prompt **3/4** asks you to pick the `admin` password; pressing Enter
means *generate a strong one*. A password you type needs at least 16 characters
(the installer asks again if it is shorter); a new one chosen later, with "Forgot
your password?" or Workforce's account menu, needs 16 characters that aren't easy to
guess (four or five unrelated words work well). Wrong passwords at `admin` pause it only
on the connection they came from, as for everyone (RUNBOOK §6), so its password is what
stops guessing. If a proxy or load balancer sits in front of the gateway, name it in
`GATEWAY_TRUSTED_PROXIES` (RUNBOOK §7a): the sign-in limits need each person's own address. Your
offices' own addresses can go in `CLIENT_ADDRESSES_CONFIRMED`, which gives each a workplace's higher (still
bounded) limit on wrong passwords, `SIGN_IN_WORKPLACE_SOURCE_LIMIT` (50 unless set; RUNBOOK §6). The
prompt itself never echoes it — that would
defeat `-rs`. The password then surfaces in exactly three places, in order:

1. **End of the installer** — in the closing `---` banner, after the health
   check: *“Your administrator password (shown once — save it now)”*. This
   block scrolls away if you started the run via `deploy_to_test.py` (the
   version-update stage prints minutes of output after it), so don't rely on
   scrolling back.
2. **End of `deploy_to_test.py` (STEP 5)** — at the very end, when you're
   actually looking at the terminal, it reminds you that the file below is
   still on the box and how to read it (it never prints the password itself:
   deploy output ends up in logs).
3. **On the appliance, durably** — `/opt/workforce-deploy/secrets/initial-admin-password`
   (mode `0400`, service-user owned). It is written as soon as the password is
   generated, before anything is installed, so an install that stops part-way
   and is run again uses the same password (Workforce issue 554). It stays until
   you delete it. From the devbox (test appliance):

   ```bash
   sudo incus exec workforce-test --project appliance -- cat /opt/workforce-deploy/secrets/initial-admin-password
   ```

   On any box (as the service user): `cat ./secrets/initial-admin-password`

**Housekeeping:** move the password to your password manager, then delete the
file (`rm /opt/workforce-deploy/secrets/initial-admin-password`).

**Resumes** (`already configured (.env exists) — resuming…`) never change the
admin password; the blueprint's user entry is `state: created`, so a running
install can't overwrite it. A first install that stopped part-way, before the
playbook finished, never showed its password: the resume uses the generated one
in that file, and tells you to read it there. If you typed your own, it is
never saved, so that resume asks you for it again (or generates one if you
press Enter). Once an install has finished, a resume never uses that file
again, and the sign-in server's blueprint file
(`blueprints/workforce-app.yaml`, readable by every account on the server)
holds the password only until it has been applied. If you picked your own
password at first install, none of the above files exist — the password is
whatever you typed then. If an earlier try left a generated password and you
then typed your own, the earlier one is set aside as
`secrets/initial-admin-password.earlier-try.*`; delete it once you can sign in.

**Lost it anyway?** Use "Forgot your password?" on the sign-in page: from the
version that includes it, the link goes to the recovery email below, as long as that is outside
this server. If the recovery mailbox is lost too, recover the account on the server
(RUNBOOK.md, "admin's way back in"): under the appliance controller, its page's
"Recover the emergency administrator" (the page on `127.0.0.1:8443` only, through
`ssh -N -L 8443:127.0.0.1:8443 …`: RUNBOOK.md §6b); on a host install without it,
`./bin/reset-admin.sh`: run it bare to get a one-time verification phrase
(`care-angels-XXXXXX`), then `./bin/reset-admin.sh --confirm <phrase>`. Either sets a
fresh password (shown once, written to no file), removes every other sign-in method,
ends the account's sessions (inside Workforce too) and tokens, and holds password resets by email, which the
sign-in server itself enforces (the controller page, or
`./bin/reset-admin.sh --allow-reset-mail`, lifts that). The two-step
phrase gate exists because the script is also the support procedure for
customer appliances — identity is verified on the call before the phrase is
accepted.

### The emergency administrator and its recovery email (Workforce ADR-0026)

The `admin` login the installer makes is the installation's **emergency
administrator**: for setting Workforce up and for getting back in when something
goes wrong. It has no staff record and no mailbox, and the app shows a standing
note while it is in use. Everyone who runs Workforce day to day — including the
owner — gets **their own account** (Setup → Administrator accounts → *Set up
your own administrator account*: a staff record, their own login and mailbox,
and the administrator access).

The emergency account's email is its **recovery email**, and it must be an
address you read **outside this server** — not the staff mail domain, not this
server's own names. Mail on this server is read by signing in here, which is
exactly what a locked-out administrator cannot do. The deployment sets it; the
app only shows it (masked) and warns when it is missing or on this server.

* `ADMIN_RECOVERY_EMAIL` in `.env` (`environments/prod.env` has it empty with a
  comment: set it before go-live; the test appliance uses a fictitious
  `@example.test` address).
* The identity converge (install, and every `./bin/update.sh`) sets it on the
  `admin` account. authentik's own bootstrap superuser `akadmin` (a separate
  account that does not sign in to Workforce) gets `akadmin@<sign-in host>`, never
  the same address, because sign-in finds an account by email or username. It refuses — and changes
  nothing — when the address is malformed, on this server, or already another
  account's sign-in. Workforce signs people in by their email, so the converge
  moves the Administrator's Workforce login to the new address first (audited as
  `EMERGENCY_ADMIN_RECOVERY_EMAIL_SET`), then changes authentik.
* `./bin/doctor.sh` warns while it is empty, on a domain this server may host,
  or set in `.env` but not applied yet.

**Setting it on an existing installation** — `update.sh` never re-renders
`.env`, so add the line yourself, then converge:

```bash
cd /opt/workforce-deploy
echo 'ADMIN_RECOVERY_EMAIL=you@your-own-provider.example' >> .env   # an address NOT on this server
./bin/update.sh "$(grep -m1 '^APP_VERSION=' .env | cut -d= -f2)"   # same version: converges identity (sets it)
./bin/doctor.sh            # "admin recovery email" row: OK
```

To change it later, edit the line in `.env` and run `./bin/update.sh <version>` again (the
running version is fine).

Re-running the same version works only on a server whose version was checked against the
release key (`APP_DIGEST` in `.env`; doctor's "release signature" row is OK). A server
installed before releases were signed is refused its own version: update it to the first
signed release (`./bin/update.sh <release>`, which converges identity too), and from then
on the same-version command above works (RUNBOOK, "Release signatures").
Signing in with the username `admin` keeps working; the email is what changes.

## Versioning

* suite images: `ghcr.io/marlon-thomas/workforce-suite:<semver>` (private; PAT)
* this repo is tagged `v<major>.<minor>` for apparatus releases; `environments/*.env`
  pins which app version each environment runs

## Operator runbook — build, then deploy

Build and deploy are discrete: the build pipeline only publishes packages to
GHCR; deploys only pull a published package onto a box. Nobody needs repo
write access to deploy — the deploy scripts run from a clone of this repo.

**1. Build (publishes to GHCR, touches no machine)**
   * release: `git tag v0.2.16 && git push --tags` in the private source repo
   * manual/snapshot: Actions → *publish* → Run workflow (optional `version` input)
   * the run summary prints the exact version string

**2. Deploy to TEST** — `python3 bin/deploy_to_test.py`
   boots/checks the appliance, installs or resumes, then CONVERGES it to
   `environments/test.env:APP_VERSION` (update.sh; backup + health check +
   auto-rollback) and verifies `/api/v1/build-meta`. The test pin is bumped
   automatically by release publishes (or `gh workflow run bump-test-pin.yml`).

**3. Deploy to PROD** — `python3 bin/deploy_to_prod.py`
   same shared converge/verify code (bin/deploylib.py) against the box in
   `ansible/inventories/prod/hosts.yml`, converging to
   `environments/prod.env:APP_VERSION`, with this repo checked out on the box
   at the release tag `environments/prod.env:DEPLOY_REF` (test follows `main`;
   production never does). The other differences are environment-specific
   (no VM/tailnet; real TLS). Prod deploys always ask you to TYPE the version
   before changing anything. Bumping prod.env is a deliberate commit — that
   commit, tagged, IS the sign-off (RUNBOOK.md, "Cutting a production release").

**4. Find versions** — on either box: `./bin/versions.sh` (newest first).

## Outbound email (#6)

Notifications (expiry reminders, RTW/registration escalations, review decisions,
contract & onboarding magic links) go through a durable ledger: rows are only
`SENT` after the SMTP transport accepts them.

- **No SMTP configured (default)**: mails are not delivered; contract/onboarding
  links remain copyable in the UI, and the Settings → Notifications run says so.
- **Sign-in codes and alerts** (Workforce ADR-0039): set `SIGNIN_SMTP_*` to a relay account of
  their own, apart from `SMTP_*`, so staff mail or a busy notification relay can't stop people signing
  in. Unset, they use `SMTP_*` and `doctor.sh` says so. They go over STARTTLS (`SIGNIN_SMTP_STARTTLS=true`, the
  default; or port 465). An older installer wrote `SIGNIN_SMTP_STARTTLS=false` into every `.env`: `update.sh` and
  the installer set it to true while there is no sign-in route, but if you add the route by hand before the next
  update, check that line too (`doctor.sh` fails a route without encryption). The sign-in page's "Send a new code" button is
  `branding/authentik-templates/if/flow.html` (authentik's own page, extended), next to the code email's words. The
  sign-in server sends each person at most one code a minute and 6 in 15 minutes (RUNBOOK §6).
- **Staff email sending alerts** (Workforce issue 290): the mail server reports what staff send to the api
  (`MAIL_EVENTS_URL`, set in `compose.yaml`; private network only). A mailbox that reaches its sending limit or
  sends far more than usual is a line on Today and a `mail volume` warning in `doctor.sh`.
- **Real relay**: set `SMTP_HOST` (+ port/username/password/starttls) and `SMTP_FROM`
  in `environments/<env>.env`, then re-run the environment's deployer. Queued
  notifications are dispatched by the worker's drain automatically — enabling mail
  is a config change, not a data fix.
- **Test appliance**: `COMPOSE_PROFILES=mail` runs a local [mailpit](https://mailpit.axllent.org/)
  catcher (loopback UI at `http://127.0.0.1:8025` on the box; `SMTP_HOST=mailpit`).
  Nothing leaves the machine.
- **Server alerts** (`OPS_ALERT_EMAIL`) use the same relay settings but are sent by
  `bin/healthwatch.sh` directly, not by the app — see RUNBOOK.md, "Server alerts".

## Off-site backups are encrypted

Off-site copies hold staff and care records, so they're encrypted with [age](https://age-encryption.org) before they leave
the server. The server holds only the public key (`BACKUP_ENCRYPT_RECIPIENT` in `.env`), so someone who takes it over can't
read them, and neither can the server. With a target and no usable key, nothing goes off-site, plaintext never does, and the
health check FAILS in plain words. Copies in `backups/` here stay as they are, on the same disk as the live data.

**Lose the private key and the off-site backups are lost.** Keep it in a password manager and a printed copy somewhere safe,
both off the server, and never in this repo or the private one. Check it each year with `./bin/backup.sh --verify-key -`.
A copy also holds the server's `.env` and `secrets/`, so the private key opens every secret as well as the data, and a copy
is all a new server needs: RUNBOOK.md, "Recovering onto a new server". Local backups never hold them.
RUNBOOK.md, "Off-site backup targets", has setup on an existing installation, rotation and restore.

## Server health in the app

Setup → Server health shows the registered manager, director and data administrator what the
15-minute health watch last found, and Setup status uses the same results, so a scanner that is
set up but down no longer shows as done. The watch writes `status/health.json`; the `api` container
mounts that folder read-only and has no other view of the server: no Docker socket and no way to
write anything here. If the watch stops, the page says so.

**On the hosted platform, `WORKFORCE_HOSTED=true` hides the page and the jobs from Setup**
(Workforce issue 341), because a tenant must not see server details. It's set by the hosted profile,
`environments/hosted.env`: each organisation has its own database there (Workforce ADR-0008), so the
app can't tell by itself. **Where one database holds more than one organisation, the app hides them by
itself**, and adding a second organisation hides them at once. Setup status then says only what is
configured. `WORKFORCE_SERVER_HEALTH_VISIBLE=false` (default `true`)
hides the page on a server with one organisation too. See RUNBOOK.md §7b for the file's format and
what is masked.

## The app's name and logo

Each organisation sets its own app name and logo in the app: **Setup → Appearance** (Workforce issue
628), beside its colour scheme and phone icon. What whoever runs the server sets here is what an
organisation has until it sets its own, the name and the logo each by itself. Where one database holds
several organisations, nobody can set them in the app and everyone has these.

- `BRAND_PRODUCT_NAME` in `.env`: the app's name, at the top of every page, on PDFs and under the icon
  on staff's phones. Default `Workforce`. The sign-in page always says Workforce, whatever is set.
  A name with a space goes in single quotes, one with an apostrophe in double quotes:
  `BRAND_PRODUCT_NAME="St Mary's"`.
- The logo: a PNG or JPG at `branding/logo.png` in this bundle (or another file in `branding/`, named
  by `BRAND_LOGO_FILE`), at most 2 MB and 4096 pixels a side. **SVG and WebP are refused.** git
  ignores it: it's this server's, not the repo's, and backups don't hold it, so keep your own copy.
  The app reads it once, at start, through its hardened picture reader and only ever serves or
  prints a PNG it draws from it.
- After changing either: `docker compose up -d api worker`. A file the app refuses is named in
  `docker compose logs api`. Without a logo, the top of the page shows the organisation's initials.

Much older versions kept a name and logo set in the app as files in the `app_data` volume
(`branding.json`, `logo.*`). Those old files are moved aside to `branding/retired-in-app-branding/`
inside that volume at the first start and never used again. What an organisation sets today isn't a
file there: it is kept in the database, so backups hold it.

## The AI assistant (ADR-0021)

The assistant is off until an AI service is set up, in either place:

- **For every organisation on this server**: set `AI_PROVIDER` (`ANTHROPIC`, `OPENAI_COMPATIBLE`
  or `AZURE_OPENAI`), `AI_MODEL` and, if needed, `AI_ENDPOINT` and `AI_REGION`, and put the key in
  `secrets/ai_api_key` (never committed). `AI_LOCKED=true` stops organisations choosing their own;
  `AI_ALLOWED_PROVIDERS` limits which kinds they may choose. A new install takes them from
  `environments/<env>.env`, and the installer writes them into `.env`. On a server that is already
  installed, change the lines in `.env` and run `docker compose up -d api`: `update.sh` never
  rewrites `.env`, and the installer, run again, keeps what `.env` says. (`AI_TRUSTED_ENDPOINTS`,
  below, works the same way.)
- **By an organisation itself**: its registered manager or a director enters a provider, model and
  key in Setup → AI assistant. Keys are encrypted with `secrets/ai_credential_key`, which the
  installer and every update create if absent. Backups on the server itself hold the database but
  not the secrets. The encrypted off-site copies hold both, so `bin/recover.sh` brings this key back.
  Restoring without it, from a local backup or an older copy, means organisations must enter their
  AI keys again (the app says so).
- **An AI machine on the customer's network** (a DGX Spark, a Ryzen AI box running an
  OpenAI-compatible server): either set it server-wide with `AI_ENDPOINT=http://dgx-spark.lan:8000/v1`,
  or list it in `AI_TRUSTED_ENDPOINTS` (host names or CIDR ranges, comma-separated) so organisations
  may choose it. Never set `AI_TRUSTED_ENDPOINTS` on the hosted platform.

## Reports from inside the app (feedback)

Staff can report a problem or suggest an improvement from the account menu. Reports always stay
with the organisation; a redacted copy (names, NHS/NI numbers, phone numbers and other personal
details removed — screenshots never) is filed as a GitHub issue for Care Angels Software when:

- `FEEDBACK_GITHUB_REPO`, `FEEDBACK_GITHUB_APP_ID` and `FEEDBACK_GITHUB_INSTALLATION_ID` are set in
  `.env`, or in `environments/<env>.env` before a new install (the installer, run again, keeps what
  `.env` says),
- the GitHub App's private key (`.pem`) is in `secrets/feedback_github_key` (never
  committed; the installer and every update create it empty), and
- the organisation leaves "Send reports to Care Angels Software" on (Setup → Feedback).

The App needs only **Issues: read and write** on the one repository. `FEEDBACK_ENGINEER_LOGIN` is the
GitHub account whose `**For the reporter:**` comments are relayed to the reporter.

## Staff email (Stalwart + Roundcube)

Staff mailboxes on this server, with webmail, following the staff records (mail-calendar-spec §11
in the source repo). Off until switched on:

```bash
./bin/staff-mail.sh on --webmail-host mail.<your domain> --relay <relay host>:587 --relay-user <user> \
    --relay-spf-include <the relay's SPF include>
# the relay password goes in secrets/mail_relay_password (never .env), then run the command again
```

- `--webmail-host` must be its own name (never a path of the app: email is untrusted HTML). By
  default the same name is the mail host the MX record points at — give it an A record for this
  server, and open **port 25** inbound. Nothing else is published; the mail server's management
  port stays on the private network.
- **The organisation's domains are not set here.** In Workforce: Setup → Email — the staff domain
  (normally a subdomain, e.g. `staff.<your domain>`, so existing email such as Microsoft 365 is
  untouched), the organisation's other domains, who has a mailbox and who may email outside. It then
  shows the DNS records to add (MX, SPF, DKIM, DMARC).
- Secrets (generated, never displayed): `mail_admin_password` (Workforce administers the mail
  server with it), `mail_db_password` (its own `stalwart` database on the suite's PostgreSQL —
  in the nightly backup and `restore.sh`), `mail_lookup_key` (the sign-in server asks Workforce which
  mailbox a login has, and webmail which shared mailboxes it may use), `webmail_oidc_secret`,
  `webmail_des_key`; `mail_relay_password` starts empty. (Generated whether or not staff email is on,
  with `health_db_password`: the health watch's read-only database role, Workforce issue 447.)
- Webmail signs in through the suite's sign-in server only; people without a working mailbox are
  refused there. `./bin/staff-mail.sh off` stops the mail server and webmail and keeps their data.
- **Shared mailboxes** (hr@, admin@ …) are set up in Workforce (Setup → Email). In webmail they
  appear as folders under *Shared Folders*, beside the person's own (Roundcube's bundled
  `subscriptions_option`, with subscriptions off for everyone), and their addresses are offered in
  the From menu by our small plugin `webmail/plugins/workforce_identities` (it asks Workforce over
  the private network after each sign-in; if Workforce is away, sign-in carries on unchanged).
- Test appliance: `--private-ca` (the private CA, ADR-0014) and a host under the app's name, e.g.
  `--webmail-host webmail.<app host> --relay mailpit:1025` so nothing leaves; `bin/gen-test-ca.sh`
  covers `*.<app host>`.

## If a deploy says "the guest has no outbound internet"

STEP 2 probes HTTPS from inside the container. The guest's way out is Incus's own
NAT on its bridge, so the deployer reads that setting (`ipv4.nat`, which must be
`true`) and says which command turns it on if it's off; it never changes it, or
anything else on the devbox's network. With the NAT on, look at the devbox's
firewall next (ufw can drop the guest's forwarded traffic), then at what it prints
of the guest's address, routes and resolver: guest DNS must be 1.1.1.1/8.8.8.8
(RUNBOOK.md, "Test appliance (Incus)", steps 2 to 4).
