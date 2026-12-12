#!/bin/sh
# Installs Eigenpost on one fresh Linux server: the mox mail server, the webmail and its database.
# mox owns ports 80 and 443 itself, gets its certificates over ACME, and forwards the mail host's web
# requests to the webmail on the loopback interface.
#
# Run as root. It asks two things, the mail domain and the mail host, or takes them as flags:
#   sh install.sh --domain example.com [--mail-host mail.example.com] [--dir /opt/eigenpost]
#                 [--ip 192.0.2.10] [--public-ip 198.51.100.7] [--yes]
# At the end it prints the DNS records and a one-time setup link; the browser does the rest (the first
# administrator, who may sign in, the admin app's addresses).
#
# An unattended install names the administrator and the admin app's hosts outright and skips the
# browser setup:
#   sh install.sh --yes --domain example.com --admin alice@example.com [--admin-host admin.example.com]...
#
# Other web sites on this server keep working through mox's web server, which now owns 80 and 443:
#   --forward webmail.example.net=http://127.0.0.1:8888   forwarded to a service on this machine
#   --redirect www.example.com=https://example.org/       redirected elsewhere
# They are kept in sites.conf in the install folder; a re-run keeps them and adds the ones it is given.
#
# Running it again upgrades: it pulls the versions images/Dockerfile pins and restarts, and keeps every
# file it generated before, so mailboxes, mail, users and settings stay. An --admin-host given on a
# re-run is added to the ones already there.
#
# A server that already runs Eigenpost's webmail on its own (its compose folder with .env.prod, keys/
# and config/), also one from before the rename when it was Imapio, moves into a new install with
# everything it holds: people, sessions, settings, stored passwords, keys and brands. Stop that webmail
# first, keeping its database running:
#   sh install.sh --domain example.com --webmail-from /opt/webmail [--webmail-dump webmail.dump]
#
# For tests, these environment variables replace the real internet:
#   EIGENPOST_ACME_DIRECTORY   the certificate authority's ACME directory (default Let's Encrypt)
#   EIGENPOST_EXTRA_CA         a PEM file of extra certificate authorities mox trusts
#   EIGENPOST_WEBMAIL_IMAGE    the webmail image to run instead of the pinned one
#   EIGENPOST_MOX_IMAGE        the mox image to run instead of the pinned one
#   EIGENPOST_PORT25_CHECK     host[:port] the outbound port 25 check connects to

set -eu

# mox drops root after binding its ports; this numeric user owns its files. A number, so the host needs
# no matching account.
MOX_UID=50025

ACME_DIRECTORY=${EIGENPOST_ACME_DIRECTORY:-https://acme-v02.api.letsencrypt.org/directory}
EXTRA_CA=${EIGENPOST_EXTRA_CA:-}
PORT25_CHECK=${EIGENPOST_PORT25_CHECK:-gmail-smtp-in.l.google.com}

DOMAIN=
MAIL_HOST=
ADMIN_HOSTS=
ADMIN=
# The web sites given as flags, one "kind|host|URL" word each.
NEW_SITES=
# Set by --dir; /opt/eigenpost otherwise, or /opt/imapio when an install made before the rename is there.
DIR=
IPS=
PUBLIC_IP=
ASSUME_YES=
ROLLBACK=
FAILED_BECAUSE=
# The webmail moved in, and a dump of its database to load instead of dumping it here.
MOVE_FROM=
MOVE_DUMP=

T=$(printf '\t')

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
	FAILED_BECAUSE=$*
	printf 'install: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: install.sh [--domain example.com] [--mail-host mail.example.com] [--dir /opt/eigenpost]
                  [--ip ADDRESS[,ADDRESS]] [--public-ip ADDRESS] [--yes]
                  [--admin alice@example.com] [--admin-host admin.example.com]...
                  [--forward host=http://127.0.0.1:PORT]... [--redirect host=https://other.example/]...
                  [--webmail-from /opt/webmail [--webmail-dump FILE]]
       install.sh --rollback [--dir /opt/eigenpost] [--yes]

  --domain      the first mail domain
  --mail-host   the mail server's host name (default mail.<domain>); the webmail answers there
  --dir         where everything is kept (default /opt/eigenpost, or /opt/imapio when an install
                from before the rename to Eigenpost is there)
  --ip          the addresses mox listens on for the internet (default: this server's outgoing ones)
  --public-ip   the public address, when the server sits behind a one-to-one NAT
  --yes         never ask; fail when an answer is missing

Without --admin, the install prints a one-time setup link, and the first administrator, who may sign in
and the admin app's addresses are set in the browser. For an unattended install:

  --admin       the administrator's address in the domain; it becomes the first mailbox, with a
                password printed once, and the browser setup is skipped. A new install only
  --admin-host  a host name for the admin app, on any domain (with --admin, default admin.<domain>);
                repeat for more. On a re-run, each one given is added to those already there

Other web sites on this server, served through mox, which owns ports 80 and 443 (each gets its
certificate through mox and its DNS record printed at the end):

  --forward     host=URL: forward the host's requests to a web server, usually one on this machine
                (http://127.0.0.1:8888). It gets the original Host header and the client's address in
                X-Forwarded-For. Repeat for more
  --redirect    host=URL: redirect the host's requests. https://other.example/ keeps the path
                (/a?b goes to https://other.example/a?b); a URL with a path sends every request
                there. Repeat for more

Sites are kept in sites.conf in the install folder. A re-run keeps them, adds the ones it is given,
and changes a host given again. The mail host and the admin app's hosts can't be sites.

Moving a webmail already on this server into a new install (not with --admin):

  --webmail-from  the folder Eigenpost's webmail runs from: its .env.prod (or .env), keys/keyset.json and
                  config/, also one from before the rename, when it was Imapio. Its database is dumped
                  from its running Postgres container; stop the rest of it first. The folder is only read
  --webmail-dump  a dump of that database (pg_dump --format=custom) to load instead, when its Postgres
                  is stopped

A re-run upgrades. Before it changes anything it saves a snapshot in backups/ in the install folder
(settings and files, image versions, the database, mox's mail data; the last 3 are kept), and a
failed upgrade puts it back by itself.

  --rollback    put the last snapshot back after an upgrade that went wrong later: image versions,
                settings and files, database and mail data. Mail and changes since then are not in
                the server it puts back; what it replaces is kept. Asks first, unless --yes
EOF
}

while [ $# -gt 0 ]; do
	case $1 in
	--domain) DOMAIN=${2:-}; shift 2 ;;
	--admin) ADMIN=${2:-}; shift 2 ;;
	--mail-host) MAIL_HOST=${2:-}; shift 2 ;;
	--admin-host) ADMIN_HOSTS="$ADMIN_HOSTS ${2:-}"; shift 2 ;;
	--forward | --redirect)
		case ${2:-} in
		*=*) ;;
		*) die "$1 takes host=URL, as in $1 www.example.com=https://example.org/" ;;
		esac
		# The full check comes later; this keeps the list's words whole.
		case $2 in
		*[!A-Za-z0-9._~:/%=-]*) die "$1 $2: only letters, digits and . _ ~ : / % - are allowed" ;;
		esac
		NEW_SITES="$NEW_SITES ${1#--}|${2%%=*}|${2#*=}"
		shift 2
		;;
	--dir) DIR=${2:-}; shift 2 ;;
	--webmail-from) MOVE_FROM=${2:-}; shift 2 ;;
	--webmail-dump) MOVE_DUMP=${2:-}; shift 2 ;;
	--ip) IPS=$(printf '%s' "${2:-}" | tr ',' ' '); shift 2 ;;
	--public-ip) PUBLIC_IP=${2:-}; shift 2 ;;
	--yes | -y) ASSUME_YES=1; shift ;;
	--rollback) ROLLBACK=1; shift ;;
	-h | --help) usage; exit 0 ;;
	*) usage >&2; die "unknown option: $1" ;;
	esac
done

[ "$(id -u)" -eq 0 ] || die "run as root: mox binds ports 25, 80 and 443"

# Before the rename to Eigenpost, installs went into /opt/imapio. A re-run without --dir keeps such an
# install where it is rather than making a second one beside it. Moving a webmail in always makes a
# new install.
if [ -z "$DIR" ]; then
	DIR=/opt/eigenpost
	if [ -z "$MOVE_FROM" ] && ! [ -f "$DIR/.env" ] && [ -f /opt/imapio/.env ]; then
		DIR=/opt/imapio
	fi
fi
# Absolute, as compose records the folder it ran from, by which the install's containers are found.
if [ -d "$DIR" ]; then DIR=$(cd "$DIR" && pwd); fi

SRC=$(cd "$(dirname "$0")" && pwd)
[ -f "$SRC/compose.yaml" ] || die "compose.yaml must sit beside install.sh"

# The versions this bundle runs are pinned in images/Dockerfile, one FROM line per image, so that
# Dependabot finds them and proposes newer releases; nothing builds it. Changing them there and
# re-running is the upgrade.
PINS=$SRC/images/Dockerfile
[ -f "$PINS" ] || die "images/Dockerfile must sit beside install.sh: it pins the versions to run"
# The image of the FROM line named $1 (its "AS" name), which must appear exactly once.
pin() {
	[ "$(grep -c "^FROM [^ ]* AS $1\$" "$PINS")" = 1 ] ||
		die "images/Dockerfile must pin the $1 image once, as: FROM <image>:<tag> AS $1"
	sed -n "s/^FROM \([^ ]*\) AS $1\$/\1/p" "$PINS"
}
MOX_IMAGE_PIN=$(pin mox)
WEBMAIL_IMAGE_PIN=$(pin webmail)
POSTGRES_IMAGE_PIN=$(pin postgres)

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

# The value of $1 in environment file $2. An EIGENPOST_ name falls back to its IMAPIO_ name, which a
# file written before the rename to Eigenpost holds.
file_value() {
	v=$(sed -n "s/^$1=//p" "$2" | tail -n 1)
	case $1 in
	EIGENPOST_*) [ -n "$v" ] || v=$(sed -n "s/^IMAPIO_${1#EIGENPOST_}=//p" "$2" | tail -n 1) ;;
	esac
	printf '%s\n' "$v"
}
# A value already in the install's .env wins over a question: a re-run asks nothing.
env_value() {
	[ -f "$DIR/.env" ] || return 0
	file_value "$1" "$DIR/.env"
}

# Sets $1 to $2 in the install's .env, under the comment $3 when it is new there. Only the shell's own
# printf sees the value, so a secret is never in a process's arguments.
set_env_value() {
	{
		grep -v "^$1=" "$DIR/.env" || :
		if ! grep -q "^$1=" "$DIR/.env"; then printf '\n# %s\n' "$3"; fi
		printf '%s=%s\n' "$1" "$2"
	} >"$DIR/.env.new"
	mv "$DIR/.env.new" "$DIR/.env"
}

# --- Snapshots: what an upgrade can go back to ---------------------------------------------------

