#!/bin/sh
# Proves install.sh end to end on a simulated internet (test/compose.yaml): two fresh servers install
# from nothing, their printed records go into the DNS, Pebble issues the certificates, the server under
# test is set up through its printed setup link as a browser would (the first administrator, who may sign
# in, the admin app's addresses), the administrator adds a mailbox through the dashboard's API, mail goes
# out and comes back signed, filters, the auto-reply and forwarding set through the webmail act on mail
# from outside, web sites that were on the server before keep working through mox (a forward to a
# service on the server's loopback and redirects), and a second run of the install upgrades without
# losing anything. The other server
# installs unattended, with --admin, first with upstream mox and then, on its re-run, with Imapio's mox,
# which turns ManageSieve on. A third server runs Imapio's webmail on its own (the previous release, with
# its Postgres, keys and an operator file with a brand), signed in to the other two's mailboxes, and moves
# into a new install with --webmail-from: its person signs in with the same password, a mailbox's stored
# password still opens, the brand shows, setup is not offered, and the old webmail's data is untouched.
# Everything is torn down at the end; KEEP=1 keeps it.
#
# Needs Docker with the compose plugin, the webmail image in $WEBMAIL_IMAGE (default imapio-webmail:dev;
# `make webmail-image` builds it) and Imapio's mox in $MOX_IMAGE (default imapio-mox:sieve; `make
# mox-image` builds it). Internet is needed only to pull missing images. The old webmail is
# $OLD_WEBMAIL_IMAGE (default the webmail's previous release from ghcr.io), or $WEBMAIL_IMAGE when that
# can't be pulled.

set -eu

TEST=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$TEST")
WORK=$TEST/work
WEBMAIL_IMAGE=${WEBMAIL_IMAGE:-imapio-webmail:dev}
MOX_IMAGE=${MOX_IMAGE:-imapio-mox:sieve}
OLD_WEBMAIL_IMAGE=${OLD_WEBMAIL_IMAGE:-ghcr.io/imapio/webmail:0.5.0}

pin() { sed -n "s/^$1=//p" "$ROOT/install.sh"; }
UPSTREAM_MOX_IMAGE=$(pin MOX_IMAGE_PIN)
POSTGRES_IMAGE=$(pin POSTGRES_IMAGE_PIN)
# The client's image also runs the web site that was on the server before the install.
SITE_IMAGE=$(sed -n 's/^    image: \(python:.*\)$/\1/p' "$TEST/compose.yaml")

START=$(date +%s)
SUMMARY=

sim() { docker compose -f "$TEST/compose.yaml" "$@"; }
client() { sim run --rm -T client "$@"; }
# The client's API calls go to host $1 instead of the webmail's.
client_at() {
	host=$1
	shift
	sim run --rm -T -e WEBMAIL_HOST="$host" client "$@"
}
elapsed() { echo $(($(date +%s) - START)); }
log() { printf '\n[%4ss] %s\n' "$(elapsed)" "$*"; }
pass() {
	printf '[%4ss] PASS %s\n' "$(elapsed)" "$*"
	SUMMARY="${SUMMARY}[$(elapsed)s] PASS $*
"
}
die() {
	printf '[%4ss] FAIL %s\n' "$(elapsed)" "$*" >&2
	exit 1
}

