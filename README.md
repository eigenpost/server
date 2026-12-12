# Eigenpost server

One script that turns a fresh Linux server into a mail server with Eigenpost's webmail on it: the
[mox](https://github.com/mjl-/mox) mail server, the webmail, its database, and HTTPS.

## Install

On a server with a public address, Docker (or rootful Podman) and a domain you control, as root, from
the [latest release](https://github.com/eigenpost/server/releases/latest):

```sh
curl -fLO https://github.com/eigenpost/server/releases/latest/download/eigenpost-server.tar.gz
tar -xzf eigenpost-server.tar.gz
cd eigenpost-server
sh install.sh
```

Always a release, never `main`: a release has passed the install test with the images it pins, which its
notes name. `main` is where changes land on their way to the next one.

It asks two things, the mail domain and the mail server's host name (`mail.<domain>` by default), or
takes them as flags (`--domain`, `--mail-host`, `--yes`; see `sh install.sh --help`). Everything goes
into `/opt/eigenpost` (`--dir` to change it).

Ports to open in a firewall in front of the server: 25 (mail in), 465 (submission), 993 (IMAPS), 80 and
443 (the web and certificates), and 4190 (ManageSieve, for mail apps' filter editors) when mox offers it.

At the end it prints the DNS records to set and a setup link, `https://<mail host>/setup?code=…`. Once
the records are set, open it: the browser does the rest, the first administrator's mailbox, who may sign
in, the admin app's addresses (any names, on any domain; mox gets their certificates) and the brand. The
code works for that one setup and stops when setup finishes; a restart of the webmail replaces it, and
running the install again prints the current one. From then on the webmail answers at
`https://<mail host>` and the admin app, for administrators only, at its addresses; more are added there,
under Settings.

For an unattended install, `--admin alice@example.com` names the first administrator outright: the
install makes the mailbox, prints its one-time password, gives the admin app `admin.<domain>` (or the
`--admin-host` names, once per host), and there is no browser setup.

## Moving a webmail in

A server that already runs Eigenpost's webmail on its own (the webmail's `compose.prod.yaml` folder, with
`.env.prod`, `keys/` and `config/`) moves into a new install with everything it holds: people, sessions,
settings, contacts, stored mailbox passwords, keys and brands. A webmail from before the rename, when it
was Imapio, moves the same way: its `IMAPIO_` settings and `config/imapio.yaml` are read where the new
names are missing. Stop the webmail, keeping its database running, then install into a folder of its
own:

```sh
cd /opt/webmail && docker compose -f compose.prod.yaml --env-file .env.prod stop backend caddy
sh install.sh --domain example.com --webmail-from /opt/webmail
```

With its database stopped too, `--webmail-dump webmail.dump` loads a dump of it instead
(`pg_dump --format=custom`, as the webmail's backup guide makes it). The install only reads the old
folder and database. It refuses an install folder that already holds one, an old webmail still running,
and `--admin`.

- **The database** is dumped from the old Postgres, loaded into the install's in one transaction and
  brought to the install's version by the webmail's own migrate. A failed load keeps nothing, so the
  install can simply be run again.
- **The keys**: `keys/keyset.json` is copied, and `EIGENPOST_MASTER_KEY` comes into the install's `.env`,
  so stored passwords open and signed-in browsers stay signed in.
- **The administrator**: the old `EIGENPOST_BOOTSTRAP_ADMIN_EMAIL` is made administrator outright. Setup
  isn't offered, since the webmail has people; the admin app gets the old file's `admin.hosts`, the
  hosts set in its admin app, or `admin.<domain>`.
- **The operator file** is merged into the install's. `signin` (with the install's domain added to a
  list that has one), `addAccount`, `assistants`, `providers`, `default`, `limits`, `push` and the
  `servers` entries come along, and every other file in `config/` (brand images, secret files) with
  them. A `servers` entry naming the install's domain would send its people to the old mail server, so
  that domain gets a first entry of its own on the install's mail server, carrying the old entry's
  brand; an entry naming only that domain is left out. `webmail`, `trustProxy` and `bundled` are the
  install's own; `systemMail` is left out, since its password is not carried (set it in the admin app).
  The install prints each block it carried or left out, and why. The result is checked with the
  webmail's own `config show`; a file it refuses falls back to the install's own, and the install says
  so.

Settings made in the old admin app live in its database and come along with it, and win over the file
as before. Its old web address needs a `--redirect` to the mail host once its proxy is stopped.

## Other web sites on the server

mox takes ports 80 and 443, so any web site already on the server is served through mox from then on,
as a forward to its own web server or as a redirect. Name each one at install time:

```sh
sh install.sh --forward webmail.example.net=http://127.0.0.1:8888 \
              --redirect www.example.com=https://example.org/ \
              --redirect old.example.com=https://example.org/moved
```

- `--forward host=URL` sends the host's requests to that web server, usually one on this machine's
  loopback. It gets the original `Host` header, the client's address in `X-Forwarded-For`, and
  `X-Forwarded-Host` and `X-Forwarded-Proto: https`; websockets pass through. Ports the mail server and
  the webmail use on loopback (143, 587, 1080, 4190, 5432, 8090) are refused.
- `--redirect host=URL` redirects (308). A bare `https://host/` keeps the path and query
  (`/a?b` goes to `https://host/a?b`); a URL with a path sends every request to that page.

Each site gets its certificate through mox and its record among the printed ones. The mail host, the
admin app's hosts and the `mta-sts.` and `autoconfig.` hosts mox answers itself can't be sites; the
install stops before writing anything when one is named, or when a URL isn't plain `http://` or
`https://` with a host, an optional port and a path.

The sites are kept in `sites.conf` in the install folder, one `forward|redirect host URL` per line. A
re-run keeps them and adds the ones it is given; a host given again takes its new URL. To remove a site,
delete its line there and its handler named `site-<host>` in `mox/config/domains.conf`.

### Moving an existing server

When the server already runs a reverse proxy (Caddy, nginx, Traefik) on 80 and 443, list what it
serves before installing, then stop it so mox can take the ports:

1. For each site the proxy forwards to a local service (a webmail container published on
   `127.0.0.1:8888`, say), add `--forward host=http://127.0.0.1:<port>`. A service published on a
   public address only should be republished on `127.0.0.1`. A service that serves several hosts
   gets one `--forward` per host, all to the same URL.
2. For each host that only redirects, add `--redirect host=URL`.
3. Sites that are plain files need a small web server on loopback first (any static file server on
   `127.0.0.1:<port>`), then a `--forward` to it.
4. Stop the old proxy, run the install with the flags, and check each host over HTTPS.

The forward targets keep seeing the client's address in `X-Forwarded-For`, from `127.0.0.1`; a service
that trusted the old proxy's address for it should trust `127.0.0.1` now.

## Limits

Stated plainly:

- Many hosting providers block outgoing port 25, or have addresses with a poor reputation. The install
  checks port 25 and says what it found; mail to other servers waits until the port is open.
- The reverse DNS name of the server's address must be the mail host. Your server provider sets it; the
  install checks it.
- mox is not yet 1.0.
- mox sees every webmail login as coming from the server itself, so its failed-login slowdown applies to
  everyone together.

## Upgrade

Run `install.sh` again from a newer release, unpacked in a fresh folder (with `--dir` if the install is not in
`/opt/eigenpost`):

```sh
rm -rf eigenpost-server eigenpost-server.tar.gz
curl -fLO https://github.com/eigenpost/server/releases/latest/download/eigenpost-server.tar.gz
tar -xzf eigenpost-server.tar.gz
cd eigenpost-server
sh install.sh
```

It asks nothing, pulls the versions that release pins (in `images/Dockerfile`, which has to sit beside it,
as `compose.yaml` does; the release's notes name them) and restarts; every file it generated before stays as it is (`sites.conf` changes only when sites are given), except that a mox that now offers ManageSieve
or the identity service gets it turned on in `mox.conf` and the webmail's `bundled` block. It prints the records again, the admin app's
addresses among them, and, once setup is finished, no code. On an unattended install, `--admin-host`
on a re-run adds a host to those already there.

**Going back.** Before it changes anything, a re-run saves a snapshot in `backups/<UTC time>/` in the
install folder: `.env`, `compose.yaml`, `sites.conf`, `config/`, `keys/` and mox's `config/`, the image
each service ran, a dump of the webmail's database and a backup of mox's data made by `mox backup` while
mox runs, then checked with `mox verifydata` (messages are hard links, so it costs little space). It
stops first when the disk can't hold it, and keeps the last three. If the upgrade then fails, or mox
and the webmail don't answer within two minutes, it puts the snapshot back by itself: the files and
images always, the database (and `keys/`) when the webmail's schema changed, mox's data when another mox
ran on it; it says so, and why.

An upgrade that looked fine but wasn't goes back with `sh install.sh --rollback` (`--yes` to skip the
question): it stops everything, puts back the last snapshot entirely and starts the versions it ran. Mail
that came in and changes made since the snapshot are **not** in the server it puts back. Nothing is
deleted: what it replaced is in `backups/replaced-<UTC time>/`, and the database as
`<name>_before_rollback_<time>`, until you remove them. IMAP clients fetch their mailboxes anew.

### To 0.12

0.12 of the webmail and the mox it comes with change their databases for good, so keep a copy of the whole
folder first, with everything stopped:

```sh
docker compose -f /opt/eigenpost/compose.yaml down
cp -a /opt/eigenpost /opt/eigenpost.before-0.12
sh install.sh
```

Going back is that copy in the folder's place and the release you came from; mail that came in since is
only in the newer folder.

- **People stay signed in.** The webmail becomes a client of mox's identity service and trades each stored
  password for tokens at its next use, then deletes it. The install turns that on after checking that
  mox takes tokens on loopback, as the pinned one does (see [below](#the-webmail-signs-in-with-tokens));
  with a mox that doesn't, it says so and everyone signs in
  with passwords as before. It keeps the database as it was in `webmail.before-identity.dump`, and the files it edits beside them as
  `*.before-identity`.
- **Mail apps keep their passwords,** except one set to CRAM-MD5, which is gone: set it to the normal
  password over TLS.
- **With tokens on, a domain added from now on requires a second factor,** and its people's mail apps an app password. The
  domain's **Access** page in the admin app makes it optional. Domains already there change nothing. One added
  while tokens are off is marked the same way, and asks for it from the day they are turned on.
- **An install whose `mox.conf` has `LegacyAuth` or `AuthPlainOnly`** is refused until they are taken out, since
  this mox doesn't start with them.
- **Afterwards,** open a domain in the admin app, then **System addresses**, and choose **Set up on all
  domains**.

### From before the rename

An install made before the rename to Eigenpost (in `/opt/imapio`, its `.env` with `IMAPIO_` names) is
upgraded the same way; a re-run without `--dir` finds it there. The re-run renames its settings to
`EIGENPOST_` (keeping the old file as `.env.before-eigenpost`) and `config/imapio.yaml` to
`config/eigenpost.yaml`, since the webmail from 0.7.0 on reads only the new names. Its folder, its
database, the database's user and the compose project keep the name `imapio`.

## Test

`make test` runs the install end to end on a simulated internet in containers: a DNS server, Let's
Encrypt's test CA (Pebble), two fresh servers each running `install.sh` (`example.com` under test and
`example.org` as someone else's mailbox, installed unattended with `--admin`), and a mail client. The
test sets the printed records and checks that each host gets a certificate and the right app (by the
page's title). It then sets the server under test up through its printed link as a browser would:
setup refuses without the code, takes it, connects the bundled server, creates the first administrator,
sets who may sign in and two admin hosts, `admin.example.com` and `manage.example.net` on a domain of
its own, which get their certificates through mox and serve the admin app, and finishes; the code then
answers 404. It signs in as the administrator on an admin host and adds a mailbox through the admin
API there, checks that the new mailbox's person is refused on the admin hosts, sends mail both ways and
checks DKIM, SPF and DMARC, re-runs the install and checks nothing was lost and no code is printed,
saves filters and an auto-reply through the webmail's API and checks that a filtered message from
outside lands in its folder, never in the inbox and with no new-mail event for it (the webmail's live
events, which drive its notifications), that a forward reaches the outside mailbox with its DKIM
signature valid, and that the auto-reply reaches it once for two messages, re-runs the install and
checks nothing was lost and no code is printed, moves the unattended one from upstream mox to the
previous release's webmail and mox, which turns ManageSieve on, signs its administrator in to that webmail,
turns that into an install from before the rename (in `/opt/imapio`, with the old names and its database
named `imapio`), re-runs it without `--dir` to add an admin host and take it to the versions under test,
checks that it now has the new names, kept its folder, database and compose project, and that its person
is still signed in, with tokens now (`TOKENS= make test` for a mox that takes none on loopback: with the
stored password still), then tears it all down. Along the
way it checks the other web sites: the server under test runs a small web server on its loopback (port
8888) standing in for a webmail that was there before, installed with `--forward
webmail.example.net=http://127.0.0.1:8888` and `--redirect www.example.com=https://example.org/`; the
client gets each over HTTPS with a valid certificate, the forwarded site sees the right `Host` and the
client's address in `X-Forwarded-For`, and the redirect keeps the path. Sites on the mail host, an
admin host or mox's admin port, and a non-HTTP URL, are refused before anything is written; the
upgrade keeps `sites.conf`; the unattended server's re-run changes one redirect to a page and adds
another. A third server is a production server before its move. It runs the webmail on its own, a
release from before the rename with the old names (`OLD_WEBMAIL_IMAGE`, by default
`ghcr.io/eigenpost/webmail:0.5.0`), with Postgres, keys and an operator file with a brand, signed in to the other two servers' mailboxes through a small relay
that hands their TLS ports to it in plain; Stalwart 0.16 (`test/stalwart.sh`) with `example.net` and
`team.example.net`, three mailboxes with mail in several folders, flags and dates, an address book, an
alias and an account allowed to sign in as any mailbox; and Caddy on 80 and 443 in front of another
webmail on loopback. A mailbox of Stalwart's is signed in to the webmail, which stores its password, and
has a filter. The move follows the production runbook: Stalwart restarted with only IMAP and its web
interface on loopback, Caddy stopped, the install with `--webmail-from`, `--forward` and `--redirect`
(it refuses while the old webmail runs, and with `--admin`), `team.example.net` added and both domains
imported through the admin API from Stalwart's loopback IMAP (`<mailbox>%<mover>`, contacts on),
passwords set for the mailboxes listed for reset, the carried servers entry of the second domain taken
out of `eigenpost.yaml`, the alias and the filter made again, the records published and Stalwart stopped.
Then each mailbox's folders, messages, flags and dates match Stalwart's, the stored password signs in
unchanged and the cards are in the address book, mail goes in and out for both domains and the alias,
the filter files mail at mox, the forwarded site and the redirect work, the old webmail's person signs
in with the same password and is still administrator, a mailbox added before the move opens with its
stored password, the brand and its logo show, setup is not offered, and the old webmail's files and
database are unchanged. The rollback (install stopped, Stalwart's listeners back, Caddy and the old
webmail started, the old records back) is timed until mail is delivered at Stalwart again. It needs the
webmail image built from the webmail's current branch, `make webmail-image WEBMAIL_SRC=../webmail`, and
Eigenpost's mox, `make mox-image MOX_SRC=../mox` (`eigenpost-mox:sieve`).

`make test-pinned` runs the same test with the images `images/Dockerfile` pins, pulled as published, and
lets `install.sh` pick them from that file itself. CI runs it on every pull request, every push to main
and once a week, and main's protection requires it. The pins sit in a Dockerfile, which nothing builds,
so that Dependabot opens a pull request when a newer image is published and the test runs it first.

The simulated internet is the network `SIM_NET` names by its first three octets, `203.0.113` (a
documentation range) unless set, in the compose project `SIM_PROJECT` (`eigenpost-sim`), with its files
in `test/work/<project>`. A host whose Docker already has a network on that range needs another
(`SIM_NET=198.51.100 make test`); two runs go side by side with a different `SIM_NET` and `SIM_PROJECT`
each.

`make lint` runs shellcheck.

### Releases

A version tag on a commit of main, `vMAJOR.MINOR.PATCH`, publishes a release (`.github/workflows/release.yml`):
shellcheck once more, then the release with `eigenpost-server.tar.gz` (the same files as the source
archive, under a name that stays the same, so the latest has a stable address) and notes naming the
pinned images. The version is the installer's own, not any image's, since one release pins several:
MAJOR when an upgrade needs the operator to do something by hand first (as for 0.12 above), MINOR for new
pins or features, PATCH for fixes. A bad release is marked broken in its notes and followed by a fixed
one; releases and published images are never changed or removed.

## Decisions

### mox serves the web itself; no Caddy

mox owns ports 80 and 443, gets its certificates over ACME itself, and its web server forwards every
request for the mail host and the admin hosts to the webmail's backend on `127.0.0.1:8090` (one
`WebHandlers` entry per host in `domains.conf`). The backend serves the admin app on the admin hosts and
the webmail on the mail host, by the request's host. mox gets each handler's host its certificate at the
first request, so an admin host on any domain needs only its DNS record.
mox already needs 443 for its own ACME validation, MTA-STS and autoconfig, so a second server in front
would have to hand those back to it. mox's forwarder keeps the `Host` header, sets `X-Forwarded-For`,
flushes after every write (the webmail's live event stream) and forwards websockets. ACME, MTA-STS and
autoconfig paths are answered by mox before the forward and don't clash with the webmail's. mox's own
webmail and account pages are kept off the public listener, so the sites are Eigenpost's alone. That
drops Caddy from the bundle.

### Other web sites as mox handlers

A server that gets Eigenpost often already serves web sites on 80 and 443. Rather than a second proxy in
front of mox, each becomes a handler named `site-<host>` in mox's web server: a `WebForward` or a
`WebRedirect`. Redirects are handlers rather than mox's `WebDomainRedirects`, because mox hands its web
server's settings out without those, so the webmail's save of the admin hosts would drop them. mox gets
each host its certificate like the admin hosts'.
`sites.conf` is the install's list, so a re-run knows them after mox or the admin app rewrote
`domains.conf`; the install compares each site's entry with what `domains.conf` holds and rewrites only
the ones that differ, keeping the file's owner so mox can still read it.

### Everything on the host's network

mox needs the machine's real addresses: the address a message arrives from decides SPF and spam checks,
and outgoing mail must leave from the address in the SPF record. On the host's network the webmail and
Postgres can then listen on loopback alone, so nothing but mox faces the internet, no host firewall
stands between them (a bridge network would need rules on hosts with a default-deny firewall), and no
subnet needs choosing. Postgres takes `127.0.0.1:5432` and the webmail `127.0.0.1:8090`; a fresh server
has neither in use.

### mox's private side is loopback only

mox has two listeners. `public`, on the server's addresses: SMTP 25, submission 465, IMAPS 993,
ManageSieve 4190 with STARTTLS, and the web on 80 and 443. `internal`, on `127.0.0.1` only: plain IMAP
143, submission 587 and ManageSieve 4190 for the webmail, and the admin and account interfaces and the
identity service on 1080. The admin interface is never on a public address. mox
answers its admin interface only to its own host name, `localhost` or an address, so the webmail's
container maps the mail host's name to `127.0.0.1` (`extra_hosts`) and reaches mox as
`http://<mail host>:1080/admin/`. Plain IMAP and submission never leave the machine, and they work
before the first certificate arrives.

### The webmail signs in with tokens

With a mox that has the identity service, the webmail is its client `eigenpost-webmail`: `mox.conf` has the
secret's hash and `.env` the secret, `EIGENPOST_IDENTITY_CLIENT_SECRET`. The webmail trades a person's
password for tokens once and keeps no password. Passkeys need the client's `Origins` in `mox.conf` too,
which the install doesn't set.

The webmail reaches mox in plain on loopback. The pinned mox takes tokens there, from the machine itself
only: the listener must allow passwords without TLS and both ends of the connection be loopback.
Connections from other machines need TLS. Another mox may take tokens over TLS only, 0.0.15-eigenpost.2
among them, and a traded password can't be traded back: everyone would be locked out of the webmail. So the
install turns the service on at mox, asks mox on each of the webmail's ports whether it offers the tokens'
sign-in (`XOAUTH2`), and tells the webmail of it only if all of them do. If not, `mox.conf` goes back as it
was and the webmail signs in with passwords. The service can't be left on at mox alone, since mox then
requires a second factor of every domain added, which the webmail couldn't ask for.

TLS on `internal` is no way around that: mox keeps the names it may get certificates for per ACME account,
each listener using it sets them anew, and `internal` would leave the mail host as the only one. Admin
hosts, sites, `mta-sts` and `autoconfig` would get no certificate.

### mox configured from templates, not `quickstart`

`quickstart` checks the real internet (DNSSEC resolver, port 25 to a big provider, domain age) and failed
in a container. The install writes `mox.conf` and `domains.conf` itself, shaped like quickstart's and
like the dashboard's domains: two RSA DKIM keys from `mox dkim genrsa` (one signs, one is a spare),
DMARC and TLS reports to the domain's `postmaster@` account, MTA-STS in enforce mode. With `--admin`,
the first mailbox is written into `domains.conf` without mox's `NoCustomPassword`, so its person can
change their password in the webmail; its password is set with `mox setaccountpassword` once mox runs.

### The admin password

One random password in two forms: the webmail reads it in plain from `config/mox-admin-password` (only
the webmail's user can read it), and mox reads its bcrypt hash, written by `mox setadminpassword`.

### The first administrator, set up in the browser

The install names no administrator. On its first start the webmail finds no one, writes a one-time
code to its keys folder (`keys/setup-code`, readable by root and the webmail only) and its log, and
serves only setup until it finishes. The install asks the webmail whether setup is still to do and, if
so, prints the link with that code. Setup then makes the first mailbox on mox, and the admin hosts go
into mox's web server as copies of the install's `imapio` forward for the mail host, which is why the
install always writes that forward. `imapio` and `imapio-admin-<host>` are the handlers' stored names from
before the rename to Eigenpost; the webmail finds them by those names.

With `--admin`, the address goes to the webmail as `EIGENPOST_BOOTSTRAP_ADMIN_EMAIL`, which skips setup;
the webmail makes that person administrator at their first sign-in.

### Keys

The webmail makes its keyset (`keys/keyset.json`) at its first start; the folder is writable for it so
the admin app can rotate them. `docker compose run --rm keys …` keeps working.

### What a re-run changes

Only the image lines of `.env` (the versions are the bundle's) and `compose.yaml` (the bundle's own
file), and, when `--admin-host` names a new host, the admin hosts in `.env`, `admin.hosts` in
`config/eigenpost.yaml` and a new handler in mox's `domains.conf`; the webmail then restarts to read it.
A mox that newly offers ManageSieve, calendars or the identity service gets them in `mox.conf`, `.env` and
`config/eigenpost.yaml`, once.
Every other file is written only when it is missing: `.env`'s secrets, mox's configuration and
keys, the webmail's operator file. A marker keeps an unattended install's first mailbox password from
being set twice. Admin hosts set in the admin app live in mox's `domains.conf` and the webmail's
database; a re-run reads them from `domains.conf` to print their records.

### Trusting a test CA

For the simulation, `EIGENPOST_ACME_DIRECTORY` points mox at Pebble and `EIGENPOST_EXTRA_CA` gives it
Pebble's roots, which mox adds to the system's (`TLS.CA` in `mox.conf`). mox then trusts Pebble for the
ACME directory, MTA-STS policies and SMTP to the other server. The webmail needs none of it: it talks
to mox in plain over loopback.

### mox with Sieve

The mox `images/Dockerfile` pins is Eigenpost's build of mox (`ghcr.io/eigenpost/mox`), published from the fork's
`v*-eigenpost*` tags; `EIGENPOST_MOX_IMAGE` runs another image, such as upstream's. The install asks the image whether it knows a ManageSieve listener
(`mox config describe-static`) and only then writes one, since upstream mox refuses a `mox.conf` naming
it. With it, the webmail's `bundled.sieve` names the loopback listener, and the webmail's filters and
auto-reply run in mox at delivery. An install made with upstream mox moves to Eigenpost's on its next
run.
