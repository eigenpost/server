#!/bin/sh
# Installs Imapio on one fresh Linux server: the mox mail server, the webmail and its database.
# mox owns ports 80 and 443 itself, gets its certificates over ACME, and forwards the mail host's web
# requests to the webmail on the loopback interface.
#
# Run as root. It asks two things, the mail domain and the mail host, or takes them as flags:
#   sh install.sh --domain example.com [--mail-host mail.example.com] [--dir /opt/imapio]
#                 [--ip 192.0.2.10] [--public-ip 198.51.100.7] [--yes]
# At the end it prints the DNS records and a one-time setup link; the browser does the rest (the first
# administrator, who may sign in, the admin app's addresses).
#
# An unattended install names the administrator and the admin app's hosts outright and skips the
# browser setup:
#   sh install.sh --yes --domain example.com --admin alice@example.com [--admin-host admin.example.com]...
#
# Running it again upgrades: it pulls the versions this script pins and restarts, and keeps every file it
# generated before, so mailboxes, mail, users and settings stay. An --admin-host given on a re-run is
# added to the ones already there.
#
# For tests, these environment variables replace the real internet:
#   IMAPIO_ACME_DIRECTORY   the certificate authority's ACME directory (default Let's Encrypt)
#   IMAPIO_EXTRA_CA         a PEM file of extra certificate authorities mox trusts
#   IMAPIO_WEBMAIL_IMAGE    the webmail image to run instead of the pinned one
#   IMAPIO_MOX_IMAGE        the mox image to run instead of the pinned one
#   IMAPIO_PORT25_CHECK     host[:port] the outbound port 25 check connects to

set -eu

# The versions this bundle runs. Changing them here and re-running is the upgrade. mox is upstream's
# until Imapio's build with Sieve is published; a mox that offers ManageSieve gets it enabled, and the
# webmail's filters and auto-reply with it.
MOX_IMAGE_PIN=r.xmox.nl/mox:v0.0.15
WEBMAIL_IMAGE_PIN=ghcr.io/imapio/webmail:0.6.0
POSTGRES_IMAGE_PIN=postgres:16.6-alpine

# mox drops root after binding its ports; this numeric user owns its files. A number, so the host needs
# no matching account.
MOX_UID=50025

ACME_DIRECTORY=${IMAPIO_ACME_DIRECTORY:-https://acme-v02.api.letsencrypt.org/directory}
EXTRA_CA=${IMAPIO_EXTRA_CA:-}
PORT25_CHECK=${IMAPIO_PORT25_CHECK:-gmail-smtp-in.l.google.com}

DOMAIN=
MAIL_HOST=
ADMIN_HOSTS=
ADMIN=
DIR=/opt/imapio
IPS=
PUBLIC_IP=
ASSUME_YES=

T=$(printf '\t')

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
	printf 'install: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: install.sh [--domain example.com] [--mail-host mail.example.com] [--dir /opt/imapio]
                  [--ip ADDRESS[,ADDRESS]] [--public-ip ADDRESS] [--yes]
                  [--admin alice@example.com] [--admin-host admin.example.com]...

  --domain      the first mail domain
  --mail-host   the mail server's host name (default mail.<domain>); the webmail answers there
  --dir         where everything is kept (default /opt/imapio)
  --ip          the addresses mox listens on for the internet (default: this server's outgoing ones)
  --public-ip   the public address, when the server sits behind a one-to-one NAT
  --yes         never ask; fail when an answer is missing

Without --admin, the install prints a one-time setup link, and the first administrator, who may sign in
and the admin app's addresses are set in the browser. For an unattended install:

  --admin       the administrator's address in the domain; it becomes the first mailbox, with a
                password printed once, and the browser setup is skipped. A new install only
  --admin-host  a host name for the admin app, on any domain (with --admin, default admin.<domain>);
                repeat for more. On a re-run, each one given is added to those already there
EOF
}

while [ $# -gt 0 ]; do
	case $1 in
	--domain) DOMAIN=${2:-}; shift 2 ;;
	--admin) ADMIN=${2:-}; shift 2 ;;
	--mail-host) MAIL_HOST=${2:-}; shift 2 ;;
	--admin-host) ADMIN_HOSTS="$ADMIN_HOSTS ${2:-}"; shift 2 ;;
	--dir) DIR=${2:-}; shift 2 ;;
	--ip) IPS=$(printf '%s' "${2:-}" | tr ',' ' '); shift 2 ;;
	--public-ip) PUBLIC_IP=${2:-}; shift 2 ;;
	--yes | -y) ASSUME_YES=1; shift ;;
	-h | --help) usage; exit 0 ;;
	*) usage >&2; die "unknown option: $1" ;;
	esac
