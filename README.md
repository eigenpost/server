# Eigenpost server

One script that turns a fresh Linux server into a mail server with Eigenpost's webmail: the
[mox](https://github.com/mjl-/mox) mail server, the webmail and admin app, their database, and HTTPS.

> **In development.** Eigenpost is not 1.0 yet; releases may bring breaking changes. Each release's
> notes say how to upgrade to it.

## What you need

- A Linux server with a public IP address, and root access.
- Docker with the compose plugin, or rootful Podman with compose.
- A domain whose DNS you control.
- Outgoing port 25 open. Many hosting providers block it; ask yours to open it.
- Reverse DNS (PTR) for the server's address set to the mail host, for example `mail.example.com`. Your
  hosting provider sets this.
- Ports 80 and 443 free: mox serves the web itself. If a web server already runs there, see
  [Web sites already on the server](#web-sites-already-on-the-server).

## Install

Download the [latest release](https://github.com/eigenpost/server/releases/latest) and run it as root:

```sh
curl -fLO https://github.com/eigenpost/server/releases/latest/download/eigenpost-server.tar.gz
tar -xzf eigenpost-server.tar.gz
cd eigenpost-server
sh install.sh
```

Use a release, not `main`: a release has passed the full install test with the image versions it pins.

The install asks for the mail domain and the mail host (default `mail.<domain>`) and installs into
`/opt/eigenpost`. When it finishes, it prints:

1. **DNS records.** Add them at your DNS provider.
2. **A setup link,** `https://<mail host>/setup?code=…`. Open it once the records are live. Setup in the
   browser creates the first administrator, chooses who may sign in, sets the admin app's addresses and
   the brand.

After setup the webmail is at `https://<mail host>` and the admin app at the addresses you chose. Lost
the link? Run `sh install.sh` again: it prints it until setup is done.

### Firewall

If a firewall sits in front of the server, open:

| Port | For |
|---|---|
| 25 | incoming mail |
| 80, 443 | the web and certificates |
| 465 | sending from mail apps |
| 993 | IMAP for mail apps |
| 4190 | filters from mail apps (ManageSieve) |

### Options

| Flag | Does |
|---|---|
| `--domain`, `--mail-host` | answer the two questions up front |
| `--dir` | install somewhere other than `/opt/eigenpost` |
| `--yes` | never ask; fail if an answer is missing |
| `--ip`, `--public-ip` | the addresses mox listens on, and the public one behind a one-to-one NAT |
| `--admin alice@example.com` | unattended: makes this mailbox the first administrator, prints its password once, skips browser setup |
| `--admin-host` | a host for the admin app (default with `--admin`: `admin.<domain>`); repeat for more |
| `--forward`, `--redirect` | keep other web sites working (below) |

`sh install.sh --help` lists them all.

## Web sites already on the server

mox takes ports 80 and 443, so other sites on the server are served through it. Name each one when you
install, or on any later run:

```sh
sh install.sh --forward blog.example.com=http://127.0.0.1:8888 \
              --redirect www.example.com=https://example.org/
```

- `--forward host=URL` passes requests to a web server, usually one on `127.0.0.1`. It receives the
  original `Host`, the visitor's address in `X-Forwarded-For`, and websockets.
- `--redirect host=URL` redirects. A bare `https://other.example/` keeps the path; a URL with a path
  sends every request to that page.

Each site gets a certificate and its DNS record in the printed list. The sites are kept in `sites.conf`
in the install folder; to remove one, delete its line there and its `site-<host>` handler in
`mox/config/domains.conf`.

**Replacing Caddy, nginx or Traefik:** before installing, note every host your proxy serves. Republish
each service on `127.0.0.1` and add a `--forward` for it, add a `--redirect` for each redirect, and put
static sites behind a small file server on `127.0.0.1`. Then stop the proxy and run the install. Services
that trusted the proxy's address for `X-Forwarded-For` should now trust `127.0.0.1`.

## Upgrade

Read the new release's notes first: they say whether it upgrades by running the installer or needs steps
by hand. To upgrade with the installer, run the new release over the old install:

```sh
rm -rf eigenpost-server eigenpost-server.tar.gz
curl -fLO https://github.com/eigenpost/server/releases/latest/download/eigenpost-server.tar.gz
tar -xzf eigenpost-server.tar.gz
cd eigenpost-server
sh install.sh      # add --dir if you installed elsewhere
```

It asks nothing, keeps your settings and sites, pulls the new versions and restarts.

**Safety net.** Before changing anything, the upgrade saves a snapshot in `backups/` in the install
folder: settings, the database and a verified backup of the mail. It keeps the last three. If the
upgrade fails, or the server doesn't come back up within two minutes, it restores the snapshot by itself
and says why.

**Going back later.** If an upgrade looked fine but wasn't:

```sh
sh install.sh --rollback      # --yes to skip the question
```

This restores the last snapshot. Mail received and changes made since the upgrade are not in the
restored server. Nothing is deleted: they stay in `backups/replaced-<time>/` and a renamed copy of the
database.

## Good to know

- The install checks port 25 and reverse DNS and says what it found. Mail to other servers waits until
  port 25 is open.
- mox sees every webmail sign-in as coming from the server itself, so its slowdown after failed
  sign-ins applies to everyone at once.
- Something wrong? `docker compose -f /opt/eigenpost/compose.yaml logs` shows the mail server and the
  webmail.

## More

- [How it is built, and why](docs/design.md)
- [Testing and releases](CONTRIBUTING.md)