cleanup() {
	status=$?
	if [ "$status" -ne 0 ]; then
		log "Logs of the install under test"
		sim exec -T server sh -c 'cd /opt/imapio 2>/dev/null && docker compose logs --tail 60 mox backend' ||
			log "no install logs to show"
	fi
	if [ -n "${KEEP:-}" ]; then
		log "KEEP is set: the simulation is still running (docker compose -f $TEST/compose.yaml down -v)"
	else
		log "Teardown"
		sim --profile tools down -v --remove-orphans || log "teardown failed; run: docker compose -f $TEST/compose.yaml down -v"
		rm -rf "$WORK"
	fi
	printf '\n%s' "$SUMMARY"
	if [ "$status" -eq 0 ]; then
		printf 'All passed in %ss\n' "$(elapsed)"
	else
		printf 'FAILED after %ss\n' "$(elapsed)"
	fi
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- The zones ------------------------------------------------------------------------------------

SERIAL=1

# Writes zone $1 from its records file, with a new serial so CoreDNS reloads it.
write_zone() {
	SERIAL=$((SERIAL + 1))
	{
		printf '%s %s.\n%s 60\n' "\$ORIGIN" "$1" "\$TTL"
		printf '@ IN SOA ns.sim. hostmaster.sim. %s 60 60 600 60\n@ IN NS ns.sim.\n' "$SERIAL"
		cat "$WORK/zones/$1.records"
	} >"$WORK/zones/db.$1"
}

# Waits until the DNS answers $2 for name $1 (a dig through the client's resolver).
await_dns() {
	tries=0
	until client_has "$1" "$2"; do
		tries=$((tries + 1))
		[ "$tries" -lt 30 ] || die "DNS did not serve $1"
		sleep 1
	done
}
client_has() {
	sim run --rm -T --entrypoint python client -c \
		"import socket,sys; sys.exit(0 if '$2' in socket.gethostbyname_ex('$1')[2] else 1)" >/dev/null 2>&1
}

# --- Preflight ------------------------------------------------------------------------------------

log "Preflight"
docker compose version >/dev/null || die "docker compose is needed"
docker image inspect "$WEBMAIL_IMAGE" >/dev/null 2>&1 ||
	die "no $WEBMAIL_IMAGE image; build it with: make webmail-image WEBMAIL_SRC=../imapio"
docker image inspect "$MOX_IMAGE" >/dev/null 2>&1 ||
	die "no $MOX_IMAGE image; build it with: make mox-image MOX_SRC=../imapio-mox"
for image in "$UPSTREAM_MOX_IMAGE" "$POSTGRES_IMAGE" "$SITE_IMAGE"; do
	docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
done
if ! docker image inspect "$OLD_WEBMAIL_IMAGE" >/dev/null 2>&1 && ! docker pull "$OLD_WEBMAIL_IMAGE"; then
	log "$OLD_WEBMAIL_IMAGE can't be pulled; the old webmail runs $WEBMAIL_IMAGE"
	OLD_WEBMAIL_IMAGE=$WEBMAIL_IMAGE
fi
sim --profile tools down -v --remove-orphans >/dev/null 2>&1 || log "nothing left from an earlier run"
rm -rf "$WORK"
mkdir -p "$WORK/zones"

cat >"$WORK/zones/Corefile" <<'EOF'
example.com {
	file /zones/db.example.com {
		reload 1s
	}
	errors
}
example.org {
	file /zones/db.example.org {
		reload 1s
	}
	errors
}
example.net {
	file /zones/db.example.net {
		reload 1s
	}
	errors
}
. {
	hosts {
		192.0.2.40 pebble
	}
	errors
}
2.0.192.in-addr.arpa {
	file /zones/db.2.0.192.in-addr.arpa {
		reload 1s
	}
	errors
}
EOF
# Before the install, as an operator would: the mail hosts have names, and their providers have set
# reverse DNS.
printf 'mail IN A 192.0.2.10\n' >"$WORK/zones/example.com.records"
printf 'mail IN A 192.0.2.20\n' >"$WORK/zones/example.org.records"
# Another domain, a client's own, holding an admin host and nothing else until the install's records.
: >"$WORK/zones/example.net.records"
printf '10 IN PTR mail.example.com.\n20 IN PTR mail.example.org.\n' >"$WORK/zones/2.0.192.in-addr.arpa.records"
for zone in example.com example.org example.net 2.0.192.in-addr.arpa; do write_zone "$zone"; done

# --- The simulated internet -----------------------------------------------------------------------

log "Starting DNS, Pebble and three fresh servers"
sim up -d dns pebble server outside moved
for box in server outside moved; do
	tries=0
	until sim exec -T "$box" docker info >/dev/null 2>&1; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || die "$box's engine did not start"
		sleep 1
	done
done
await_dns mail.example.com 192.0.2.10
pass "simulated internet up"

log "Loading the images into the servers (they have no internet)"
docker save -o "$WORK/images.tar" "$MOX_IMAGE" "$UPSTREAM_MOX_IMAGE" "$POSTGRES_IMAGE" "$WEBMAIL_IMAGE" "$SITE_IMAGE"
for box in server outside moved; do sim exec -T "$box" docker load -i /work/images.tar; done
rm -f "$WORK/images.tar"
if [ "$OLD_WEBMAIL_IMAGE" != "$WEBMAIL_IMAGE" ]; then
	docker save -o "$WORK/old-webmail.tar" "$OLD_WEBMAIL_IMAGE"
	sim exec -T moved docker load -i /work/old-webmail.tar
	rm -f "$WORK/old-webmail.tar"
fi

log "Starting the web site already on the server under test"
# As an existing webmail is in production: a container listening on the server's loopback only.
sim exec -T server docker run -d --name existing-site --network host --restart unless-stopped \
	-v /src/test/site.py:/site.py:ro "$SITE_IMAGE" python /site.py 8888 >/dev/null
tries=0
until sim exec -T server wget -q -O /dev/null http://127.0.0.1:8888/; do
	tries=$((tries + 1))
	[ "$tries" -lt 30 ] || die "the existing site did not start"
	sleep 1
done
pass "existing site up on the server's loopback, port 8888"

log "Trusting Pebble"
# Pebble's own certificate, then the root it issues from, which it makes anew at every start.
sim cp pebble:/test/certs/pebble.minica.pem "$WORK/minica.pem"
client fetch https://pebble:15000/roots/0 --cafile /work/minica.pem >"$WORK/pebble-root.pem"
cat "$WORK/minica.pem" "$WORK/pebble-root.pem" >"$WORK/ca.pem"
pass "test CA trusted"

# --- 1. Install from nothing ----------------------------------------------------------------------

# Runs install.sh on server $1, with the remaining arguments, and keeps its output in work/$1-$2.log.
# It runs the mox image in $INSTALL_MOX_IMAGE, Imapio's unless set.
install() {
	box=$1
	run=$2
	status=0
	port25=$3
	shift 3
	sim exec -T \
		-e IMAPIO_ACME_DIRECTORY=https://pebble:14000/dir \
		-e IMAPIO_EXTRA_CA=/work/ca.pem \
		-e IMAPIO_WEBMAIL_IMAGE="$WEBMAIL_IMAGE" \
		-e IMAPIO_MOX_IMAGE="${INSTALL_MOX_IMAGE:-$MOX_IMAGE}" \
		-e IMAPIO_PORT25_CHECK="$port25" \
		"$box" sh /src/install.sh --yes "$@" >"$WORK/$box-$run.log" 2>&1 || status=$?
	cat "$WORK/$box-$run.log"
	[ "${status:-0}" -eq 0 ] || die "install.sh on $box failed ($status)"
}
# Runs install.sh on server $1 with the remaining arguments and requires it to stop, saying $2.
refused() {
	box=$1
	want=$2
	shift 2
	if sim exec -T "$box" sh /src/install.sh --yes "$@" >"$WORK/refused.log" 2>&1; then
		cat "$WORK/refused.log"
		die "install.sh on $box took: $*"
	fi
	grep -qF -- "$want" "$WORK/refused.log" || {
		cat "$WORK/refused.log"
		die "install.sh on $box refused $*, but not saying: $want"
	}
}
records() { sed -n '/^BEGIN DNS RECORDS$/,/^END DNS RECORDS$/p' "$1" | sed '1d;$d'; }
# The server's printed records split by zone: the admin hosts on example.net go to theirs.
set_server_records() {
	records "$1" | awk '$1 !~ /\.example\.net\.$/' >"$WORK/zones/example.com.records"
	records "$1" | awk '$1 ~ /\.example\.net\.$/' >"$WORK/zones/example.net.records"
	write_zone example.com
	write_zone example.net
}
password() { sed -n 's/^Password: *//p' "$1"; }
setup_code() { sed -n 's|^Set up: *https://mail\.example\.com/setup?code=||p' "$1"; }
# Adds name $1 with address $2 to zone $3's records, as the operator does for an admin host.
add_record() {
	printf '%s. IN A %s\n' "$1" "$2" >>"$WORK/zones/$3.records"
	write_zone "$3"
}

log "Installing example.org on the outside server, unattended, with upstream mox"
INSTALL_MOX_IMAGE=$UPSTREAM_MOX_IMAGE install outside 1 192.0.2.10 --domain example.org --admin bob@example.org \
	--redirect www.example.org=https://example.net/
sim exec -T outside sh -c '! grep -q ManageSieve: /opt/imapio/mox/config/mox.conf && ! grep -q "^  sieve:" /opt/imapio/config/imapio.yaml' ||
	die "ManageSieve configured for a mox without it"
grep -q 'Outbound port 25: BLOCKED' "$WORK/outside-1.log" || die "a closed port 25 was not reported"
BOB_PASSWORD=$(password "$WORK/outside-1.log")
[ -n "$BOB_PASSWORD" ] || die "no one-time password printed for --admin"
! grep -q 'setup?code=' "$WORK/outside-1.log" || die "an unattended install printed a setup link"
pass "outside installed with --admin and upstream mox: one-time password, no setup link, no ManageSieve; closed port 25 reported and not fatal"

log "Refusing sites that would take the mail host or are not a plain URL"
refused server "mail.example.com is the mail host" --domain example.com --forward mail.example.com=http://127.0.0.1:8888
refused server "must start with http:// or https://" --domain example.com --forward webmail.example.net=ftp://127.0.0.1/
refused server "port 1080 is the mail server's" --domain example.com --forward webmail.example.net=http://127.0.0.1:1080
sim exec -T server sh -c '! test -e /opt/imapio' || die "a refused install wrote files"
pass "sites on the mail host, with a URL other than http or https, or on mox's admin port refused before anything is written"

log "Installing example.com on the server under test, with its domain and the sites already there"
install server 1 192.0.2.20 --domain example.com \
	--forward webmail.example.net=http://127.0.0.1:8888 --redirect www.example.com=https://example.org/
grep -q 'Outbound port 25: open' "$WORK/server-1.log" || die "the open port 25 was not found"
grep -q 'Reverse DNS of 192.0.2.10: mail.example.com (matches)' "$WORK/server-1.log" || die "reverse DNS not checked"
SETUP_CODE=$(setup_code "$WORK/server-1.log")
[ -n "$SETUP_CODE" ] || die "no setup link printed"
[ -z "$(password "$WORK/server-1.log")" ] || die "a password was printed without --admin"
sim exec -T server sh -c '! grep -q "^IMAPIO_BOOTSTRAP_ADMIN_EMAIL=" /opt/imapio/.env' ||
	die "the install named an administrator without --admin"
[ "$(sim exec -T server cat /opt/imapio/keys/setup-code | tr -d '[:space:]')" = "$SETUP_CODE" ] ||
	die "the printed code is not the webmail's"
grep -q '^Site: *https://webmail.example.net (forward to http://127.0.0.1:8888/)$' "$WORK/server-1.log" ||
	die "the forwarded site is not listed"
sim exec -T server grep -qx 'redirect www.example.com https://example.org/' /opt/imapio/sites.conf ||
	die "the redirect is not in sites.conf"
pass "server installed from its domain and two sites; port 25 and reverse DNS reported; setup link printed"

# --- 2. The printed records, and certificates -----------------------------------------------------

log "Setting the printed records"
set_server_records "$WORK/server-1.log"
records "$WORK/outside-1.log" >"$WORK/zones/example.org.records"
grep -q '_domainkey.example.com.' "$WORK/zones/example.com.records" || die "no DKIM record printed"
write_zone example.org
await_dns mta-sts.example.com 192.0.2.10
await_dns admin.example.org 192.0.2.20
await_dns mta-sts.example.org 192.0.2.20
pass "records from mox set in DNS"

log "Waiting for certificates from Pebble"
client wait-https \
	https://mail.example.com/healthz https://mta-sts.example.com/.well-known/mta-sts.txt \
	https://mail.example.org/healthz https://mta-sts.example.org/.well-known/mta-sts.txt \
	https://admin.example.org/healthz
pass "certificates issued for the mail hosts and the unattended admin host; the backend answers over HTTPS"

log "Checking which app each host serves"
client title https://mail.example.org/ "Imapio"
client title https://admin.example.org/ "Imapio administration"
# Until setup finishes, every host opens the admin app's setup.
client title "https://mail.example.com/setup?code=$SETUP_CODE" "Imapio administration"
pass "the setup link opens the admin app; the unattended install serves the webmail and the admin app"

log "Checking the sites that were on the server before"
client site https://webmail.example.net/inbox "existing site"
client redirect "https://www.example.com/some/page?x=1" "https://example.org/some/page?x=1"
pass "webmail.example.net: valid certificate, forwarded to the site on the server's loopback with its Host and the client's address in X-Forwarded-For; www.example.com redirects to example.org keeping the path"

log "Checking that only mox faces the network"
# The admin and account interfaces, plain IMAP and submission, the webmail and the database.
client closed mail.example.com 1080 143 587 8090 5432
pass "admin interface, plain mail ports, webmail and database closed from outside"
client sieve-starttls mail.example.com
pass "ManageSieve answers from outside on 4190, with STARTTLS and a valid certificate"

# --- 3. Setup in the browser ----------------------------------------------------------------------

log "Setting up through the link, as a browser does"
client setup-refused
ADMIN_PASSWORD=sim-$(date +%s)-admin
TOKEN=$(client setup "$SETUP_CODE" admin@example.com "$ADMIN_PASSWORD")
client setup-step signin
client put-setting "$TOKEN" signIn '{"allow": ["example.com"], "block": []}'
client setup-step hosts
client put-setting "$TOKEN" adminHosts '{"hosts": ["admin.example.com", "manage.example.net"]}'
client setup-step brand
pass "setup refused without the code; code, bundled server, first administrator, sign-in and admin hosts set"

log "The admin hosts set in setup get their records, certificates and the admin app"
add_record admin.example.com 192.0.2.10 example.com
add_record manage.example.net 192.0.2.10 example.net
await_dns admin.example.com 192.0.2.10
await_dns manage.example.net 192.0.2.10
client wait-https https://admin.example.com/healthz https://manage.example.net/healthz
client title https://admin.example.com/ "Imapio administration"
client title https://manage.example.net/ "Imapio administration"
pass "admin.example.com and manage.example.net got certificates through mox and serve the admin app"

log "Finishing setup"
client finish-setup "$TOKEN"
client setup-closed "$SETUP_CODE"
sim exec -T server sh -c '! test -e /opt/imapio/keys/setup-code' || die "the setup code file outlived setup"
client title https://mail.example.com/ "Imapio"
client title https://admin.example.com/ "Imapio administration"
pass "setup finished: the code answers 404, its file is gone, the mail host serves the webmail again"

# --- 3 and 4. The dashboard -----------------------------------------------------------------------

log "Signing in as the administrator on an admin host and adding alice@example.com"
# The access token from setup is the mail host's; an administrator signs in at the admin host.
TOKEN=$(client_at admin.example.com login admin@example.com "$ADMIN_PASSWORD")
ALICE_PASSWORD=sim-$(date +%s)-alice
client_at admin.example.com add-mailbox "$TOKEN" alice@example.com "$ALICE_PASSWORD"
client_at admin.example.com mailboxes "$TOKEN" example.com | grep -qx alice@example.com || die "alice is not listed"
pass "administrator signed in on admin.example.com; alice@example.com added through the admin API there"

log "Signing in as alice on the admin hosts and on the webmail"
client_at admin.example.com login-refused alice@example.com "$ALICE_PASSWORD"
client_at manage.example.net login-refused alice@example.com "$ALICE_PASSWORD"
client login alice@example.com "$ALICE_PASSWORD" >/dev/null
pass "alice refused with 403 administrator_required on both admin hosts; signs in to the webmail"

# --- 5 and 6. Mail out and in ---------------------------------------------------------------------

OUT_SUBJECT="sim out $(date +%s)"
IN_SUBJECT="sim in $(date +%s)"

log "Mail from alice to the outside"
client send mail.example.com alice@example.com "$ALICE_PASSWORD" bob@example.org "$OUT_SUBJECT"
client expect mail.example.org bob@example.org "$BOB_PASSWORD" "$OUT_SUBJECT" example.com
pass "mail out arrived with DKIM, SPF and DMARC passing"

log "Mail from the outside to alice"
client send mail.example.org bob@example.org "$BOB_PASSWORD" alice@example.com "$IN_SUBJECT"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "$IN_SUBJECT" example.org
pass "mail in arrived with DKIM, SPF and DMARC passing"

# --- Filters, auto-reply and forwarding ----------------------------------------------------------

STAMP=$(date +%s)
ALICE_TOKEN=$(client login alice@example.com "$ALICE_PASSWORD")
client filters-available "$ALICE_TOKEN"

log "Filters set through the webmail: receipts to a folder, a forward to the outside"
client set-filters "$ALICE_TOKEN" '{"rules": [
	{"id": "r1", "name": "Receipts", "on": true, "match": "all",
	 "conditions": [{"field": "subject", "op": "contains", "value": "sim receipt"}],
	 "actions": [{"type": "move", "folder": "Receipts"}]},
	{"id": "r2", "name": "Forward", "on": true, "match": "all",
	 "conditions": [{"field": "subject", "op": "contains", "value": "sim forward"}],
	 "actions": [{"type": "forward", "address": "bob@example.org"}]}]}'
