#!/bin/sh
# Proves install.sh end to end on a simulated internet (test/compose.yaml): two fresh servers install
# from nothing, their printed records go into the DNS, Pebble issues the certificates, the server under
# test is set up through its printed setup link as a browser would (the first administrator, who may sign
# in, the admin app's addresses), the administrator adds a mailbox through the dashboard's API, mail goes
# out and comes back signed, filters, the auto-reply and forwarding set through the webmail act on mail
# from outside, web sites that were on the server before keep working through mox (a forward to a
# service on the server's loopback and redirects), and a second run of the install upgrades without
# losing anything. The other server
# installs unattended, with --admin, first with upstream mox, then the previous release's webmail and mox,
# which turns ManageSieve on; it is then turned into an install made before the rename to Eigenpost (in
# /opt/imapio, with the old names), and its re-run, with the webmail and mox under test, takes it to the
# new names and signs its people in with tokens, nobody having to sign in again (or, with TOKENS set to
# nothing for a mox that takes tokens over TLS only, leaves their passwords alone). A third server is a production server before
# its move, from before the rename: Imapio's webmail on
# its own (the previous release, with its Postgres, keys and an operator file with a brand), signed in to
# the other two's mailboxes and to its own Stalwart's, which serves two domains, and a proxy holding 80
# and 443 in front of another webmail on loopback. It moves as the production runbook says: inbound
# stopped at Stalwart, the proxy stopped, the install with --webmail-from and the proxy's sites, the
# second domain added and both domains' mailboxes imported from Stalwart through the admin API with their
# filters, the alias made again and the records published. Then its people sign in with the same passwords, the
# mailboxes hold what Stalwart held, mail flows for both domains, the sites work, the old webmail's data is
# untouched; and the rollback brings mail back to Stalwart, timed.
# Everything is torn down at the end; KEEP=1 keeps it.
#
# Needs Docker with the compose plugin, the webmail image in $WEBMAIL_IMAGE (default eigenpost-webmail:dev;
# `make webmail-image` builds it) and Eigenpost's mox in $MOX_IMAGE (default eigenpost-mox:sieve; `make
# mox-image` builds it). With PINNED set (`make test-pinned`, as CI runs it), the defaults are instead the
# images that images/Dockerfile pins, as published. Internet is needed only to pull missing images. The
# old webmail is $OLD_WEBMAIL_IMAGE, a release from before the rename that reads the old IMAPIO_ names;
# the current webmail reads only the new ones, so it can't stand in.
#
# The simulated internet is the /24 network SIM_NET names by its first three octets (default 203.0.113,
# a documentation range, so no address in it belongs to anyone), in the compose project SIM_PROJECT
# (default eigenpost-sim), with its files in test/work/<project>. Two runs go side by side with a
# different SIM_NET and SIM_PROJECT each; SIM_NET must not overlap a Docker network already on the host.

set -eu

TEST=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$TEST")
SIM_NET=${SIM_NET:-203.0.113}
SIM_PROJECT=${SIM_PROJECT:-eigenpost-sim}
printf '%s' "$SIM_NET" | grep -Eqx '([0-9]{1,3}\.){2}[0-9]{1,3}' || {
	echo "SIM_NET must be a network's first three octets, such as 203.0.113" >&2
	exit 2
}
printf '%s' "$SIM_PROJECT" | grep -Eqx '[a-z0-9][a-z0-9_-]*' || {
	echo "SIM_PROJECT must be a compose project name: lowercase letters, digits, - and _" >&2
	exit 2
}
# The zone that holds the network's reverse DNS: its octets backwards.
REVERSE_ZONE=$(printf '%s' "$SIM_NET" | awk -F. '{ print $3 "." $2 "." $1 ".in-addr.arpa" }')
WORK=$TEST/work/$SIM_PROJECT
# test/compose.yaml reads both.
SIM_WORK=$WORK
export SIM_NET SIM_WORK
# The image install.sh pins under the name $1.
pin() { sed -n "s/^FROM \([^ ]*\) AS $1\$/\1/p" "$ROOT/images/Dockerfile"; }
if [ -n "${PINNED:-}" ]; then
	WEBMAIL_IMAGE=${WEBMAIL_IMAGE:-$(pin webmail)}
	MOX_IMAGE=${MOX_IMAGE:-$(pin mox)}
fi
WEBMAIL_IMAGE=${WEBMAIL_IMAGE:-eigenpost-webmail:dev}
MOX_IMAGE=${MOX_IMAGE:-eigenpost-mox:sieve}
# Releases from before the rename moved to ghcr.io/eigenpost/webmail under their old tags.
OLD_WEBMAIL_IMAGE=${OLD_WEBMAIL_IMAGE:-ghcr.io/eigenpost/webmail:0.5.0}

# Installs made before the pin moved to Eigenpost's mox ran upstream's; one server starts on it to prove
# the move.
UPSTREAM_MOX_IMAGE=r.xmox.nl/mox:v0.0.15
# What the release before this one pinned, which the upgrade starts from.
PREVIOUS_MOX_IMAGE=ghcr.io/eigenpost/mox:v0.0.15-eigenpost.1
PREVIOUS_WEBMAIL_IMAGE=ghcr.io/eigenpost/webmail:0.8.0
# Set to nothing for a mox that takes the webmail's sign-in tokens over TLS only: the install must then
# leave its identity service off, everywhere, and people sign in with passwords.
TOKENS=${TOKENS-1}
POSTGRES_IMAGE=$(pin postgres)
# The client's image also runs the web site that was on the server before the install.
SITE_IMAGE=$(sed -n 's/^    image: \(python:.*\)$/\1/p' "$TEST/compose.yaml")
# The moved server's old mail server, and the proxy in front of its web sites, as in production.
STALWART_IMAGE=stalwartlabs/stalwart:v0.16.14
PROXY_IMAGE=caddy:2.10.2-alpine

START=$(date +%s)
SUMMARY=

sim() { docker compose -p "$SIM_PROJECT" -f "$TEST/compose.yaml" "$@"; }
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
		sim exec -T server sh -c 'cd /opt/eigenpost 2>/dev/null && docker compose logs --tail 60 mox backend' ||
			log "no install logs to show"
	fi
	if [ -n "${KEEP:-}" ]; then
		log "KEEP is set: the simulation is still running (SIM_NET=$SIM_NET SIM_WORK=$WORK docker compose -p $SIM_PROJECT -f $TEST/compose.yaml --profile tools down -v)"
	else
		log "Teardown"
		sim --profile tools down -v --remove-orphans ||
			log "teardown failed; run: SIM_NET=$SIM_NET SIM_WORK=$WORK docker compose -p $SIM_PROJECT -f $TEST/compose.yaml --profile tools down -v"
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
docker image inspect "$WEBMAIL_IMAGE" >/dev/null 2>&1 || docker pull "$WEBMAIL_IMAGE" ||
	die "no $WEBMAIL_IMAGE image; build it with: make webmail-image WEBMAIL_SRC=../webmail, or test the pinned one with PINNED=1"
