# The same server on ejabberd

This folder rebuilds the Prosody setup in [`../prosody/`](../prosody/README.md) on [ejabberd 26.04](https://www.ejabberd.im). It has the same channels, roles, invite-only signup, uploads with photo metadata stripped, Discord-themed web client and Cloudflare tunnel. It's self-contained: run everything from inside `ejabberd/`.

Like the Prosody version, it's a **local testing profile**: ports listen on `127.0.0.1` only, and users are `name@localhost`.

## First run

```sh
cd ejabberd
./setup.sh
```

The script builds the image (ejabberd plus our own Erlang modules), starts it, creates `admin@localhost` and **prints its password once**, creates `#general`, `#nikke`, `#announcements` and `#llm` (see [LLM channel](#llm-channel)), and prints a single-use invite link. It's safe to re-run.

Then open the web client at http://localhost:5280/conversejs/, or point Gajim or Dino at `localhost:5222`.

**It uses the same ports as the Prosody version.** Stop that one first (`docker compose stop` in `prosody/`), or run this one on other ports by putting them in `ejabberd/.env`:

```sh
XMPP_PORT=25222
HTTP_PORT=25280
ADMIN_PORT=25281
HTTP_BASE=http://localhost:25280
```

Then the web client is at http://localhost:25280/conversejs/, the web admin at http://localhost:25281/admin/, and apps connect to port 25222.

**Requirements:** Docker with Compose, `bash`, and internet access to pull the image and load Converse.js.

## How the pieces map

| Prosody version | ejabberd version |
|---|---|
| `prosody.cfg.lua` (Lua) | `ejabberd.yml` (YAML) |
| `prosodyctl shell` | `ejabberdctl` |
| Community modules downloaded by `setup.sh`, pinned by hash | Not needed: ejabberd has invites, moderation, login throttling and Converse.js built in. The base image is pinned by digest in the `Dockerfile` |
| `mod_invites` + `mod_invites_page` + `mod_invites_register_web` | `mod_invites` (landing page and web signup built in) |
| `registration_invite_only` | `mod_register` with `allow_modules: [mod_invites]` |
| `mod_password_policy` | `mod_register`'s `password_strength` |
| `mod_muc_moderation` | Built into `mod_muc` |
| `muc_mam`, kept forever | `mod_mam` with `mam: true` in the default room options. ejabberd never expires archives on its own |
| `restrict_room_creation` | `access_create: muc_create`, allowed for `admin` only |
| `mod_limit_auth` (5 failed logins/min per IP) | `mod_fail2ban`: after 5 failures, the IP is banned for 1 minute |
| `limits` (10 kB/s per connection) | `shaper` `normal: 10000` |
| `mod_http_file_share` (100 MB/file, 5 GB total) | `mod_http_upload` (100 MB/file) + `mod_http_upload_quota` (5 GB **per user**; ejabberd has no global quota) |
| `mod_default_bookmarks` (community) | `mod_default_bookmarks.erl` (ours, in `modules/`) |
| `mod_strip_image_metadata.lua` (ours) | `mod_strip_image_metadata.erl` (ours, a direct port) |
| `mod_conversejs` generating the page | A hand-written page in `web/conversejs/`, served by `mod_http_fileserver` |
| `mod_llm_channel.lua` (ours) | `mod_llm_channel.erl` (ours) |
| `mod_share_libjs` | Not needed: ejabberd's invite pages ship their own CSS |
| `ENV_PROSODY_HTTP_BASE` | `HTTP_BASE`, written into the config by `start.sh` |
| `prosody/data/` folder | Docker volumes `ejabberd_database` and `ejabberd_upload` |
| SQLite (`prosody.sqlite`) | SQLite (`ejabberd.db`). Mnesia still holds a little internal state |
| `authentication = "internal_hashed"` | `auth_password_format: scram` with SHA-256. ejabberd's default stores passwords in plain text |

### Our Erlang modules

They are compiled into the image by the `Dockerfile`, so a change to them needs `docker compose up -d --build`.

- **`mod_strip_image_metadata`**: ejabberd's upload module has no "upload finished" hook either. So this module is the HTTP handler for `/upload`: it passes each request on to `mod_http_upload`, and after a successful PUT it cleans the file before answering. The uploader only learns the download URL from that answer, so nobody can fetch the file before it's clean. That's tidier than the Prosody version, which has to patch `os.rename` inside another module. The scrubbing itself is a line-by-line port. On test JPEG (including trailing "motion photo" data), PNG and WebP files it produces byte-identical output to the Lua module.
- **`mod_default_bookmarks`**: on account creation (the `register_user` hook), it writes the channel list from `DEFAULT_ROOMS` in `ejabberd.yml` to the user's bookmarks and copies them to PEP. The bookmarks carry no nickname, so each client joins with the user's own: in the web client, the profile nickname (Your Profile → Nickname), or the username if none is set.

### Why a hand-written web client page

ejabberd has a built-in `mod_conversejs`, but its `conversejs_options` only accept strings, numbers and booleans, not lists like `allowed_image_domains`. It also can't add our own scripts (theme, resizable sidebar, upload link fixing, password change messages, profile nickname in channels) unless all of Converse is hosted locally. So `web/conversejs/index.html` loads Converse 14.0.1 from its CDN, like the Prosody page does, and `init.js` holds the settings. As a bonus, `init.js` takes the WebSocket and media addresses from the page's own location, so the same file works on localhost, through a tunnel and on a VPS.

`password-change.js` fills two gaps in Converse's change-password form. If the server refuses the new password (for example "The password is too weak"), the form now says so instead of showing nothing. After a successful change it logs out and asks you to log in with the new password: otherwise the next refresh fails, because Converse still holds login keys for the old one.

`nickname.js` keeps your nickname the same in every channel: your profile nickname (Your Profile → Nickname), or your username without one. Saving a new profile nickname renames you in every channel you're in and updates the channels' bookmarks, so the next login joins with it straight away. Entering a channel under another nickname (say, after changing it in another app) renames you there too. A `/nick` in one channel lasts until you next enter it or change your profile nickname. Without the plugin, Converse would auto-join before loading your profile and keep each channel's first nickname for good. It also fixes the notice others get when someone changes nickname: Converse 14 shows them its raw "Your nickname has been changed to %1$s" template, and the plugin replaces that with "old is now known as new".

## LLM channel

Everything said in `#llm` goes to a local LLM, which answers as `assistant`. It works like [the Prosody version](../prosody/README.md#llm-channel), which also explains how to make `llama-server` reachable from the container: same settings, same "LLM assistant" section in the channel's **Configure** form, same `!reset`. In `ejabberd.yml` it's `mod_llm_channel`. To use another LLM server, set `LLM_API_URL` in `ejabberd/.env`. The system prompt goes in `ejabberd/prompts/llm.txt`, which git ignores; `docker compose restart` applies a change.

Behind the scenes it differs a little:
- **The assistant is a real member of the channel.** It has no account: the module serves the internal address `llm.localhost`, and the assistant joins as `<channel>@llm.localhost`. So it's in the member list.
- **It becomes a channel member** (the affiliation) where it's turned on, so it can also speak in moderated channels such as `#announcements`.
- **If an admin kicks it,** it stays away until the channel's settings are saved or the server restarts.
- **Settings changed in the form** are in the Mnesia table `llm_channel`, in the database volume.

## Admin tasks

```sh
alias ectl='docker compose exec -T ejabberd ejabberdctl'

ectl generate_invite localhost                                # new invite link (valid 7 days)
ectl registered_users localhost                               # accounts
ectl change_password bob localhost newpass                    # reset a password
ectl create_room_with_opts gaming groups.localhost localhost 'title:gaming,affiliations:owner=admin@localhost'
ectl muc_online_rooms groups.localhost                        # channels
ectl set_room_affiliation general groups.localhost bob localhost admin    # make a mod
ectl set_room_affiliation general groups.localhost bob localhost outcast  # ban
ectl destroy_room gaming groups.localhost                     # delete a channel
ectl delete_old_mam_messages chat 365                         # drop 1:1 history older than a year
```

**After editing `ejabberd.yml`, run `docker compose restart`.** `ejabberdctl reload_config` may still read the old file: Docker mounts the file itself, and most editors save a new file in its place, which the container doesn't see until it restarts.

For a new channel to show up in new users' sidebars automatically, also add it to `DEFAULT_ROOMS` in `ejabberd.yml` and restart.

## Sharing with someone remote

`./tunnel.sh` works like the Prosody one (see [its README](../prosody/README.md#sharing-with-someone-remote-cloudflare-tunnel)): it opens a Cloudflare quick tunnel, points the server's links at it, and prints the web client address and an invite. The differences:

- **Invites are valid for 7 days, not 1.** ejabberd can't set a lifetime per invite, only one for all of them (`token_expire_seconds`).
- **The invite page lists native apps too.** They can't connect through the tunnel. Hiding them needs a copy of ejabberd's templates with a shorter `apps.json` (`mod_invites`' `templates_dir`). After signing up, the success page links to the web client.

The privacy properties are the same: `trusted_proxies` is unset, so the server never sees tunnel visitors' real IPs, and they all share one fail2ban budget.

## What's different, or missing

- **Global upload quota:** there isn't one, only per user (5 GB each here). Past the hard limit, ejabberd deletes that user's oldest uploads.
- **1:1 chat history never expires** unless you run `delete_old_mam_messages` (from cron, for example). The Prosody version drops it after a year.
- **Invite and signup pages aren't Discord-themed.** They use ejabberd's default look. `mod_invites`' `templates_dir` can replace the templates.
- **Data lives in Docker volumes, not a folder.** The image runs as uid 9000, so a folder in the repo would need `chown` first. To back up, stop the server and archive both volumes, for example `docker run --rm -v ejabberd_database:/d -v "$PWD":/out alpine tar czf /out/database.tgz -C /d .` (and the same for `ejabberd_upload`).
- **The web admin is on its own port**, http://localhost:5281/admin/ (log in as `admin@localhost`). It isn't on 5280, because `tunnel.sh` shares that port with the internet. There's no HTTP API.
- **Certificates:** the image's self-signed certificate secures port 5222 locally, as Prosody's does.

## Moving to a VPS

Roughly the same as [the Prosody VPS guide](../prosody/VPS.md), with ejabberd names:

1. In `ejabberd.yml`, set `HOST` to your domain, and set `XMPP_DOMAIN` in `web/conversejs/init.js` to match.
2. Set `HTTP_BASE=https://example.com` in `.env`.
3. TLS: either add `acme:` with your contact address and let ejabberd fetch Let's Encrypt certificates itself (it needs port 80), or put it behind your existing reverse proxy and keep the HTTP listener on plain HTTP.
4. Federation: add an `ejabberd_s2s_in` listener on 5269 and remove `s2s_access: none`.
5. In `docker-compose.yml`, publish 5222 and your HTTPS port (plus 5269 for federation) publicly, and use `restart: unless-stopped`. **Keep the web admin (5281) on `127.0.0.1`**: it's plain HTTP, so your admin password would cross the internet unencrypted. Reach it through an SSH tunnel instead: `ssh -L 5281:localhost:5281 user@vps`, then open http://localhost:5281/admin/.
