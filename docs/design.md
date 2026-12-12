# How the Eigenpost server is built, and why

The decisions behind `install.sh`, for whoever changes it. Operators need only the [README](../README.md).

## mox serves the web itself; no Caddy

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

## Other web sites as mox handlers

A server that gets Eigenpost often already serves web sites on 80 and 443. Rather than a second proxy in
front of mox, each becomes a handler named `site-<host>` in mox's web server: a `WebForward` or a
`WebRedirect`. Redirects are handlers rather than mox's `WebDomainRedirects`, because mox hands its web
server's settings out without those, so the webmail's save of the admin hosts would drop them. mox gets
each host its certificate like the admin hosts'.
`sites.conf` is the install's list, so a re-run knows them after mox or the admin app rewrote
`domains.conf`; the install compares each site's entry with what `domains.conf` holds and rewrites only
the ones that differ, keeping the file's owner so mox can still read it.

## Everything on the host's network

mox needs the machine's real addresses: the address a message arrives from decides SPF and spam checks,
and outgoing mail must leave from the address in the SPF record. On the host's network the webmail and
Postgres can then listen on loopback alone, so nothing but mox faces the internet, no host firewall
stands between them (a bridge network would need rules on hosts with a default-deny firewall), and no
subnet needs choosing. Postgres takes `127.0.0.1:5432` and the webmail `127.0.0.1:8090`; a fresh server
has neither in use.

## mox's private side is loopback only

mox has two listeners. `public`, on the server's addresses: SMTP 25, submission 465, IMAPS 993,
ManageSieve 4190 with STARTTLS, and the web on 80 and 443. `internal`, on `127.0.0.1` only: plain IMAP
143, submission 587 and ManageSieve 4190 for the webmail, and the admin and account interfaces and the
identity service on 1080. The admin interface is never on a public address. mox
answers its admin interface only to its own host name, `localhost` or an address, so the webmail's
container maps the mail host's name to `127.0.0.1` (`extra_hosts`) and reaches mox as
`http://<mail host>:1080/admin/`. Plain IMAP and submission never leave the machine, and they work
before the first certificate arrives.

## The webmail signs in with tokens

The webmail is the client `eigenpost-webmail` of mox's identity service: `mox.conf` has the
secret's hash and `.env` the secret, `EIGENPOST_IDENTITY_CLIENT_SECRET`. The webmail trades a person's
password for tokens once and keeps no password. Passkeys need the client's `Origins` in `mox.conf` too,
which the install doesn't set.

The webmail reaches mox in plain on loopback. The pinned mox takes tokens there, from the machine itself
only: the listener must allow passwords without TLS and both ends of the connection be loopback.
Connections from other machines need TLS. The install turns the service on at mox, asks mox on each of
the webmail's ports whether it offers the tokens' sign-in (`XOAUTH2`), and tells the webmail of it only
once all of them do: the operator file must never name a client mox doesn't know. If one doesn't,
`mox.conf` goes back as it was and the install stops.

TLS on `internal` is no way around that: mox keeps the names it may get certificates for per ACME account,
each listener using it sets them anew, and `internal` would leave the mail host as the only one. Admin
hosts, sites, `mta-sts` and `autoconfig` would get no certificate.

## mox configured from templates, not `quickstart`

`quickstart` checks the real internet (DNSSEC resolver, port 25 to a big provider, domain age) and failed
in a container. The install writes `mox.conf` and `domains.conf` itself, shaped like quickstart's and
like the dashboard's domains: two RSA DKIM keys from `mox dkim genrsa` (one signs, one is a spare),
DMARC and TLS reports to the domain's `postmaster@` account, MTA-STS in enforce mode. With `--admin`,
the first mailbox is written into `domains.conf` without mox's `NoCustomPassword`, so its person can
change their password in the webmail; its password is set with `mox setaccountpassword` once mox runs.

## The admin password

One random password in two forms: the webmail reads it in plain from `config/mox-admin-password` (only
the webmail's user can read it), and mox reads its bcrypt hash, written by `mox setadminpassword`.

## The first administrator, set up in the browser

The install names no administrator. On its first start the webmail finds no one, writes a one-time
code to its keys folder (`keys/setup-code`, readable by root and the webmail only) and its log, and
serves only setup until it finishes. The install asks the webmail whether setup is still to do and, if
so, prints the link with that code. Setup then makes the first mailbox on mox, and the admin hosts go
into mox's web server as copies of the install's forward for the mail host, which is why the install
always writes that forward. The webmail finds these handlers by name, so their names change only
together with the webmail's.

With `--admin`, the address goes to the webmail as `EIGENPOST_BOOTSTRAP_ADMIN_EMAIL`, which skips setup;
the webmail makes that person administrator at their first sign-in.

## Keys

The webmail makes its keyset (`keys/keyset.json`) at its first start; the folder is writable for it so
the admin app can rotate them. `docker compose run --rm keys …` keeps working.

## What a re-run changes

Only the image lines of `.env` (the versions are the bundle's) and `compose.yaml` (the bundle's own
file), and, when `--admin-host` names a new host, the admin hosts in `.env`, `admin.hosts` in
`config/eigenpost.yaml` and a new handler in mox's `domains.conf`; the webmail then restarts to read it.
Every other file is written only when it is missing: `.env`'s secrets, mox's configuration and
keys, the webmail's operator file. A marker keeps an unattended install's first mailbox password from
being set twice. Admin hosts set in the admin app live in mox's `domains.conf` and the webmail's
database; a re-run reads them from `domains.conf` to print their records.

## Trusting a test CA

For the simulation, `EIGENPOST_ACME_DIRECTORY` points mox at Pebble and `EIGENPOST_EXTRA_CA` gives it
Pebble's roots, which mox adds to the system's (`TLS.CA` in `mox.conf`). mox then trusts Pebble for the
ACME directory, MTA-STS policies and SMTP to the other server. The webmail needs none of it: it talks
to mox in plain over loopback.

## mox with Sieve

The mox `images/Dockerfile` pins is Eigenpost's build of mox (`ghcr.io/eigenpost/mox`), published from the fork's
release tags. The install needs it: it always writes ManageSieve and CalDAV listeners and the
identity service, which upstream mox doesn't have. The webmail's `bundled.sieve` names the loopback
ManageSieve listener, and the webmail's filters and auto-reply run in mox at delivery.