client filter-delivery "$ALICE_TOKEN" alice@example.com "$ALICE_PASSWORD" Receipts \
	mail.example.org bob@example.org "$BOB_PASSWORD" "sim receipt $STAMP" "sim hello $STAMP"
pass "a message from outside filed in Receipts at delivery, never in the inbox, no new mail event for the inbox; an unfiltered one raised one"

log "Forwarding to the outside"
client send mail.example.org bob@example.org "$BOB_PASSWORD" alice@example.com "sim forward $STAMP"
client expect mail.example.org bob@example.org "$BOB_PASSWORD" "sim forward $STAMP" example.org
pass "a forwarded message reached the outside mailbox with its DKIM signature still valid"

log "The auto-reply"
client set-auto-reply "$ALICE_TOKEN" "{\"on\": true, \"subject\": \"Away $STAMP\", \"body\": \"Back on Monday.\", \"days\": 7}"
client send mail.example.org bob@example.org "$BOB_PASSWORD" alice@example.com "sim question $STAMP"
client expect mail.example.org bob@example.org "$BOB_PASSWORD" "Away $STAMP" example.com
client send mail.example.org bob@example.org "$BOB_PASSWORD" alice@example.com "sim question again $STAMP"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "sim question again $STAMP"
client count mail.example.org bob@example.org "$BOB_PASSWORD" "Away $STAMP" 1 20
client set-auto-reply "$ALICE_TOKEN" "{\"on\": false, \"subject\": \"Away $STAMP\", \"body\": \"Back on Monday.\", \"days\": 7}"
pass "the auto-reply reached the outside mailbox once for two messages, signed for example.com"