# Before an upgrade changes anything it saves, in backups/<UTC time>/: the install's own files
# (files/, mox's configuration as files/mox-config), the image each service ran (images), the webmail's
# database (webmail.dump) and its schema version (schema), and mox's data as mox itself backs it up while
# it runs, then verified (mox/data). A snapshot is whole once it has its "complete" file.
BACKUPS=$DIR/backups
SNAPSHOTS_KEPT=3
SNAPSHOT_FILES='.env compose.yaml sites.conf config keys'
SNAP=
# Set once the snapshot is made: a failure from then on undoes the upgrade.
ARMED=
# Set once the new versions may have started, and once the webmail began trading passwords for tokens.
STARTED=
TOKENS_TURNED_ON=
# Where a restore puts what it replaces, and the name the replaced database keeps.
REPLACED=
ASIDE_DB=
PG=

now_stamp() { date -u +%Y%m%dT%H%M%SZ; }

# The running container of the install's service $1. Found by the folder compose ran from, so an
# install started under another project name is found too.
running() {
	c=$("$ENGINE" ps -q --filter "label=com.docker.compose.project.working_dir=$DIR" \
		--filter "label=com.docker.compose.service=$1" | head -n 1)
	[ -n "$c" ] || c=$(compose ps -q "$1" 2>/dev/null | head -n 1)
	printf '%s' "$c"
}

# Starts the database when it isn't running and waits, two minutes at most, until it answers; PG is its
# container then.
postgres_ready() {
	PG=$(running postgres)
	[ -n "$PG" ] || compose up -d --no-deps postgres >/dev/null || return 1
	tries=0
	while :; do
		PG=$(running postgres)
		if [ -n "$PG" ] && "$ENGINE" exec "$PG" pg_isready -q -h 127.0.0.1 >/dev/null 2>&1; then
			return 0
		fi
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || return 1
		sleep 2
	done
}
# A setting of the database container's environment: its user and database are named there.
pg_env() { "$ENGINE" exec "$PG" printenv "$1"; }
# psql on the database $1 with the SQL on stdin, as the database's user.
pg_sql() {
	"$ENGINE" exec -i "$PG" psql -v ON_ERROR_STOP=1 -q -t -A -U "$(pg_env POSTGRES_USER)" -d "$1"
}
# The webmail's schema version as its migrate keeps it ("27|f": version, dirty), or "unknown".
schema_version() {
	if db=$(pg_env POSTGRES_DB) && v=$(echo 'SELECT version, dirty FROM schema_migrations;' | pg_sql "$db") && [ -n "$v" ]; then
		printf '%s\n' "$v"
	else
		echo unknown
	fi
}

# Kilobytes free where $1 is.
free_kb() { df -Pk "$1" | awk 'NR == 2 { print $4 }'; }
# Kilobytes the files under the folders given take, mail messages left out: a snapshot links those
# rather than copying them.
copied_kb() { find "$@" -type f ! -path '*/msg/*' -exec du -k {} + | awk '{ s += $1 } END { print s + 0 }'; }

# Copies mox's data folder $1 to $2, which must not exist. mox never changes a message file once
# written, so both copies share them; every other file is copied, so mox's writes reach one copy only.
copy_mox_data() {
	if ! cp -al "$1" "$2"; then
		say "Linking the message files failed (another file system?); copying them instead"
		rm -rf "$2"
		cp -a "$1" "$2"
		return
	fi
	# Listed first: the copies made below must not be listed themselves.
	list=$(find "$2" -type f ! -path '*/msg/*') || return 1
	printf '%s\n' "$list" | while IFS= read -r f; do
		[ -n "$f" ] || continue
		cp -p "$f" "$f.copy" || exit 1
		mv "$f.copy" "$f" || exit 1
	done
}

# The snapshots, oldest first; a whole one has its "complete" file.
snapshots() {
	for d in "$BACKUPS"/[0-9]*/; do
		if [ -f "${d}complete" ]; then printf '%s\n' "${d%/}"; fi
	done
}
# An image ref the snapshot $1 recorded for $2 (MOX_IMAGE, WEBMAIL_IMAGE, POSTGRES_IMAGE); $3 = 3 for
# its image ID.
snapshot_image() { awk -v k="$2" -v f="${3:-2}" '$1 == k { print $f }' "$1/images"; }

snapshot_failed() {
	rm -rf "$SNAP" "$DIR/mox/data/tmp/eigenpost-snapshot-$stamp"
	die "could not make the snapshot an upgrade makes first: $1. Nothing was changed"
}

# Saves what the upgrade is about to change. Stops the install when that can't be done.
snapshot() {
	step "Snapshot"
	# It holds the settings' secrets and the database: for root alone.
	umask 077
	stamp=$(now_stamp)
	SNAP=$BACKUPS/$stamp
	[ ! -e "$SNAP" ] || die "$SNAP is there already; run this again"
	# Room for the database's files, mox's except its messages, and the install's files, with 256 MB to
	# spare: an estimate, on the large side, since the dump is smaller than the database.
	need=$(copied_kb "$DIR/postgres" "$DIR/mox/data" "$DIR/mox/config" "$DIR/config" "$DIR/keys")
	mkdir -p "$BACKUPS"
	if [ "$(stat -c %d "$DIR/mox/data")" != "$(stat -c %d "$BACKUPS")" ]; then
		# The messages can't be linked across file systems, so they are copied too.
		need=$((need + $(du -sk "$DIR/mox/data" | cut -f 1)))
	fi
	need=$((need + 262144))
	free=$(free_kb "$BACKUPS")
	[ "$free" -ge "$need" ] ||
		die "not enough free disk space for the snapshot an upgrade makes before it changes anything: about $((need / 1024)) MB needed in $BACKUPS, $((free / 1024)) MB free. Make room (earlier snapshots are in $BACKUPS) and run this again. Nothing was changed"

	mkdir -p "$SNAP/files"
	for f in $SNAPSHOT_FILES; do
		[ -e "$DIR/$f" ] || continue
		cp -a "$DIR/$f" "$SNAP/files/$f" || snapshot_failed "copying $DIR/$f"
	done
	cp -a "$DIR/mox/config" "$SNAP/files/mox-config" || snapshot_failed "copying $DIR/mox/config"

	for key in MOX_IMAGE WEBMAIL_IMAGE POSTGRES_IMAGE; do
		ref=$(env_value "$key")
		[ -n "$ref" ] || continue
		id=$("$ENGINE" image inspect --format '{{.Id}}' "$ref") || snapshot_failed "the image $ref, which runs now, is not on this server"
		printf '%s %s %s\n' "$key" "$ref" "$id"
	done >"$SNAP/images"

	postgres_ready || snapshot_failed "the database did not answer"
	"$ENGINE" exec "$PG" pg_dump -U "$(pg_env POSTGRES_USER)" -d "$(pg_env POSTGRES_DB)" --format=custom \
		>"$SNAP/webmail.dump" </dev/null || snapshot_failed "dumping the webmail's database"
	[ "$(head -c 5 "$SNAP/webmail.dump")" = PGDMP ] || snapshot_failed "the database dump is not one"
	schema_version >"$SNAP/schema"
	say "Database: dumped, schema version $(cat "$SNAP/schema")"

	# mox's own backup is consistent while it runs; copying its files then would not be. It writes where
	# mox can, in its data folder, where the messages are linked; from there it moves into the snapshot.
	mox=$(running mox)
	if [ -n "$mox" ]; then
		"$ENGINE" exec "$mox" mox backup "/mox/data/tmp/eigenpost-snapshot-$stamp" </dev/null ||
			snapshot_failed "mox's backup of its data"
		mv "$DIR/mox/data/tmp/eigenpost-snapshot-$stamp" "$SNAP/mox" || snapshot_failed "moving mox's backup"
	else
		# A stopped mox: its files are as consistent as they get.
		mkdir "$SNAP/mox"
		copy_mox_data "$DIR/mox/data" "$SNAP/mox/data" || snapshot_failed "copying mox's data"
	fi
	"$ENGINE" run --rm --network none -v "$SNAP/mox/data:/snapshot" "$(env_value MOX_IMAGE)" \
		mox verifydata /snapshot </dev/null || snapshot_failed "mox's check of its backup found errors (above)"
	say "Mail: backed up by mox and verified"

	date -u >"$SNAP/complete"
	say "Snapshot: $SNAP"

	# The last few are kept; one left unfinished by an interrupted run is never used, so it goes too.
	for d in "$BACKUPS"/[0-9]*/; do
		[ -d "$d" ] || continue
		if ! [ -f "${d}complete" ]; then
			rm -rf "${d%/}"
			say "Unfinished snapshot ${d%/} removed"
		fi
	done
	count=$(snapshots | wc -l)
	if [ "$count" -gt "$SNAPSHOTS_KEPT" ]; then
		snapshots | head -n $((count - SNAPSHOTS_KEPT)) | while IFS= read -r d; do
			rm -rf "$d"
			say "Snapshot $d removed: the last $SNAPSHOTS_KEPT are kept"
		done
	fi
}

# --- Putting a snapshot back ---------------------------------------------------------------------

# Each step returns 1 when it fails; restore_failed then says what is where.