done

[ "$(id -u)" -eq 0 ] || die "run as root: mox binds ports 25, 80 and 443"

SRC=$(cd "$(dirname "$0")" && pwd)
[ -f "$SRC/compose.yaml" ] || die "compose.yaml must sit beside install.sh"

# --- The container engine -------------------------------------------------------------------------

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
	ENGINE=docker
elif command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
	ENGINE=podman
else
	die "no running Docker or Podman found; install one first"
fi
"$ENGINE" compose version >/dev/null 2>&1 || die "$ENGINE compose is not available; install the compose plugin"

compose() {
	"$ENGINE" compose --project-directory "$DIR" -f "$DIR/compose.yaml" --env-file "$DIR/.env" "$@"
}

# --- Answers --------------------------------------------------------------------------------------

# A value already in the install's .env wins over a question: a re-run asks nothing.
env_value() {
	[ -f "$DIR/.env" ] || return 0
	sed -n "s/^$1=//p" "$DIR/.env" | tail -n 1
}

# The administrator is named only by --admin, on a new install; a re-run reads the one named then.
if [ -n "$ADMIN" ] && [ -f "$DIR/.env" ] && [ -z "$(env_value IMAPIO_BOOTSTRAP_ADMIN_EMAIL)" ]; then
	die "--admin names the administrator of a new install; add administrators in the admin app"
fi
[ -n "$DOMAIN" ] || DOMAIN=$(env_value IMAPIO_DOMAIN)
[ -n "$MAIL_HOST" ] || MAIL_HOST=$(env_value IMAPIO_MAIL_HOST)
[ -n "$ADMIN" ] || ADMIN=$(env_value IMAPIO_BOOTSTRAP_ADMIN_EMAIL)
[ -n "$IPS" ] || IPS=$(env_value IMAPIO_IPS)
[ -n "$PUBLIC_IP" ] || PUBLIC_IP=$(env_value IMAPIO_PUBLIC_IP)

ask() {
	# $1 the question, $2 a default; the answer is printed.
	if [ -n "$ASSUME_YES" ] || ! [ -t 0 ]; then
		[ -n "$2" ] || die "missing answer: $1 (pass it as a flag)"
		printf '%s' "$2"
		return
	fi
	if [ -n "$2" ]; then
		printf '%s [%s]: ' "$1" "$2" >&2
	else
		printf '%s: ' "$1" >&2
	fi
	read -r answer
	printf '%s' "${answer:-$2}"
}

[ -n "$DOMAIN" ] || DOMAIN=$(ask "Mail domain (example.com)" "")
[ -n "$MAIL_HOST" ] || MAIL_HOST=$(ask "Mail server host name" "mail.$DOMAIN")
# The admin app's hosts given to the install: those of earlier runs, then any new ones. Without them
# the admin app's addresses are set in the admin app. An unattended install with an administrator
# gets admin.<domain> when it names none.
KEPT_ADMIN_HOSTS=$(env_value IMAPIO_ADMIN_HOSTS | tr ',' ' ')
if [ -n "$ADMIN" ] && ! [ -f "$DIR/.env" ] && [ -z "$(printf '%s' "$ADMIN_HOSTS" | tr -d ' ')" ]; then
	ADMIN_HOSTS="admin.$DOMAIN"
fi

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
DOMAIN=$(lower "$DOMAIN")
MAIL_HOST=$(lower "$MAIL_HOST")
ADMIN=$(lower "$ADMIN")

valid_name() {
	case $1 in
	"" | *[!a-z0-9.-]* | .* | *. | *..* | *.-* | *-.* | -*) return 1 ;;
	*.*) return 0 ;;
	*) return 1 ;;
	esac
}
valid_name "$DOMAIN" || die "not a domain name: $DOMAIN"
valid_name "$MAIL_HOST" || die "not a host name: $MAIL_HOST"
merged=
for host in $KEPT_ADMIN_HOSTS $ADMIN_HOSTS; do
	host=$(lower "$host")
	valid_name "$host" || die "not a host name: $host"
	# The mail host is the webmail's; an admin host there would hide it.
	[ "$host" != "$MAIL_HOST" ] || die "the admin app needs a host of its own, not $MAIL_HOST"
	case " $merged " in
	*" $host "*) ;;
	*) merged="${merged:+$merged }$host" ;;
	esac
