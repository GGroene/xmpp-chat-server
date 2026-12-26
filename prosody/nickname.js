// Converse.js plugin: your profile nickname is your nickname in every channel.
//
// The nickname you want in channels is your profile nickname (Your Profile ->
// Nickname, the NICKNAME field of your vCard), or your username without one.
// Converse doesn't keep channels in step with it by itself:
// - It loads your vCard asynchronously, and the default channels auto-join
//   before it arrives, so they joined with the username.
// - A channel keeps the nickname it was first joined with: Converse saves it
//   in the channel's bookmark and in this browser.
//
// So this plugin:
// - offers the wanted nickname when a channel needs one ("getNicknameForMUC";
//   don't turn on muc_nickname_from_jid, which stamps the username on each
//   channel before this hook runs),
// - renames you in every channel you're in when you save a new profile
//   nickname here, and in any channel you enter under another nickname (say,
//   after changing it in another app),
// - saves the new nickname in the channel's bookmark once the server confirms
//   it, so the next login joins with it straight away.
// A nickname set with /nick in one channel lasts until you next enter it or
// change your profile nickname.
//
// It also fixes the notice others see when someone changes nickname (Converse
// 14 shows "Your nickname has been changed to %1$s" there).
//
// Inlined into the page by conversejs_tags and enabled through
// whitelisted_plugins in prosody.cfg.lua. (A copy of ejabberd/web/conversejs/
// nickname.js; keep the two in sync.)
window.addEventListener("converse-loaded", (event) => {
	const { converse } = event.detail;

	converse.plugins.add("nickname", {
		initialize() {
			const _converse = this._converse;
			const { api } = _converse;
			const { stx, Strophe } = converse.env;
			let profileNick = null; // a promise: the vCard nickname, or null
			const watched = new WeakSet();

			const username = () =>
				Strophe.unescapeNode(Strophe.getNodeFromJid(_converse.session.get("bare_jid")));

			const fetchProfileNick = async () => {
				try {
					const reply = await api.sendIQ(stx`
						<iq type="get" xmlns="jabber:client">
							<vCard xmlns="${Strophe.NS.VCARD}"/>
						</iq>`);
					return reply?.querySelector("vCard > NICKNAME")?.textContent?.trim() || null;
				} catch (err) {
					if (err?.querySelector?.("item-not-found")) return null; // no vCard yet
					throw err; // timeout, disconnect, ...: the nickname is unknown
				}
			};

			// Rejects when the profile can't be loaded, and asks again next time.
			// (Taking that for "no nickname" would rename you to your username.)
			const wantedNick = async () => {
				const lookup = (profileNick ??= fetchProfileNick());
				try {
					return (await lookup) || username();
				} catch (err) {
					if (profileNick === lookup) profileNick = null;
					throw err;
				}
			};
			const wantedNickOr = (fallback) => wantedNick().catch((err) => {
				console.warn("nickname: could not load the profile", err);
				return fallback;
			});

			// Ask the server for the new nickname in one channel. Converse updates
			// the channel's "nick" when the server confirms (see watch()).
			const rename = async (muc) => {
				const nick = await wantedNickOr(null);
				if (nick && muc.isEntered?.() && muc.get("nick") !== nick) muc.setNickname(nick);
			};

			// Keep the channel's bookmark on the nickname it actually has. Only
			// the nickname: no bookmark is created, and autojoin stays as it is.
			const watch = (muc) => {
				if (watched.has(muc)) return;
				watched.add(muc);
				muc.on("change:nick", async () => {
					const nick = muc.get("nick");
					if (!nick || nick !== (await wantedNickOr(null))) return;
					try {
						await api.bookmarks.set({ jid: muc.get("jid"), nick }, false);
					} catch (err) {
						console.warn("nickname: could not update the bookmark", err);
					}
				});
			};

			api.listen.on("getNicknameForMUC", async (_muc, nick) => nick || wantedNickOr(username()));

			api.listen.on("enteredNewRoom", (muc) => {
				watch(muc);
				rename(muc);
			});

			const renameEverywhere = async () => {
				const rooms = await api.rooms.get(); // a promise in Converse 14
				(Array.isArray(rooms) ? rooms : rooms?.models ?? []).forEach(rename);
			};

			// Saving "Your Profile" goes through api.vcard.set(): when it saves
			// your own vCard, follow its nickname everywhere.
			const setVCard = api.vcard.set;
			api.vcard.set = async function (jid, data, ...rest) {
				const result = await setVCard.call(this, jid, data, ...rest);
				if (Strophe.getBareJidFromJid(jid) === _converse.session.get("bare_jid") && data && "nickname" in data) {
					profileNick = Promise.resolve(data.nickname?.trim() || null);
					// After saving, Converse sends a presence update to every
					// channel, addressed to the old nickname, which the server
					// takes as a rename back. Let that go out first.
					setTimeout(renameEverywhere, 1500);
				}
				return result;
			};

			// Converse 14 bug: when *someone else* changes nickname, it shows its
			// raw self-message template ("Your nickname has been changed to
			// %1$s"). Show "<old> is now known as <new>" instead; everything else
			// still goes to Converse's own handler.
			const MUC = _converse.exports?.MUC;
			const showInfo = MUC?.prototype.createInfoMessageFromPresence;
			if (showInfo) {
				MUC.prototype.createInfoMessageFromPresence = function (code, attrs) {
					if (code === "303" && !attrs?.is_self) {
						if (_converse.exports.isInfoVisible?.(code) === false) return;
						const before = Strophe.getResourceFromJid(attrs.from || "");
						const after = attrs.nick;
						if (before && after) {
							this.createMessage({
								type: "info",
								is_ephemeral: true,
								message: `${before} is now known as ${after}`,
								code,
							});
						}
						return;
					}
					return showInfo.call(this, code, attrs);
				};
			}

			// A new login may be another account, and the profile may have been
			// changed elsewhere. After a dropped connection Converse triggers
			// "reconnected" instead of "connected".
			api.listen.on("connected", () => { profileNick = null; });
			api.listen.on("reconnected", () => { profileNick = null; });
		},
	});
});