# Stops every container of the install, whatever project it runs under.
stop_install() {
	ids=$("$ENGINE" ps -q --filter "label=com.docker.compose.project.working_dir=$DIR")
	if [ -n "$ids" ]; then printf '%s\n' "$ids" | xargs "$ENGINE" stop >/dev/null || return 1; fi
	compose stop >/dev/null 2>&1 || return 1
}
# The install's files from snapshot $1, keys/ too with $2 = keys (the keys go with the database). What
# they replace goes to $REPLACED.
put_back_files() {
	mkdir -p "$REPLACED" || return 1
	for f in $SNAPSHOT_FILES; do
		[ "$f" != keys ] || [ "${2:-}" = keys ] || continue
		if [ -e "$DIR/$f" ]; then mv "$DIR/$f" "$REPLACED/$f" || return 1; fi
		if [ -e "$1/files/$f" ]; then cp -a "$1/files/$f" "$DIR/$f" || return 1; fi
	done
}
put_back_mox_config() {
	mkdir -p "$REPLACED/mox" || return 1
	mv "$DIR/mox/config" "$REPLACED/mox/config" || return 1
	cp -a "$1/files/mox-config" "$DIR/mox/config"
}
# mox's data, with mox stopped. Each account's mailboxes then get a new UID validity: mail that came
# after the snapshot is gone, and IMAP clients, the webmail's among them, would otherwise take new
# messages for the ones they remember under the same numbers.
put_back_mail() {
	owner=$(stat -c %u:%g "$DIR/mox/data") || return 1
	mkdir -p "$REPLACED/mox" || return 1
	mv "$DIR/mox/data" "$REPLACED/mox/data" || return 1
	copy_mox_data "$1/mox/data" "$DIR/mox/data" || return 1
	# The backup's mark of the mox that made it; in a live data folder mox's next backup trips over it.
	rm -f "$DIR/mox/data/moxversion"
	for a in "$DIR"/mox/data/accounts/*/; do
		[ -d "$a" ] || continue
		account=$(basename "$a")
		compose run --rm --no-deps -T mox mox bumpuidvalidity "$account" </dev/null >/dev/null ||
			say "Could not renew the UID validity of $account; its mail apps may show stale messages until they are set up again"
	done
	chown -R "$owner" "$DIR/mox/data"
}
# Each image the snapshot $1 ran, under the name it ran by.
put_back_images() {
	while read -r key ref id; do
		[ -n "$id" ] || continue
		if [ "$("$ENGINE" image inspect --format '{{.Id}}' "$ref" 2>/dev/null)" = "$id" ]; then
			continue
		elif "$ENGINE" image inspect "$id" >/dev/null 2>&1; then
			"$ENGINE" tag "$id" "$ref" || return 1
		else
			say "$ref ($key) is no longer on this server; pulling it"
			"$ENGINE" pull "$ref" || return 1
		fi
	done <"$1/images"
}
# The webmail's database from snapshot $1, into a database of the same name. The one it replaces is
# kept under another name, ASIDE_DB.
put_back_database() {
	postgres_ready || return 1
	db=$(pg_env POSTGRES_DB) && user=$(pg_env POSTGRES_USER) || return 1
	case $db$user in
	"" | *[!A-Za-z0-9_]*) say "The database's name or user is not a plain name: $db, $user"; return 1 ;;
	esac
	ASIDE_DB=${db}_before_rollback_$(date -u +%Y%m%d%H%M%S)
	printf '%s\n' \
		"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$db' AND pid <> pg_backend_pid();" \
		"ALTER DATABASE \"$db\" RENAME TO \"$ASIDE_DB\";" \
		"CREATE DATABASE \"$db\" OWNER \"$user\";" | pg_sql postgres >/dev/null || return 1
	if "$ENGINE" exec -i "$PG" pg_restore -U "$user" -d "$db" --no-owner --no-acl --exit-on-error \
		--single-transaction <"$1/webmail.dump"; then
		return 0
	fi
	# The new database is empty after a failed single transaction; the old one takes its name again.
	printf '%s\n' "DROP DATABASE \"$db\";" "ALTER DATABASE \"$ASIDE_DB\" RENAME TO \"$db\";" | pg_sql postgres >/dev/null ||
		say "The database as it was is still named $ASIDE_DB"
	return 1
}
# Starts the install from its files and waits, two minutes for each, until mox and the webmail answer.
start_install() {
	compose up -d --remove-orphans || return 1
	tries=0
	until compose exec -T mox mox config account list >/dev/null 2>&1; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || return 1
		sleep 2
	done
	tries=0
	until compose exec -T mox wget -q -O /dev/null http://127.0.0.1:8090/healthz >/dev/null 2>&1; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || return 1
		sleep 2
	done
}
restore_failed() {
	say "" >&2
	say "install: putting the snapshot back stopped at: $1." >&2
	say "  The snapshot is whole in $SNAP; what was replaced so far is in $REPLACED." >&2
	[ -z "$ASIDE_DB" ] || say "  The database as it was before is named $ASIDE_DB." >&2
	say "  Nothing was deleted. Fix the cause (see the output above and: $ENGINE compose -f $DIR/compose.yaml logs)," >&2
	say "  then run: sh install.sh --rollback --dir $DIR" >&2
	say "  By hand: stop everything; put the snapshot's files/ back in $DIR, files/mox-config as mox/config" >&2
	say "  and mox/data as mox/data; load webmail.dump into an empty database with pg_restore; start again." >&2
	exit 1
}
# The versions snapshot $1 ran, for the reports.
snapshot_versions() {
	printf 'webmail %s, mox %s' "$(snapshot_image "$1" WEBMAIL_IMAGE)" "$(snapshot_image "$1" MOX_IMAGE)"
}

# A failed upgrade puts back what it changed. Files always; the database (and the keys with it) when a
# migration ran or the webmail began trading passwords for tokens; mox's data when a different mox ran
# on it. Then the old versions start.
undo_upgrade() {
	step "Undoing the upgrade"
	reason=${FAILED_BECAUSE:-a step stopped with status $1; its output is above}
	say "The upgrade failed: $reason"
	REPLACED=$BACKUPS/replaced-$(now_stamp)
	if [ -z "$STARTED" ]; then
		# Nothing new has run: only files changed, and mox reloads its own when they change back.
		put_back_files "$SNAP" || restore_failed "putting the install's files back"
		if ! diff -r "$SNAP/files/mox-config" "$DIR/mox/config" >/dev/null 2>&1; then
			put_back_mox_config "$SNAP" || restore_failed "putting mox's configuration back"
			compose restart mox >/dev/null || restore_failed "restarting mox"
		fi
		say "The upgrade was undone, before anything was restarted: its files are as they were, and the"
		say "server runs what it ran ($(snapshot_versions "$SNAP"))."
		say "Files it replaced are in $REPLACED."
		return
	fi
	migrated=
	mail=
	PG=$(running postgres)
	schema=unknown
	[ -z "$PG" ] || schema=$(schema_version)
	if [ -n "$TOKENS_TURNED_ON" ] || [ "$schema" = unknown ] || [ "$schema" != "$(cat "$SNAP/schema")" ]; then
		migrated=1
	fi
	new_mox=$("$ENGINE" image inspect --format '{{.Id}}' "$(env_value MOX_IMAGE)" 2>/dev/null || echo unknown)
	[ "$new_mox" = "$(snapshot_image "$SNAP" MOX_IMAGE 3)" ] || mail=1

	stop_install || restore_failed "stopping the install"
	put_back_files "$SNAP" "${migrated:+keys}" || restore_failed "putting the install's files back"
	put_back_images "$SNAP" || restore_failed "putting the images back"
	put_back_mox_config "$SNAP" || restore_failed "putting mox's configuration back"
	if [ -n "$mail" ]; then put_back_mail "$SNAP" || restore_failed "putting mox's data back"; fi
	if [ -n "$migrated" ]; then put_back_database "$SNAP" || restore_failed "putting the database back"; fi
	start_install || restore_failed "starting the previous versions (they did not answer within two minutes)"
	say "The upgrade was undone: the server runs what it ran before ($(snapshot_versions "$SNAP")),"
	say "with its files${migrated:+, database}${mail:+, mail data} as they were at ${SNAP##*/}."
	say "What it replaced is in $REPLACED."
	if [ -n "$migrated" ]; then
		say "The database put back because the upgrade had changed it; the changed one is kept as $ASIDE_DB."
	fi
	if [ -n "$mail" ]; then
		say "mox's data put back because the new mox had run on it; mail that came in meanwhile is only in"
		say "$REPLACED/mox/data."
	fi
}
on_exit() {
	status=$?
	if [ -z "$ARMED" ] || [ "$status" -eq 0 ]; then return 0; fi
	ARMED=
	trap - EXIT
	set +e
	undo_upgrade "$status"
	exit 1
}

# install.sh --rollback: the last snapshot back, everything in it.
rollback() {
	[ -f "$DIR/.env" ] || die "no install in $DIR; pass --dir"
	SNAP=$(snapshots | tail -n 1)
	[ -n "$SNAP" ] || die "no snapshot in $BACKUPS; an upgrade makes one before it changes anything"
	say "Snapshot:  $SNAP"
	say "Then:      $(snapshot_versions "$SNAP")"
	say "Now:       webmail $(env_value WEBMAIL_IMAGE), mox $(env_value MOX_IMAGE)"
	say "It puts back the image versions, settings and files, the webmail's database and mox's mail data as"
	say "they were then. Mail that came in and changes made since are not in the server it puts back; what it"
	say "replaces is kept beside it."
	# Room for the database again and mox's files except the messages, which are linked: an estimate.
	need=$(($(copied_kb "$SNAP/mox/data" "$SNAP/files") + 4 * $(du -k "$SNAP/webmail.dump" | cut -f 1) + 262144))
	free=$(free_kb "$BACKUPS")
	[ "$free" -ge "$need" ] ||
		die "not enough free disk space to put the snapshot back: about $((need / 1024)) MB needed, $((free / 1024)) MB free. Nothing was changed"
	if [ -z "$ASSUME_YES" ]; then
		[ -t 0 ] || die "--rollback asks before it changes anything; pass --yes to go ahead without asking"
		printf 'Type yes to go back to it: ' >&2
		read -r answer
		[ "$answer" = yes ] || die "nothing was changed"
	fi
	step "Rolling back to ${SNAP##*/}"
	umask 077
	REPLACED=$BACKUPS/replaced-$(now_stamp)
	stop_install || restore_failed "stopping the install"
	put_back_files "$SNAP" keys || restore_failed "putting the install's files back"
	put_back_images "$SNAP" || restore_failed "putting the images back"
	put_back_mox_config "$SNAP" || restore_failed "putting mox's configuration back"
	put_back_mail "$SNAP" || restore_failed "putting mox's data back"
	put_back_database "$SNAP" || restore_failed "putting the database back"
	start_install || restore_failed "starting the versions put back (they did not answer within two minutes)"
	step "Rolled back"
	say "The server runs $(snapshot_versions "$SNAP") again,"
	say "with the settings and files, the database and mox's mail data of ${SNAP##*/}."
	say "Mail apps fetch their mailboxes anew."
	say "What it replaced is kept: files and mox's data in $REPLACED,"
	say "the database as $ASIDE_DB. Remove them when you no longer need them:"
	say "  rm -r $REPLACED"
	say "  $ENGINE compose -f $DIR/compose.yaml --env-file $DIR/.env exec postgres dropdb -U $user $ASIDE_DB"
}

if [ -n "$ROLLBACK" ]; then
	if [ -n "$DOMAIN$MAIL_HOST$ADMIN$ADMIN_HOSTS$NEW_SITES$MOVE_FROM$MOVE_DUMP$IPS$PUBLIC_IP" ]; then
		die "--rollback takes only --dir and --yes"
	fi
	rollback
	exit 0
fi

# The administrator is named only by --admin, on a new install; a re-run reads the one named then.
if [ -n "$ADMIN" ] && [ -f "$DIR/.env" ] && [ -z "$(env_value EIGENPOST_BOOTSTRAP_ADMIN_EMAIL)" ]; then
	die "--admin names the administrator of a new install; add administrators in the admin app"
fi

# mox from its 0.0.15-eigenpost.2 on doesn't start with these two settings, which carried passwords over
# from a server mox replaced. Taking them out locks out whoever never signed in since, so it is the
# operator's to do, and nothing is changed until then.
if [ -f "$DIR/mox/config/mox.conf" ] && grep -qE '^(LegacyAuth|AuthPlainOnly):' "$DIR/mox/config/mox.conf"; then
	die "$DIR/mox/config/mox.conf has LegacyAuth or AuthPlainOnly, which this mox no longer knows; see \"To 0.10 with the bundled mox\" in the webmail's docs/hosting/upgrading.md, take them out, then run this again"
fi

# --- A webmail moved in ---------------------------------------------------------------------------