# --- 7. Upgrade -----------------------------------------------------------------------------------

# Every file the install generated, the database excepted: mox's domains.conf changed when alice and
# the admin hosts were added, and must not change again now.
GENERATED='.env sites.conf config/imapio.yaml config/mox-admin-password keys/keyset.json mox/config/mox.conf mox/config/domains.conf mox/config/adminpasswd mox/config/dkim/*'
fingerprint() { sim exec -T server sh -c "cd /opt/imapio && sha256sum $GENERATED"; }

log "Running the install again (the upgrade)"
fingerprint >"$WORK/before.sum"
install server 2 192.0.2.20
fingerprint >"$WORK/after.sum"
diff "$WORK/before.sum" "$WORK/after.sum" || die "the upgrade rewrote generated files"
! grep -q 'setup?code=' "$WORK/server-2.log" || die "the upgrade printed a setup code after setup"
grep -q '^Setup is finished' "$WORK/server-2.log" || die "the upgrade did not say how to sign in"
grep -q '^Admin app: *https://manage.example.net$' "$WORK/server-2.log" || die "the upgrade lost the admin hosts"
grep -q '^Site: *https://www.example.com (redirect to https://example.org/)$' "$WORK/server-2.log" ||
	die "the upgrade lost the sites"
pass "upgrade kept every generated file, sites.conf among them; no setup code printed; sign-in, the admin hosts and the sites shown"