docker image inspect "$MOX_IMAGE" >/dev/null 2>&1 || docker pull "$MOX_IMAGE" ||
	die "no $MOX_IMAGE image; build it with: make mox-image MOX_SRC=../mox, or test the pinned one with PINNED=1"
for image in "$UPSTREAM_MOX_IMAGE" "$PREVIOUS_MOX_IMAGE" "$PREVIOUS_WEBMAIL_IMAGE" "$POSTGRES_IMAGE" "$SITE_IMAGE" "$STALWART_IMAGE" "$PROXY_IMAGE"; do
	docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
done
docker image inspect "$OLD_WEBMAIL_IMAGE" >/dev/null 2>&1 || docker pull "$OLD_WEBMAIL_IMAGE" ||
	die "no $OLD_WEBMAIL_IMAGE; set OLD_WEBMAIL_IMAGE to a webmail release from before the rename"
[ "$OLD_WEBMAIL_IMAGE" != "$WEBMAIL_IMAGE" ] ||
	die "OLD_WEBMAIL_IMAGE must be a release from before the rename, not the webmail under test"
sim --profile tools down -v --remove-orphans >/dev/null 2>&1 || log "nothing left from an earlier run"
rm -rf "$WORK"
mkdir -p "$WORK/zones"
# The simulated internet's only resolver. Docker's own would answer reverse lookups for container
# addresses with container names, hiding the PTR records the test sets.
printf 'nameserver %s.53\n' "$SIM_NET" >"$WORK/resolv.conf"

cat >"$WORK/zones/Corefile" <<EOF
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
		$SIM_NET.40 pebble
	}
	errors
}
$REVERSE_ZONE {
	file /zones/db.$REVERSE_ZONE {
		reload 1s
	}
	errors
}
EOF
# Before the install, as an operator would: the mail hosts have names, and their providers have set
# reverse DNS.
printf 'mail IN A %s.10\n' "$SIM_NET" >"$WORK/zones/example.com.records"
printf 'mail IN A %s.20\n' "$SIM_NET" >"$WORK/zones/example.org.records"
# Another domain, a client's own, holding an admin host and nothing else until the install's records.
: >"$WORK/zones/example.net.records"
printf '10 IN PTR mail.example.com.\n20 IN PTR mail.example.org.\n30 IN PTR mail.example.net.\n' >"$WORK/zones/$REVERSE_ZONE.records"
for zone in example.com example.org example.net "$REVERSE_ZONE"; do write_zone "$zone"; done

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
await_dns mail.example.com "$SIM_NET.10"
pass "simulated internet up"

log "Loading the images into the servers (they have no internet)"
docker save -o "$WORK/images.tar" "$MOX_IMAGE" "$UPSTREAM_MOX_IMAGE" "$POSTGRES_IMAGE" "$WEBMAIL_IMAGE" "$SITE_IMAGE"
for box in server outside moved; do sim exec -T "$box" docker load -i /work/images.tar; done
rm -f "$WORK/images.tar"
# The previous release, which only the outside server starts from.
docker save -o "$WORK/previous.tar" "$PREVIOUS_MOX_IMAGE" "$PREVIOUS_WEBMAIL_IMAGE"
sim exec -T outside docker load -i /work/previous.tar
rm -f "$WORK/previous.tar"
# The moved server's old software: its mail server, its proxy and its webmail.
docker save -o "$WORK/old-server.tar" "$STALWART_IMAGE" "$PROXY_IMAGE" "$OLD_WEBMAIL_IMAGE"
sim exec -T moved docker load -i /work/old-server.tar
rm -f "$WORK/old-server.tar"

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

# Image $1, or nothing when it is the one install.sh pins as $2: install.sh then picks it from its own pins
# file, which proves it reads them (the servers have no internet, so a wrong one fails to start).
unless_pinned() { [ "$1" = "$(pin "$2")" ] || printf '%s' "$1"; }