# The webmail's own compose folder, as docs/hosting in the webmail repository sets it up: .env.prod (or
# .env) with the database's name and user and the master key, keys/keyset.json, config/eigenpost.yaml and
# its brand files, and a Postgres container started from that folder. It is only read. A webmail from
# before the rename to Eigenpost has IMAPIO_ names in its environment file and config/imapio.yaml; those
# are read when the new names are missing.
OLD_ENV=
OLD_CONFIG=
OLD_DB_CONTAINER=
# A value from the old webmail's environment file, without quotes around it.
old_env() {
	file_value "$1" "$OLD_ENV" | sed "s/^\"\(.*\)\"\$/\1/; s/^'\(.*\)'\$/\1/"
}
# The running container of service $1 that compose started from the old webmail's folder.
old_container() {
	"$ENGINE" ps -q --filter "label=com.docker.compose.project.working_dir=$MOVE_FROM" \
		--filter "label=com.docker.compose.service=$1"
}
# The admin app's hosts in operator file $1's admin block, one per line, in flow ([a, b]) or block (- a)
# form.
old_admin_hosts() {
	awk '
		/^[^ \t#-]/ { admin = ($0 ~ /^admin[ \t]*:[ \t]*(#.*)?$/); list = 0; next }
		!admin { next }
		/^[ \t]+hosts[ \t]*:/ {
			v = $0
			sub(/^[ \t]+hosts[ \t]*:[ \t]*/, "", v)
			if (v ~ /^\[/) {
				sub(/^\[/, "", v)
				sub(/\].*$/, "", v)
				n = split(v, a, ",")
				for (i = 1; i <= n; i++) {
					gsub(/[ \t"\047]/, "", a[i])
					if (a[i] != "") print a[i]
				}
			} else list = 1
			next
		}
		list && /^[ \t]+-/ {
			v = $0
			sub(/^[ \t]+-[ \t]*/, "", v)
			sub(/[ \t]+#.*$/, "", v)
			gsub(/[ \t"\047]/, "", v)
			if (v != "") print v
			next
		}
		list && /^[ \t]+[A-Za-z]/ { list = 0 }
	' "$1"
}
if [ -n "$MOVE_DUMP" ] && [ -z "$MOVE_FROM" ]; then
	die "--webmail-dump goes with --webmail-from, which names the webmail's folder (its keys and settings)"
fi
if [ -n "$MOVE_FROM" ]; then
	[ -d "$MOVE_FROM" ] || die "--webmail-from: no folder $MOVE_FROM"
	MOVE_FROM=$(cd "$MOVE_FROM" && pwd)
	[ -z "$ADMIN" ] || die "--admin and --webmail-from don't go together: the moved webmail brings its administrators"
	[ "$MOVE_FROM" != "$(cd "$DIR" 2>/dev/null && pwd)" ] || die "the install needs a folder of its own, not $MOVE_FROM; pass --dir"
	# Moving in fills a new install's database; one with data of its own would lose it.
	if [ -f "$DIR/.env" ] || [ -e "$DIR/keys/keyset.json" ] || [ -n "$(ls -A "$DIR/postgres" 2>/dev/null)" ]; then
		die "$DIR already holds an install; --webmail-from moves a webmail into a new one only"
	fi
	for f in .env.prod .env; do
		if [ -f "$MOVE_FROM/$f" ]; then
			OLD_ENV=$MOVE_FROM/$f
			break
		fi
	done
	[ -n "$OLD_ENV" ] || die "--webmail-from: no .env.prod or .env in $MOVE_FROM"
	[ -s "$MOVE_FROM/keys/keyset.json" ] ||
		die "--webmail-from: no keys/keyset.json in $MOVE_FROM; without it the stored passwords can't be opened"
	for f in eigenpost.yaml imapio.yaml; do
		if [ -f "$MOVE_FROM/config/$f" ]; then
			OLD_CONFIG=$MOVE_FROM/config/$f
			break
		fi
	done
	OLD_DB_USER=$(old_env POSTGRES_USER)
	OLD_DB_USER=${OLD_DB_USER:-postgres}
	OLD_DB_NAME=$(old_env POSTGRES_DB)
	OLD_DB_NAME=${OLD_DB_NAME:-$OLD_DB_USER}
	case $OLD_DB_USER$OLD_DB_NAME in
	*[!A-Za-z0-9_-]*) die "--webmail-from: POSTGRES_USER and POSTGRES_DB in $OLD_ENV must be plain names" ;;
	esac
	# A webmail still running holds the ports the install needs, and could write while it is dumped.
	for service in backend caddy; do
		[ -z "$(old_container "$service")" ] ||
			die "the webmail in $MOVE_FROM is still running; stop it, keeping its database: $ENGINE compose stop backend caddy (from that folder, with its -f and --env-file)"
	done
	if [ -n "$MOVE_DUMP" ]; then
		[ -s "$MOVE_DUMP" ] || die "--webmail-dump: no dump at $MOVE_DUMP"
	else
		OLD_DB_CONTAINER=$(old_container postgres | head -n 1)
		[ -n "$OLD_DB_CONTAINER" ] ||
			die "the webmail's database in $MOVE_FROM is not running; start it alone ($ENGINE compose up -d postgres, from that folder), or pass --webmail-dump with a dump of it"
	fi
	# The old operator file's admin hosts stay the admin app's, as if given with --admin-host.
	if [ -n "$OLD_CONFIG" ]; then
		ADMIN_HOSTS="$ADMIN_HOSTS $(old_admin_hosts "$OLD_CONFIG" | tr '\n' ' ')"
	fi
fi
[ -n "$DOMAIN" ] || DOMAIN=$(env_value EIGENPOST_DOMAIN)
[ -n "$MAIL_HOST" ] || MAIL_HOST=$(env_value EIGENPOST_MAIL_HOST)
[ -n "$ADMIN" ] || ADMIN=$(env_value EIGENPOST_BOOTSTRAP_ADMIN_EMAIL)
[ -n "$IPS" ] || IPS=$(env_value EIGENPOST_IPS)
[ -n "$PUBLIC_IP" ] || PUBLIC_IP=$(env_value EIGENPOST_PUBLIC_IP)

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
KEPT_ADMIN_HOSTS=$(env_value EIGENPOST_ADMIN_HOSTS | tr ',' ' ')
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

# --- Other web sites ------------------------------------------------------------------------------

# Web sites that were on this server before mox took ports 80 and 443, served by mox as a forward to
# their own web server or as a redirect. sites.conf keeps them across runs: one "forward|redirect host
# URL" per line.
SITES_FILE=$DIR/sites.conf
DOMAINS_CONF=$DIR/mox/config/domains.conf

# Sets URL_BASE (scheme://host[:port]), URL_PATH (at least /) and URL_TARGET (the host alone) from
# the URL in $3, the $1 for host $2; dies when it isn't a plain http or https URL.
split_url() {
	case $3 in
	http://*) URL_BASE=http:// rest=${3#http://} ;;
	https://*) URL_BASE=https:// rest=${3#https://} ;;
	*) die "$1 $2: the URL must start with http:// or https://: $3" ;;
	esac
	case $rest in
	*[!A-Za-z0-9._~:/%-]*) die "$1 $2: only letters, digits and . _ ~ : / % - are allowed in the URL: $3" ;;
	esac
	authority=${rest%%/*}
	URL_PATH=${rest#"$authority"}
	URL_PATH=${URL_PATH:-/}
	URL_TARGET=$(lower "${authority%:*}")
	port=
	case $authority in
	*:*)
		port=${authority##*:}
		case $port in
		"" | *[!0-9]* | 0*) die "$1 $2: not a port in $3" ;;
		esac
		[ "$port" -le 65535 ] || die "$1 $2: not a port in $3"
		;;
	esac
	case $URL_TARGET in
	localhost) ;;
	*[!0-9.]*) valid_name "$URL_TARGET" || die "$1 $2: not a host name in $3" ;;
	*.*.*.*) ;;
	*) die "$1 $2: not an address in $3" ;;
	esac
	URL_BASE=$URL_BASE$URL_TARGET${port:+:$port}
}

# The mail host and the admin app's hosts are the webmail's, mox answers MTA-STS and autoconfig hosts
# itself, and the mail server's and the webmail's own ports on loopback stay private.
check_site() {
	kind=$1 host=$2 url=$3
	valid_name "$host" || die "$kind: not a host name: $host"
	[ "$host" != "$MAIL_HOST" ] || die "$kind: $host is the mail host, the webmail's; a site needs a host of its own"
	case " $ADMIN_HOSTS $CONF_ADMIN_HOSTS " in
	*" $host "*) die "$kind: $host is an admin host; a site needs a host of its own" ;;
	esac
	case $host in
	mta-sts.* | autoconfig.*) die "$kind: mox answers $host itself; a site needs another host" ;;
	esac
	split_url "$kind" "$host" "$url"
	case $kind in
	forward)
		case $URL_TARGET in
		127.0.0.1 | localhost)
			case $port in
			143 | 587 | 1080 | 4190 | 5432 | 8090) die "forward $host: port $port is the mail server's or the webmail's own" ;;
			esac
			;;
		esac
		;;
	redirect)
		[ "$URL_TARGET" != "$host" ] || die "redirect $host: it would redirect to itself"
		;;
	*) die "$SITES_FILE: unknown kind $kind; use forward or redirect" ;;
	esac
}

# The admin app's hosts mox serves, those set in the admin app among them. imapio-admin-<host> is the
# handlers' stored name, kept from before the rename to Eigenpost: the webmail finds them by it.
CONF_ADMIN_HOSTS=
if [ -f "$DOMAINS_CONF" ]; then
	CONF_ADMIN_HOSTS=$(sed -n 's/^[[:space:]]*LogName: imapio-admin-//p' "$DOMAINS_CONF" | tr '\n' ' ')
fi

# The sites of earlier runs, then the flags': a host given again takes its new URL.
SITES=
add_site() {
	host=$(lower "$2")
	check_site "$1" "$host" "$3"
	url=$URL_BASE$URL_PATH
	kept=
	for site in $SITES; do
		rest=${site#*|}
		[ "${rest%%|*}" = "$host" ] || kept="$kept $site"
	done
	SITES="$kept $1|$host|$url"
}
if [ -f "$SITES_FILE" ]; then
	while read -r kind host url extra; do
		case $kind in "" | "#"*) continue ;; esac
		if [ -z "$url" ] || [ -n "$extra" ]; then
			die "$SITES_FILE: each line is: forward|redirect host URL"
		fi
		add_site "$kind" "$host" "$url"
	done <"$SITES_FILE"
fi
for site in $NEW_SITES; do
	kind=${site%%|*}
	rest=${site#*|}
	add_site "$kind" "${rest%%|*}" "${rest#*|}"
done
SITE_HOSTS=
for site in $SITES; do
	rest=${site#*|}
	SITE_HOSTS="$SITE_HOSTS ${rest%%|*}"
done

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
if [ -n "$MOVE_FROM" ]; then
	say "Moving in:      the webmail in $MOVE_FROM${MOVE_DUMP:+, its database from $MOVE_DUMP}"
	say "Administrator:  the moved webmail's"
	say "Admin app:      ${ADMIN_HOSTS:-from the moved webmail, or admin.$DOMAIN}"
else
	say "Administrator:  ${ADMIN:-set up in the browser}"
	say "Admin app:      ${ADMIN_HOSTS:-set up in the browser}"
fi
say "Sites:          ${SITE_HOSTS:-none}"
say "Addresses:      $IPS${PUBLIC_IP:+ (public $PUBLIC_IP)}"
say "Folder:         $DIR"
say "Engine:         $ENGINE"

# An upgrade saves what it is about to change, and from then on a failure puts it back. A new install,
# or one that never finished starting, has nothing to go back to.
if [ -z "$MOVE_FROM" ] && [ -f "$DIR/.env" ]; then
	if [ -f "$DIR/mox/config/mox.conf" ] && [ -n "$(ls -A "$DIR/postgres" 2>/dev/null)" ]; then
		snapshot
		ARMED=1
		trap on_exit EXIT
		# Interrupted, the upgrade is undone too.
		trap 'exit 130' INT TERM
	else
		say "No snapshot: the install in $DIR never finished, so there is nothing to go back to"
	fi
fi

# --- Files ----------------------------------------------------------------------------------------

umask 077
mkdir -p "$DIR/config" "$DIR/keys" "$DIR/mox/config/dkim" "$DIR/mox/data" "$DIR/postgres"
# The sites file is written only when sites are given, so hand edits and comments stay otherwise.
if [ -n "$NEW_SITES" ]; then
	{
		say "# The web sites mox serves beside Eigenpost's, one \"forward|redirect host URL\" per line. Written by"
		say "# install.sh, which reads it on every run: edit it, then run install.sh again. Removing a line"
		say "# doesn't remove the site from mox; delete its site-<host> handler in mox/config/domains.conf too."
		for site in $SITES; do
			rest=${site#*|}
			say "${site%%|*} ${rest%%|*} ${rest#*|}"
		done
	} >"$SITES_FILE.tmp"
	mv "$SITES_FILE.tmp" "$SITES_FILE"
	say "sites.conf written"
fi
# The bundle's own file: replaced on every run, so an upgrade brings its changes.
cp "$SRC/compose.yaml" "$DIR/compose.yaml"
chmod 644 "$DIR/compose.yaml"

rand_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

WEBMAIL_IMAGE=${EIGENPOST_WEBMAIL_IMAGE:-$WEBMAIL_IMAGE_PIN}
MOX_IMAGE=${EIGENPOST_MOX_IMAGE:-$MOX_IMAGE_PIN}

step "Settings"
if [ -f "$DIR/.env" ] && grep -q '^IMAPIO_' "$DIR/.env"; then
	# An install made before the rename to Eigenpost: its settings take the names the webmail now
	# reads, and its operator file the name the webmail now opens. Its database, the database's user
	# and its compose project keep the name imapio: renaming a live database gains nothing, and a new
	# project name would start a second set of containers beside the running ones.
	cp "$DIR/.env" "$DIR/.env.before-eigenpost"
	kept=
	for key in POSTGRES_USER POSTGRES_DB COMPOSE_PROJECT_NAME; do
		grep -q "^$key=" "$DIR/.env" || kept="$kept $key"
	done
	sed -i 's/^IMAPIO_/EIGENPOST_/' "$DIR/.env"
	if [ -n "$kept" ]; then
		printf '\n# Kept from before the rename to Eigenpost.\n' >>"$DIR/.env"
		for key in $kept; do printf '%s=imapio\n' "$key" >>"$DIR/.env"; done
	fi
	if [ -f "$DIR/config/imapio.yaml" ] && ! [ -e "$DIR/config/eigenpost.yaml" ]; then
		mv "$DIR/config/imapio.yaml" "$DIR/config/eigenpost.yaml"
	fi
	say "$DIR/.env: settings renamed to EIGENPOST_ (the old file is .env.before-eigenpost); config/imapio.yaml is now config/eigenpost.yaml"
fi
if [ -f "$DIR/.env" ]; then
	say "$DIR/.env kept; image versions set to this bundle's"
	# Only the image lines change, and the admin hosts when one was added; everything else stays as
	# generated.
	sed -i \
		-e "s|^MOX_IMAGE=.*|MOX_IMAGE=$MOX_IMAGE|" \
		-e "s|^WEBMAIL_IMAGE=.*|WEBMAIL_IMAGE=$WEBMAIL_IMAGE|" \
		-e "s|^POSTGRES_IMAGE=.*|POSTGRES_IMAGE=$POSTGRES_IMAGE_PIN|" \
		-e "s|^EIGENPOST_ADMIN_HOSTS=.*|EIGENPOST_ADMIN_HOSTS=$(printf '%s' "$ADMIN_HOSTS" | tr ' ' ',')|" \
		"$DIR/.env"
	grep -q '^EIGENPOST_ADMIN_HOSTS=' "$DIR/.env" ||
		printf 'EIGENPOST_ADMIN_HOSTS=%s\n' "$(printf '%s' "$ADMIN_HOSTS" | tr ' ' ',')" >>"$DIR/.env"
else
	db_password=$(rand_hex 24)
	master_key=$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | base64 | tr -d '\n')
	# A moved webmail keeps its master key: the access tokens it signed stay good, and its keyset's
	# first key came from it.
	if [ -n "$MOVE_FROM" ]; then
		old_key=$(old_env EIGENPOST_MASTER_KEY)
		case $old_key in
		"") say "No EIGENPOST_MASTER_KEY (or IMAPIO_MASTER_KEY) in $OLD_ENV; a new one signs access tokens, so browsers fetch new ones" ;;
		*[!A-Za-z0-9+/=]*) die "the master key in $OLD_ENV is not base64" ;;
		*) master_key=$old_key ;;
		esac
		unset old_key
	fi
	cat >"$DIR/.env" <<EOF
# Written once by install.sh. Back it up with the rest of this folder; the master key and keys/ are
# needed to read the stored passwords. Re-running install.sh changes only the image lines.
MOX_IMAGE=$MOX_IMAGE
WEBMAIL_IMAGE=$WEBMAIL_IMAGE
POSTGRES_IMAGE=$POSTGRES_IMAGE_PIN

EIGENPOST_DOMAIN=$DOMAIN
EIGENPOST_MAIL_HOST=$MAIL_HOST
EIGENPOST_ADMIN_HOSTS=$(printf '%s' "$ADMIN_HOSTS" | tr ' ' ',')
EIGENPOST_IPS=$IPS
EIGENPOST_PUBLIC_IP=$PUBLIC_IP

POSTGRES_USER=eigenpost
POSTGRES_DB=eigenpost
POSTGRES_PASSWORD=$db_password
EIGENPOST_DATABASE_URL=postgres://eigenpost:$db_password@127.0.0.1:5432/eigenpost?sslmode=disable
EIGENPOST_MASTER_KEY=$master_key
EOF
	# Naming the administrator outright tells the webmail to skip the browser setup.
	if [ -n "$ADMIN" ]; then
		printf '\n# The first administrator, named by --admin; the browser setup is skipped.\nEIGENPOST_BOOTSTRAP_ADMIN_EMAIL=%s\n' "$ADMIN" >>"$DIR/.env"
	fi
	if [ -n "$MOVE_FROM" ]; then
		printf '\n# The webmail in %s moved in on %s.\n' "$MOVE_FROM" "$(date -u +%Y-%m-%d)" >>"$DIR/.env"
	fi
	say "$DIR/.env written"
fi

# The install's database and its user: eigenpost, or imapio on an install made before the rename.
DB_USER=$(env_value POSTGRES_USER)
DB_USER=${DB_USER:-eigenpost}
DB_NAME=$(env_value POSTGRES_DB)
DB_NAME=${DB_NAME:-$DB_USER}
sql() { compose exec -T postgres psql -q -t -A -U "$DB_USER" -d "$DB_NAME" "$@"; }
database_up() {
	compose up -d postgres >/dev/null 2>&1 || return 1
	tries=0
	until compose exec -T postgres pg_isready -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; do
		tries=$((tries + 1))
		[ "$tries" -lt 60 ] || return 1
		sleep 2
	done
}

step "Images"
for image in "$(env_value MOX_IMAGE)" "$(env_value WEBMAIL_IMAGE)" "$(env_value POSTGRES_IMAGE)"; do
	if "$ENGINE" image inspect "$image" >/dev/null 2>&1; then
		say "$image present"
	else
		"$ENGINE" pull "$image"
	fi
done

# --- The webmail moved in -------------------------------------------------------------------------

# The admin app's hosts the moved webmail's admin app set (in its database), which mox must serve too.
MOVED_ADMIN_HOSTS=
MOVED_PEOPLE=
MOVED_ADMINS=
if [ -n "$MOVE_FROM" ]; then
	step "Moving the webmail in"
	DUMP=$DIR/.webmail.dump
	# Nothing of a failed move is kept, so running the install again starts it afresh. The old
	# webmail's folder and database were only read.
	move_failed() {
		say "install: $1" >&2
		compose down >/dev/null 2>&1 || say "could not stop the install's database; run: $ENGINE compose -f $DIR/compose.yaml down"
		rm -rf "$DIR/postgres" "$DIR/.env" "$DIR/keys/keyset.json" "$DUMP"
		die "nothing was moved; the webmail in $MOVE_FROM is as it was"
	}
	if [ -n "$MOVE_DUMP" ]; then
		cp "$MOVE_DUMP" "$DUMP"
		say "Database: the dump $MOVE_DUMP"
	else
		"$ENGINE" exec "$OLD_DB_CONTAINER" pg_dump -U "$OLD_DB_USER" -d "$OLD_DB_NAME" --format=custom >"$DUMP" ||
			move_failed "could not dump the database $OLD_DB_NAME from the webmail's Postgres"
		say "Database: $OLD_DB_NAME dumped from the webmail's Postgres"
	fi

	database_up || move_failed "the install's database did not start"
	# One transaction: a dump that doesn't load leaves nothing behind. Objects come to the install's own
	# database user, whatever the webmail's was called.
	if [ "$(head -c 5 "$DUMP")" = PGDMP ]; then
		compose exec -T postgres pg_restore -U "$DB_USER" -d "$DB_NAME" --no-owner --no-acl --exit-on-error \
			--single-transaction <"$DUMP" || move_failed "the dump did not load"
	else
		compose exec -T postgres psql -q -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 --single-transaction \
			<"$DUMP" >/dev/null || move_failed "the dump did not load; a plain SQL dump needs pg_dump --no-owner --no-acl"
	fi
	rm "$DUMP"
	# The webmail's own migrate brings the database to the version the install runs, now rather than at
	# the start below, so what follows reads it as that version does.
	compose run --rm -T migrate >/dev/null ||
		move_failed "the install's webmail could not bring the database to its version (an older webmail can't take a newer one's database)"
	say "Database: loaded and brought to the install's version"

	# The old webmail named its administrator in its environment; that person is one here outright.
	old_admin=$(old_env EIGENPOST_BOOTSTRAP_ADMIN_EMAIL | tr '[:upper:]' '[:lower:]')
	if [ -n "$old_admin" ]; then
		printf "UPDATE users SET is_administrator = true WHERE sign_in_address = :'address';\n" |
			sql -v address="$old_admin" >/dev/null || move_failed "could not make $old_admin an administrator"
	fi
	MOVED_PEOPLE=$(echo 'SELECT count(*) FROM users;' | sql)
	MOVED_ADMINS=$(echo 'SELECT count(*) FROM users WHERE is_administrator;' | sql)
	moved_mailboxes=$(echo 'SELECT count(*) FROM mail_accounts;' | sql)
	say "Database: $MOVED_PEOPLE people, $moved_mailboxes mailboxes, $MOVED_ADMINS administrators"
	settings=$(echo 'SELECT string_agg(key, $$ $$ ORDER BY key) FROM operator_settings;' | sql)
	if [ -n "$settings" ]; then
		say "Settings made in the old admin app kept, and they win over eigenpost.yaml: $settings"
		case " $settings " in
		*" mailServers "*) say "  Check its mail servers in the admin app: one for $DOMAIN would send its people elsewhere than this mox" ;;
		esac
	fi
	for host in $(echo "SELECT h FROM operator_settings, jsonb_array_elements_text(value->'hosts') h WHERE key = 'adminHosts';" | sql); do
		host=$(lower "$host")
		valid_name "$host" || continue
		case " $SITE_HOSTS " in
		*" $host "*) move_failed "the old admin app's host $host is also given as a site" ;;
		esac
		MOVED_ADMIN_HOSTS="$MOVED_ADMIN_HOSTS $host"
	done
	# Setup is done on a webmail with people, so the admin app needs an address of its own.
	if [ -z "$ADMIN_HOSTS$MOVED_ADMIN_HOSTS" ]; then
		case " $SITE_HOSTS " in
		*" admin.$DOMAIN "*) say "No admin app host: admin.$DOMAIN is a site. Run the install again with --admin-host" ;;
		*)
			ADMIN_HOSTS=admin.$DOMAIN
			sed -i "s|^EIGENPOST_ADMIN_HOSTS=.*|EIGENPOST_ADMIN_HOSTS=$ADMIN_HOSTS|" "$DIR/.env"
			;;
		esac
	fi

	cp "$MOVE_FROM/keys/keyset.json" "$DIR/keys/keyset.json"
	chown 65532:65532 "$DIR/keys/keyset.json"
	chmod 600 "$DIR/keys/keyset.json"
	say "Keys: keyset.json copied"
	# The operator file's other files, brand images and secret files among them, keep their paths beside
	# the operator file, which is merged below. Files the install writes itself stay the install's.
	for f in "$MOVE_FROM"/config/* "$MOVE_FROM"/config/.[!.]*; do
		[ -e "$f" ] || continue
		name=$(basename "$f")
		case $name in
		eigenpost.yaml | imapio.yaml | mox-admin-password | extra-ca.pem) continue ;;
		esac
		if [ -e "$DIR/config/$name" ]; then
			say "Config: $name left out; the install has one"
			continue
		fi
		cp -R "$f" "$DIR/config/$name"
		chown -R 65532:65532 "$DIR/config/$name"
		say "Config: $name copied"
	done
fi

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

# mox sends from every address it listens on, and other servers check each against SPF, which names
# $MAIL_HOST (mx, a). An address $MAIL_HOST doesn't point to fails SPF without a word: an IPv6 address
# without its AAAA record is the usual one. When the name already points here (DNS is in place), such
# an address stays out of a new mox.conf; with mox.conf kept, it is said plainly. A name that doesn't
# point here yet (a new server, or a move before the DNS switch) changes nothing.
DNS_IPS=$IPS
forward=$(for type in a aaaa; do
	moxrun --entrypoint nslookup mox "-type=$type" "$MAIL_HOST" 2>/dev/null |
		sed -n '/^Name:/,$s/^Address:[[:space:]]*//p'
done | tr '\n' ' ' || true)
points_here=
for ip in ${PUBLIC_IP:-$IPS}; do
	case " $forward " in *" $ip "*) points_here=1 ;; esac
done
if [ -n "$points_here" ]; then
	kept=
	for ip in ${PUBLIC_IP:-$IPS}; do
		case " $forward " in *" $ip "*) kept="$kept $ip"; continue ;; esac
		case $ip in *:*) record="$MAIL_HOST AAAA $ip" ;; *) record="$MAIL_HOST A $ip" ;; esac
		if [ -f "$DIR/mox/config/mox.conf" ]; then
			grep -q -- "- $ip\$" "$DIR/mox/config/mox.conf" &&
				say "Address $ip: mox sends mail from it, but $MAIL_HOST doesn't point to it, so that mail" \
					"fails SPF. Add this DNS record: $record"
		elif [ -z "$PUBLIC_IP" ]; then
			say "Address $ip: left out, because $MAIL_HOST doesn't point to it and mail sent from it" \
				"would fail SPF. To use it, add this DNS record: $record, then add $ip under" \
				"Listeners > public > IPs in $DIR/mox/config/mox.conf and restart mox."
		fi
	done
	[ -n "$PUBLIC_IP" ] || [ -f "$DIR/mox/config/mox.conf" ] || IPS=${kept# }
fi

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
# Calendars, when this mox offers CalDAV: over HTTPS on the public listener for phones and calendar
# apps, and over plain HTTP on loopback, beside the admin interface, for the webmail.
CALDAV=
if moxrun --entrypoint mox mox config describe-static 2>/dev/null | grep -q 'CalDAVHTTPS:'; then
	CALDAV=1
fi
caldav_listener() {
	if [ "$1" = public ]; then
		say "${T}${T}CalDAVHTTPS:"
		say "${T}${T}${T}Enabled: true"
	else
		say "${T}${T}CalDAVHTTP:"
		say "${T}${T}${T}Enabled: true"
		say "${T}${T}${T}Port: 1080"
	fi
}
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
		cp -p "$MOXCONF/mox.conf" "$MOXCONF/mox.conf.before-sieve"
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
	# Likewise CalDAV, in a mox.conf written before mox offered it: before the public listener's
	# MTASTSHTTPS and the internal one's AdminHTTP.
	if [ -n "$CALDAV" ] && ! grep -q 'CalDAVHTTPS:' "$MOXCONF/mox.conf"; then
		cp -p "$MOXCONF/mox.conf" "$MOXCONF/mox.conf.before-caldav"
		while IFS= read -r line; do
			case $line in
			"${T}${T}MTASTSHTTPS:") caldav_listener public ;;
			"${T}${T}AdminHTTP:") caldav_listener internal ;;
			esac
			printf '%s\n' "$line"
		done <"$MOXCONF/mox.conf.before-caldav" >"$MOXCONF/mox.conf"
		if moxrun mox mox config test >/dev/null 2>&1; then
			rm "$MOXCONF/mox.conf.before-caldav"
			say "mox.conf: calendars enabled"
		else
			mv "$MOXCONF/mox.conf.before-caldav" "$MOXCONF/mox.conf"
			say "mox.conf: could not enable calendars; left as it was. Add CalDAVHTTPS and CalDAVHTTP listeners by hand."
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
		[ -z "$CALDAV" ] || caldav_listener public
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
		[ -z "$CALDAV" ] || caldav_listener internal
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
		say "# Handlers named site-<host> are the other web sites, from sites.conf."
		say "WebHandlers:"
		# imapio is the handler's stored name, kept from before the rename to Eigenpost: the webmail
		# copies this handler for the admin hosts it adds.
		web_handler "$MAIL_HOST" imapio
	} >"$MOXCONF/domains.conf"
	say "domains.conf written"
