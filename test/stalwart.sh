#!/bin/sh
# The old mail server on the moved server: Stalwart, as a production server runs it before moving to
# Eigenpost's install, with its data in volumes so it outlives a restart. Runs inside Stalwart's image.
#
#   stalwart.sh serve                  set it up on its first start (domains, mailboxes, an alias and
#                                      the mover account), then run it
#   stalwart.sh listeners production   its listeners as in production: mail on the public ports, its
#                                      web interface on loopback behind the proxy, and plain IMAP and
#                                      submission for the old webmail
#   stalwart.sh listeners window       only plain IMAP, plain ManageSieve on 14190 and the web interface,
#                                      all on loopback, for the import: every port the install's mox
#                                      takes is free
#
# Listener changes apply at Stalwart's next start (its own reload refuses the default settings), so
# `listeners` is followed by a restart of the container.
#
# serve reads, on the first start only:
#   STALWART_DOMAINS   the domains, the first the default one
#   STALWART_USERS     address:password ...
#   STALWART_ALIASES   alias=mailbox ...    an extra address of a mailbox
#   STALWART_MOVER     address:password     an account that may sign in as any mailbox, for the copy
# Never use this for real mail: its certificates are self-signed and IMAP takes passwords in plain.
set -eu

config=/etc/stalwart/config.json
# Its administrator password, written last on the first start: finding it means setup is over.
admin_file=/etc/stalwart/sim-admin
url=http://127.0.0.1:8080/jmap/
using='"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"]'

wait_up() {
	tries=0
	until curl -s -o /dev/null "$url"; do
		tries=$((tries + 1))
		[ "$tries" -lt 300 ] || {
			echo "stalwart did not answer" >&2
			exit 1
		}
		sleep 0.2
	done
}

call() { # user:password, method calls
	curl -sS -u "$1" -H 'Content-Type: application/json' -d "{$using,\"methodCalls\":[$2]}" "$url"
}

# Fails with the answer when a /set call created, updated or destroyed nothing it was asked to.
check() {
	case $1 in
	*'"notCreated"'* | *'"notUpdated"'* | *'"notDestroyed"'* | *'"error"'*)
		echo "stalwart: $1" >&2
		exit 1
		;;
	esac
}

admin() { printf 'admin@%s:%s' "${STALWART_DOMAINS%% *}" "$(cat "$admin_file.tmp" 2>/dev/null || cat "$admin_file")"; }

# The id of domain $1.
domain_id() {
	call "$(admin)" '["x:Domain/get",{"properties":["name"]},"c1"]' |
		sed 's/},{/}\n{/g' | sed -n "s/.*\"name\":\"$1\",\"id\":\"\([^\"]*\)\".*/\1/p"
}

listener() { # name, address:port, protocol, TLS (none, starttls or implicit)
	case $4 in
	none) tls='"useTls":false,"tlsImplicit":false' ;;
	starttls) tls='"useTls":true,"tlsImplicit":false' ;;
	*) tls='"useTls":true,"tlsImplicit":true' ;;
	esac
	printf '"%s":{"name":"%s","bind":{"%s":true},"protocol":"%s",%s}' "$1" "$1" "$2" "$3" "$tls"
}

set_listeners() {
	ids=$(call "$(admin)" '["x:NetworkListener/get",{"properties":["name"]},"c1"]' |
		sed 's/},{/}\n{/g' | sed -n 's/.*"id":"\([^"]*\)".*/"\1"/p' | tr '\n' ',' | sed 's/,$//')
	web=$(listener http 127.0.0.1:8080 http none)
	imap=$(listener imap 0.0.0.0:1143 imap none)
	case $1 in
	production)
		set="$(listener smtp 0.0.0.0:25 smtp starttls),$(listener submissions 0.0.0.0:465 smtp implicit),$(listener imaps 0.0.0.0:993 imap implicit),$(listener sieve 0.0.0.0:4190 manageSieve starttls),$web,$imap,$(listener submission 0.0.0.0:1587 smtp none)"
		;;
	window) set="$web,$(listener imap 127.0.0.1:1143 imap none),$(listener sieve 127.0.0.1:14190 manageSieve none)" ;;
	*)
		echo "listeners: production or window" >&2
		exit 2
		;;
	esac
	# Destroyed first: a new listener may not take an old one's name.
	check "$(call "$(admin)" "[\"x:NetworkListener/set\",{\"destroy\":[$ids]},\"c1\"]")"
	check "$(call "$(admin)" "[\"x:NetworkListener/set\",{\"create\":{$set}},\"c1\"]")"
}