# The upgrade's records include the admin hosts set in the admin app, so setting them keeps them.
set_server_records "$WORK/server-2.log"
await_dns manage.example.net 192.0.2.10
TOKEN=$(client_at manage.example.net login admin@example.com "$ADMIN_PASSWORD")
client_at manage.example.net mailboxes "$TOKEN" example.com | grep -qx alice@example.com ||
	die "alice is gone after the upgrade"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "$IN_SUBJECT"
client_at admin.example.com login-refused alice@example.com "$ALICE_PASSWORD"
client site https://webmail.example.net/ "existing site"
pass "after the upgrade: administrator still administrator, alice and her mail still there, the site still forwarded"

refused outside "admin.example.org is an admin host" --forward admin.example.org=http://127.0.0.1:8888
refused outside "console.example.org is an admin host" --admin-host console.example.org --redirect console.example.org=https://example.net/
pass "a site on an admin host refused, given before or with the host"

log "Running the unattended install again with one more admin host and sites, now with Imapio's mox"
install outside 2 192.0.2.10 --admin-host console.example.org \
	--redirect www.example.org=https://example.net/welcome --redirect old.example.org=https://example.org/
sim exec -T outside sh -c 'grep -q "ManageSieve:" /opt/imapio/mox/config/mox.conf && grep -q "^  sieve:" /opt/imapio/config/imapio.yaml' ||
	die "the upgrade to a mox with ManageSieve did not turn it on"