fi
# Admin hosts get their handlers here, on the first run as on later ones that add a host. A new one
# goes first in the list; mox reloads domains.conf when it changes. imapio-admin-<host> is the stored
# name from before the rename to Eigenpost, which the webmail also gives the handlers it adds.
for host in $ADMIN_HOSTS $MOVED_ADMIN_HOSTS; do
	grep -qF "LogName: imapio-admin-$host" "$MOXCONF/domains.conf" && continue
	grep -q '^WebHandlers:$' "$MOXCONF/domains.conf" || say "WebHandlers:" >>"$MOXCONF/domains.conf"
	web_handler "$host" "imapio-admin-$host" >"$MOXCONF/handler.tmp"
	sed -i "/^WebHandlers:\$/r $MOXCONF/handler.tmp" "$MOXCONF/domains.conf"
	rm "$MOXCONF/handler.tmp"
	say "admin host $host added to mox"
done

# Replaces file $2 with file $1 in one step, keeping $2's owner and mode: mox reads domains.conf as its
# own user and reloads it when it changes.
replace_file() {
	chown "$(stat -c %u:%g "$2")" "$1"
	chmod "$(stat -c %a "$2")" "$1"
	mv "$1" "$2"
}

# The web handler domains.conf should hold for site $1 ("kind|host|URL"), named site-<host>. Redirects
# are handlers too, not mox's WebDomainRedirects: the webmail saves mox's web server without those when
# the admin app's hosts change, which would drop them.
site_entry() {
	kind=${1%%|*} rest=${1#*|}
	host=${rest%%|*} url=${rest#*|}
	split_url "$kind" "$host" "$url"
	say "${T}-"
	say "${T}${T}LogName: site-$host"
	say "${T}${T}Domain: $host"
	say "${T}${T}PathRegexp: ^/"
	if [ "$kind" = forward ]; then
		# mox passes the Host header on as it came and sets X-Forwarded-For, -Host and -Proto.
		say "${T}${T}WebForward:"
		say "${T}${T}${T}URL: $url"
	else
		# Without a path the request's path and query go along; mox's redirect URL takes no path, so
		# one given replaces every request's.
		say "${T}${T}WebRedirect:"
		say "${T}${T}${T}BaseURL: $URL_BASE"
		if [ "$URL_PATH" != / ]; then
			say "${T}${T}${T}OrigPathRegexp: ^/.*\$"
			say "${T}${T}${T}ReplacePath: $URL_PATH"
		fi
	fi
}

# The handlers named site-$2 in domains.conf on stdin: with $1 show, those handlers; with $1 drop, the
# file without them.
site_entries() {
	awk -v mode="$1" -v host="$2" '
		function end_item() {
			if (mine) shown = shown item
			else if (mode == "drop") printf "%s", item
			item = ""
			mine = 0
		}
		substr($0, 1, 1) != "\t" {
			if (handlers) end_item()
			handlers = ($0 == "WebHandlers:")
			if (mode == "drop") print
			next
		}
		handlers {
			if ($0 == "\t-") end_item()
			item = item $0 "\n"
			if ($0 == "\t\tLogName: site-" host) mine = 1
			next
		}
		mode == "drop" { print }
		END {
			if (handlers) end_item()
			if (mode == "show") printf "%s", shown
		}
	'
}

# Each site goes into mox's web server unless it is there as it should be; a changed one replaces
# what was there for its host. New entries go first, like the admin hosts'.
for site in $SITES; do
	rest=${site#*|}
	host=${rest%%|*}
	what="${site%%|*} to ${rest#*|}"
	site_entry "$site" >"$MOXCONF/site.tmp"
	if [ "$(site_entries show "$host" <"$DOMAINS_CONF")" = "$(cat "$MOXCONF/site.tmp")" ]; then
		rm "$MOXCONF/site.tmp"
		continue
	fi
	site_entries drop "$host" <"$DOMAINS_CONF" >"$MOXCONF/domains.conf.new"
	grep -q '^WebHandlers:$' "$MOXCONF/domains.conf.new" || say "WebHandlers:" >>"$MOXCONF/domains.conf.new"
	sed -i "/^WebHandlers:\$/r $MOXCONF/site.tmp" "$MOXCONF/domains.conf.new"
	rm "$MOXCONF/site.tmp"
	replace_file "$MOXCONF/domains.conf.new" "$DOMAINS_CONF"
	say "site $host set in mox: $what"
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
# The operator file's settings for this install's own mail server and web; with $1 signin, who may sign
# in too.
install_yaml() {
	cat <<EOF
# Written once by install.sh. Every key: docs/hosting/configuration.md in the webmail repository.
# Edits apply when the webmail restarts.

EOF
	if [ "${1:-}" = signin ]; then
		cat <<EOF
# Who may sign in. Add each domain you create in the dashboard.
signin:
  allow: ["$DOMAIN"]

EOF
	fi
	cat <<EOF
# The address people open, for the links Eigenpost mails.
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
		cat <<EOF

# The admin app's addresses: the dashboard, for administrators only. Any host names, on any domain.
# Once they are changed in the admin app, its list wins.
admin:
  hosts: [$hosts_yaml]
EOF
	fi
}
# The webmail's own `config` command on the operator file: it checks the file as the webmail reads it.
webmail_config() {
	"$ENGINE" run --rm --user 0 -v "$DIR/config:/etc/eigenpost" "$(env_value WEBMAIL_IMAGE)" \
		config --file /etc/eigenpost/eigenpost.yaml "$@"
}

# The moved webmail's operator file $1, as this install takes it: the blocks it keeps, on stdout, and a
# line per block carried or left out, and why, in file $2. Domain $DOMAIN is this install's mail
# server's: a servers entry naming it would send its people elsewhere, so a first entry sends them to
# mox, with the old entry's brand.
carry_config() {
	sieve_ep=
	[ -z "$SIEVE" ] || sieve_ep="{host: \"$MAIL_HOST\", port: 4190, tls: \"none\"}"
	awk -v domain="$DOMAIN" -v report="$2" \
		-v imap="{host: \"$MAIL_HOST\", port: 143, tls: \"none\"}" \
		-v smtp="{host: \"$MAIL_HOST\", port: 587, tls: \"none\"}" -v sieve="$sieve_ep" '
		function note(s) { print s > report }
		function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
		function unquote(s) {
			s = trim(s)
			if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
			return tolower(s)
		}
		function spaces(n,   s) { s = ""; while (n-- > 0) s = s " "; return s }
		function indent(s) { match(s, /^ */); return RLENGTH }
		function blank(s) { return s ~ /^[ \t]*(#.*)?$/ }
		# Whether domain pattern p (a domain, * for any run of characters) matches domain d.
		function matches(p, d,   r, i, c) {
			if (p !~ /^[a-z0-9.*-]+$/) return 0
			r = ""
			for (i = 1; i <= length(p); i++) {
				c = substr(p, i, 1)
				if (c == ".") r = r "[.]"
				else if (c == "*") r = r ".*"
				else r = r c
			}
			return d ~ ("^" r "$")
		}
		# Line i of the servers entry starting at line first, with its "- " turned into spaces, so the
		# entry is a mapping at indentation key.
		function entry_line(i, first, key) {
			if (i == first) return spaces(key) substr(L[i], key + 1)
			return L[i]
		}
		# The domains of the entry on lines first..last, keys at indentation key, space-separated; ""
		# when they can not be read.
		function entry_domains(first, last, key,   i, t, v, n, a, j, out, list) {
			out = ""
			for (i = first; i <= last; i++) {
				t = entry_line(i, first, key)
				if (indent(t) != key || t !~ /^ *domains[ \t]*:/) continue
				v = t
				sub(/^ *domains[ \t]*:[ \t]*/, "", v)
				if (v ~ /^\[/) {
					if (v !~ /\]/) return ""
					sub(/^\[/, "", v)
					sub(/\].*$/, "", v)
					n = split(v, a, ",")
					for (j = 1; j <= n; j++) if (unquote(a[j]) != "") out = out " " unquote(a[j])
					return trim(out)
				}
				if (!blank(v)) return ""
				for (j = i + 1; j <= last && (blank(L[j]) || indent(L[j]) > key); j++) {
					if (blank(L[j])) continue
					if (L[j] !~ /^ *- /) return ""
					v = L[j]
					sub(/^ *- */, "", v)
					sub(/[ \t]+#.*$/, "", v)
					out = out " " unquote(v)
				}
				return trim(out)
			}
			return ""
		}
		# The brand block of the entry on lines first..last, keys at indentation key; "" for none.
		function entry_brand(first, last, key,   i, j, t, out) {
			for (i = first; i <= last; i++) {
				t = entry_line(i, first, key)
				if (indent(t) != key || t !~ /^ *brand[ \t]*:/) continue
				out = t "\n"
				for (j = i + 1; j <= last && (blank(L[j]) || indent(L[j]) > key); j++) out = out L[j] "\n"
				return out
			}
			return ""
		}
		{ L[++N] = $0 }
		END {
			# The top-level keys. Comments and blank lines at the margin after a block belong to the
			# next one.
			nb = 0
			for (i = 1; i <= N; i++) {
				if (L[i] ~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*:/) {
					nb++
					start[nb] = i
					k = L[i]
					sub(/[ \t]*:.*/, "", k)
					name[nb] = k
				}
			}
			for (b = 1; b <= nb; b++) {
				e = (b < nb ? start[b + 1] - 1 : N)
				while (e > start[b] && (L[e] ~ /^#/ || L[e] ~ /^[ \t]*$/ || L[e] == "---")) e--
				end[b] = e
				from[b] = (b == 1 ? 1 : end[b - 1] + 1)
			}
			signin = 0
			for (b = 1; b <= nb; b++) {
				k = name[b]
				if (k == "signin" || k == "addAccount" || k == "assistants" || k == "providers" || k == "default" || k == "limits" || k == "push") {
					if (k == "signin") signin = 1
					printf "\n"
					for (i = from[b]; i <= end[b]; i++) if (L[i] != "---") print L[i]
					note("carried: " k)
				} else if (k == "servers") {
					servers(b)
				} else if (k == "webmail") {
					note("left out: webmail; this install answers at its mail host")
				} else if (k == "trustProxy") {
					note("left out: trustProxy; mox forwards from 127.0.0.1, which this install trusts")
				} else if (k == "bundled") {
					note("left out: bundled; this install has its own mail server")
				} else if (k == "admin") {
					note("carried: admin hosts, as the admin app'"'"'s hosts here")
				} else if (k == "systemMail") {
					note("left out: systemMail; its password is not carried: set the system mailbox in the admin app, under Settings")
				} else {
					note("left out: " k "; not known to this install")
				}
			}
			if (!signin) note("carried: no signin list, so sign-in stays open to any address, as it was")
		}
		function servers(b,   v, i, n, dash, key, first, last, doms, a, m, j, hit, only, shadowed, out, brand, have) {
			v = L[start[b]]
			sub(/^servers[ \t]*:[ \t]*/, "", v)
			sub(/[ \t]*#.*$/, "", v)
			if (v == "[]") return
			if (v != "") {
				note("left out: servers; written on one line, so its entries are not read: add them by hand")
				return
			}
			# Each entry starts with a dash at the first entry'"'"'s indentation.
			n = 0
			dash = -1
			for (i = start[b] + 1; i <= end[b]; i++) {
				if (L[i] !~ /^ *-( |$)/) continue
				if (dash < 0) dash = indent(L[i])
				if (indent(L[i]) == dash) first_of[++n] = i
			}
			out = ""
			brand = ""
			have = 0
			shadowed = 0
			for (j = 1; j <= n; j++) {
				first = first_of[j]
				last = (j < n ? first_of[j + 1] - 1 : end[b])
				match(L[first], /^ *- */)
				key = RLENGTH
				doms = entry_domains(first, last, key)
				if (doms == "") {
					note("left out: a servers entry whose domains can not be read; add it by hand")
					continue
				}
				m = split(doms, a, " ")
				hit = 0
				only = 1
				for (i = 1; i <= m; i++) {
					if (matches(a[i], domain)) hit = 1
					if (a[i] != domain) only = 0
				}
				if (hit && !have) {
					have = 1
					brand = entry_brand(first, last, key)
					entry_key = key
				}
				if (hit && only) {
					note("left out: the servers entry for " domain "; this install'"'"'s mail server serves it now" (brand != "" ? ", with that entry'"'"'s brand" : ""))
					continue
				}
				for (i = first; i <= last; i++) out = out L[i] "\n"
				if (hit) {
					shadowed = 1
					note("carried: the servers entry for " doms "; " domain " goes to this install'"'"'s mail server before it")
				} else note("carried: the servers entry for " doms)
			}
			if (out == "" && brand == "") return
			printf "\nservers:\n"
			if (brand != "" || shadowed) {
				key = entry_key
				print spaces(dash) "-" spaces(key - dash - 1) "domains: [\"" domain "\"]"
				print spaces(key) "imap: " imap
				print spaces(key) "smtp: " smtp
				if (sieve != "") print spaces(key) "sieve: " sieve
				printf "%s", brand
			}
			printf "%s", out
		}
	' "$1"
}

# The webmail reaches mox's ManageSieve as it reaches IMAP and submission: plain, on loopback.
SIEVE_YAML="  sieve: {host: \"$MAIL_HOST\", port: 4190, tls: \"none\"}"
hosts_yaml=$(for host in $ADMIN_HOSTS; do printf '"%s", ' "$host"; done | sed 's/, $//')
config_changed=
yaml_written=
if [ -f "$DIR/config/eigenpost.yaml" ]; then
	say "eigenpost.yaml kept"
	# A host added on this run goes into the admin app's list, the only line a re-run may change.
	if [ -n "$ADMIN_HOSTS" ] && ! grep -qxF "  hosts: [$hosts_yaml]" "$DIR/config/eigenpost.yaml"; then
		if grep -q '^admin:$' "$DIR/config/eigenpost.yaml"; then
			sed -i "/^admin:\$/,/^[^ ]/ s|^  hosts: .*|  hosts: [$hosts_yaml]|" "$DIR/config/eigenpost.yaml"
		else
			printf '\nadmin:\n  hosts: [%s]\n' "$hosts_yaml" >>"$DIR/config/eigenpost.yaml"
		fi
		grep -qxF "  hosts: [$hosts_yaml]" "$DIR/config/eigenpost.yaml" ||
			die "could not set admin.hosts in $DIR/config/eigenpost.yaml; set it to [$hosts_yaml] by hand"
		config_changed=1
		say "eigenpost.yaml: admin hosts now $ADMIN_HOSTS"
	fi
else
	if [ -n "$MOVE_FROM" ]; then
		# The moved webmail's operator file, merged into the install's own, then checked by the webmail
		# itself. One it does not take falls back to the install's own file.
		report=$DIR/config/.carried
		{
			install_yaml
			[ -z "$OLD_CONFIG" ] || carry_config "$OLD_CONFIG" "$report"
		} >"$DIR/config/eigenpost.yaml"
		[ -n "$OLD_CONFIG" ] || say "carried: no operator file, so sign-in stays open to any address, as it was" >"$report"
		chown 65532:65532 "$DIR/config/eigenpost.yaml"
		chmod 400 "$DIR/config/eigenpost.yaml"
		if checked=$(webmail_config show 2>&1); then
			say "eigenpost.yaml: the moved webmail's operator file merged in:"
			sed 's/^/  /' "$report"
			if ! printf '%s\n' "$checked" | sed -n '/^signin:/{n;p;}' | grep -q '(empty'; then
				# This install's people sign in too, beside those the old list lets in.
				added=$(webmail_config domain-add "$DOMAIN" 2>&1) || {
					printf '%s\n' "$added" >&2
					die "could not add $DOMAIN to who may sign in, in $DIR/config/eigenpost.yaml; add it to signin.allow by hand"
				}
				say "  $DOMAIN added to who may sign in"
			fi
		else
			say "eigenpost.yaml: the webmail refused the moved webmail's operator file merged in, so nothing of it"
			say "  was carried and the install's own was written. Carry its settings by hand from"
			say "  $OLD_CONFIG, or in the admin app. The webmail said:"
			printf '%s\n' "$checked" | sed 's/^/  /'
			install_yaml signin >"$DIR/config/eigenpost.yaml"
		fi
		rm "$report"
	else
		install_yaml signin >"$DIR/config/eigenpost.yaml"
	fi
	chown 65532:65532 "$DIR/config/eigenpost.yaml"
	chmod 400 "$DIR/config/eigenpost.yaml"
	say "eigenpost.yaml written"
	yaml_written=1
fi
# mox's ManageSieve, when mox offers it, goes into the bundled block after its smtp line: on a new
# install as on a re-run after mox gained it.
if [ -n "$SIEVE" ] && ! sed -n '/^bundled:$/,/^[^ ]/p' "$DIR/config/eigenpost.yaml" | grep -q '^  sieve:'; then
	sed -i "/^bundled:\$/,/^[^ ]/ s|^\(  smtp: .*\)\$|\1\n$SIEVE_YAML|" "$DIR/config/eigenpost.yaml"
	grep -qxF "$SIEVE_YAML" "$DIR/config/eigenpost.yaml" ||
		die "could not add ManageSieve to $DIR/config/eigenpost.yaml; add this line to bundled by hand: $SIEVE_YAML"
	chown 65532:65532 "$DIR/config/eigenpost.yaml"
	chmod 400 "$DIR/config/eigenpost.yaml"
	# A running webmail reads it at its restart below; a new one at its first start.
	[ -n "$yaml_written" ] || config_changed=1
	say "eigenpost.yaml: filters and auto-reply through mox's ManageSieve"
fi

# --- Start ----------------------------------------------------------------------------------------

step "Start"
# From here the new versions may run, and change the database and mox's data.
STARTED=1
# The new webmail changes its database for good, and signing in with tokens deletes the stored passwords
# one by one, so the database as it was before both is kept once.
if [ -z "$yaml_written" ] && ! grep -q '^  identity:' "$DIR/config/eigenpost.yaml" && ! [ -s "$DIR/webmail.before-identity.dump" ]; then
	database_up || die "the database did not start; see: $ENGINE compose -f $DIR/compose.yaml logs postgres"
	compose exec -T postgres pg_dump -U "$DB_USER" -d "$DB_NAME" --format=custom >"$DIR/webmail.before-identity.dump.tmp" </dev/null ||
		die "could not back up the webmail's database; nothing was upgraded"
	mv "$DIR/webmail.before-identity.dump.tmp" "$DIR/webmail.before-identity.dump"
	say "The webmail's database backed up to $DIR/webmail.before-identity.dump"
fi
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

# With mox's identity service the webmail trades a person's password for tokens once and keeps no
# password. The webmail is its client eigenpost-webmail: mox.conf has a hash of the client's secret, .env
# the secret. A traded password can't be traded back, and a mox that takes tokens only over TLS would
# then refuse the webmail, which reaches it in plain on loopback. So the service is turned on at mox
# first, and the webmail told of it only if mox then offers the tokens' sign-in (XOAUTH2) there. If not,
# mox.conf goes back as it was and the webmail signs in with passwords: with the service on, mox would
# ask a second factor of every domain added from then on, which the webmail couldn't give.
IDENTITY_CLIENT=eigenpost-webmail
identity_client() {
	say "${T}${T}$IDENTITY_CLIENT:"
	say "${T}${T}${T}Name: Eigenpost webmail"
	say "${T}${T}${T}SecretHash: $identity_hash"
}
# Whether every protocol the webmail uses on loopback offers XOAUTH2.
tokens_offered() {
	for ask in "143 a1 CAPABILITY" "587 EHLO localhost" "${SIEVE:+4190 CAPABILITY}"; do
		[ -n "$ask" ] || continue
		compose exec -T mox sh -c "(sleep 1; printf '${ask#* }\\r\\n'; sleep 1) | nc -w 5 127.0.0.1 ${ask%% *}" </dev/null 2>/dev/null |
			grep -q XOAUTH2 || return 1
	done
}
restart_mox() {
	compose restart mox >/dev/null
	await "mox" compose exec -T mox mox config account list
}
yaml=$DIR/config/eigenpost.yaml
# A run interrupted below left its copy of mox.conf: that is the file as it was.
[ ! -f "$MOXCONF/mox.conf.identity" ] || mv "$MOXCONF/mox.conf.identity" "$MOXCONF/mox.conf"
bundled=$(sed -n '/^bundled:$/,/^[^ ]/p' "$yaml")
if printf '%s\n' "$bundled" | grep -q '^  identity:'; then
	: # On already.
elif ! moxrun --entrypoint mox mox config describe-static 2>/dev/null | grep -q '^Identity:'; then
	: # This mox has no identity service.
elif grep -q '^Identity:' "$MOXCONF/mox.conf" ||
	! printf '%s\n' "$bundled" | grep -qxF "  imap:  {host: \"$MAIL_HOST\", port: 143, tls: \"none\"}" ||
	! printf '%s\n' "$bundled" | grep -qxF "  smtp:  {host: \"$MAIL_HOST\", port: 587, tls: \"none\"}"; then
	say "The identity service is left as it is: mox.conf or eigenpost.yaml was changed by hand where it goes."
else
	made=$(moxrun mox mox config identity client add "$IDENTITY_CLIENT" "Eigenpost webmail")
	identity_secret=$(printf '%s\n' "$made" | sed -n 's/^[[:space:]]*\(epcs_[A-Za-z0-9_-]*\)$/\1/p')
	identity_hash=$(printf '%s\n' "$made" | sed -n 's/^[[:space:]]*SecretHash: //p')
	if [ -z "$identity_secret" ] || [ -z "$identity_hash" ]; then die "mox made no client secret for the webmail"; fi
	# With its owner: mox reads mox.conf as its own user, and the copy may go back.
	cp -p "$MOXCONF/mox.conf" "$MOXCONF/mox.conf.identity"
	{
		say "# The webmail trades a person's password for tokens once and keeps no password."
		say "Identity:"
		say "${T}Clients:"
		identity_client
	} >>"$MOXCONF/mox.conf"
	tokens=
	# A mox that doesn't come back ends only the subshell, so mox.conf still goes back below.
	if moxrun mox mox config test >/dev/null 2>&1 && (restart_mox) && tokens_offered; then
		tokens=1
	fi
	if [ -n "$tokens" ]; then
		set_env_value EIGENPOST_IDENTITY_CLIENT_SECRET "$identity_secret" \
			"The webmail's secret at mox's identity service; mox.conf has its hash."
		TOKENS_TURNED_ON=1
		cp -p "$yaml" "$yaml.before-identity"
		# From here mox.conf stays as it is: the operator file must never name a client mox doesn't know.
		mv "$MOXCONF/mox.conf.identity" "$MOXCONF/mox.conf.before-identity"
		identity_yaml="  identity: {url: \"http://$MAIL_HOST:1080/identity/\", clientId: \"$IDENTITY_CLIENT\"}"
		sed -i "/^bundled:\$/,/^[^ ]/ s|^\(  smtp: .*\)\$|\1\n$identity_yaml|" "$yaml"
		chown 65532:65532 "$yaml"
		chmod 400 "$yaml"
		# A new install has nothing to go back to.
		[ -z "$yaml_written" ] || rm "$MOXCONF/mox.conf.before-identity" "$yaml.before-identity"
		# Made anew, not restarted: its environment has the secret now.
		compose up -d --no-deps --force-recreate backend >/dev/null 2>&1
		await "the webmail" compose exec -T mox wget -q -O /dev/null http://127.0.0.1:8090/healthz
		config_changed=
		say "The webmail signs in to mox with tokens: mox.conf, .env and eigenpost.yaml have its client $IDENTITY_CLIENT"
	else
		mv "$MOXCONF/mox.conf.identity" "$MOXCONF/mox.conf"
		restart_mox
		say "Sign-in stays with passwords: this mox takes no tokens on loopback, where the webmail reaches it."
	fi
	unset made identity_secret identity_hash
fi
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

# The admin app's hosts as mox serves them: the install's, and those set in the admin app since, by
# their handlers' stored name.
WEB_ADMIN_HOSTS=$(sed -n 's/^[[:space:]]*LogName: imapio-admin-//p' "$MOXCONF/domains.conf" | tr '\n' ' ')

# --- What to do next ------------------------------------------------------------------------------

step "DNS records"
say "Set these at your DNS provider. Reverse DNS (PTR) of each address must be $MAIL_HOST; your server"
say "provider sets that, not your DNS provider."
say ""
say "BEGIN DNS RECORDS"
for host in "$MAIL_HOST" $WEB_ADMIN_HOSTS $SITE_HOSTS; do
	for ip in ${PUBLIC_IP:-$DNS_IPS}; do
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
# The upgrade went through; a later failure here would only be in what is printed.
ARMED=
say "Webmail:        https://$MAIL_HOST (once the records are set)"
for host in $WEB_ADMIN_HOSTS; do say "Admin app:      https://$host"; done
for site in $SITES; do
	rest=${site#*|}
	say "Site:           https://${rest%%|*} (${site%%|*} to ${rest#*|})"
done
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
if [ -n "$SNAP" ]; then
	say "Snapshot:       $SNAP, from before this upgrade; to go back to it: sh install.sh --rollback"
fi
if [ -n "$MOVE_FROM" ]; then
	say "Moved in:       $MOVED_PEOPLE people, $MOVED_ADMINS administrators, from $MOVE_FROM (left as it was)"
	say "Its people sign in here with the same passwords, and their mailboxes' stored passwords still open."
	if [ "$MOVED_ADMINS" = 0 ]; then
		say "No administrator came with it, so the admin app has nobody. Make one, with their sign-in address:"
		say "  echo \"UPDATE users SET is_administrator = true WHERE sign_in_address = 'alice@example.com'\" |"
		say "    $ENGINE compose -f $DIR/compose.yaml --env-file $DIR/.env exec -T postgres psql -U $DB_USER -d $DB_NAME"
	fi
	say "Its old address now needs a --redirect (or --forward) to https://$MAIL_HOST on a re-run, once its"
	say "proxy is stopped. Remove its stopped stack when you no longer need it."
fi
