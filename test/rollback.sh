# Going back from an upgrade, on the server under test. Sourced by run.sh once that server is set up,
# has alice and her mail, and was upgraded once; it uses run.sh's helpers and what it made.
#
# An upgrade to a webmail that changes the database and then never starts undoes itself: the previous
# versions, files and database come back, and everything works as before. An upgrade that went through
# is then taken back with --rollback: the previous versions, the database and the mail as they were
# before it. Mail that came in between is not in the server put back (the documented loss); it is kept
# among what the rollback replaced.

ROLLBACK_STAMP=$(date +%s)
# The outside server, whose port 25 the install checks: on the simulated network wherever run.sh put it.
OUTSIDE_IP=$SIM_NET.20
# The webmail's schema version and whether table $1 is there, on the server under test.
server_sql() {
	sim exec -T server sh -c "cd /opt/eigenpost && docker compose exec -T postgres psql -t -A -U eigenpost -d eigenpost -c \"$1\""
}
# The image the install's service $1 runs.
server_image() {
	sim exec -T server sh -c "cd /opt/eigenpost && docker inspect --format '{{.Config.Image}}' \$(docker compose ps -q $1)"
}
# The install's people and mail, as before any of this.
still_works() {
	client wait-https https://mail.example.com/healthz https://manage.example.net/healthz
	TOKEN=$(client_at manage.example.net login admin@example.com "$ADMIN_PASSWORD")
	client_at manage.example.net mailboxes "$TOKEN" example.com | grep -qx alice@example.com || die "alice is gone ($1)"
	client login alice@example.com "$ALICE_PASSWORD" >/dev/null
	client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "$IN_SUBJECT"
}

log "An upgrade to a webmail that changes the database, then never starts"
# Made on the server from the database's image, which has a shell and psql. Its migrate takes the
# schema to a version no webmail knows and leaves a table, so the previous webmail starts again only on
# the database put back; the webmail itself exits at once.
sim exec -T server sh -s "$POSTGRES_IMAGE" <<'EOF' || die "could not make the broken webmail image"
set -e
cat >/tmp/broken.sh <<'SCRIPT'
case "${1:-}" in
migrate)
	psql "$EIGENPOST_DATABASE_URL" -v ON_ERROR_STOP=1 -q -c 'CREATE TABLE sim_failed_upgrade (kept boolean)' \
		-c 'UPDATE schema_migrations SET version = version + 1000'
	;;
*)
	echo "this webmail never starts" >&2
	exit 1
	;;
esac
SCRIPT
docker create --name sim-broken "$1" >/dev/null
docker cp /tmp/broken.sh sim-broken:/broken.sh
docker commit --change 'ENTRYPOINT ["/bin/sh", "/broken.sh"]' --change 'CMD []' sim-broken eigenpost-webmail:broken >/dev/null
docker rm sim-broken >/dev/null
EOF
SCHEMA_BEFORE=$(server_sql 'SELECT version, dirty FROM schema_migrations')
fingerprint >"$WORK/before-failed.sum"
failed_status=0
# The webmail exits at once, so its wait need not last the two minutes an operator gets: 30 seconds is
# still several times what mox, which this upgrade doesn't change, takes to answer.
sim exec -T \
	-e EIGENPOST_ACME_DIRECTORY=https://pebble:14000/dir \
	-e EIGENPOST_EXTRA_CA=/work/ca.pem \
	-e EIGENPOST_WEBMAIL_IMAGE=eigenpost-webmail:broken \
	-e EIGENPOST_MOX_IMAGE="$MOX_IMAGE" \
	-e EIGENPOST_PORT25_CHECK="$OUTSIDE_IP" \
	-e EIGENPOST_START_TIMEOUT=30 \
	server sh /src/install.sh --yes >"$WORK/server-failed.log" 2>&1 || failed_status=$?
cat "$WORK/server-failed.log"
[ "$failed_status" -ne 0 ] || die "the upgrade to a webmail that never starts reported success"
grep -q '^Snapshot: /opt/eigenpost/backups/' "$WORK/server-failed.log" || die "the upgrade said nowhere where its snapshot is"
grep -q '^Mail: backed up by mox and verified$' "$WORK/server-failed.log" || die "the snapshot has no verified mail backup"
grep -q '^The upgrade failed: the webmail did not start' "$WORK/server-failed.log" || die "the undo did not say why"
grep -q '^The upgrade was undone: the server runs what it ran before' "$WORK/server-failed.log" || die "the undo did not say the upgrade was undone"
grep -q '^The database put back because the upgrade had changed it' "$WORK/server-failed.log" || die "the migrated database was not put back"
! grep -q "mox's data put back" "$WORK/server-failed.log" || die "mox's data was put back though the same mox ran"
fingerprint >"$WORK/after-failed.sum"
diff "$WORK/before-failed.sum" "$WORK/after-failed.sum" || die "the undone upgrade left files changed"
[ "$(server_image backend)" = "$WEBMAIL_IMAGE" ] || die "the webmail runs $(server_image backend) after the undo"
[ "$(server_sql 'SELECT version, dirty FROM schema_migrations')" = "$SCHEMA_BEFORE" ] || die "the database's schema is not as before"
[ "$(server_sql "SELECT to_regclass('sim_failed_upgrade') IS NULL")" = t ] || die "the failed upgrade's table is still there"
still_works "after the undone upgrade"
pass "an upgrade whose webmail migrated the database and never started undid itself: it said so and why, the files, the image and the database are as before, sign-in and mail work"