setup() {
	default=${STALWART_DOMAINS%% *}
	setup_password=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
	STALWART_RECOVERY_ADMIN="admin:$setup_password" /usr/local/bin/stalwart --config "$config" &
	server=$!
	wait_up
	answer=$(call "admin:$setup_password" "[\"x:Bootstrap/set\",{\"update\":{\"singleton\":{\"serverHostname\":\"mail.$default\",\"defaultDomain\":\"$default\",\"requestTlsCertificate\":false,\"generateDkimKeys\":false}}},\"c1\"]")
	secret=$(printf '%s' "$answer" | sed -n 's/.*"secret":"\([^"]*\)".*/\1/p')
	[ -n "$secret" ] || {
		echo "stalwart setup: no administrator in the answer: $answer" >&2
		exit 1
	}
	printf '%s' "$secret" >"$admin_file.tmp"
	kill "$server"
	wait "$server" || true

	/usr/local/bin/stalwart --config "$config" &
	server=$!
	wait_up
	# Passwords over plain IMAP and submission, for the old webmail and the import on this machine.
	check "$(call "$(admin)" '["x:Imap/set",{"update":{"singleton":{"allowPlainTextAuth":true}}},"c1"]')"
	check "$(call "$(admin)" '["x:MtaStageAuth/set",{"update":{"singleton":{"saslMechanisms":{"match":{"0":{"if":"local_port != 25","then":"[plain, login]"}},"else":"false"}}}},"c1"]')"
	# Its web interface is downloaded from the internet, which the simulation has none of.
	app=$(call "$(admin)" '["x:Application/get",{"properties":["description"]},"c1"]' | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
	check "$(call "$(admin)" "[\"x:Application/set\",{\"update\":{\"$app\":{\"enabled\":false}}},\"c1\"]")"
	for domain in ${STALWART_DOMAINS#"$default"}; do
		check "$(call "$(admin)" "[\"x:Domain/set\",{\"create\":{\"d\":{\"name\":\"$domain\"}}},\"c1\"]")"
	done
	for user in $STALWART_USERS; do
		address=${user%%:*}
		name=${address%@*}
		aliases=
		n=0
		for alias in ${STALWART_ALIASES:-}; do
			[ "${alias#*=}" = "$address" ] || continue
			a=${alias%=*}
			aliases="$aliases${aliases:+,}\"$n\":{\"name\":\"${a%@*}\",\"domainId\":\"$(domain_id "${a#*@}")\"}"
			n=$((n + 1))
		done
		check "$(call "$(admin)" "[\"x:Account/set\",{\"create\":{\"a\":{\"@type\":\"User\",\"name\":\"$name\",\"domainId\":\"$(domain_id "${address#*@}")\",\"aliases\":{$aliases},\"credentials\":{\"0\":{\"@type\":\"Password\",\"secret\":\"${user#*:}\"}}}}},\"c1\"]")"
	done
	# The copy's account: impersonate lets it sign in as <mailbox>%<its address> with its own password.
	mover=${STALWART_MOVER%%:*}
	check "$(call "$(admin)" "[\"x:Account/set\",{\"create\":{\"m\":{\"@type\":\"User\",\"name\":\"${mover%@*}\",\"domainId\":\"$(domain_id "${mover#*@}")\",\"roles\":{\"@type\":\"User\"},\"permissions\":{\"@type\":\"Merge\",\"enabledPermissions\":{\"impersonate\":true},\"disabledPermissions\":{}},\"credentials\":{\"0\":{\"@type\":\"Password\",\"secret\":\"${STALWART_MOVER#*:}\"}}}}},\"c1\"]")"
	set_listeners production
	kill "$server"
	wait "$server" || true
	mv "$admin_file.tmp" "$admin_file"
}

case ${1:-} in
serve)
	[ -s "$admin_file" ] || setup
	exec /usr/local/bin/stalwart --config "$config"
	;;
listeners)
	set_listeners "${2:-}"
	echo "listeners set to ${2:-}; they apply at the next start"
	;;
*)
	echo "usage: stalwart.sh serve | listeners production|window" >&2
	exit 2
	;;
esac