# Runs install.sh on server $1, with the remaining arguments, and keeps its output in work/$1-$2.log.
# It runs the images in $INSTALL_MOX_IMAGE and $INSTALL_WEBMAIL_IMAGE, the ones under test unless set.
install() {
	box=$1
	run=$2
	status=0
	port25=$3
	shift 3
	sim exec -T \
		-e EIGENPOST_ACME_DIRECTORY=https://pebble:14000/dir \
		-e EIGENPOST_EXTRA_CA=/work/ca.pem \
		-e EIGENPOST_WEBMAIL_IMAGE="$(unless_pinned "${INSTALL_WEBMAIL_IMAGE:-$WEBMAIL_IMAGE}" webmail)" \
		-e EIGENPOST_MOX_IMAGE="$(unless_pinned "${INSTALL_MOX_IMAGE:-$MOX_IMAGE}" mox)" \
		-e EIGENPOST_PORT25_CHECK="$port25" \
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
# Requires the install in folder $2 of server $1, mail host $3, to have the webmail as a client of mox's
# identity service and the webmail to say so, or, without TOKENS, no trace of it.
check_identity() {
	if [ -n "$TOKENS" ]; then
		sim exec -T "$1" sh -s "$2" "$3" <<'EOF' || die "$1's webmail does not sign in with tokens"
set -e
cd "$1"
grep -q '^EIGENPOST_IDENTITY_CLIENT_SECRET=epcs_' .env
[ "$(grep -c '^Identity:$' mox/config/mox.conf)" = 1 ]
[ "$(grep -c '^		eigenpost-webmail:$' mox/config/mox.conf)" = 1 ]
[ "$(grep -cxF "  identity: {url: \"http://$2:1080/identity/\", clientId: \"eigenpost-webmail\"}" config/eigenpost.yaml)" = 1 ]
docker compose logs backend 2>&1 | grep -q 'mailboxes on the bundled server sign in with tokens'
EOF
	else
		sim exec -T "$1" sh -s "$2" <<'EOF' || die "$1 has the identity service on with a mox that takes no tokens on loopback"
set -e
cd "$1"
for f in .env mox/config/mox.conf config/eigenpost.yaml; do ! grep -qi identity "$f" || exit 1; done
! test -e mox/config/mox.conf.identity
EOF
	fi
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
INSTALL_MOX_IMAGE=$UPSTREAM_MOX_IMAGE INSTALL_WEBMAIL_IMAGE=$PREVIOUS_WEBMAIL_IMAGE install outside 1 "$SIM_NET.10" --domain example.org --admin bob@example.org \
	--redirect www.example.org=https://example.net/
sim exec -T outside sh -c '! grep -q ManageSieve: /opt/eigenpost/mox/config/mox.conf && ! grep -q "^  sieve:" /opt/eigenpost/config/eigenpost.yaml' ||
	die "ManageSieve configured for a mox without it"
sim exec -T outside sh -c 'cd /opt/eigenpost && ! grep -q "^Identity:" mox/config/mox.conf && ! grep -q "^  identity:" config/eigenpost.yaml && ! grep -q "^EIGENPOST_IDENTITY_CLIENT_SECRET=" .env' ||
	die "the identity service configured for a mox without it"
grep -q 'Outbound port 25: BLOCKED' "$WORK/outside-1.log" || die "a closed port 25 was not reported"
BOB_PASSWORD=$(password "$WORK/outside-1.log")
[ -n "$BOB_PASSWORD" ] || die "no one-time password printed for --admin"
! grep -q 'setup?code=' "$WORK/outside-1.log" || die "an unattended install printed a setup link"
pass "outside installed with --admin and upstream mox: one-time password, no setup link, no ManageSieve; closed port 25 reported and not fatal"

log "Refusing sites that would take the mail host or are not a plain URL"
refused server "mail.example.com is the mail host" --domain example.com --forward mail.example.com=http://127.0.0.1:8888
refused server "must start with http:// or https://" --domain example.com --forward webmail.example.net=ftp://127.0.0.1/
refused server "port 1080 is the mail server's" --domain example.com --forward webmail.example.net=http://127.0.0.1:1080
sim exec -T server sh -c '! test -e /opt/eigenpost' || die "a refused install wrote files"
pass "sites on the mail host, with a URL other than http or https, or on mox's admin port refused before anything is written"

log "Installing example.com on the server under test, with its domain and the sites already there"
install server 1 "$SIM_NET.20" --domain example.com \
	--forward webmail.example.net=http://127.0.0.1:8888 --redirect www.example.com=https://example.org/
grep -q 'Outbound port 25: open' "$WORK/server-1.log" || die "the open port 25 was not found"
grep -qF "Reverse DNS of $SIM_NET.10: mail.example.com (matches)" "$WORK/server-1.log" || die "reverse DNS not checked"
SETUP_CODE=$(setup_code "$WORK/server-1.log")
[ -n "$SETUP_CODE" ] || die "no setup link printed"
[ -z "$(password "$WORK/server-1.log")" ] || die "a password was printed without --admin"
sim exec -T server sh -c '! grep -q "^EIGENPOST_BOOTSTRAP_ADMIN_EMAIL=" /opt/eigenpost/.env' ||
	die "the install named an administrator without --admin"
[ "$(sim exec -T server cat /opt/eigenpost/keys/setup-code | tr -d '[:space:]')" = "$SETUP_CODE" ] ||
	die "the printed code is not the webmail's"
grep -q '^Site: *https://webmail.example.net (forward to http://127.0.0.1:8888/)$' "$WORK/server-1.log" ||
	die "the forwarded site is not listed"
sim exec -T server grep -qx 'redirect www.example.com https://example.org/' /opt/eigenpost/sites.conf ||
	die "the redirect is not in sites.conf"
check_identity server /opt/eigenpost mail.example.com
sim exec -T server sh -c 'cd /opt/eigenpost && ! test -e webmail.before-identity.dump && ! test -e mox/config/mox.conf.before-identity' ||
	die "a new install left copies of what was before it"
pass "server installed from its domain and two sites; port 25 and reverse DNS reported; setup link printed; mox's identity service $([ -n "$TOKENS" ] && echo on || echo 'left off')"

# --- 2. The printed records, and certificates -----------------------------------------------------

log "Setting the printed records"
set_server_records "$WORK/server-1.log"
records "$WORK/outside-1.log" >"$WORK/zones/example.org.records"
grep -q '_domainkey.example.com.' "$WORK/zones/example.com.records" || die "no DKIM record printed"
write_zone example.org
await_dns mta-sts.example.com "$SIM_NET.10"
await_dns admin.example.org "$SIM_NET.20"
await_dns mta-sts.example.org "$SIM_NET.20"
pass "records from mox set in DNS"

log "Waiting for certificates from Pebble"
client wait-https \
	https://mail.example.com/healthz https://mta-sts.example.com/.well-known/mta-sts.txt \
	https://mail.example.org/healthz https://mta-sts.example.org/.well-known/mta-sts.txt \
	https://admin.example.org/healthz
pass "certificates issued for the mail hosts and the unattended admin host; the backend answers over HTTPS"

log "Checking which app each host serves"
client title https://mail.example.org/ "Eigenpost"
client title https://admin.example.org/ "Eigenpost administration"
# Until setup finishes, every host opens the admin app's setup.
client title "https://mail.example.com/setup?code=$SETUP_CODE" "Eigenpost administration"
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
client setup-step "done"
pass "setup refused without the code; code, bundled server, first administrator, sign-in and admin hosts set; saving the hosts ends setup"

log "The admin hosts set in setup get their records, certificates and the admin app"
add_record admin.example.com "$SIM_NET.10" example.com
add_record manage.example.net "$SIM_NET.10" example.net
await_dns admin.example.com "$SIM_NET.10"
await_dns manage.example.net "$SIM_NET.10"
client wait-https https://admin.example.com/healthz https://manage.example.net/healthz
client title https://admin.example.com/ "Eigenpost administration"
client title https://manage.example.net/ "Eigenpost administration"
pass "admin.example.com and manage.example.net got certificates through mox and serve the admin app"

log "Finishing setup"
client finish-setup "$TOKEN"
client setup-closed "$SETUP_CODE"
sim exec -T server sh -c '! test -e /opt/eigenpost/keys/setup-code' || die "the setup code file outlived setup"
client title https://mail.example.com/ "Eigenpost"
client title https://admin.example.com/ "Eigenpost administration"
pass "setup finished: the code answers 404, its file is gone, the mail host serves the webmail again"

# --- 3 and 4. The dashboard -----------------------------------------------------------------------

log "Signing in as the administrator on an admin host and adding alice@example.com"
# The access token from setup is the mail host's; an administrator signs in at the admin host.
TOKEN=$(client_at admin.example.com login admin@example.com "$ADMIN_PASSWORD")
ALICE_PASSWORD=sim-$(date +%s)-alice
client_at admin.example.com add-mailbox "$TOKEN" alice@example.com "$ALICE_PASSWORD"
client_at admin.example.com mailboxes "$TOKEN" example.com | grep -qx alice@example.com || die "alice is not listed"
pass "administrator signed in on admin.example.com; alice@example.com added through the admin API there"
[ "$(sim exec -T server sh -c "cd /opt/eigenpost && docker compose exec -T postgres psql -t -A -U eigenpost -d eigenpost -c \"SELECT DISTINCT sign_in_kind, imap_tls_mode, imap_secret_encrypted IS NULL FROM mail_accounts\"")" = "${TOKENS:+eigenpost|none|t}$([ -n "$TOKENS" ] || echo 'password|none|f')" ] ||
	die "the new install's mailboxes do not sign in as they should"
pass "the administrator's mailbox signs in with ${TOKENS:+tokens; the webmail keeps no password}$([ -n "$TOKENS" ] || echo 'its stored password')"

log "Signing in as alice on the admin hosts and on the webmail"
client_at admin.example.com login-refused alice@example.com "$ALICE_PASSWORD"
client_at manage.example.net login-refused alice@example.com "$ALICE_PASSWORD"
client login alice@example.com "$ALICE_PASSWORD" >/dev/null
pass "alice refused with 403 administrator_required on both admin hosts; signs in to the webmail"
client caldav mail.example.com alice@example.com "$ALICE_PASSWORD" >/dev/null
pass "calendars from outside: /.well-known/caldav leads to CalDAV over HTTPS, alice's password opens it, a wrong one is refused"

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
GENERATED='.env sites.conf config/eigenpost.yaml config/mox-admin-password keys/keyset.json mox/config/mox.conf mox/config/domains.conf mox/config/adminpasswd mox/config/dkim/*'
fingerprint() { sim exec -T server sh -c "cd /opt/eigenpost && sha256sum $GENERATED"; }

log "Running the install again (the upgrade)"
fingerprint >"$WORK/before.sum"
install server 2 "$SIM_NET.20"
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
await_dns manage.example.net "$SIM_NET.10"
TOKEN=$(client_at manage.example.net login admin@example.com "$ADMIN_PASSWORD")
client_at manage.example.net mailboxes "$TOKEN" example.com | grep -qx alice@example.com ||
	die "alice is gone after the upgrade"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "$IN_SUBJECT"
client_at admin.example.com login-refused alice@example.com "$ALICE_PASSWORD"
client site https://webmail.example.net/ "existing site"
pass "after the upgrade: administrator still administrator, alice and her mail still there, the site still forwarded"

# Going back from an upgrade: a failed one undoes itself, and --rollback.
# shellcheck source=test/rollback.sh
. "$TEST/rollback.sh"

log "The outside server's install with the previous release's webmail and mox"
INSTALL_MOX_IMAGE=$PREVIOUS_MOX_IMAGE INSTALL_WEBMAIL_IMAGE=$PREVIOUS_WEBMAIL_IMAGE install outside previous "$SIM_NET.10"
sim exec -T outside sh -c 'grep -q "ManageSieve:" /opt/eigenpost/mox/config/mox.conf && grep -q "^  sieve:.*none" /opt/eigenpost/config/eigenpost.yaml' ||
	die "the move to a mox with ManageSieve did not turn it on"
sim exec -T outside sh -c '! grep -q "^Identity:" /opt/eigenpost/mox/config/mox.conf' ||
	die "the identity service configured for a mox without it"
client wait-https https://mail.example.org/healthz
# Bob signs in to the webmail now and not again: the upgrade must keep him signed in.
BOB_COOKIE=$(client_at mail.example.org login-cookie bob@example.org "$BOB_PASSWORD")
BOB_TOKEN=$(client_at mail.example.org renew "$BOB_COOKIE")
client_at mail.example.org account-opens "$BOB_TOKEN" bob@example.org
pass "the previous release's mox turned ManageSieve on; bob is signed in to its webmail, which stores his password"

log "Turning the outside server's install into one made before the rename to Eigenpost"
# As install.sh wrote it then: in /opt/imapio, IMAPIO_ names in .env with no POSTGRES_USER or
# POSTGRES_DB, config/imapio.yaml, and its database, the database's user and its compose project named
# imapio, with its database and mail server running. A superuser can't rename itself, so a second one
# renames the first and is dropped.
sim exec -T outside sh -s <<'EOF' || die "could not turn the install into one from before the rename"
set -e
cd /opt/eigenpost
docker compose stop backend >/dev/null 2>&1
docker compose exec -T postgres psql -q -U eigenpost -d postgres -c 'CREATE ROLE renamer SUPERUSER LOGIN'
docker compose exec -T postgres psql -q -U renamer -d postgres \
	-c 'ALTER DATABASE eigenpost RENAME TO imapio' -c 'ALTER ROLE eigenpost RENAME TO imapio'
docker compose exec -T postgres psql -q -U imapio -d postgres -c 'DROP ROLE renamer'
# A marker the re-run must keep.
docker compose exec -T postgres psql -q -U imapio -d imapio -c 'CREATE TABLE sim_before_rename (kept boolean)'
docker compose down >/dev/null 2>&1
sed -i -e 's/^EIGENPOST_/IMAPIO_/' -e '/^POSTGRES_USER=/d' -e '/^POSTGRES_DB=/d' \
	-e 's|^IMAPIO_DATABASE_URL=postgres://eigenpost:\([^@]*\)@\(.*\)/eigenpost?|IMAPIO_DATABASE_URL=postgres://imapio:\1@\2/imapio?|' .env
grep -q '^IMAPIO_DATABASE_URL=postgres://imapio:.*/imapio?' .env
mv config/eigenpost.yaml config/imapio.yaml
cd /
mv /opt/eigenpost /opt/imapio
cd /opt/imapio
# The old compose file isn't here, so the new one starts the two services that need no webmail
# settings, under the old project name.
EIGENPOST_MAIL_HOST=mail.example.org COMPOSE_PROJECT_NAME=imapio POSTGRES_USER=imapio POSTGRES_DB=imapio \
	docker compose up -d --wait postgres mox >/dev/null 2>&1
EOF
pass "outside's install is now one from before the rename, in /opt/imapio, its database and mail server running"

refused outside "admin.example.org is an admin host" --forward admin.example.org=http://127.0.0.1:8888
refused outside "console.example.org is an admin host" --admin-host console.example.org --redirect console.example.org=https://example.net/
sim exec -T outside sh -c "echo 'AuthPlainOnly: true' >>/opt/imapio/mox/config/mox.conf"
refused outside "mox.conf has LegacyAuth or AuthPlainOnly"
sim exec -T outside sed -i '/^AuthPlainOnly:/d' /opt/imapio/mox/config/mox.conf
pass "an install whose mox.conf has a setting the new mox doesn't start with refused"
sim exec -T outside sh -c '! test -e /opt/eigenpost && grep -q "^IMAPIO_DOMAIN=" /opt/imapio/.env' ||
	die "a refused re-run touched the install from before the rename"
pass "a site on an admin host refused, given before or with the host, on an install from before the rename"

log "Running the unattended install again with one more admin host and sites, now with the webmail and mox under test, on the install from before the rename"
install outside 2 "$SIM_NET.10" --admin-host console.example.org \
	--redirect www.example.org=https://example.net/welcome --redirect old.example.org=https://example.org/
sim exec -T outside sh -s <<'EOF' || die "the re-run did not take the install from before the rename to the new names, keeping its database and project"
set -e
! test -e /opt/eigenpost
cd /opt/imapio
grep -qx 'EIGENPOST_DOMAIN=example.org' .env
grep -qx 'EIGENPOST_BOOTSTRAP_ADMIN_EMAIL=bob@example.org' .env
! grep -q '^IMAPIO_' .env
grep -qx 'POSTGRES_USER=imapio' .env
grep -qx 'POSTGRES_DB=imapio' .env
grep -qx 'COMPOSE_PROJECT_NAME=imapio' .env
grep -q '^IMAPIO_DOMAIN=' .env.before-eigenpost
test -f config/eigenpost.yaml
! test -e config/imapio.yaml
[ -z "$(docker ps -q --filter label=com.docker.compose.project=eigenpost)" ]
[ -n "$(docker ps -q --filter label=com.docker.compose.project=imapio --filter label=com.docker.compose.service=backend)" ]
docker compose exec -T postgres psql -q -t -A -U imapio -d imapio -c "SELECT to_regclass('sim_before_rename') IS NOT NULL" | grep -qx t
EOF
pass "the re-run without --dir found /opt/imapio, renamed its settings and operator file, and kept its database, the database's user and its compose project"
sim exec -T outside sh -c 'grep -q "ManageSieve:" /opt/imapio/mox/config/mox.conf && grep -q "^  sieve:" /opt/imapio/config/eigenpost.yaml' ||
	die "the upgrade lost ManageSieve"
sim exec -T outside sh -c 'grep -q "CalDAVHTTPS:" /opt/imapio/mox/config/mox.conf && grep -q "CalDAVHTTP:" /opt/imapio/mox/config/mox.conf' ||
	die "the upgrade lost the calendars"
check_identity outside /opt/imapio mail.example.org
# As bob's browser does: with the session cookie he has, for an access token of the new webmail's.
BOB_TOKEN=$(client_at mail.example.org renew "$BOB_COOKIE")
sim exec -T outside sh -c 'cd /opt/imapio && test -s webmail.before-identity.dump' ||
	die "the upgrade kept no copy of the webmail's database"
[ -z "$TOKENS" ] || sim exec -T outside sh -c 'cd /opt/imapio && test -s mox/config/mox.conf.before-identity && test -s config/eigenpost.yaml.before-identity' ||
	die "the upgrade kept no copy of the files it edited"
client_at mail.example.org account-opens "$BOB_TOKEN" bob@example.org
client_at mail.example.org filters-available "$BOB_TOKEN"
client_at mail.example.org webmail-send "$BOB_TOKEN" bob@example.org alice@example.com "sim token $STAMP"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "sim token $STAMP" example.org
sim exec -T outside sh -c "cd /opt/imapio && docker compose exec -T postgres psql -t -A -U imapio -d imapio -c 'SELECT sign_in_kind, imap_secret_encrypted IS NULL, smtp_secret_encrypted IS NULL FROM mail_accounts'" |
	grep -qx "${TOKENS:+eigenpost|t|t}$([ -n "$TOKENS" ] || echo 'password|f|f')" || die "bob's stored password was not handled as it should"
client send mail.example.org bob@example.org "$BOB_PASSWORD" bob@example.org "sim app $STAMP"
client expect mail.example.org bob@example.org "$BOB_PASSWORD" "sim app $STAMP"
pass "after the upgrade from the previous release bob is still signed in and reads, sends and filters mail through the webmail; his mail program's password still works; his stored password was ${TOKENS:+traded for tokens}$([ -n "$TOKENS" ] || echo kept)"
sim exec -T outside grep -qF '"console.example.org"' /opt/imapio/config/eigenpost.yaml ||
	die "the new admin host is not in eigenpost.yaml"
grep -q '^Password: *unchanged' "$WORK/outside-2.log" || die "adding an admin host changed the password"
records "$WORK/outside-2.log" >"$WORK/zones/example.org.records"
write_zone example.org
await_dns console.example.org "$SIM_NET.20"
client wait-https https://console.example.org/healthz
client title https://console.example.org/ "Eigenpost administration"
client title https://admin.example.org/ "Eigenpost administration"
client_at console.example.org login bob@example.org "$BOB_PASSWORD" >/dev/null
pass "an admin host added on a re-run gets its record, certificate and the admin app; the others stay"
client_at mail.example.org filters-available "$(client_at mail.example.org login bob@example.org "$BOB_PASSWORD")"
pass "the re-run with Eigenpost's mox turned ManageSieve on, and the webmail offers filters and auto-reply"
client caldav mail.example.org bob@example.org "$BOB_PASSWORD" >/dev/null
pass "the same re-run turned calendars on: /.well-known/caldav on mail.example.org opens with bob's password"
await_dns old.example.org "$SIM_NET.20"
client redirect https://www.example.org/anything https://example.net/welcome
client redirect "https://old.example.org/a/b?c=1" "https://example.org/a/b?c=1"
[ "$(sim exec -T outside grep -c '^redirect ' /opt/imapio/sites.conf)" = 2 ] || die "sites.conf does not hold both redirects"
pass "the re-run changed www.example.org's redirect to a page and added old.example.org's; both have certificates"

log "Running the upgraded install once more"
outside_fingerprint() { sim exec -T outside sh -c "cd /opt/imapio && sha256sum $GENERATED webmail.before-identity.dump"; }
outside_fingerprint >"$WORK/outside-before.sum"
install outside 3 "$SIM_NET.10"
outside_fingerprint >"$WORK/outside-after.sum"
diff "$WORK/outside-before.sum" "$WORK/outside-after.sum" || die "running the upgraded install again rewrote its files"
BOB_TOKEN=$(client_at mail.example.org renew "$BOB_COOKIE")
client_at mail.example.org account-opens "$BOB_TOKEN" bob@example.org
pass "running the upgraded install again changed none of its files, and bob is still signed in"

# --- A server moved in: its webmail and its mail server ----------------------------------------

# The moved server as a production server is before the move, and before the rename to Eigenpost:
# Imapio's webmail on its own (test/old-webmail, with the old names), Stalwart
# with two domains, and a proxy holding 80 and 443 in front of another webmail on loopback. The window
# then follows the production runbook in order: inbound stopped at Stalwart, the proxy stopped, the
# install with --webmail-from and the sites, the second domain added in the admin app, the mailboxes
# imported from Stalwart's loopback IMAP and ManageSieve, the alias made again, the records published
# and Stalwart stopped; then the rollback.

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
old_webmail_up() {
	tries=0
	until moved wget -q -O /dev/null http://127.0.0.1:8090/healthz; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || die "the old webmail did not start"
		sleep 2
	done
}
# Waits for Stalwart's web interface, which answers once Stalwart has started.
stalwart_up() {
	tries=0
	until moved docker exec stalwart curl -sf -o /dev/null http://127.0.0.1:8080/healthz/live; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || die "Stalwart did not start"
		sleep 1
	done
}
# Stalwart applies listener changes when it starts.
stalwart_restart() {
	moved docker restart stalwart >/dev/null
	stalwart_up
}
# The example.net zone from the server under test's records and $1, the moved server's records file.
# The admin app gives a DKIM key as one string; a zone file takes at most 255 characters a string, so a
# longer one is split, as DNS providers do.
moved_zone() {
	cat "$WORK/zones/example.net.base" "$1" | awk '
		match($0, /"[^"]*"/) && RLENGTH > 257 {
			s = substr($0, RSTART + 1, RLENGTH - 2)
			out = ""
			while (length(s) > 255) {
				out = out "\"" substr(s, 1, 255) "\" "
				s = substr(s, 256)
			}
			$0 = substr($0, 1, RSTART - 1) out "\"" s "\"" substr($0, RSTART + RLENGTH)
		}
		{ print }
	' >"$WORK/zones/example.net.records"
	write_zone example.net
}

MOVE_STAMP=$(date +%s)
CAROL_PASSWORD=sim-$MOVE_STAMP-carol
DAVE_PASSWORD=sim-$MOVE_STAMP-dave
ERIN_PASSWORD=sim-$MOVE_STAMP-erin
MOVER_PASSWORD=sim-$MOVE_STAMP-mover

log "Starting the old mail server on the moved server: Stalwart, a proxy on 80 and 443 and a webmail behind it"
moved docker run -d --name stalwart --network host --user 0 --restart unless-stopped \
	-v stalwart-data:/var/lib/stalwart -v stalwart-config:/etc/stalwart -v /src/test/stalwart.sh:/stalwart.sh:ro \
	-e STALWART_DOMAINS="example.net team.example.net" \
	-e STALWART_USERS="carol@example.net:$CAROL_PASSWORD dave@example.net:$DAVE_PASSWORD erin@team.example.net:$ERIN_PASSWORD" \
	-e STALWART_ALIASES="info@example.net=carol@example.net" -e STALWART_MOVER="mover@example.net:$MOVER_PASSWORD" \
	--entrypoint sh "$STALWART_IMAGE" /stalwart.sh serve >/dev/null
tries=0
until moved docker exec stalwart test -s /etc/stalwart/sim-admin 2>/dev/null; do
	tries=$((tries + 1))
	[ "$tries" -lt 90 ] || die "Stalwart's setup did not finish"
	sleep 1
done
stalwart_up
moved docker run -d --name snappymail --network host --restart unless-stopped \
	-v /src/test/site.py:/site.py:ro "$SITE_IMAGE" python /site.py 8888 >/dev/null
moved docker run -d --name proxy --network host --restart unless-stopped \
	-v /src/test/Caddyfile:/etc/caddy/Caddyfile:ro "$PROXY_IMAGE" >/dev/null
# Its records before the move. The rollback puts them back.
cp "$WORK/zones/example.net.records" "$WORK/zones/example.net.base"
cat >"$WORK/zones/example.net.old" <<EOF
example.net. IN MX 10 mail.example.net.
team.example.net. IN MX 10 mail.example.net.
example.net. IN TXT "v=spf1 mx -all"
team.example.net. IN TXT "v=spf1 mx -all"
mail.example.net. IN A $SIM_NET.30
admin.example.net. IN A $SIM_NET.30
snappy.example.net. IN A $SIM_NET.30
oldmail.example.net. IN A $SIM_NET.30
EOF
moved_zone "$WORK/zones/example.net.old"
await_dns snappy.example.net "$SIM_NET.30"
client fetch http://snappy.example.net/ | grep -qx 'existing site' || die "the proxy does not serve the site"
pass "old server up: Stalwart with example.net and team.example.net, three mailboxes, an alias and a mover account; the proxy on 80 and 443 serves a webmail on loopback"

log "Mail and contacts on Stalwart"
client seed "$SIM_NET.30" 1143 none carol@example.net "$CAROL_PASSWORD"
client seed "$SIM_NET.30" 1143 none dave@example.net "$DAVE_PASSWORD"
client seed "$SIM_NET.30" 1143 none erin@team.example.net "$ERIN_PASSWORD"
old_client add-cards http://127.0.0.1:8080 carol@example.net "$CAROL_PASSWORD" 3
client send mail.example.org bob@example.org "$BOB_PASSWORD" info@example.net "sim before $MOVE_STAMP"
client find "$SIM_NET.30" 1143 none carol@example.net "$CAROL_PASSWORD" "sim before $MOVE_STAMP"
pass "each mailbox seeded with 11 messages in INBOX, Sent, Junk, Drafts and two folders of its own, with flags, keywords and dates; 3 cards in carol's address book; mail from outside to the alias info@example.net reached carol at Stalwart"

log "Starting the webmail on its own on the moved server ($OLD_WEBMAIL_IMAGE), with the other two's mailboxes and Stalwart's"
# The other two's TLS ports, in plain on this server: the install's webmail trusts no test CA.
moved docker run -d --name relay --network host --restart unless-stopped \
	-v /src/test/relay.py:/relay.py:ro -v /work/ca.pem:/ca.pem:ro "$SITE_IMAGE" python /relay.py /ca.pem \
	10143=mail.example.org:993 10465=mail.example.org:465 10144=mail.example.com:993 10466=mail.example.com:465 >/dev/null
moved mkdir -p "$OLD/config/brands" "$OLD/keys"
moved cp /src/test/old-webmail/compose.prod.yaml "$OLD/"
# Its servers' addresses are the simulated network's, filled in here.
moved sh -c "sed 's/@SIM_NET@/$SIM_NET/g' /src/test/old-webmail/imapio.yaml >$OLD/config/imapio.yaml"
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
old_webmail_up
OLD_TOKEN=$(old_client login bob@example.org "$BOB_PASSWORD")
old_client add-account "$OLD_TOKEN" alice@example.com "$ALICE_PASSWORD"
old_client account-opens "$OLD_TOKEN" alice@example.com
CAROL_OLD_TOKEN=$(old_client login carol@example.net "$CAROL_PASSWORD")
old_client account-opens "$CAROL_OLD_TOKEN" carol@example.net
old_client set-filters "$CAROL_OLD_TOKEN" '{"rules": [
	{"id": "r1", "name": "Receipts", "on": true, "match": "all",
	 "conditions": [{"field": "subject", "op": "contains", "value": "sim receipt"}],
	 "actions": [{"type": "move", "folder": "Receipts"}]}]}'
