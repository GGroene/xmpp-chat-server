// Starts Converse.js with the server's settings (the equivalent of
// conversejs_options in the Prosody version). Every address is taken from the
// page's own location, so the same file works on localhost, through a
// Cloudflare tunnel and on a VPS.
// The XMPP domain users live on (user@localhost). Change for a VPS.
const XMPP_DOMAIN = "localhost";
const here = window.location;
const wsScheme = here.protocol === "https:" ? "wss:" : "ws:";
// Only show images, audio and video from this server inline: fetching media
// from another site would reveal viewers' IPs to that site.
const ownMedia = [here.hostname, "localhost"];

window.converse.initialize({
	websocket_url: `${wsScheme}//${here.host}/websocket`,
	// The address above is all Converse needs: don't look for others at
	// http://<XMPP domain>/.well-known/host-meta.
	discover_connection_methods: false,
	// Emoji data, sounds etc. come from the same pinned CDN build as the script.
	assets_path: "https://cdn.conversejs.org/14.0.1/dist/",
	// Users log in as "bob", not "bob@localhost", whatever address the page
	// is opened on.
	default_domain: XMPP_DOMAIN,
	locked_domain: XMPP_DOMAIN,
	view_mode: "fullscreen",
	// Channel nickname: nickname.js picks the profile nickname (Your Profile ->
	// Nickname), else the username. (Not muc_nickname_from_jid: it stamps the
	// username on each room before nickname.js is asked.)
	auto_join_on_invite: true,
	// Discord look: the built-in dark theme, recoloured by discord-theme.css
	theme: "dracula",
	dark_theme: "dracula",
	show_background: false,
	allowed_image_domains: ownMedia,
	allowed_audio_domains: ownMedia,
	allowed_video_domains: ownMedia,
	// upload-links.js: point upload links at whatever address the page is on.
	// password-change.js: say whether a password change worked.
	// nickname.js: join channels with the profile nickname.
	whitelisted_plugins: ["upload-links", "password-change", "nickname"],
	// Refetch messages from the server on each join instead of reusing the
	// browser's copy, so older upload links get fixed too and messages deleted
	// on the server disappear.
	clear_messages_on_reconnection: true,
	// Don't load the room's owner/admin/member lists into the participant
	// list. Converse files those entries without an occupant-id, so it can't
	// always match them to the live participant, and the same person shows up
	// twice (once offline). The cost: offline members aren't listed.
	muc_fetch_members: false,
	// (Not clear_cache_on_logout: in Converse 14 a failed login counts as a
	// logout, the cache clearing then crashes, and the page goes blank instead
	// of saying the password is wrong.)
	// No "share my location" button in the message toolbar.
	visible_toolbar_buttons: { call: false, clear: true, emoji: true, location: false, spoiler: false },
});