done
ADMIN_HOSTS=$merged
if [ -n "$ADMIN" ]; then
	case $ADMIN in
	*@"$DOMAIN") ;;
	*) die "the administrator's address must be in $DOMAIN: $ADMIN" ;;
	esac
	case ${ADMIN%@*} in
	"" | *[!a-z0-9._+-]*) die "not a mailbox address: $ADMIN" ;;
	esac
fi
POSTMASTER=postmaster@$DOMAIN

# The addresses mox listens on for the internet: the source address of the default routes. The
# documentation addresses below are never contacted; they only pick a route.
detect_ips() {
	for target in 192.0.2.1 2001:db8::1; do
		ip route get "$target" 2>/dev/null |
			sed -n 's/.* src \([0-9a-fA-F.:]*\).*/\1/p' | head -n 1
	done
}
[ -n "$IPS" ] || IPS=$(detect_ips | tr '\n' ' ')
IPS=$(printf '%s' "$IPS" | tr -s ' ' | sed 's/^ //; s/ $//')
[ -n "$IPS" ] || die "could not find this server's addresses; pass --ip"

is_private() {
	case $1 in
	10.* | 192.168.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 100.6[4-9].* | 100.[7-9][0-9].* | 100.1[01][0-9].* | 100.12[0-7].* | f[cd]*) return 0 ;;
	*) return 1 ;;
	esac
}

say "Domain:         $DOMAIN"
say "Mail host:      $MAIL_HOST"
say "Administrator:  ${ADMIN:-set up in the browser}"
say "Admin app:      ${ADMIN_HOSTS:-set up in the browser}"
say "Addresses:      $IPS${PUBLIC_IP:+ (public $PUBLIC_IP)}"
say "Folder:         $DIR"
say "Engine:         $ENGINE"

# --- Files ----------------------------------------------------------------------------------------

umask 077
mkdir -p "$DIR/config" "$DIR/keys" "$DIR/mox/config/dkim" "$DIR/mox/data" "$DIR/postgres"
# The bundle's own file: replaced on every run, so an upgrade brings its changes.
cp "$SRC/compose.yaml" "$DIR/compose.yaml"
chmod 644 "$DIR/compose.yaml"

rand_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

WEBMAIL_IMAGE=${IMAPIO_WEBMAIL_IMAGE:-$WEBMAIL_IMAGE_PIN}
MOX_IMAGE=${IMAPIO_MOX_IMAGE:-$MOX_IMAGE_PIN}

step "Settings"
if [ -f "$DIR/.env" ]; then
	say "$DIR/.env kept; image versions set to this bundle's"
	# Only the image lines change, and the admin hosts when one was added; everything else stays as
	# generated.
	sed -i \
		-e "s|^MOX_IMAGE=.*|MOX_IMAGE=$MOX_IMAGE|" \
		-e "s|^WEBMAIL_IMAGE=.*|WEBMAIL_IMAGE=$WEBMAIL_IMAGE|" \
		-e "s|^POSTGRES_IMAGE=.*|POSTGRES_IMAGE=$POSTGRES_IMAGE_PIN|" \
		-e "s|^IMAPIO_ADMIN_HOSTS=.*|IMAPIO_ADMIN_HOSTS=$(printf '%s' "$ADMIN_HOSTS" | tr ' ' ',')|" \
		"$DIR/.env"
	grep -q '^IMAPIO_ADMIN_HOSTS=' "$DIR/.env" ||
		printf 'IMAPIO_ADMIN_HOSTS=%s\n' "$(printf '%s' "$ADMIN_HOSTS" | tr ' ' ',')" >>"$DIR/.env"
else
	db_password=$(rand_hex 24)
	master_key=$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | base64 | tr -d '\n')
	cat >"$DIR/.env" <<EOF
# Written once by install.sh. Back it up with the rest of this folder; the master key and keys/ are
# needed to read the stored passwords. Re-running install.sh changes only the image lines.
MOX_IMAGE=$MOX_IMAGE
WEBMAIL_IMAGE=$WEBMAIL_IMAGE
POSTGRES_IMAGE=$POSTGRES_IMAGE_PIN

IMAPIO_DOMAIN=$DOMAIN
IMAPIO_MAIL_HOST=$MAIL_HOST
IMAPIO_ADMIN_HOSTS=$(printf '%s' "$ADMIN_HOSTS" | tr ' ' ',')
IMAPIO_IPS=$IPS
IMAPIO_PUBLIC_IP=$PUBLIC_IP

