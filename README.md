# Imapio server

One script that turns a fresh Linux server into a mail server with Imapio's webmail on it: the
[mox](https://github.com/mjl-/mox) mail server, the webmail, its database, and HTTPS.

## Install

On a server with a public address, Docker (or rootful Podman) and a domain you control, as root:

```sh
sh install.sh
```

It asks for the mail domain, the mail server's host name (`mail.<domain>` by default), the
administrator's address and the admin app's host names (`admin.<domain>` by default; any names, on any
domain), or takes them as flags (`--domain`, `--mail-host`, `--admin`, `--admin-host` once per host,
`--yes`; see `sh install.sh --help`). Everything goes into `/opt/imapio` (`--dir` to change it).

At the end it prints the DNS records to set, the webmail's and the admin app's addresses and the
administrator's one-time password. Once the records are set, the webmail answers at
`https://<mail host>` and the admin app, for administrators only, at each admin host.

Limits, stated plainly:

- Many hosting providers block outgoing port 25, or have addresses with a poor reputation. The install
  checks port 25 and says what it found; mail to other servers waits until the port is open.
- The reverse DNS name of the server's address must be the mail host. Your server provider sets it; the
  install checks it.
- mox is not yet 1.0.
- mox sees every webmail login as coming from the server itself, so its failed-login slowdown applies to
  everyone together.

## Upgrade

Run `install.sh` again from a newer release. It pulls the versions that release pins and restarts; every
file it generated before stays as it is. To add an admin host, run it again with `--admin-host`; the
hosts already there stay. Then set the new host's record, which it prints with the others.

## Test

`make test` runs the install end to end on a simulated internet in containers: a DNS server, Let's
Encrypt's test CA (Pebble), two fresh servers each running `install.sh` (`example.com` under test and
`example.org` as someone else's mailbox), and a mail client. The server under test has two admin hosts,
`admin.example.com` and `manage.example.net` on a domain of its own. The test sets the printed records,
checks that each host gets a certificate and the right app (by the page's title), signs in as the
administrator on an admin host and adds a mailbox through the admin API there, checks that the new
mailbox's person is refused on the admin hosts, sends mail both ways and checks DKIM, SPF and DMARC,
re-runs the install and checks nothing was lost, re-runs it once more to add a third admin host, then
tears it all down. It needs the webmail
image: `make webmail-image WEBMAIL_SRC=../imapio`.

`make lint` runs shellcheck.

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
webmail and account pages are kept off the public listener, so the sites are Imapio's alone. That
drops Caddy from the bundle.

### Everything on the host's network

mox needs the machine's real addresses: the address a message arrives from decides SPF and spam checks,
and outgoing mail must leave from the address in the SPF record. On the host's network the webmail and
Postgres can then listen on loopback alone, so nothing but mox faces the internet, no host firewall
stands between them (a bridge network would need rules on hosts with a default-deny firewall), and no
subnet needs choosing. Postgres takes `127.0.0.1:5432` and the webmail `127.0.0.1:8090`; a fresh server
has neither in use.

### mox's private side is loopback only

mox has two listeners. `public`, on the server's addresses: SMTP 25, submission 465, IMAPS 993, and the
web on 80 and 443. `internal`, on `127.0.0.1` only: plain IMAP 143 and submission 587 for the webmail,
and the admin and account interfaces on 1080. The admin interface is never on a public address. mox
answers its admin interface only to its own host name, `localhost` or an address, so the webmail's
container maps the mail host's name to `127.0.0.1` (`extra_hosts`) and reaches mox as
`http://<mail host>:1080/admin/`. Plain IMAP and submission never leave the machine, and they work
before the first certificate arrives.

### mox configured from templates, not `quickstart`

`quickstart` checks the real internet (DNSSEC resolver, port 25 to a big provider, domain age) and failed
in a container. The install writes `mox.conf` and `domains.conf` itself, shaped like quickstart's and
like the dashboard's domains: two RSA DKIM keys from `mox dkim genrsa` (one signs, one is a spare),
DMARC and TLS reports to the domain's `postmaster@` account, MTA-STS in enforce mode. The first mailbox
is written into `domains.conf` without mox's `NoCustomPassword`, so its person can change their
password in the webmail; its password is set with `mox setaccountpassword` once mox runs.

### The admin password

One random password in two forms: the webmail reads it in plain from `config/mox-admin-password` (only
the webmail's user can read it), and mox reads its bcrypt hash, written by `mox setadminpassword`.

### The first administrator

The administrator's address goes to the webmail as `IMAPIO_BOOTSTRAP_ADMIN_EMAIL`; the webmail makes
it administrator at its first sign-in.

### What a re-run changes

Only the image lines of `.env` (the versions are the bundle's) and `compose.yaml` (the bundle's own
file), and, when `--admin-host` names a new host, the admin hosts in `.env`, `admin.hosts` in
`config/imapio.yaml` and a new handler in mox's `domains.conf`; the webmail then restarts to read it.
Every other file is written only when it is missing: `.env`'s secrets, mox's configuration and
keys, the webmail's operator file and keyset. A marker keeps the first mailbox's password from being
set twice.

### Trusting a test CA

For the simulation, `IMAPIO_ACME_DIRECTORY` points mox at Pebble and `IMAPIO_EXTRA_CA` gives it
Pebble's roots, which mox adds to the system's (`TLS.CA` in `mox.conf`). mox then trusts Pebble for the
ACME directory, MTA-STS policies and SMTP to the other server. The webmail needs none of it: it talks
to mox in plain over loopback.