old_client get-filters "$CAROL_OLD_TOKEN" >"$WORK/carol-filters.json"
pass "old webmail up on its own: bob@example.org signed in, alice@example.com added with her stored password; carol@example.net signed in with her Stalwart password, which it stores, and saved a filter in Stalwart"

# What the copy must reproduce, read just before the window.
client snapshot "$SIM_NET.30" 1143 none carol@example.net "$CAROL_PASSWORD" >"$WORK/carol-before.json"
client snapshot "$SIM_NET.30" 1143 none dave@example.net "$DAVE_PASSWORD" >"$WORK/dave-before.json"
client snapshot "$SIM_NET.30" 1143 none erin@team.example.net "$ERIN_PASSWORD" >"$WORK/erin-before.json"

# --- The window ---

log "Window 1: inbound stopped; Stalwart keeps only IMAP, ManageSieve and its web interface, on loopback, for the copy"
WINDOW_START=$(date +%s)
moved docker exec stalwart sh /stalwart.sh listeners window
stalwart_restart
client closed "$SIM_NET.30" 25 465 993 4190 1143 1587 14190
moved docker run --rm --network host -v /src/test/client.py:/client.py:ro -e CA_FILE=/work/ca.pem -v /work:/work \
	"$SITE_IMAGE" python /client.py find 127.0.0.1 1143 none carol@example.net "$CAROL_PASSWORD" "sim before $MOVE_STAMP"