POSTGRES_PASSWORD=$db_password
IMAPIO_DATABASE_URL=postgres://imapio:$db_password@127.0.0.1:5432/imapio?sslmode=disable
IMAPIO_MASTER_KEY=$master_key
EOF
	# Naming the administrator outright tells the webmail to skip the browser setup.
	if [ -n "$ADMIN" ]; then
		printf '\n# The first administrator, named by --admin; the browser setup is skipped.\nIMAPIO_BOOTSTRAP_ADMIN_EMAIL=%s\n' "$ADMIN" >>"$DIR/.env"
	fi
	say "$DIR/.env written"
fi

step "Images"
for image in "$(env_value MOX_IMAGE)" "$(env_value WEBMAIL_IMAGE)" "$(env_value POSTGRES_IMAGE)"; do
	if "$ENGINE" image inspect "$image" >/dev/null 2>&1; then
		say "$image present"
	else
		"$ENGINE" pull "$image"
	fi
done

# --- Checks: reported, never fatal ----------------------------------------------------------------

step "Checks"
# mox's image has the tools for both checks, so the host needs none.
moxrun() { compose run --rm --no-deps -T "$@"; }

port25_host=${PORT25_CHECK%:*}
port25_port=25
[ "$port25_host" = "$PORT25_CHECK" ] || port25_port=${PORT25_CHECK##*:}
banner=$(moxrun --entrypoint sh mox -c "sleep 5 | nc -w 10 $port25_host $port25_port 2>/dev/null | head -n 1" 2>/dev/null || true)
case $banner in
220*) say "Outbound port 25: open ($port25_host answered)" ;;
*) say "Outbound port 25: BLOCKED or unreachable ($port25_host did not answer). Mail to other servers will" \
	"wait in the queue until your provider opens port 25." ;;
esac

check_ips=${PUBLIC_IP:-$IPS}
for ip in $check_ips; do
	is_private "$ip" && say "Address $ip is private: pass --public-ip if this server is behind NAT."
	# nslookup asks the DNS alone; a lookup through the system would answer from /etc/hosts first.
	names=$(moxrun --entrypoint nslookup mox "$ip" 2>/dev/null | sed -n 's/.*name = //p' | tr '\n' ' ' || true)
	case " $names " in
	*" $MAIL_HOST "* | *" $MAIL_HOST. "*) say "Reverse DNS of $ip: $MAIL_HOST (matches)" ;;
	"  ") say "Reverse DNS of $ip: none. Ask your provider to set it to $MAIL_HOST; other servers may refuse mail." ;;
	*) say "Reverse DNS of $ip: ${names% } (does NOT match $MAIL_HOST). Ask your provider to set it to $MAIL_HOST." ;;
	esac
done

# --- mox ------------------------------------------------------------------------------------------

step "Mail server"
MOXCONF=$DIR/mox/config

if [ -n "$EXTRA_CA" ] && ! [ -f "$MOXCONF/extra-ca.pem" ]; then
	cp "$EXTRA_CA" "$MOXCONF/extra-ca.pem"
fi