sim exec -T outside grep -qF '"console.example.org"' /opt/imapio/config/imapio.yaml ||
	die "the new admin host is not in imapio.yaml"
grep -q '^Password: *unchanged' "$WORK/outside-2.log" || die "adding an admin host changed the password"
records "$WORK/outside-2.log" >"$WORK/zones/example.org.records"
write_zone example.org
await_dns console.example.org 192.0.2.20
client wait-https https://console.example.org/healthz
client title https://console.example.org/ "Imapio administration"
client title https://admin.example.org/ "Imapio administration"
client_at console.example.org login bob@example.org "$BOB_PASSWORD" >/dev/null
pass "an admin host added on a re-run gets its record, certificate and the admin app; the others stay"
client_at mail.example.org filters-available "$(client_at mail.example.org login bob@example.org "$BOB_PASSWORD")"
pass "the re-run with Imapio's mox turned ManageSieve on, and the webmail offers filters and auto-reply"
await_dns old.example.org 192.0.2.20
client redirect https://www.example.org/anything https://example.net/welcome
client redirect "https://old.example.org/a/b?c=1" "https://example.org/a/b?c=1"
[ "$(sim exec -T outside grep -c '^redirect ' /opt/imapio/sites.conf)" = 2 ] || die "sites.conf does not hold both redirects"
pass "the re-run changed www.example.org's redirect to a page and added old.example.org's; both have certificates"

