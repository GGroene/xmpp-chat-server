#!/usr/bin/env bash
# One-time bootstrap: community modules, admin account, channels, first invite.
# Safe to re-run: existing modules, accounts and rooms are left alone.
set -euo pipefail
cd "$(dirname "$0")"

DOMAIN="${DOMAIN:-localhost}"
MUC="groups.$DOMAIN"
ADMIN="admin@$DOMAIN"

# Community modules, pinned by version and SHA-256 of the published rock.
# Listed in dependency order so luarocks never fetches an unpinned dependency.
# To upgrade one: bump the version, download the new .src.rock from
# https://modules.prosody.im/rocks/, review it, and update the hash.
MODULES=(
	"mod_password_policy      10-1 21bba04b08d45b5f7e250fa77c0f1bf4eabfb8aa5b68d17027a741bd2e41fcce"
	"mod_register_apps        24-1 89f3f93f39f4e77ab34a2dcd4ab0ec437a9ec41fec22cac3a07782b1e0abeb61"
	"mod_invites_page         39-1 3fbee42a28fea49f9dab6394621caf830a216fd1d1f7f8159f01bc1624ac395e"
	"mod_invites_register_web 25-1 4eb83e87610e57561ca04d8e9d3eee0d85fa430804ae00d6e479a755bdc68bac"
	"mod_conversejs           77-1 b5ea4c6d6ab095a7a1e80d83294f60b661aba4554a2286645d5deccbaa58fef0"
	"mod_default_bookmarks    19-1 41feaef67eaaae9b2060239ae196dcbf2cd25c4bba1af793ec7fdbc0715c576c"
	"mod_muc_moderation       33-1 a4af949b8c4c15e63b8fa47892a5fddcf921db500baa660929072a68a5451d9a"
	"mod_limit_auth           6-1  e5eb0eca6cab671641ac8797f479a5a07a875db4c766c29d526644ec6cc7983b"
)
ROCKS_URL="https://modules.prosody.im/rocks"
ROCKS_DIR="data/custom_plugins/lib/luarocks/rocks-5.4"

# The data dir must exist and be owned by you (not root) before first start.
mkdir -p data

shell() { docker compose exec -T prosody prosodyctl shell "$@"; }

# SHA-256 of a file; macOS has shasum instead of GNU sha256sum.
sha256_of() {
	if command -v sha256sum >/dev/null; then
		sha256sum "$1" | cut -d' ' -f1
	else
		shasum -a 256 "$1" | cut -d' ' -f1
	fi
}

echo "==> Community modules"
was_running="$(docker compose ps --status running -q prosody)"
installed_any=""
download_dir="$(mktemp -d)"
trap 'rm -rf "$download_dir"' EXIT
for entry in "${MODULES[@]}"; do
	read -r name version sha256 <<<"$entry"
	if [ -d "$ROCKS_DIR/$name/$version" ]; then
		echo "    $name $version (installed)"
		continue
	fi
	rock="$name-$version.src.rock"
	curl -fsSL -o "$download_dir/$rock" "$ROCKS_URL/$rock"
	if [ "$(sha256_of "$download_dir/$rock")" != "$sha256" ]; then
		echo "    $rock: SHA-256 mismatch, refusing to install" >&2
		exit 1
	fi
	docker compose run --rm -T -v "$download_dir:/rocks:ro" prosody install "/rocks/$rock" >/dev/null
	echo "    $name $version (installed now, hash verified)"
	installed_any=1
done

echo "==> Starting Prosody"
if [ -n "$was_running" ] && [ -n "$installed_any" ]; then
	# A running server only picks up newly installed modules after a restart.
	docker compose restart prosody
else
	docker compose up -d
fi
ready=""
for _ in $(seq 30); do
	if shell "server:version()" >/dev/null 2>&1; then ready=1; break; fi
	sleep 1
done
if [ -z "$ready" ]; then
	echo "Prosody did not come up; check 'docker compose logs prosody'" >&2
	exit 1
fi

echo "==> Admin account"
# Capture output before grepping: with pipefail, 'shell | grep -q' can fail
# spuriously when grep exits early and the writer gets SIGPIPE.
users="$(shell "user:list('$DOMAIN')")"
if grep -qx "$ADMIN" <<<"$users"; then
	echo "    $ADMIN already exists"
else
	PASS="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
	shell "user:create('$ADMIN', '$PASS', 'prosody:admin')" >/dev/null
	echo "    created $ADMIN with password: $PASS"
	echo "    (change it in your client after logging in)"
fi

# create_channel <name> <description> [extra lua config]
create_channel() {
	local jid="$1@$MUC"
	local rooms
	rooms="$(shell "muc:list('$MUC')")"
	if grep -qx "$jid" <<<"$rooms"; then
		echo "    #$1 exists"
		return
	fi
	shell "muc:create('$jid', { name = '$1', description = '$2', persistent = true, public = true${3:+, $3} })" >/dev/null
	shell "muc:room('$jid'):set_affiliation(true, '$ADMIN', 'owner')" >/dev/null
	echo "    #$1 created"
}

echo "==> Channels"
create_channel general "General chat"
create_channel nikke "NIKKE"
# Moderated: only moderators (owners/admins) can post, like a Discord announcements channel.
create_channel announcements "Server news" "moderated = true"
# Answered by the local LLM (llm_channels in prosody.cfg.lua).
create_channel llm "Chat with the local LLM"

echo "==> Invite link (single use, valid 7 days)"
shell invite create_account "$DOMAIN" --expires-after 7d