# Two DKIM keys from mox's own command, as mox itself makes them: one signs, the other is a spare to
# switch to by a config change.
# The key file for selector suffix $1 (a or b), by name only; nothing when there is none yet.
dkim_key() {
	for f in "$MOXCONF"/dkim/*"$1._domainkey.$DOMAIN.rsa2048.privatekey.pkcs8.pem"; do
		[ -f "$f" ] && basename "$f" && return
	done
	return 0
}
year=$(date +%Y)
for s in a b; do
	if [ -z "$(dkim_key "$s")" ]; then
		key=$MOXCONF/dkim/$year$s._domainkey.$DOMAIN.rsa2048.privatekey.pkcs8.pem
		moxrun mox mox dkim genrsa >"$key.tmp"
		mv "$key.tmp" "$key"
	fi
done
dkim_a=$(dkim_key a)
dkim_b=$(dkim_key b)
selector_a=${dkim_a%%._domainkey.*}
selector_b=${dkim_b%%._domainkey.*}

# ManageSieve, for the webmail's filters and auto-reply, when this mox offers it: on 4190 with STARTTLS
# for mail apps, and plain on loopback for the webmail, like its IMAP.
SIEVE=
if moxrun --entrypoint mox mox config describe-static 2>/dev/null | grep -q 'ManageSieve:'; then
	SIEVE=1
fi
sieve_listener() {
	say "${T}${T}ManageSieve:"
	say "${T}${T}${T}Enabled: true"
	[ "$1" = public ] || say "${T}${T}${T}NoRequireSTARTTLS: true"
}

if [ -f "$MOXCONF/mox.conf" ]; then
	say "mox.conf kept"
	# A mox that now offers ManageSieve gets it in a mox.conf written before it did: on the public
	# listener, before its IMAPS, and on the internal one, before its IMAP. mox checks the result.
	if [ -n "$SIEVE" ] && ! grep -q 'ManageSieve:' "$MOXCONF/mox.conf"; then
		cp "$MOXCONF/mox.conf" "$MOXCONF/mox.conf.before-sieve"
		while IFS= read -r line; do
			case $line in
			"${T}${T}IMAPS:") sieve_listener public ;;
			"${T}${T}IMAP:") sieve_listener internal ;;
			esac
			printf '%s\n' "$line"
		done <"$MOXCONF/mox.conf.before-sieve" >"$MOXCONF/mox.conf"
		if moxrun mox mox config test >/dev/null 2>&1; then
			rm "$MOXCONF/mox.conf.before-sieve"
			say "mox.conf: ManageSieve enabled"
		else
			mv "$MOXCONF/mox.conf.before-sieve" "$MOXCONF/mox.conf"
			SIEVE=
			say "mox.conf: could not enable ManageSieve; left as it was. Add a ManageSieve listener by hand."
		fi
	fi
else
	{
		say "# Written once by install.sh. mox reads it at start; edit, then restart mox."
		say "DataDir: ../data"
		say "User: $MOX_UID"
		say "LogLevel: info"
		say "Hostname: $MAIL_HOST"
		say "AdminPasswordFile: adminpasswd"
		if [ -f "$MOXCONF/extra-ca.pem" ]; then
			say "TLS:"
			say "${T}CA:"
			say "${T}${T}AdditionalToSystem: true"
			say "${T}${T}CertFiles:"
			say "${T}${T}${T}- extra-ca.pem"
		fi
		say "ACME:"
		say "${T}acme:"
		say "${T}${T}DirectoryURL: $ACME_DIRECTORY"
		say "${T}${T}ContactEmail: ${ADMIN:-$POSTMASTER}"
		say "Listeners:"
		say "${T}public:"
		say "${T}${T}IPs:"
		for ip in $IPS; do say "${T}${T}${T}- $ip"; done
		if [ -n "$PUBLIC_IP" ]; then
			say "${T}${T}NATIPs:"
			say "${T}${T}${T}- $PUBLIC_IP"
		fi
		say "${T}${T}TLS:"
		say "${T}${T}${T}ACME: acme"
		say "${T}${T}SMTP:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}Submissions:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}IMAPS:"
		say "${T}${T}${T}Enabled: true"
		[ -z "$SIEVE" ] || sieve_listener public
		say "${T}${T}AutoconfigHTTPS:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}MTASTSHTTPS:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}WebserverHTTP:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}WebserverHTTPS:"
		say "${T}${T}${T}Enabled: true"
		say "# The webmail's side: loopback only. Plain IMAP, submission and ManageSieve never leave this"
		say "# machine, and the admin interface is never on a public address. mox's own webmail and account"
		say "# pages are off, so the public site is the webmail's alone."
		say "${T}internal:"
		say "${T}${T}IPs:"
		say "${T}${T}${T}- 127.0.0.1"
		say "${T}${T}IMAP:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}${T}NoRequireSTARTTLS: true"
		[ -z "$SIEVE" ] || sieve_listener internal
		say "${T}${T}Submission:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}${T}NoRequireSTARTTLS: true"
		say "${T}${T}AccountHTTP:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}${T}Port: 1080"
		say "${T}${T}${T}Path: /account/"
		say "${T}${T}AdminHTTP:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}${T}Port: 1080"
		say "Postmaster:"
		say "${T}Account: $POSTMASTER"
		say "${T}Mailbox: Postmaster"
		say "HostTLSRPT:"
		say "${T}Account: $POSTMASTER"
		say "${T}Mailbox: TLSRPT"
		say "${T}Localpart: tlsreports"
	} >"$MOXCONF/mox.conf"
	say "mox.conf written"
fi

# A web handler that forwards host $1 to the webmail. mox gets each handler's host a certificate at its
# first request.
web_handler() {
	say "${T}-"
	say "${T}${T}LogName: $2"
	say "${T}${T}Domain: $1"
	say "${T}${T}PathRegexp: ^/"
	say "${T}${T}WebForward:"
	say "${T}${T}${T}URL: http://127.0.0.1:8090/"
	say "${T}${T}${T}ResponseHeaders:"
	say "${T}${T}${T}${T}Strict-Transport-Security: max-age=31536000"
}

# An account as mox's own AccountAdd makes it, except that its person may choose their own password.
account() {
	say "${T}$1:"
	say "${T}${T}Domain: $DOMAIN"
	say "${T}${T}Destinations:"
	say "${T}${T}${T}$1: nil"
	say "${T}${T}RejectsMailbox: Rejects"
	say "${T}${T}JunkFilter:"
	say "${T}${T}${T}Threshold: 0.95"
	say "${T}${T}${T}Params:"
	say "${T}${T}${T}${T}Onegrams: true"
	say "${T}${T}${T}${T}MaxPower: 0.01"
	say "${T}${T}${T}${T}TopWords: 10"
	say "${T}${T}${T}${T}IgnoreWords: 0.1"
	say "${T}${T}${T}${T}RareWords: 2"
	say "${T}${T}AutomaticJunkFlags:"
	say "${T}${T}${T}Enabled: true"
	say "${T}${T}${T}JunkMailboxRegexp: ^(junk|spam)"
	say "${T}${T}${T}NeutralMailboxRegexp: ^(inbox|neutral|postmaster|dmarc|tlsrpt|rejects)"
	say "${T}${T}SubjectPass:"
	say "${T}${T}${T}Period: 12h0m0s"
}

if [ -f "$MOXCONF/domains.conf" ]; then
	say "domains.conf kept"
else
	{
		say "# Written once by install.sh; from then on mox and the dashboard keep it."
		say "Domains:"
		say "${T}$DOMAIN:"
		say "${T}${T}LocalpartCatchallSeparator: +"
		say "${T}${T}DKIM:"
		say "${T}${T}${T}Selectors:"
		say "${T}${T}${T}${T}$selector_a:"
		say "${T}${T}${T}${T}${T}Expiration: 72h"
		say "${T}${T}${T}${T}${T}PrivateKeyFile: dkim/$dkim_a"
		say "${T}${T}${T}${T}$selector_b:"
		say "${T}${T}${T}${T}${T}Expiration: 72h"
		say "${T}${T}${T}${T}${T}PrivateKeyFile: dkim/$dkim_b"
		say "${T}${T}${T}Sign:"
		say "${T}${T}${T}${T}- $selector_a"
		# Reports go to the domain's postmaster account, as for a domain the dashboard adds.
		say "${T}${T}DMARC:"
		say "${T}${T}${T}Localpart: dmarcreports"
		say "${T}${T}${T}Account: $POSTMASTER"
		say "${T}${T}${T}Mailbox: DMARC"
		say "${T}${T}MTASTS:"
		say "${T}${T}${T}PolicyID: $(date -u +%Y%m%dT%H%M%S)"
		say "${T}${T}${T}Mode: enforce"
		say "${T}${T}${T}MaxAge: 24h0m0s"
		say "${T}${T}${T}MX:"
		say "${T}${T}${T}${T}- $MAIL_HOST"
		say "${T}${T}TLSRPT:"
		say "${T}${T}${T}Localpart: tlsreports"
		say "${T}${T}${T}Account: $POSTMASTER"
		say "${T}${T}${T}Mailbox: TLSRPT"
		say "Accounts:"
		account "$POSTMASTER"
		if [ -n "$ADMIN" ] && [ "$ADMIN" != "$POSTMASTER" ]; then account "$ADMIN"; fi
		say "# The mail host's and the admin hosts' web requests go to the webmail, which tells the apps"
		say "# apart by host; mox answers ACME, MTA-STS and autoconfig itself, before these handlers."
		say "WebHandlers:"
		web_handler "$MAIL_HOST" imapio
	} >"$MOXCONF/domains.conf"
	say "domains.conf written"
fi
# Admin hosts get their handlers here, on the first run as on later ones that add a host. A new one
# goes first in the list; mox reloads domains.conf when it changes.
for host in $ADMIN_HOSTS; do
	grep -qF "LogName: imapio-admin-$host" "$MOXCONF/domains.conf" && continue
	grep -q '^WebHandlers:$' "$MOXCONF/domains.conf" || say "WebHandlers:" >>"$MOXCONF/domains.conf"
	web_handler "$host" "imapio-admin-$host" >"$MOXCONF/handler.tmp"
	sed -i "/^WebHandlers:\$/r $MOXCONF/handler.tmp" "$MOXCONF/domains.conf"
	rm "$MOXCONF/handler.tmp"
	say "admin host $host added to mox"
done

# One administrator password, two forms: the webmail reads it in plain, mox reads its bcrypt hash.
if [ -f "$DIR/config/mox-admin-password" ]; then
	say "mox administrator password kept"
else
	admin_pw=$(rand_hex 24)
	printf '%s\n' "$admin_pw" | moxrun mox mox setadminpassword >/dev/null
	printf '%s' "$admin_pw" >"$DIR/config/mox-admin-password"
	unset admin_pw
	say "mox administrator password written"
fi
# The webmail runs as user 65532; only it reads its folders.
chown 65532:65532 "$DIR/config" "$DIR/config/mox-admin-password" "$DIR/keys"
chmod 400 "$DIR/config/mox-admin-password"

# --- The webmail ----------------------------------------------------------------------------------

step "Webmail"
# The webmail reaches mox's ManageSieve as it reaches IMAP and submission: plain, on loopback.
SIEVE_YAML="  sieve: {host: \"$MAIL_HOST\", port: 4190, tls: \"none\"}"
hosts_yaml=$(for host in $ADMIN_HOSTS; do printf '"%s", ' "$host"; done | sed 's/, $//')
config_changed=
yaml_written=
if [ -f "$DIR/config/imapio.yaml" ]; then
	say "imapio.yaml kept"
	# A host added on this run goes into the admin app's list, the only line a re-run may change.
	if [ -n "$ADMIN_HOSTS" ] && ! grep -qxF "  hosts: [$hosts_yaml]" "$DIR/config/imapio.yaml"; then
		if grep -q '^admin:$' "$DIR/config/imapio.yaml"; then
			sed -i "/^admin:\$/,/^[^ ]/ s|^  hosts: .*|  hosts: [$hosts_yaml]|" "$DIR/config/imapio.yaml"
		else
			printf '\nadmin:\n  hosts: [%s]\n' "$hosts_yaml" >>"$DIR/config/imapio.yaml"
		fi
		grep -qxF "  hosts: [$hosts_yaml]" "$DIR/config/imapio.yaml" ||
			die "could not set admin.hosts in $DIR/config/imapio.yaml; set it to [$hosts_yaml] by hand"
		config_changed=1
		say "imapio.yaml: admin hosts now $ADMIN_HOSTS"
	fi
else
	cat >"$DIR/config/imapio.yaml" <<EOF
# Written once by install.sh. Every key: docs/hosting/configuration.md in the webmail repository.
# Edits apply when the webmail restarts.

# Who may sign in. Add each domain you create in the dashboard.
signin:
  allow: ["$DOMAIN"]

# The address people open, for the links Imapio mails.
webmail: "https://$MAIL_HOST"

# mox, on this machine's loopback interface. The webmail container maps the mail host's name to
# 127.0.0.1, since mox answers its admin interface only to its own name, localhost or an address.
bundled:
  imap:  {host: "$MAIL_HOST", port: 143, tls: "none"}
  smtp:  {host: "$MAIL_HOST", port: 587, tls: "none"}
  admin: "http://$MAIL_HOST:1080/admin/"
  adminPasswordFile: mox-admin-password

# mox forwards the web requests from loopback and passes the client's address along.
trustProxy: ["127.0.0.1/32"]
EOF
	if [ -n "$ADMIN_HOSTS" ]; then
		cat >>"$DIR/config/imapio.yaml" <<EOF

# The admin app's addresses: the dashboard, for administrators only. Any host names, on any domain.
# Once they are changed in the admin app, its list wins.
admin:
  hosts: [$hosts_yaml]
EOF
	fi
	chown 65532:65532 "$DIR/config/imapio.yaml"
	chmod 400 "$DIR/config/imapio.yaml"
	say "imapio.yaml written"
	yaml_written=1
fi
# mox's ManageSieve, when mox offers it, goes into the bundled block after its smtp line: on a new
# install as on a re-run after mox gained it.
if [ -n "$SIEVE" ] && ! grep -q '^  sieve:' "$DIR/config/imapio.yaml"; then
	sed -i "/^bundled:\$/,/^[^ ]/ s|^\(  smtp: .*\)\$|\1\n$SIEVE_YAML|" "$DIR/config/imapio.yaml"
	grep -qxF "$SIEVE_YAML" "$DIR/config/imapio.yaml" ||
		die "could not add ManageSieve to $DIR/config/imapio.yaml; add this line to bundled by hand: $SIEVE_YAML"
	chown 65532:65532 "$DIR/config/imapio.yaml"
	chmod 400 "$DIR/config/imapio.yaml"
	# A running webmail reads it at its restart below; a new one at its first start.
	[ -n "$yaml_written" ] || config_changed=1
	say "imapio.yaml: filters and auto-reply through mox's ManageSieve"
fi

# --- Start ----------------------------------------------------------------------------------------

step "Start"
compose up -d --remove-orphans

# $1 what is awaited, then the command that succeeds once it is there. Two minutes at most.
await() {
	what=$1
	shift
	tries=0
	until "$@" >/dev/null 2>&1; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || die "$what did not start; see: $ENGINE compose -f $DIR/compose.yaml logs"
		sleep 2
	done
}
await "mox" compose exec -T mox mox config account list
await "the webmail" compose exec -T mox wget -q -O /dev/null http://127.0.0.1:8090/healthz
# The webmail reads its operator file at start.
if [ -n "$config_changed" ]; then
	compose restart backend >/dev/null
	await "the webmail" compose exec -T mox wget -q -O /dev/null http://127.0.0.1:8090/healthz
fi
say "mox and the webmail are running"

# The first mailbox's password, for an administrator named outright: set once, shown once, never
# stored here.
first_password=
if [ -n "$ADMIN" ] && ! [ -f "$DIR/.first-mailbox" ]; then
	first_password=$(rand_hex 12)
	printf '%s\n' "$first_password" | compose exec -T mox mox setaccountpassword "$ADMIN" >/dev/null
	date -u >"$DIR/.first-mailbox"
	say "Password set for $ADMIN"
fi

# Whether the browser setup is still to do, as the webmail says. It writes a new one-time code to its
# keys folder at every start until setup finishes, and removes it then; it answers only once that is
# done, so the file read after this is the running webmail's.
setup_state=$(compose exec -T mox wget -q -O - http://127.0.0.1:8090/api/v1/setup 2>/dev/null) ||
	die "the webmail did not say whether setup is done; see: $ENGINE compose -f $DIR/compose.yaml logs backend"
setup_code=
case $setup_state in
*'"needed":true'*)
	[ -s "$DIR/keys/setup-code" ] ||
		die "the webmail wrote no setup code; it is in its log: $ENGINE compose -f $DIR/compose.yaml logs backend"
	setup_code=$(tr -d '[:space:]' <"$DIR/keys/setup-code")
	;;
esac

# The admin app's hosts as mox serves them: the install's, and those set in the admin app since.
WEB_ADMIN_HOSTS=$(sed -n 's/^[[:space:]]*LogName: imapio-admin-//p' "$MOXCONF/domains.conf" | tr '\n' ' ')

# --- What to do next ------------------------------------------------------------------------------

step "DNS records"
say "Set these at your DNS provider. Reverse DNS (PTR) of each address must be $MAIL_HOST; your server"
say "provider sets that, not your DNS provider."
say ""
say "BEGIN DNS RECORDS"
for host in "$MAIL_HOST" $WEB_ADMIN_HOSTS; do
	for ip in ${PUBLIC_IP:-$IPS}; do
		case $ip in
		*:*) say "$host.                    AAAA $ip" ;;
		*) say "$host.                    A $ip" ;;
		esac
	done
done
compose exec -T mox mox config dnsrecords "$DOMAIN" ||
	say "; mox could not print the records now; run: $ENGINE compose -f $DIR/compose.yaml exec mox mox config dnsrecords $DOMAIN"
say "END DNS RECORDS"

step "Done"
say "Webmail:        https://$MAIL_HOST (once the records are set)"
for host in $WEB_ADMIN_HOSTS; do say "Admin app:      https://$host"; done
if [ -n "$setup_code" ]; then
	say "Set up:         https://$MAIL_HOST/setup?code=$setup_code"
	say "Open it once the records are set. The link is for one setup: it stops working when setup is"
	say "finished, and a restart replaces its code (run install.sh again to see the new one)."
elif [ -n "$ADMIN" ]; then
	say "Administrator:  $ADMIN"
	if [ -n "$first_password" ]; then
		say "Password:       $first_password"
		say "This password is shown only now. Sign in and change it in Settings."
	else
		say "Password:       unchanged"
	fi
else
	say "Setup is finished. Administrators sign in to the admin app with their mailbox address."
fi
