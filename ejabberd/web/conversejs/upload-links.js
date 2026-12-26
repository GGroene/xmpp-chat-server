// Converse.js plugin: show uploaded files whatever address the web client is
// opened on.
//
// An upload's link contains the address the uploader used: localhost (on any
// port, see HTTP_PORT in docker-compose.yml), or a Cloudflare quick tunnel that may have closed since. Before Converse looks
// for media in a message, point such links at the current page's origin. Only
// this server's upload paths (/upload/<user hash>/<random>/...) are touched;
// other links are left alone. Loaded by index.html and enabled through
// whitelisted_plugins in init.js.
window.addEventListener("converse-loaded", (event) => {
	const { converse } = event.detail;
	const UPLOAD_LINK = /(?:http:\/\/localhost(?::\d+)?|https:\/\/[a-z0-9-]+\.trycloudflare\.com)(\/upload\/[0-9a-f]{40}\/[A-Za-z0-9]+\/[^\s<>"']*)/g;
	const relink = (text) => text && text.replace(UPLOAD_LINK, (_, path) => window.location.origin + path);

	converse.plugins.add("upload-links", {
		initialize() {
			const fix = (_stanza, attrs) => {
				for (const key of ["body", "message", "oob_url"]) {
					if (typeof attrs[key] === "string") attrs[key] = relink(attrs[key]);
				}
				return attrs;
			};
			this._converse.api.listen.on("parseMessage", fix);
			this._converse.api.listen.on("parseMUCMessage", fix);
		},
	});
});
