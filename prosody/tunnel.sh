#!/usr/bin/env bash
# Share the server through a Cloudflare quick tunnel: a random
# https://<words>.trycloudflare.com address, no account, no open ports, and
# your IP stays hidden. Runs until Ctrl+C, then switches back to localhost.
#
#   ./tunnel.sh              start the tunnel and print a new invite link
#   ./tunnel.sh --no-invite  start the tunnel only (the other person already
#                            has an account and just needs the new address)
set -euo pipefail
cd "$(dirname "$0")"

make_invite=1
[ "${1:-}" = "--no-invite" ] && make_invite=""

if ! command -v cloudflared >/dev/null; then
	echo "cloudflared is not installed" >&2
	exit 1
fi

# HTTP_PORT may come from .env (see docker-compose.yml). There may be no .env:
# without '|| true', errexit would then end the script here without a word.
http_port="${HTTP_PORT:-$(sed -n 's/^HTTP_PORT=//p' .env 2>/dev/null || true)}"
http_port="${http_port:-5280}"
# The address links go back to afterwards: .env's, or the default.
local_base="$(sed -n 's/^PROSODY_HTTP_BASE=//p' .env 2>/dev/null || true)"
local_base="${local_base:-http://localhost:5280/}"

log="$(mktemp)"
cf_pid=""
cleaned=""
cleanup() {
	[ -n "$cleaned" ] && return
	cleaned=1
	# Always finish: after the terminal closes even echo fails, and errexit
	# would then skip switching Prosody back.
	set +e
	echo
	echo "==> Stopping tunnel, switching back to $local_base"
	if [ -n "$cf_pid" ]; then kill "$cf_pid" 2>/dev/null || true; wait "$cf_pid" 2>/dev/null || true; fi
	# Recreate the container without PROSODY_HTTP_BASE (back to the default).
	env -u PROSODY_HTTP_BASE docker compose up -d >/dev/null 2>&1 || echo "    could not recreate the container; run: docker compose up -d" >&2
	rm -f "$log"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP # Ctrl+C, kill, or closing the terminal

echo "==> Starting Cloudflare quick tunnel"
cloudflared tunnel --no-autoupdate --url "http://localhost:$http_port" >"$log" 2>&1 &
cf_pid=$!

url=""
for _ in $(seq 60); do
	# Not api.trycloudflare.com: that's in the error when no tunnel is created.
	url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$log" | grep -vF 'https://api.' | head -1 || true)"
	[ -n "$url" ] && break
	if ! kill -0 "$cf_pid" 2>/dev/null; then
		echo "cloudflared exited:" >&2
		cat "$log" >&2
		exit 1
	fi
	sleep 1
done
if [ -z "$url" ]; then
	echo "No tunnel address after 60s; cloudflared log:" >&2
	cat "$log" >&2
	exit 1
fi
echo "    $url"

echo "==> Pointing Prosody at the tunnel"
PROSODY_HTTP_BASE="$url/" docker compose up -d >/dev/null 2>&1

# The new hostname takes a moment to resolve and to reach Prosody: Cloudflare
# can take ~2 min to publish it, and a router may cache the earlier "no such
# name" answer for a minute more. So wait up to ~5 min.
echo "==> Waiting for the tunnel to answer"
reachable=""
for _ in $(seq 150); do
	if curl -fs -o /dev/null "$url/conversejs/"; then reachable=1; break; fi
	kill -0 "$cf_pid" 2>/dev/null || break # cloudflared died: stop waiting
	sleep 2
done
if [ -z "$reachable" ]; then
	echo "Tunnel address does not answer; cloudflared log:" >&2
	tail -20 "$log" >&2
	exit 1
fi

echo
echo "Web client: $url/conversejs/"
if [ -n "$make_invite" ]; then
	invite="$(docker compose exec -T prosody prosodyctl shell invite create_account localhost --expires-after 1d)"
	echo "Invite (single use, valid 1 day): ${invite#OK: }"
fi
echo
echo "The address changes every time the tunnel starts; send the new one each time."
echo "Press Ctrl+C to stop sharing."
wait "$cf_pid"