pass "Stalwart restarted with its mail ports closed from outside; its IMAP answers on loopback"

log "Window 2: the proxy stopped, kept installed"
moved docker update --restart no proxy >/dev/null
moved docker stop proxy >/dev/null
pass "the proxy stopped and kept from starting again; the webmail behind it still runs on loopback"

log "Window 3: moving the webmail into a new install of example.net, with the sites the proxy served"
refused moved "the webmail in $OLD is still running" --domain example.net --webmail-from "$OLD"
old_stack stop backend
old_fingerprint >"$WORK/old-before.sum"
refused moved "--admin and --webmail-from don't go together" --domain example.net --webmail-from "$OLD" --admin bob@example.net
moved sh -c '! test -e /opt/eigenpost' || die "a refused move wrote files"
install moved 1 "$SIM_NET.10" --domain example.net --webmail-from "$OLD" \
	--forward snappy.example.net=http://127.0.0.1:8888 --redirect oldmail.example.net=https://mail.example.net/
! grep -q 'setup?code=' "$WORK/moved-1.log" || die "the move printed a setup link"
grep -q '^Setup is finished' "$WORK/moved-1.log" || die "the move did not say setup is finished"
grep -q '^Database: 2 people, 3 mailboxes, 1 administrators$' "$WORK/moved-1.log" || die "the move did not bring the database"
grep -q 'left out: the servers entry for example.net; .*, with that entry.s brand$' "$WORK/moved-1.log" ||
	die "the old entry for the install's own domain was not replaced"