log "An upgrade that goes through, then --rollback"
sim exec -T server sh -s "$WEBMAIL_IMAGE" "$MOX_IMAGE" <<'EOF' || die "could not prepare the upgrade to roll back"
set -e
# Other names for the same images, so the upgrade changes versions as a release does.
docker tag "$1" eigenpost-webmail:next
docker tag "$2" eigenpost-mox:next
# Two snapshots older than the others: this upgrade's makes five, and the oldest two go.
for s in 20000101T000000Z 20000102T000000Z; do
	mkdir -p /opt/eigenpost/backups/$s
	date -u >/opt/eigenpost/backups/$s/complete
done
EOF
INSTALL_WEBMAIL_IMAGE=eigenpost-webmail:next INSTALL_MOX_IMAGE=eigenpost-mox:next install server next "$OUTSIDE_IP"
[ "$(server_image backend) $(server_image mox)" = "eigenpost-webmail:next eigenpost-mox:next" ] ||
	die "the upgrade to the next versions did not take"
for s in 20000101T000000Z 20000102T000000Z; do
	grep -qx "Snapshot /opt/eigenpost/backups/$s removed: the last 3 are kept" "$WORK/server-next.log" || die "the snapshot $s was not removed"
done
[ "$(sim exec -T server sh -c 'ls -d /opt/eigenpost/backups/2*Z | wc -l')" = 3 ] || die "not 3 snapshots kept"
# The outside server's re-runs (run.sh) restart its mox; they finish before it sends mail again.
await_jobs
# What happens after the upgrade, which the rollback can't keep: a message, and a change to the database.
client send mail.example.org bob@example.org "$BOB_PASSWORD" alice@example.com "sim after upgrade $ROLLBACK_STAMP"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "sim after upgrade $ROLLBACK_STAMP"
server_sql 'CREATE TABLE sim_after_upgrade (kept boolean)' >/dev/null
pass "an upgrade to other versions kept the last 3 snapshots, removing the oldest and saying so; mail came in after it"

if sim exec -T server sh /src/install.sh --rollback </dev/null >"$WORK/refused.log" 2>&1; then
	die "--rollback went ahead without asking"
fi
grep -q 'pass --yes' "$WORK/refused.log" || die "--rollback without a terminal did not ask for --yes"
[ "$(server_image backend)" = eigenpost-webmail:next ] || die "a refused --rollback changed the install"

sim exec -T server sh /src/install.sh --rollback --yes >"$WORK/server-rollback.log" 2>&1 || {
	cat "$WORK/server-rollback.log"
	die "--rollback failed"
}
cat "$WORK/server-rollback.log"
grep -qF "The server runs webmail $WEBMAIL_IMAGE, mox $MOX_IMAGE again" "$WORK/server-rollback.log" ||
	die "--rollback did not say what it put back"
! grep -q 'Could not renew the UID validity' "$WORK/server-rollback.log" || die "the mailboxes' UID validity was not renewed"
sim exec -T server sh -c "grep -qx 'WEBMAIL_IMAGE=$WEBMAIL_IMAGE' /opt/eigenpost/.env && grep -qx 'MOX_IMAGE=$MOX_IMAGE' /opt/eigenpost/.env" ||
	die "--rollback did not put the image versions back in .env"
[ "$(server_image backend) $(server_image mox)" = "$WEBMAIL_IMAGE $MOX_IMAGE" ] ||
	die "the previous versions do not run after --rollback"
[ "$(server_sql "SELECT to_regclass('sim_after_upgrade') IS NULL")" = t ] || die "the database is not the one from before the upgrade"
server_sql 'SELECT datname FROM pg_database' | grep -q '^eigenpost_before_rollback_' || die "the replaced database was not kept"
still_works "after --rollback"
client count mail.example.com alice@example.com "$ALICE_PASSWORD" "sim after upgrade $ROLLBACK_STAMP" 0 0
sim exec -T server sh -c "grep -rqF 'sim after upgrade $ROLLBACK_STAMP' /opt/eigenpost/backups/replaced-*/mox/data/accounts" ||
	die "the message that came in after the upgrade is not kept among what the rollback replaced"
client send mail.example.org bob@example.org "$BOB_PASSWORD" alice@example.com "sim after rollback $ROLLBACK_STAMP"
client expect mail.example.com alice@example.com "$ALICE_PASSWORD" "sim after rollback $ROLLBACK_STAMP" example.org
pass "--rollback put back the previous versions, the database and the mail of before the upgrade: sign-in and mail work, new mail arrives; the message that came in after the upgrade is not in the mailbox but kept with what was replaced, as the README says"
