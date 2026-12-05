# RustMailStack

One installable package for a complete mail stack: [Stalwart](https://stalw.art) (SMTP/IMAP/JMAP
server) plus [IRIS](https://github.com/fvaha/irisproject) (webmail UI, white-label fork).
No Docker, no compiler on the target host, about 90 MB RSS in total.

```
Caddy (HTTPS) ──┬─→ 127.0.0.1:8080  Stalwart  (admin UI + JMAP + mail ports)
                └─→ 127.0.0.1:8000  IRIS      (webmail API; static dist served by Caddy)
```

## What the package contains

| Path | Content |
|---|---|
| `/usr/local/bin/stalwart` | official static musl build of the pinned tag (Debian, Ubuntu, Arch, Fedora) |
| `/opt/iris/iris-api` + `/srv/iris/dist` | webmail API and web bundle from the `fvaha/irisproject` fork |
| `/lib/systemd/system/{stalwart,iris}.service` | units with `MemoryMax` and hardening |
| `/etc/caddy/mailstack.caddy` | two vhosts: mail host to Stalwart, webmail host to IRIS and static files |
| `/usr/local/sbin/mailstack-cert-sync` | daily: copies Caddy's renewed cert into Stalwart, restarts only on change |
| `/usr/local/sbin/mailstack-health` | checks JMAP session, IRIS `/health`, TLS on 993/465 |
| `/usr/local/sbin/mailstack-provision` + `mailstack-setup` | unattended Stalwart setup: domain, admin account, TLS certificate object, DNS zone file |
| `/usr/local/sbin/mailstack-upgrade` + `mailstack-repair` | one-shot upgrade steps: promote the admin account, add the new role permissions, seed the IRIS admin credential |
| `/usr/local/bin/mailxrayd` + `mailxrayd.service` | attachment inspection on loopback `127.0.0.1:8377` (mailxray: PDF, Office, archives, executables) |
| `/usr/local/sbin/mailstack-mailxray` | registers the Stalwart MTA hook that inspects attachments at DATA |
| `/lib/systemd/system/mailstack-cleanup.{service,timer}` | runs `iris-api cleanup-once` every 15 minutes |
| `/etc/mailstack/mailstack.env` | `MAIL_HOST`, `WEBMAIL_HOST`, `MAIL_DOMAIN`, optional `CF_API_TOKEN` |
| `/etc/iris/branding.json` | white-label name, logo, colours, contact, footer links (served at `/branding.json`) |

## Install

```bash
# Debian / Ubuntu
sudo apt install ./rustmailstack_1.5.0_amd64.deb

# any other systemd distro
tar -xzf rustmailstack-1.5.0-amd64.tar.gz -C /tmp/rms && sudo /tmp/rms/install.sh
```

The installer asks for one mail domain. Give it and Stalwart is provisioned on the spot: domain,
admin account, DKIM keys, TLS certificate object, and `/etc/mailstack/dns-zone.txt` with the records
you have to publish. Leave the answer empty (or install non-interactively) and you get the setup
wizard at `http://127.0.0.1:8080/admin` instead. Non-interactive installs can preseed the answer:

```bash
sudo MAILSTACK_DOMAIN=example.com apt install ./rustmailstack_1.5.0_amd64.deb
sudo MAILSTACK_DOMAIN=example.com ./install.sh        # tarball
```

After that, add `/etc/caddy/mailstack.caddy` to your Caddyfile and run `mailstack-health`. The admin
password is printed once and stored in `/etc/mailstack/admin.credentials` (mode 600).

Two steps stay manual because the provider owns them: the reverse DNS (PTR) record, and, at some
providers, the default outbound SMTP block. netcup for example ships a "Mail block" firewall policy
that blocks outgoing 25, 465 and 587; remove that rule in the Server Control Panel under
Firewall, Firewall-Policy bearbeiten.

## Upgrading

Install the newer `.deb` (or unpack the tarball and run `install.sh`) over the running stack. Nothing
is reprovisioned, `/etc/iris/branding.json`, `/etc/iris/iris.env` and the Stalwart data store are
kept, and `iris-api` runs its SQL migrations on start. Two things are not automatic in the upstream
releases and are handled by `mailstack-upgrade`, which the packaging calls on every configure:

- **The admin account and the default roles.** Releases up to 1.4.x created the admin account as a
  plain `User`, so Stalwart refused every management call IRIS makes (aliases and catch-all answered
  503 `aliases_unavailable`, `/heartbeat` stayed degraded) and the roles lacked the permissions 1.1.0
  and 1.2.0 added (passkeys, mail rules, junk lists, calendar settings, Exchange). `mailstack-repair`
  stops Stalwart once, runs a throwaway instance on the same data store with a one-time recovery
  admin and `STALWART_UPDATE_ROLE_PERMISSIONS=true`, promotes the account to `Admin` (System
  Administrator plus User), and starts the service again. It is a no-op when the credential already
  works, so reinstalling does nothing. Fresh installs get the `Admin` role from the start.
- **IRIS aliases and catch-all.** IRIS 0.5 manages them through that management API. The upgrade seeds
  `STALWART_MANAGEMENT_URL`, `STALWART_ADMIN_USER` and `STALWART_ADMIN_PASSWORD` into
  `/etc/iris/iris.env` from `/etc/mailstack/admin.credentials`. If you change the admin password in
  Stalwart, change it in `iris.env` too.

Worth knowing when jumping from 1.0.x to 1.2.x:

- 1.2.0 renamed the archiving setting `archiveDeletedItemsFor` to `archiveDeletedEmailsFor`. Stored
  values survive, but a hand-written `config.json` that uses the old name must be edited.
- The Stalwart WebUI is downloaded by the binary from the rolling `webui` `v2` release, so the 1.2.x
  WebUI (2.1.x) arrives with the binary; there is nothing to pin here.
- Exchange/EWS/MAPI/ActiveSync exist but are disabled by default. Windows Outlook and native
  ActiveSync clients need them enabled in the admin UI first.

## Adopting an existing Stalwart install

A server that already runs Stalwart and IRIS by hand (config in `/etc/stalwart/config.json`, data in
`/var/lib/stalwart`, a webmail tree in `/srv/iris/dist`) can be moved onto this package without
touching its data:

1. Write `/etc/mailstack/mailstack.env` (`MAIL_HOST`, `WEBMAIL_HOST`, `MAIL_DOMAIN`,
   `MAIL_ADMIN_EMAIL`) and `touch /var/lib/stalwart/.mailstack-provisioned`. With that marker, and
   with `/etc/stalwart/config.json` present, the postinst never provisions: no new domain, no new
   admin, no new DKIM keys.
2. Install the `.deb` (or the tarball). The units land in `/lib/systemd/system`.
3. Remove the hand-written units in `/etc/systemd/system` (`stalwart.service`, `iris.service`): those
   shadow the packaged ones, and the packaged Stalwart unit is the one that carries
   `AmbientCapabilities=CAP_NET_BIND_SERVICE` for the ports below 1024.
4. Add `STALWART_MANAGEMENT_URL`, `STALWART_ADMIN_USER` and `STALWART_ADMIN_PASSWORD` to
   `/etc/iris/iris.env`. A dedicated account with the `Admin` role is better than reusing a person's
   mailbox credential.
5. Keep the existing Caddy vhosts; the package only drops `/etc/caddy/mailstack.caddy` when that file
   is absent, and never edits the Caddyfile.

The package keeps `/etc/iris/iris.env`, `/etc/iris/branding.json` and `/etc/caddy/mailstack.caddy`
across upgrades, and `iris-api` migrates its own database on start.

## Attachment inspection (mailxray)

Every attachment is inspected before it reaches a mailbox, and the verdict is shown next to the file
in the webmail.

- `mailxrayd` runs on `127.0.0.1:8377`, no auth, no CORS, hardened unit (`ProtectSystem=strict`,
  `MemoryMax=256M`). Tier 1 (RAR/7z and other containers) runs 7-Zip inside `bwrap`, so `bubblewrap`
  and `7zip` are dependencies.
- Stalwart gets one `MtaHook` at `http://127.0.0.1:8377/mta-hook`, stage `data`, created by
  `mailstack-mailxray` on install and on upgrade. Stalwart reads the hook list at startup, so the
  restart that follows an install or upgrade is what activates it.
- Policy: an attachment the engine classifies `blocked` (an executable, a PDF that runs JavaScript)
  is refused at SMTP time with `550 5.7.1`; `suspicious` or `partial` is delivered with
  `X-Quarantine: true` and `X-Mailxray-Verdict`; `clean` is delivered with the verdict header only.
  Reports are cached by content hash and fetched later by the webmail.
- `tempFailOnError` is `false`: a dead inspector is skipped and mail keeps flowing, which is the safe
  choice for availability. Flip it to `true` in Settings > MTA > Filters > MTA Hooks if you would
  rather have 451s (nothing uninspected) during an inspector outage.
- The webmail reads `MAILXRAY_URL` from `/etc/iris/iris.env`. Empty means the feature is off: the
  inspect endpoint answers 503 `mailxray_unavailable` and no badge is drawn.

## Branding (white-label)

The webmail ships without any customer identity. The package creates `/etc/iris/branding.json` on
first install from `branding.json.example`. Edit it and reload the page; there is no rebuild and no
restart:

```json
{
  "name": "Acme Mail",
  "tagline": "Mail that stays yours.",
  "product": "webmail",
  "url": "https://mail.acme.com",
  "contactEmail": "postmaster@acme.com",
  "contactAddress": "Acme d.o.o., Ulica 1, 11000 Beograd",
  "themeColor": "#0F62FE",
  "logoUrl": "/branding/logo.svg",
  "faviconUrl": "/branding/favicon.svg",
  "ogImageUrl": "/branding/og-image.png",
  "hideTempInbox": false,
  "links": [
    { "label": "Privacy", "href": "/privacy/" },
    { "label": "Terms", "href": "/terms/" }
  ]
}
```

Every field is optional, and missing values fall back to the shipped defaults. The three image
fields take any URL the browser can load. Put the files in `/etc/iris/branding/` (served at
`/branding/*`, and kept outside `/srv/iris/dist` so upgrades do not touch them) and reference them
as `/branding/logo.svg`. The full schema is in `docs/branding.md` in the
[irisproject fork](https://github.com/fvaha/irisproject).

`deploy/example/` has a template you can copy and edit. Identities for real deployments live in
private repos, not in this one.

## Repo layout (payload-first)

```
versions.env              pinned STALWART_TAG / IRIS_REF; bump and tag to ship an update
payload/                  units, Caddy snippet, scripts, env example (arch independent)
build/build-payload.sh    fetches the pinned binaries, assembles build/root/
debian/                   control, postinst, prerm  ->  .deb
install.sh                same tree, no dpkg  ->  portable tarball
deploy/example/           branding.json template for a deployment's own identity
tests/container-test.sh   installs the .deb in a Debian 12 container and checks it comes up
tests/upgrade-test.sh     installs the previous release, upgrades it, checks roles, iris.env, restarts
.github/workflows/        tag v* -> amd64 + arm64: .deb and .tar.gz on the release
```

`build/build-payload.sh` produces one filesystem tree. `dpkg-deb` and `tar` are two wrappers around
it, so adding an `.rpm` later is one `fpm -s dir -t rpm` line on the same tree.

## Releases

`versions.env` pins both halves of the stack: `STALWART_TAG` and `IRIS_REF`, the latter a tag of the
webmail fork. Bumping either one is the whole update procedure, because CI checks out exactly that
ref, so what is tested is what ships.

Push a tag: `git tag v1.5.0 && git push --tags`. CI builds IRIS from the pinned fork tag, downloads
the pinned Stalwart release, and attaches:

- `rustmailstack_1.5.0_amd64.deb`, `rustmailstack_1.5.0_arm64.deb`
- `rustmailstack-1.5.0-amd64.tar.gz`, `rustmailstack-1.5.0-arm64.tar.gz`

What 1.5.0 pins:

| Component | Pin | Contents |
|---|---|---|
| Stalwart | `v1.2.3` | passkeys, Exchange/EWS/MAPI/ActiveSync, server-side mail rules, MDN, archive+restore, calendar availability |
| IRIS | `v0.6.0` | mail aliases + per-domain catch-all, `/heartbeat`, attachment verdicts from mailxray |
| mailxray | `v0.3.0` | `POST /mta-hook` (SMTP-time verdicts), static musl build |

## Status

- [x] packaging skeleton, units, Caddy snippet, cert sync, health check
- [x] CI matrix (amd64 + arm64), `.deb` and tarball
- [x] white-label branding via `/etc/iris/branding.json` (webmail 0.5.0)
- [x] unattended Stalwart configuration: one domain question, DNS zone file, admin credentials
- [x] retention cleanup timer, container install test in CI
- [x] upgrade path across Stalwart 1.0 -> 1.2 (default-role permissions, WebUI, archiving rename)
- [x] aliases and per-domain catch-all in the webmail, wired to the Stalwart admin credential
- [ ] automatic DNS records for the first domain (needs `CF_API_TOKEN`)
- [ ] `.rpm` (payload-first, about 30 minutes when needed)

## Licence

Packaging is MIT. Bundled components keep their own licences: Stalwart (AGPL-3.0), IRIS
(MIT/Apache-2.0). Upstream sources are linked above and nothing is re-licensed here.