# --- A webmail moved in --------------------------------------------------------------------------

OLD=/srv/webmail
moved() { sim exec -T moved "$@"; }
# Compose for the old webmail, from its folder, as its operator runs it.
old_stack() { moved sh -c "cd $OLD && docker compose -f compose.prod.yaml --env-file .env.prod $*"; }
# The test client inside the moved server, at the old webmail's plain loopback port.
old_client() {
	moved docker run --rm --network host -e CA_FILE=/work/ca.pem -e WEBMAIL_HOST=old \
		-e WEBMAIL_BASE=http://127.0.0.1:8090 -v /src/test/client.py:/client.py:ro -v /work:/work \
		"$SITE_IMAGE" python /client.py "$@"
}
# What the old webmail keeps: its files and every row of its database.
old_fingerprint() {
	moved sh -c "cd $OLD && sha256sum .env.prod keys/keyset.json config/imapio.yaml config/brands/example-org.svg &&
		docker compose -f compose.prod.yaml --env-file .env.prod exec -T postgres pg_dump -U webmail -d webmail --data-only | sha256sum"
}

log "Starting the webmail on its own on the moved server ($OLD_WEBMAIL_IMAGE), with the other two's mailboxes"
# Its mailboxes' TLS ports, in plain on this server: the install's webmail trusts no test CA.
moved docker run -d --name relay --network host --restart unless-stopped \
	-v /src/test/relay.py:/relay.py:ro -v /work/ca.pem:/ca.pem:ro "$SITE_IMAGE" python /relay.py /ca.pem \
	10143=mail.example.org:993 10465=mail.example.org:465 10144=mail.example.com:993 10466=mail.example.com:465 >/dev/null
