// Converse.js plugin: make "change password" (Your Profile -> Password) say
// what happened.
//
// Converse 14's own form has two gaps:
// - When the server refuses the new password (for example "Password is too
//   short", from mod_password_policy), the error goes uncaught and the form
//   shows nothing, so it looks as if it was saved.
// - When the change works, Converse keeps the login keys it saved for the old
//   password, so the next page refresh fails with "Your XMPP address and/or
//   password is incorrect".
//
// This replaces the form's submit step: a refusal shows the server's reason,
// and a successful change logs out with a message to log in again using the
// new password. Inlined into the page by conversejs_tags and enabled through
// whitelisted_plugins in prosody.cfg.lua. (A copy of ejabberd/web/conversejs/
// password-change.js; keep the two in sync.)
window.addEventListener("converse-loaded", (event) => {
	const { converse } = event.detail;

	converse.plugins.add("password-change", {
		initialize() {
			const _converse = this._converse;
			const { api } = _converse;
			const { Strophe, stx } = converse.env;
			// Converse registers its components after plugins initialize, so
			// wait for the form's to exist before replacing its submit step.
			customElements.whenDefined("converse-change-password-form").then((Form) => {
				Form.prototype.onSubmit = onSubmit;
			});

			async function onSubmit(ev) {
				ev.preventDefault();
				if (this.checkPasswordsMatch(ev)) return; // "The new passwords must match"
				const password = new FormData(ev.target).get("password");
				const jid = _converse.session?.get("bare_jid") || api.connection.get()?.jid;
				// stx escapes the interpolated values.
				const iq = stx`
					<iq type="set" to="${Strophe.getDomainFromJid(jid)}" xmlns="jabber:client">
						<query xmlns="${Strophe.NS.REGISTER}">
							<username>${Strophe.getNodeFromJid(jid)}</username>
							<password>${password}</password>
						</query>
					</iq>`;
				let reply;
				try {
					reply = await api.sendIQ(iq);
				} catch (err) {
					reply = err; // an error stanza, or null on timeout
				}
				if (!reply) {
					api.alert("error", "Password not changed", ["The server didn't answer. Try again."]);
					return;
				}
				if (reply.getAttribute?.("type") === "error") {
					const text = reply.querySelector("error text")?.textContent;
					const condition = reply.querySelector("error > *")?.localName;
					api.alert("error", "Password not changed", [
						text || `The server refused the new password (${condition || "unknown error"}).`,
					]);
					return;
				}
				// Saved. Converse's stored login keys belong to the old password,
				// so log out now rather than fail on the next refresh. Close the
				// profile dialog first and tell the user on the login screen:
				// logging out underneath an open dialog leaves it stuck.
				this.closest(".modal")?.querySelector("[data-bs-dismiss=modal], .btn-close")?.click();
				await api.user.logout();
				setTimeout(() => api.alert("info", "Password changed", [
					"Your new password has been set. Log in again with it.",
				]), 500);
			}
		},
	});
});
