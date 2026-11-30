#!/bin/sh
# Proves install.sh end to end on a simulated internet (test/compose.yaml): two fresh servers install
# from nothing, their printed records go into the DNS, Pebble issues the certificates, the administrator
# adds a mailbox through the dashboard's API, mail goes out and comes back signed, and a second run of
# the install upgrades without losing anything. Everything is torn down at the end; KEEP=1 keeps it.
#
# Needs Docker with the compose plugin, and the webmail image in $WEBMAIL_IMAGE (default
# imapio-webmail:dev; `make webmail-image` builds it). Internet is needed only to pull missing images.

set -eu

TEST=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$TEST")
WORK=$TEST/work
WEBMAIL_IMAGE=${WEBMAIL_IMAGE:-imapio-webmail:dev}

pin() { sed -n "s/^$1=//p" "$ROOT/install.sh"; }
MOX_IMAGE=$(pin MOX_IMAGE_PIN)
POSTGRES_IMAGE=$(pin POSTGRES_IMAGE_PIN)

START=$(date +%s)
SUMMARY=

sim() { docker compose -f "$TEST/compose.yaml" "$@"; }
client() { sim run --rm -T client "$@"; }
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
for image in "$MOX_IMAGE" "$POSTGRES_IMAGE"; do
	docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
done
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
printf '10 IN PTR mail.example.com.\n20 IN PTR mail.example.org.\n' >"$WORK/zones/2.0.192.in-addr.arpa.records"
for zone in example.com example.org 2.0.192.in-addr.arpa; do write_zone "$zone"; done

# --- The simulated internet -----------------------------------------------------------------------

log "Starting DNS, Pebble and two fresh servers"
sim up -d dns pebble server outside
for box in server outside; do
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
docker save -o "$WORK/images.tar" "$MOX_IMAGE" "$POSTGRES_IMAGE" "$WEBMAIL_IMAGE"
for box in server outside; do sim exec -T "$box" docker load -i /work/images.tar; done
rm -f "$WORK/images.tar"

log "Trusting Pebble"
# Pebble's own certificate, then the root it issues from, which it makes anew at every start.
sim cp pebble:/test/certs/pebble.minica.pem "$WORK/minica.pem"
client fetch https://pebble:15000/roots/0 --cafile /work/minica.pem >"$WORK/pebble-root.pem"
cat "$WORK/minica.pem" "$WORK/pebble-root.pem" >"$WORK/ca.pem"
pass "test CA trusted"

# --- 1. Install from nothing ----------------------------------------------------------------------

# Runs install.sh on server $1, with the remaining arguments, and keeps its output in work/$1-$2.log.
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
		-e IMAPIO_PORT25_CHECK="$port25" \
		"$box" sh /src/install.sh --yes "$@" >"$WORK/$box-$run.log" 2>&1 || status=$?
	cat "$WORK/$box-$run.log"
	[ "${status:-0}" -eq 0 ] || die "install.sh on $box failed ($status)"
}
records() { sed -n '/^BEGIN DNS RECORDS$/,/^END DNS RECORDS$/p' "$1" | sed '1d;$d'; }
password() { sed -n 's/^Password: *//p' "$1"; }

log "Installing example.org on the outside server"
install outside 1 192.0.2.10 --domain example.org --admin bob@example.org
grep -q 'Outbound port 25: BLOCKED' "$WORK/outside-1.log" || die "a closed port 25 was not reported"
pass "outside installed; closed port 25 reported and not fatal"

log "Installing example.com on the server under test"
install server 1 192.0.2.20 --domain example.com --admin admin@example.com
grep -q 'Outbound port 25: open' "$WORK/server-1.log" || die "the open port 25 was not found"
grep -q 'Reverse DNS of 192.0.2.10: mail.example.com (matches)' "$WORK/server-1.log" || die "reverse DNS not checked"
ADMIN_PASSWORD=$(password "$WORK/server-1.log")
BOB_PASSWORD=$(password "$WORK/outside-1.log")
if [ -z "$ADMIN_PASSWORD" ] || [ -z "$BOB_PASSWORD" ]; then die "no one-time password printed"; fi
pass "server installed; port 25 and reverse DNS reported; one-time password printed"

# --- 2. The printed records, and certificates -----------------------------------------------------

log "Setting the printed records"
records "$WORK/server-1.log" >"$WORK/zones/example.com.records"
records "$WORK/outside-1.log" >"$WORK/zones/example.org.records"
grep -q '_domainkey.example.com.' "$WORK/zones/example.com.records" || die "no DKIM record printed"
write_zone example.com
write_zone example.org
await_dns mta-sts.example.com 192.0.2.10
await_dns mta-sts.example.org 192.0.2.20
pass "records from mox set in DNS"

log "Waiting for certificates from Pebble"
client wait-https \
	https://mail.example.com/healthz https://mta-sts.example.com/.well-known/mta-sts.txt \
	https://mail.example.org/healthz https://mta-sts.example.org/.well-known/mta-sts.txt
pass "certificates issued; the webmail answers over HTTPS through mox"

log "Checking that only mox faces the network"
# The admin and account interfaces, plain IMAP and submission, the webmail and the database.
client closed mail.example.com 1080 143 587 8090 5432
pass "admin interface, plain mail ports, webmail and database closed from outside"

# --- 3 and 4. The dashboard -----------------------------------------------------------------------

log "Signing in as the administrator and adding alice@example.com"
TOKEN=$(client login admin@example.com "$ADMIN_PASSWORD")
ALICE_PASSWORD=sim-$(date +%s)-alice
client add-mailbox "$TOKEN" alice@example.com "$ALICE_PASSWORD"
client mailboxes "$TOKEN" example.com | grep -qx alice@example.com || die "alice is not listed"
pass "administrator signed in; alice@example.com added through the admin API"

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

# --- 7. Upgrade -----------------------------------------------------------------------------------

# Every file the install generated, the database excepted: mox's domains.conf changed when alice was
# added, and must not change again now.
GENERATED='.env .first-mailbox config/imapio.yaml config/mox-admin-password keys/keyset.json mox/config/mox.conf mox/config/domains.conf mox/config/adminpasswd mox/config/dkim/*'
fingerprint() { sim exec -T server sh -c "cd /opt/imapio && sha256sum $GENERATED"; }

log "Running the install again (the upgrade)"
fingerprint >"$WORK/before.sum"
install server 2 192.0.2.20
fingerprint >"$WORK/after.sum"
diff "$WORK/before.sum" "$WORK/after.sum" || die "the upgrade rewrote generated files"
grep -q '^Password: *unchanged' "$WORK/server-2.log" || die "the upgrade changed the administrator's password"
pass "upgrade kept every generated file"

TOKEN=$(client login admin@example.com "$ADMIN_PASSWORD")
client mailboxes "$TOKEN" example.com | grep -qx alice@example.com || die "alice is gone after the upgrade"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "$IN_SUBJECT"
pass "after the upgrade: administrator still administrator, alice and her mail still there"

# --- The admin secret never shows -----------------------------------------------------------------

log "Searching the logs for the mail server's admin password"
# grep -c prints the count whatever it finds; its exit status only says whether it was zero.
leaks=$(sim exec -T server sh -c \
	"cd /opt/imapio && docker compose logs --no-color >/tmp/logs 2>&1 && echo count=\$(grep -cF \"\$(cat config/mox-admin-password)\" /tmp/logs)")
[ "$leaks" = count=0 ] || die "the admin password search: $leaks"
pass "the admin password is in no log line"
