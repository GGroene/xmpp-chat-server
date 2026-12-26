-- Prosody config: Discord-style community server, LOCAL TESTING profile.
-- For a public deployment see VPS.md (domain, TLS, s2s).

-- The domain users live on (user@localhost). Change for a VPS.
local domain = "localhost"
-- Public base URL for links (invites, uploads, web client). tunnel.sh sets
-- PROSODY_HTTP_BASE to the Cloudflare tunnel's address while it runs.
local http_base = ENV_PROSODY_HTTP_BASE or "http://localhost:5280/"
local http_hostname = http_base:match("^%a+://([^/:]+)")

admins = { "admin@" .. domain }

-- Community modules installed by setup.sh land here (persisted in ./data).
-- Our own modules (modules/) come first.
plugin_paths = { "/etc/prosody/modules", "/var/lib/prosody/custom_plugins" }
installer_plugin_path = "/var/lib/prosody/custom_plugins"

modules_enabled = {
	-- Core
	-- ("version" and "uptime" left out: they tell any client the server's OS and uptime)
	"disco"; "roster"; "saslauth"; "tls"; "ping"; "time";
	"blocklist"; "bookmarks"; "carbons"; "pep"; "private"; "smacks";
	"vcard4"; "vcard_legacy"; "csi_simple"; "account_activity";
	"mam";             -- Server-side history for 1:1 chats
	"admin_adhoc"; "admin_shell";

	-- Signup only through invite links
	"register";
	"invites"; "invites_adhoc"; "invites_register";
	"invites_page";         -- community: landing page for invite links
	"invites_register_web"; -- community: register in the browser from an invite

	-- Web access
	"http"; "bosh"; "websocket";
	"conversejs";        -- community: serves the Converse.js web client
	"default_bookmarks"; -- community: every user gets the channel list
	"share_libjs";       -- ours: styles/scripts for the invite and register pages

	-- Rate limiting
	"limits";     -- Bandwidth cap per connection
	"limit_auth"; -- community: throttle failed logins per IP
}

-- No federation while testing locally (re-enable on a VPS if wanted).
modules_disabled = { "s2s"; "dialback" }

authentication = "internal_hashed"
-- Everything except uploaded file contents lives in data/prosody.sqlite.
-- Uploaded files stay on disk in data/upload%2e<domain>/http_file_share/.
storage = "sql"
sql = { driver = "SQLite3", database = "prosody.sqlite" }

allow_registration = true
registration_invite_only = true

c2s_require_encryption = true
-- Docker port-forwarding makes local browser connections look non-local,
-- so treat plain-HTTP BOSH/WebSocket as secure. Remove this on a VPS (HTTPS).
consider_bosh_secure = true
consider_websocket_secure = true

-- Incoming data per connection (the image's defaults). Uploads go over HTTP
-- and are not affected; http_file_share has its own per-user daily quota.
limits = {
	c2s = { rate = "10kb/s"; burst = "2s" };
	s2sin = { rate = "30kb/s"; burst = "2s" };
}

-- At most 5 failed logins per minute per IP, then temporary refusals.
-- Locally, all clients reach Prosody through Docker's proxy and share one IP,
-- so a burst of typos briefly locks out everyone; on a VPS IPs are real.
limit_auth_period = 60
limit_auth_max = 5

archive_expires_after = "1y"

log = { info = "*console" }

-- Also look names up in /etc/hosts, which Prosody's resolver skips by default.
-- Docker puts host.docker.internal there (see llm_api_url below).
unbound = { hoststxt = true }

certificates = "certs"

-- Everything HTTP is served from one host/port.
http_ports = { 5280 }
http_interfaces = { "*" }
https_ports = {}
http_host = domain
http_external_url = http_base
-- Requests via a tunnel or proxy carry its hostname; serve them as this host.
http_default_host = domain
-- trusted_proxies stays at its default (127.0.0.1, ::1). Tunnel visitors
-- arrive through Docker's network, so Prosody ignores their X-Forwarded-For
-- header and never sees their real IP. The cost: they all share one
-- limit_auth budget.

-- Channels every user sees and auto-joins.
default_bookmarks = {
	{ jid = "general@groups." .. domain; name = "general"; autojoin = true };
	{ jid = "nikke@groups." .. domain; name = "nikke"; autojoin = true };
	{ jid = "announcements@groups." .. domain; name = "announcements"; autojoin = true };
	{ jid = "llm@groups." .. domain; name = "llm"; autojoin = true };
}

-- Pinned so the theme's CSS overrides keep matching Converse's markup.
conversejs_version = "14.0.1"
conversejs_options = {
	view_mode = "fullscreen";
	auto_join_on_invite = true;
	-- Discord look: the built-in dark theme, recoloured by discord-theme.css
	theme = "dracula";
	dark_theme = "dracula";
	show_background = false;
	-- Only show images, audio and video from this server inline: fetching
	-- media from another site would reveal viewers' IPs to that site.
	allowed_image_domains = { http_hostname; "localhost" };
	allowed_audio_domains = { http_hostname; "localhost" };
	allowed_video_domains = { http_hostname; "localhost" };
	-- upload-links.js: point upload links at whatever address the page is on.
	-- password-change.js: say whether a password change worked.
	-- nickname.js: your profile nickname is your nickname in every channel.
	whitelisted_plugins = { "upload-links"; "password-change"; "nickname" };
	-- Refetch messages from the server on each join instead of reusing the
	-- browser's copy, so older upload links get fixed too and messages
	-- deleted on the server disappear.
	clear_messages_on_reconnection = true;
	-- No "share my location" button in the message toolbar.
	visible_toolbar_buttons = { call = false; clear = true; emoji = true; location = false; spoiler = false };
}
conversejs_tags = {
	"<style>" .. FileContents("discord-theme.css") .. "</style>";
	"<script>" .. FileContents("sidebar-resize.js") .. "</script>"; -- draggable channel list
	"<script>" .. FileContents("upload-links.js") .. "</script>"; -- uploads load on any address
	"<script>" .. FileContents("password-change.js") .. "</script>"; -- says whether it worked
	"<script>" .. FileContents("nickname.js") .. "</script>"; -- profile nickname in every channel
}
conversejs_pwa_color = "#1e1f22"

-- Invite pages offer only the web client: native apps need direct access to
-- port 5222, which the Cloudflare tunnel doesn't carry. On a VPS, remove this
-- to also offer apps like Conversations, Gajim and Monal.
site_apps_show = { "converse-js" }

VirtualHost (domain)

-- "Text channels": group chats.
Component ("groups." .. domain) "muc"
	name = "Channels"
	modules_enabled = {
		"muc_mam";        -- Persistent, searchable channel history
		"muc_moderation"; -- community: moderators can delete messages
		"llm_channel";    -- ours: chat with a local LLM in a channel
	}
	restrict_room_creation = true -- Only server admins create channels
	muc_room_default_persistent = true
	muc_room_default_public = true
	muc_room_default_members_only = false -- No s2s, so only local users can join anyway
	muc_room_default_history_length = 50
	muc_log_by_default = true
	muc_log_all_rooms = true
	muc_log_expires_after = "never"

	-- The LLM server (OpenAI-compatible, e.g. llama-server). See
	-- ../docs/llm-channel.md for how to make it reachable from the container.
	llm_api_url = ENV_LLM_API_URL or "http://host.docker.internal:9931/v1"
	llm_model = "gemma-4-12b-it-qat-q4_0" -- As listed by <llm_api_url>/models
	llm_rate_limit = 10 -- Messages per user per minute
	-- Channels the assistant answers in, and their settings. Channel owners can
	-- override these in the channel's configuration form in their client. Also
	-- available: model, top_p, thinking, mention_only (only answer when mentioned).
	-- The system prompt comes from prompts/llm.txt, which git ignores. Without
	-- that file, the module's own default is used.
	local has_prompt, prompt = Lua.pcall(FileContents, "prompts/llm.txt")
	llm_channels = {
		llm = {
			nick = "assistant";
			system_prompt = has_prompt and prompt or nil;
			temperature = 0.7;
			max_tokens = 1000; -- Maximum length of a reply
			history = 20; -- Recent messages it sees
		};
	}

-- File and image sharing.
Component ("upload." .. domain) "http_file_share"
	modules_enabled = {
		"strip_image_metadata"; -- ours: remove EXIF/GPS/XMP from JPEG, PNG, WebP
	}
	http_file_share_size_limit = 100 * 1024 * 1024 -- 100 MB per file
	http_file_share_global_quota = 5 * 1024 * 1024 * 1024 -- 5 GB total
	http_file_share_expires_after = -1 -- Keep files forever
	http_paths = { file_share = "/share" }