moved mkdir -p "$OLD/config/brands" "$OLD/keys"
moved cp /src/test/old-webmail/compose.prod.yaml "$OLD/"
moved cp /src/test/old-webmail/imapio.yaml "$OLD/config/"
moved cp /src/test/old-webmail/example-org.svg "$OLD/config/brands/"
moved chown 65532:65532 "$OLD/keys"
OLD_DB_PASSWORD=sim-$(date +%s)-db
cat >"$WORK/old.env" <<EOF
IMAPIO_IMAGE=${OLD_WEBMAIL_IMAGE%:*}
IMAPIO_VERSION=${OLD_WEBMAIL_IMAGE##*:}
POSTGRES_IMAGE=$POSTGRES_IMAGE
POSTGRES_USER=webmail
POSTGRES_DB=webmail
POSTGRES_PASSWORD=$OLD_DB_PASSWORD
IMAPIO_DATABASE_URL=postgres://webmail:$OLD_DB_PASSWORD@postgres:5432/webmail?sslmode=disable
IMAPIO_MASTER_KEY=$(head -c 32 /dev/urandom | base64)
IMAPIO_COOKIE_SECURE=false
IMAPIO_BOOTSTRAP_ADMIN_EMAIL=bob@example.org
EOF
moved cp /work/old.env "$OLD/.env.prod"
rm "$WORK/old.env"
old_stack run --rm keys init --out /etc/imapio-keys/keyset.json
old_stack up -d
tries=0
until moved wget -q -O /dev/null http://127.0.0.1:8090/healthz; do
	tries=$((tries + 1))
	[ "$tries" -lt 60 ] || die "the old webmail did not start"
	sleep 2
done
OLD_TOKEN=$(old_client login bob@example.org "$BOB_PASSWORD")
old_client add-account "$OLD_TOKEN" alice@example.com "$ALICE_PASSWORD"
old_client account-opens "$OLD_TOKEN" alice@example.com
pass "old webmail up on its own: bob@example.org signed in, alice@example.com added with her stored password"

log "Moving it into a new install of example.net"
refused moved "the webmail in $OLD is still running" --domain example.net --webmail-from "$OLD"
old_stack stop backend
old_fingerprint >"$WORK/old-before.sum"
refused moved "--admin and --webmail-from don't go together" --domain example.net --webmail-from "$OLD" --admin bob@example.net
moved sh -c '! test -e /opt/imapio' || die "a refused move wrote files"
install moved 1 192.0.2.10 --domain example.net --webmail-from "$OLD"
! grep -q 'setup?code=' "$WORK/moved-1.log" || die "the move printed a setup link"
grep -q '^Setup is finished' "$WORK/moved-1.log" || die "the move did not say setup is finished"
grep -q '^Database: 1 people, 2 mailboxes, 1 administrators$' "$WORK/moved-1.log" || die "the move did not bring the database"
grep -q 'left out: the servers entry for example.net; .*, with that entry.s brand$' "$WORK/moved-1.log" ||
	die "the old entry for the install's own domain was not replaced"
grep -q 'carried: the servers entry for example.org$' "$WORK/moved-1.log" || die "example.org's entry was not carried"
grep -q '^Config: brands copied$' "$WORK/moved-1.log" || die "the brand files were not copied"
grep -q '^  example.net added to who may sign in$' "$WORK/moved-1.log" || die "example.net may not sign in"
[ "$(moved sh -c "grep -c 'host: \"mail.example.net\", port: 143' /opt/imapio/config/imapio.yaml")" = 2 ] ||
	die "example.net does not go to the install's mail server"
moved grep -q 'name: "Example Net Mail"' /opt/imapio/config/imapio.yaml || die "example.net's brand was lost"
moved cmp "$OLD/keys/keyset.json" /opt/imapio/keys/keyset.json || die "the keyset was not carried"
pass "moved in: database loaded and migrated, keyset and brand files copied, the operator file merged with example.net given to mox; no setup link"

log "Checking the moved webmail over HTTPS"
records "$WORK/moved-1.log" >>"$WORK/zones/example.net.records"
write_zone example.net
await_dns mail.example.net 192.0.2.30
await_dns admin.example.net 192.0.2.30
client wait-https https://mail.example.net/healthz https://admin.example.net/healthz
client_at mail.example.net setup-done
client_at mail.example.net brand bob@example.org "$BOB_PASSWORD" "Example Org Mail"
MOVED_TOKEN=$(client_at mail.example.net login bob@example.org "$BOB_PASSWORD")
client_at mail.example.net account-opens "$MOVED_TOKEN" alice@example.com
client_at admin.example.net login bob@example.org "$BOB_PASSWORD" >/dev/null
pass "bob signs in with the same password and is still administrator, on admin.example.net; alice's stored password opens her mailbox; the brand and its logo show"

old_fingerprint >"$WORK/old-after.sum"
diff "$WORK/old-before.sum" "$WORK/old-after.sum" || die "the move changed the old webmail's data"
pass "the old webmail's files and database are as they were"

# --- The admin secret never shows -----------------------------------------------------------------

log "Searching the logs for the mail server's admin password"
# grep -c prints the count whatever it finds; its exit status only says whether it was zero.
leaks=$(sim exec -T server sh -c \
	"cd /opt/imapio && docker compose logs --no-color >/tmp/logs 2>&1 && echo count=\$(grep -cF \"\$(cat config/mox-admin-password)\" /tmp/logs)")
[ "$leaks" = count=0 ] || die "the admin password search: $leaks"
pass "the admin password is in no log line"
