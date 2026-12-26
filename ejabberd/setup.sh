#!/usr/bin/env bash
# One-time bootstrap for the ejabberd version: build and start the server,
# admin account, channels, first invite.
# Safe to re-run: existing accounts and rooms are left alone.
set -euo pipefail
cd "$(dirname "$0")"

DOMAIN="${DOMAIN:-localhost}"
MUC="groups.$DOMAIN"
ADMIN_USER="admin"
ADMIN="$ADMIN_USER@$DOMAIN"

ctl() { docker compose exec -T ejabberd ejabberdctl "$@"; }

echo "==> Building and starting ejabberd"
# The image is ejabberd plus our modules (modules/*.erl), compiled at build time.
docker compose build -q ejabberd >/dev/null
docker compose up -d
ready=""
for _ in $(seq 60); do
	if ctl status >/dev/null 2>&1; then ready=1; break; fi
	sleep 1
done
if [ -z "$ready" ]; then
	echo "ejabberd did not come up; check 'docker compose logs ejabberd'" >&2
	exit 1
fi

echo "==> Admin account"
# Capture output before grepping: with pipefail, 'ctl | grep -q' can fail
# spuriously when grep exits early and the writer gets SIGPIPE.
users="$(ctl registered_users "$DOMAIN")"
if grep -qx "$ADMIN_USER" <<<"$users"; then
	echo "    $ADMIN already exists"
else
	PASS="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
	ctl register "$ADMIN_USER" "$DOMAIN" "$PASS" >/dev/null
	echo "    created $ADMIN with password: $PASS"
	echo "    (change it in your client after logging in)"
fi

# create_channel <name> <description> [extra options, comma-separated]
create_channel() {
	local rooms
	rooms="$(ctl muc_online_rooms "$MUC")"
	if grep -qx "$1@$MUC" <<<"$rooms"; then
		echo "    #$1 exists"
		return
	fi
	# persistent, public and mam come from default_room_options in ejabberd.yml.
	ctl create_room_with_opts "$1" "$MUC" "$DOMAIN" \
		"title:$1,description:$2,affiliations:owner=$ADMIN${3:+,$3}" >/dev/null
	echo "    #$1 created"
}

echo "==> Channels"
create_channel general "General chat"
create_channel nikke "NIKKE"
# Moderated, and newcomers join as visitors: only moderators (owners/admins)
# can post, like a Discord announcements channel.
create_channel announcements "Server news" "moderated:true,members_by_default:false"
# Answered by the local LLM (mod_llm_channel in ejabberd.yml).
create_channel llm "Chat with the local LLM"

echo "==> Invite link (single use, valid 7 days)"
ctl generate_invite "$DOMAIN" | cut -f2