grep -q 'carried: the servers entry for example.org$' "$WORK/moved-1.log" || die "example.org's entry was not carried"
grep -q 'carried: the servers entry for team.example.net$' "$WORK/moved-1.log" || die "team.example.net's entry was not carried"
grep -q '^Config: brands copied$' "$WORK/moved-1.log" || die "the brand files were not copied"
grep -q '^Site: *https://snappy.example.net (forward to http://127.0.0.1:8888/)$' "$WORK/moved-1.log" ||
	die "the forwarded site is not listed"
[ "$(moved sh -c "grep -c 'host: \"mail.example.net\", port: 143' /opt/eigenpost/config/eigenpost.yaml")" = 2 ] ||
	die "example.net does not go to the install's mail server"
moved grep -q 'name: "Example Net Mail"' /opt/eigenpost/config/eigenpost.yaml || die "example.net's brand was lost"
moved cmp "$OLD/keys/keyset.json" /opt/eigenpost/keys/keyset.json || die "the keyset was not carried"
pass "moved in: database loaded and migrated, keyset and brand files copied, the operator file merged with example.net given to mox, team.example.net's entry carried; the sites listed; no setup link"

log "Window 4: no setup for a moved webmail; checking it over HTTPS (its hosts' records were already there)"
client wait-https https://mail.example.net/healthz https://admin.example.net/healthz
client_at mail.example.net setup-done
client_at mail.example.net brand bob@example.org "$BOB_PASSWORD" "Example Org Mail"
MOVED_TOKEN=$(client_at mail.example.net login bob@example.org "$BOB_PASSWORD")
client_at mail.example.net account-opens "$MOVED_TOKEN" alice@example.com
ADMIN_TOKEN=$(client_at admin.example.net login bob@example.org "$BOB_PASSWORD")
pass "bob signs in with the same password and is still administrator, on admin.example.net; alice's stored password opens her mailbox; the brand and its logo show"

