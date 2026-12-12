#!/bin/sh
# Proves install.sh end to end on a simulated internet (test/compose.yaml): two fresh servers install
# from nothing, their printed records go into the DNS, Pebble issues the certificates, the server under
# test is set up through its printed setup link as a browser would (the first administrator, who may sign
# in, the admin app's addresses), the administrator adds a mailbox through the dashboard's API, mail goes
# out and comes back signed, filters, the auto-reply and forwarding set through the webmail act on mail
# from outside, web sites that were on the server before keep working through mox (a forward to a
# service on the server's loopback and redirects), and a second run of the install upgrades without
# losing anything, or undoes itself when it fails, and --rollback goes back. The other server installs
# unattended, with --admin, and its re-run adds an admin host and sites, keeping its person signed in.
# Everything is torn down at the end; KEEP=1 keeps it. The end lists every PASS and what each phase took.
#
# Needs Docker with the compose plugin, the webmail image in $WEBMAIL_IMAGE (default eigenpost-webmail:dev;
# `make webmail-image` builds it) and Eigenpost's mox in $MOX_IMAGE (default eigenpost-mox:sieve; `make
# mox-image` builds it). With PINNED set (`make test-pinned`, as CI runs it), the defaults are instead the
# images that images/Dockerfile pins, as published. Internet is needed only to pull missing images, and
# to build the test client (test/client) the first time.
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

POSTGRES_IMAGE=$(pin postgres)
# The client's image, built from test/client, also runs the web site that was on the server before the
# install.
CLIENT_IMAGE=$(sed -n 's/^    image: \(eigenpost-test-client:.*\)$/\1/p' "$TEST/compose.yaml")

START=$(date +%s)
SUMMARY=
# What each phase took, a line each, printed at the end; PHASE is the one running, since PHASE_START.
PHASES=
PHASE=
PHASE_START=$START