old_fingerprint >"$WORK/old-after.sum"
diff "$WORK/old-before.sum" "$WORK/old-after.sum" || die "the move changed the old webmail's data"
pass "the old webmail's files and database are as they were"

log "Window 5: team.example.net added in the admin app"
client_at admin.example.net add-domain "$ADMIN_TOKEN" team.example.net
# A domain added now requires a second factor of its people. Moved people have none yet and their mail
# programs sign in with the password, so the operator lets it be optional.
client_at admin.example.net second-factor-optional "$ADMIN_TOKEN" team.example.net
pass "team.example.net added through the admin API, its second factor made optional; nothing published yet"

log "Window 6: importing both domains from Stalwart's loopback IMAP and ManageSieve, as each mailbox through the mover account"
# On the same machine the source's ManageSieve is named: its usual 4190 is now mox's.
SOURCE='"source": {"host": "127.0.0.1", "port": 1143, "tls": "none", "sieve": {"host": "127.0.0.1", "port": 14190, "tls": "none"}}'
LOGIN="\"kind\": \"master\", \"user\": \"mover@example.net\", \"password\": \"$MOVER_PASSWORD\", \"form\": \"target%master\""
CONTACTS='"contacts": "http://127.0.0.1:8080/dav/card"'
client_at admin.example.net import "$ADMIN_TOKEN" \
	"{$SOURCE, \"login\": {$LOGIN, \"mailboxes\": [\"carol@example.net\", \"dave@example.net\"]}, \"domain\": \"example.net\", $CONTACTS}" \
	'{"carol@example.net": {"password": "kept", "contacts": 3, "filters": 1}, "dave@example.net": {"password": "reset", "contacts": 0, "filters": 0}}'
client_at admin.example.net import "$ADMIN_TOKEN" \
	"{$SOURCE, \"login\": {$LOGIN, \"mailboxes\": [\"erin@team.example.net\"]}, \"domain\": \"team.example.net\", $CONTACTS}" \
	'{"erin@team.example.net": {"password": "reset", "contacts": 0, "filters": 0}}'
DAVE_NEW_PASSWORD=sim-$(date +%s)-dave-new
ERIN_NEW_PASSWORD=sim-$(date +%s)-erin-new
client_at admin.example.net set-password "$ADMIN_TOKEN" dave@example.net "$DAVE_NEW_PASSWORD"
client_at admin.example.net set-password "$ADMIN_TOKEN" erin@team.example.net "$ERIN_NEW_PASSWORD"
pass "both domains imported, every message copied; carol's password carried from the webmail, dave and erin listed for reset and given passwords in the admin app; carol's 3 cards and her filter script copied"

log "team.example.net's carried servers entry still sends its people to Stalwart"
client_at mail.example.net login-fails erin@team.example.net "$ERIN_NEW_PASSWORD"
moved sh -s <<'EOF'
f=/opt/eigenpost/config/eigenpost.yaml
awk '/^  - domains: \["team\.example\.net"\]$/ { skip = 1; next } skip && /^    / { next } { skip = 0; print }' "$f" >"$f.new"
cat "$f.new" >"$f"
rm "$f.new"
EOF
! moved grep -q 'domains: \["team.example.net"\]' /opt/eigenpost/config/eigenpost.yaml || die "the entry is still there"
moved sh -c 'cd /opt/eigenpost && docker compose restart backend' >/dev/null 2>&1
client fetch https://mail.example.net/healthz >/dev/null
client_at mail.example.net login erin@team.example.net "$ERIN_NEW_PASSWORD" >/dev/null
pass "erin was refused while the entry pointed at Stalwart; with it taken out of eigenpost.yaml and the webmail restarted, she signs in through mox"

log "Window 7 and 8: the alias made again; carol's filters as the import brought them"
client_at admin.example.net add-address "$ADMIN_TOKEN" carol@example.net info@example.net
CAROL_TOKEN=$(client_at mail.example.net login carol@example.net "$CAROL_PASSWORD")
client_at mail.example.net contacts "$CAROL_TOKEN" "Sim Contact 1" "Sim Contact 2" "Sim Contact 3"
client_at mail.example.net same-filters "$CAROL_TOKEN" "$(cat "$WORK/carol-filters.json")"
pass "carol signs in to the webmail with her password unchanged, her 3 cards in her address book; info@example.net is hers again; her filters at mox are the rules the old webmail showed, their script active"

log "Window 9 and 10: the records of both domains published, Stalwart stopped"
records "$WORK/moved-1.log" >"$WORK/zones/example.net.new"
client_at admin.example.net records "$ADMIN_TOKEN" team.example.net >>"$WORK/zones/example.net.new"
moved_zone "$WORK/zones/example.net.new"
await_dns mta-sts.team.example.net "$SIM_NET.30"
moved docker update --restart no stalwart >/dev/null
moved docker stop stalwart >/dev/null
pass "records from the install and the admin app published; Stalwart stopped and kept from starting again"

log "Checking the moved mailboxes against Stalwart's"
client snapshot mail.example.net 993 tls carol@example.net "$CAROL_PASSWORD" >"$WORK/carol-after.json"
client snapshot mail.example.net 993 tls dave@example.net "$DAVE_NEW_PASSWORD" >"$WORK/dave-after.json"
client snapshot mail.example.net 993 tls erin@team.example.net "$ERIN_NEW_PASSWORD" >"$WORK/erin-after.json"
for who in carol dave erin; do
	diff "$WORK/$who-before.json" "$WORK/$who-after.json" || die "$who's mail differs from Stalwart's"
done
pass "carol, dave and erin have the same folders as at Stalwart (Sent, Junk and Drafts by their use), the same messages, flags, keywords and internal dates"

log "Mail in and out for both domains"
client send mail.example.org bob@example.org "$BOB_PASSWORD" carol@example.net "sim in net $MOVE_STAMP"
client send mail.example.org bob@example.org "$BOB_PASSWORD" erin@team.example.net "sim in team $MOVE_STAMP"
client send mail.example.org bob@example.org "$BOB_PASSWORD" info@example.net "sim in alias $MOVE_STAMP"
client expect mail.example.net carol@example.net "$CAROL_PASSWORD" "sim in net $MOVE_STAMP" example.org
client expect mail.example.net erin@team.example.net "$ERIN_NEW_PASSWORD" "sim in team $MOVE_STAMP" example.org
client expect mail.example.net carol@example.net "$CAROL_PASSWORD" "sim in alias $MOVE_STAMP"
client send mail.example.net carol@example.net "$CAROL_PASSWORD" bob@example.org "sim out net $MOVE_STAMP"
client expect mail.example.org bob@example.org "$BOB_PASSWORD" "sim out net $MOVE_STAMP" example.net
client send mail.example.net erin@team.example.net "$ERIN_NEW_PASSWORD" bob@example.org "sim out team $MOVE_STAMP"
client expect mail.example.org bob@example.org "$BOB_PASSWORD" "sim out team $MOVE_STAMP" team.example.net
pass "mail in to example.net, team.example.net and the alias; out from both with DKIM, SPF and DMARC passing"

log "The sites the proxy served, and carol's filter"
client site https://snappy.example.net/ "existing site"
client redirect "https://oldmail.example.net/inbox?x=1" "https://mail.example.net/inbox?x=1"
client_at mail.example.net filter-delivery "$CAROL_TOKEN" carol@example.net "$CAROL_PASSWORD" Receipts \
	mail.example.org bob@example.org "$BOB_PASSWORD" "sim receipt $MOVE_STAMP" "sim hello $MOVE_STAMP"
pass "snappy.example.net forwarded by mox to the webmail on loopback, oldmail.example.net redirected keeping the path; carol's filter files mail from outside at mox"
pass "the window, from stopping inbound to the last check, took $(($(date +%s) - WINDOW_START))s"

# --- The rollback ---

log "Rollback: the install stopped; Stalwart, the proxy and the old webmail started; the old records back"
ROLLBACK_START=$(date +%s)
moved sh -c 'cd /opt/eigenpost && docker compose down' >/dev/null 2>&1
moved docker update --restart unless-stopped stalwart proxy >/dev/null
moved docker start stalwart >/dev/null
stalwart_up
moved docker exec stalwart sh /stalwart.sh listeners production
stalwart_restart
moved docker start proxy >/dev/null
old_stack up -d
moved_zone "$WORK/zones/example.net.old"
client smtp-deliver mail.example.net bob@example.org carol@example.net "sim rollback $MOVE_STAMP"
client find "$SIM_NET.30" 1143 none carol@example.net "$CAROL_PASSWORD" "sim rollback $MOVE_STAMP"
pass "rollback: mail delivered at Stalwart again $(($(date +%s) - ROLLBACK_START))s after the install was stopped"
client fetch http://snappy.example.net/ | grep -qx 'existing site' || die "the proxy does not serve the site again"
old_webmail_up
old_client login carol@example.net "$CAROL_PASSWORD" >/dev/null
pass "after the rollback the proxy serves the site again and carol signs in to the old webmail against Stalwart"

# --- The admin secret never shows -----------------------------------------------------------------

log "Searching the logs and the install's output for the mail server's admin password and the webmail's secret there"
# grep -c prints the count whatever it finds; its exit status only says whether it was zero.
leaks=$(sim exec -T server sh -c \
	"cd /opt/eigenpost && docker compose logs --no-color >/tmp/logs 2>&1 && cat /work/server-*.log >>/tmp/logs &&
		echo count=\$(grep -cF -e \"\$(cat config/mox-admin-password)\" -e epcs_ /tmp/logs)")
[ "$leaks" = count=0 ] || die "the secrets search: $leaks"
! grep -q epcs_ "$WORK"/*.log || die "an install printed the webmail's secret"
pass "neither secret is in a log line or the install's output"