sim() { docker compose -p "$SIM_PROJECT" -f "$TEST/compose.yaml" "$@"; }
# The client runs in one container for the whole test, each call a process in it: a container started
# for each call took about 1.5s, and the test makes some 150 calls.
CLIENT=$SIM_PROJECT-client
client() { docker exec "$CLIENT" /client "$@"; }
# The client's API calls go to host $1 instead of the webmail's.
client_at() {
	host=$1
	shift
	docker exec -e WEBMAIL_HOST="$host" "$CLIENT" /client "$@"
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
# Ends the phase running and starts phase $1 (none when empty).
phase() {
	now=$(date +%s)
	[ -z "$PHASE" ] || PHASES="${PHASES}$(printf '%5ss to %5ss %5ss  %s' $((PHASE_START - START)) $((now - START)) $((now - PHASE_START)) "$PHASE")
"
	PHASE=$1
	PHASE_START=$now
}

cleanup() {
	status=$?
	phase ""
	if [ "$status" -ne 0 ]; then
		log "Logs of the install under test"
		sim exec -T server sh -c 'cd /opt/eigenpost 2>/dev/null && docker compose logs --tail 60 mox backend' ||
			log "no install logs to show"
	fi
	docker rm -f "$CLIENT" >/dev/null 2>&1 || log "no client container to remove"
	if [ -n "${KEEP:-}" ]; then
		log "KEEP is set: the simulation is still running (SIM_NET=$SIM_NET SIM_WORK=$WORK docker compose -p $SIM_PROJECT -f $TEST/compose.yaml --profile tools down -v)"
	else
		log "Teardown"
		sim --profile tools down -v --remove-orphans ||
			log "teardown failed; run: SIM_NET=$SIM_NET SIM_WORK=$WORK docker compose -p $SIM_PROJECT -f $TEST/compose.yaml --profile tools down -v"
		rm -rf "$WORK"
	fi
	printf '\n%s' "$SUMMARY"
	printf '\nPhases (start, end, duration):\n%s' "$PHASES"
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

# Writes zone $1 from its records file, with a new serial so CoreDNS reloads it. Written aside and
# renamed into place: CoreDNS reads the file every second, and one read halfway through a write loaded
# the new serial without the records after it, and never reloaded the same serial.
write_zone() {
	SERIAL=$((SERIAL + 1))
	{
		printf '%s %s.\n%s 60\n' "\$ORIGIN" "$1" "\$TTL"
		printf '@ IN SOA ns.sim. hostmaster.sim. %s 60 60 600 60\n@ IN NS ns.sim.\n' "$SERIAL"
		cat "$WORK/zones/$1.records"
	} >"$WORK/zones/db.$1.tmp"
	mv "$WORK/zones/db.$1.tmp" "$WORK/zones/db.$1"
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
	docker exec "$CLIENT" /client lookup "$1" "$2" >/dev/null 2>&1
}

# Waits until the install's mox on server $1 has nothing in its queue for $2: delivered, or never queued.
queue_drained() {
	tries=0
	while :; do
		queue=$(sim exec -T "$1" sh -c 'cd /opt/eigenpost && docker compose exec -T mox mox queue list') ||
			die "could not list $1's queue"
		printf '%s\n' "$queue" | grep -qF " to:$2 " || return 0
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || die "$1's queue still holds mail to $2: $queue"
		sleep 1
	done
}

# --- Preflight ------------------------------------------------------------------------------------

phase "preflight"
log "Preflight"
docker compose version >/dev/null || die "docker compose is needed"
docker image inspect "$WEBMAIL_IMAGE" >/dev/null 2>&1 || docker pull "$WEBMAIL_IMAGE" ||
	die "no $WEBMAIL_IMAGE image; build it with: make webmail-image WEBMAIL_SRC=../webmail, or test the pinned one with PINNED=1"
docker image inspect "$MOX_IMAGE" >/dev/null 2>&1 || docker pull "$MOX_IMAGE" ||
	die "no $MOX_IMAGE image; build it with: make mox-image MOX_SRC=../mox, or test the pinned one with PINNED=1"
docker image inspect "$POSTGRES_IMAGE" >/dev/null 2>&1 || docker pull "$POSTGRES_IMAGE"
# Built every run, from the cache after the first: a change to the client is in the next run.
sim build -q client || die "the client did not build"
docker rm -f "$CLIENT" >/dev/null 2>&1 || log "no client left from an earlier run"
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
printf '10 IN PTR mail.example.com.\n20 IN PTR mail.example.org.\n' >"$WORK/zones/$REVERSE_ZONE.records"
for zone in example.com example.org example.net "$REVERSE_ZONE"; do write_zone "$zone"; done

# --- The simulated internet -----------------------------------------------------------------------

# Runs the rest of the arguments in the background with its output in work/<project>/$1.log, and
# adds it to JOBS for await_jobs.
JOBS=
job() {
	name=$1
	shift
	"$@" >"$WORK/$name.log" 2>&1 &
	JOBS="$JOBS $name:$!"
}
# Waits for every job, prints each one's output, and fails if any failed. A job runs in a subshell, so
# its PASS lines reach the summary from its output; nothing else it sets comes back.
await_jobs() {
	failed=
	for j in $JOBS; do
		wait "${j#*:}" || failed="$failed ${j%%:*}"
		cat "$WORK/${j%%:*}.log"
		passes=$(sed -n '/^\[ *[0-9]*s\] PASS /p' "$WORK/${j%%:*}.log")
		[ -z "$passes" ] || SUMMARY="${SUMMARY}${passes}
"
	done
	JOBS=
	[ -z "$failed" ] || die "failed:$failed; the output is above"
}
# Loads the image files named into server $1, one after the other.
load_into() {
	box=$1
	shift
	for f in "$@"; do sim exec -T "$box" docker load -i "/work/$f" || return 1; done
}

phase "the simulated internet"
log "Starting DNS, Pebble and two fresh servers, and saving the images for them meanwhile"
# The images the servers load (they have no internet), saved while the servers start.
job save-images docker save -o "$WORK/images.tar" "$MOX_IMAGE" "$POSTGRES_IMAGE" "$WEBMAIL_IMAGE" "$CLIENT_IMAGE"
sim up -d dns pebble server outside
# The client, in the background for the whole run: its calls are processes in it.
sim run -d --name "$CLIENT" --entrypoint tail client -f /dev/null >/dev/null 2>&1 || die "the client did not start"
for box in server outside; do
	tries=0
	until sim exec -T "$box" docker info >/dev/null 2>&1; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || die "$box's engine did not start"
		sleep 1
	done
done
await_dns mail.example.com "$SIM_NET.10"
pass "simulated internet up"

phase "loading the images"
log "Loading the images into the two servers at once"
await_jobs
job load-server load_into server images.tar
job load-outside load_into outside images.tar
await_jobs
rm -f "$WORK/images.tar"

phase "fresh installs and setup"
log "Starting the web site already on the server under test"
# As an existing webmail is in production: a container listening on the server's loopback only.
sim exec -T server docker run -d --name existing-site --network host --restart unless-stopped \
	"$CLIENT_IMAGE" /client serve-site 8888 >/dev/null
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
		-e EIGENPOST_FIRST_TIME_SENDER_DELAY=0s \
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
# identity service and the webmail to say so.
check_identity() {
	sim exec -T "$1" sh -s "$2" "$3" <<'EOF' || die "$1's webmail does not sign in with tokens"
set -e
cd "$1"
grep -q '^EIGENPOST_IDENTITY_CLIENT_SECRET=epcs_' .env
[ "$(grep -c '^Identity:$' mox/config/mox.conf)" = 1 ]
[ "$(grep -c '^		eigenpost-webmail:$' mox/config/mox.conf)" = 1 ]
[ "$(grep -cxF "  identity: {url: \"http://$2:1080/identity/\", clientId: \"eigenpost-webmail\"}" config/eigenpost.yaml)" = 1 ]
! test -e mox/config/mox.conf.identity
docker compose logs backend 2>&1 | grep -q 'mailboxes on the bundled server sign in with tokens'
EOF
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

log "Installing example.org on the outside server, unattended"
install outside 1 "$SIM_NET.10" --domain example.org --admin bob@example.org \
	--redirect www.example.org=https://example.net/
check_identity outside /opt/eigenpost mail.example.org
grep -q 'Outbound port 25: BLOCKED' "$WORK/outside-1.log" || die "a closed port 25 was not reported"
BOB_PASSWORD=$(password "$WORK/outside-1.log")
[ -n "$BOB_PASSWORD" ] || die "no one-time password printed for --admin"
! grep -q 'setup?code=' "$WORK/outside-1.log" || die "an unattended install printed a setup link"
pass "outside installed with --admin: one-time password, no setup link, the identity service on; closed port 25 reported and not fatal"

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
pass "server installed from its domain and two sites; port 25 and reverse DNS reported; setup link printed; mox's identity service on"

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
client put-setting "$TOKEN" access '{"rules": [{"match": "example.com", "signIn": true, "addAccount": true}, {"match": "*", "signIn": false, "addAccount": false}], "blocklist": []}'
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
[ "$(sim exec -T server sh -c "cd /opt/eigenpost && docker compose exec -T postgres psql -t -A -U eigenpost -d eigenpost -c \"SELECT DISTINCT sign_in_kind, imap_tls_mode, imap_secret_encrypted IS NULL FROM mail_accounts\"")" = "eigenpost|none|t" ] ||
	die "the new install's mailboxes do not sign in as they should"
pass "the administrator's mailbox signs in with tokens; the webmail keeps no password"

log "Signing in as alice on the admin hosts and on the webmail"
client_at admin.example.com login-refused alice@example.com "$ALICE_PASSWORD"
client_at manage.example.net login-refused alice@example.com "$ALICE_PASSWORD"
client login alice@example.com "$ALICE_PASSWORD" >/dev/null
pass "alice refused with 403 administrator_required on both admin hosts; signs in to the webmail"
client caldav mail.example.com alice@example.com "$ALICE_PASSWORD" >/dev/null
pass "calendars from outside: /.well-known/caldav leads to CalDAV over HTTPS, alice's password opens it, a wrong one is refused"

# --- 5 and 6. Mail out and in ---------------------------------------------------------------------

phase "mail scenarios"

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
# A second reply would be queued by alice's mox while it takes the message, before it answers the
# outside's mox, and mox stores a message before it answers the server sending it. So once the outside's
# queue holds nothing for alice and the server's nothing for bob, any reply is in bob's inbox. The short
# wait after it is only a margin for his IMAP to show what was stored.
queue_drained outside alice@example.com
queue_drained server bob@example.org
client count mail.example.org bob@example.org "$BOB_PASSWORD" "Away $STAMP" 1 2
client set-auto-reply "$ALICE_TOKEN" "{\"on\": false, \"subject\": \"Away $STAMP\", \"body\": \"Back on Monday.\", \"days\": 7}"
pass "the auto-reply reached the outside mailbox once for two messages, signed for example.com"

# --- 7. Upgrade -----------------------------------------------------------------------------------

phase "upgrades"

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

# The outside server's re-runs, beside the rollback scenarios: they touch only the outside server and
# example.org's zone, and rollback.sh waits for them before its first mail from the outside.
outside_rerun() {
	client wait-https https://mail.example.org/healthz
	# Bob signs in to the webmail now and not again: the re-run must keep him signed in.
	BOB_COOKIE=$(client_at mail.example.org login-cookie bob@example.org "$BOB_PASSWORD")
	BOB_TOKEN=$(client_at mail.example.org renew "$BOB_COOKIE")
	client_at mail.example.org account-opens "$BOB_TOKEN" bob@example.org

	refused outside "admin.example.org is an admin host" --forward admin.example.org=http://127.0.0.1:8888
	refused outside "console.example.org is an admin host" --admin-host console.example.org --redirect console.example.org=https://example.net/
	pass "a site on an admin host refused, given before or with the host"

	log "Running the unattended install again with one more admin host and sites"
	install outside 2 "$SIM_NET.10" --admin-host console.example.org \
		--redirect www.example.org=https://example.net/welcome --redirect old.example.org=https://example.org/
	sim exec -T outside grep -qF '"console.example.org"' /opt/eigenpost/config/eigenpost.yaml ||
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
	await_dns old.example.org "$SIM_NET.20"
	client redirect https://www.example.org/anything https://example.net/welcome
	client redirect "https://old.example.org/a/b?c=1" "https://example.org/a/b?c=1"
	[ "$(sim exec -T outside grep -c '^redirect ' /opt/eigenpost/sites.conf)" = 2 ] || die "sites.conf does not hold both redirects"
	pass "the re-run changed www.example.org's redirect to a page and added old.example.org's; both have certificates"
	BOB_TOKEN=$(client_at mail.example.org renew "$BOB_COOKIE")
	client_at mail.example.org account-opens "$BOB_TOKEN" bob@example.org
	pass "bob is still signed in after the re-run"

	log "Running the install once more"
	outside_fingerprint() { sim exec -T outside sh -c "cd /opt/eigenpost && sha256sum $GENERATED"; }
	outside_fingerprint >"$WORK/outside-before.sum"
	install outside 3 "$SIM_NET.10"
	outside_fingerprint >"$WORK/outside-after.sum"
	diff "$WORK/outside-before.sum" "$WORK/outside-after.sum" || die "running the install again rewrote its files"
	BOB_TOKEN=$(client_at mail.example.org renew "$BOB_COOKIE")
	client_at mail.example.org account-opens "$BOB_TOKEN" bob@example.org
	pass "running the install again changed none of its files, and bob is still signed in"
}

# Going back from an upgrade: a failed one undoes itself, and --rollback.
phase "rollback scenarios, with the outside server's re-runs beside them"
job outside-rerun outside_rerun
# shellcheck source=test/rollback.sh
. "$TEST/rollback.sh"

# --- The admin secret never shows -----------------------------------------------------------------

phase "the secrets search"
log "Searching the logs and the install's output for the mail server's admin password and the webmail's secret there"
# grep -c prints the count whatever it finds; its exit status only says whether it was zero.
leaks=$(sim exec -T server sh -c \
	"cd /opt/eigenpost && docker compose logs --no-color >/tmp/logs 2>&1 && cat /work/server-*.log >>/tmp/logs &&
		echo count=\$(grep -cF -e \"\$(cat config/mox-admin-password)\" -e epcs_ /tmp/logs)")
[ "$leaks" = count=0 ] || die "the secrets search: $leaks"
! grep -q epcs_ "$WORK"/*.log || die "an install printed the webmail's secret"
pass "neither secret is in a log line or the install's output"
