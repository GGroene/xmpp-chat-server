# Moving to a VPS

This guide turns the local testing setup into a public server at your own domain. The examples use **`example.com`**, so replace it everywhere.

The end result:

| Name | Purpose |
|---|---|
| `example.com` | User accounts (`name@example.com`), web client, invite pages, uploads (HTTPS on 443) |
| `groups.example.com` | Channels (`general@groups.example.com`) |
| `upload.example.com` | File-share component (its HTTP is served via `example.com`) |

TLS certificates come from Let's Encrypt via certbot, and Prosody serves HTTPS itself. No separate reverse proxy is needed.

> If `example.com` already hosts a website, use a subdomain such as `chat.example.com` as the XMPP domain instead (users become `name@chat.example.com`, channels `groups.chat.example.com`). Alternatively, put Prosody's HTTP behind your existing web server; see [Behind an existing reverse proxy](#behind-an-existing-reverse-proxy).

---

## 1. Prepare the VPS

Any small Linux VPS works (1 vCPU / 1 GB RAM is plenty for a small community).

1. Install Docker Engine with the compose plugin.
2. Open these ports in the firewall (`ufw`, nftables, or your provider's panel):

   | Port | For |
   |---|---|
   | 80/tcp | Let's Encrypt HTTP challenge (certbot) |
   | 443/tcp | Web client, invite pages, uploads |
   | 5222/tcp | XMPP clients |
   | 5269/tcp | Federation with other XMPP servers. Optional, skip it if you leave s2s off |

## 2. DNS

At your DNS provider, create records pointing at the VPS:

```
example.com.            A     203.0.113.10
groups.example.com.     A     203.0.113.10
upload.example.com.     A     203.0.113.10
; plus AAAA records if the VPS has IPv6
```

SRV records are optional when the XMPP domain points directly at the server, but they help some clients:

```
_xmpp-client._tcp.example.com.  SRV 0 5 5222 example.com.
_xmpp-server._tcp.example.com.  SRV 0 5 5269 example.com.   ; only with federation
```

Wait until `dig +short example.com` returns the VPS IP before getting certificates.

## 3. Copy the project

Copy the project to the VPS, **without** `prosody/data/`. Accounts, rooms, and history are stored under the old domain name (`localhost`), so start fresh on the new domain:

```sh
rsync -av --exclude prosody/data ./ user@vps:~/xmpp/   # from the repo root
```

(Migrating the test data to a new domain means renaming JIDs inside Prosody's storage files. It's not worth it for test data.)

## 4. Certificates (Let's Encrypt)

On the VPS host, install certbot and get one certificate per name. Port 80 must be free:

```sh
sudo certbot certonly --standalone -d example.com
sudo certbot certonly --standalone -d groups.example.com
sudo certbot certonly --standalone -d upload.example.com
```

Certbot renews these automatically. Add a deploy hook so Prosody picks up renewed certs. Create `/etc/letsencrypt/renewal-hooks/deploy/prosody.sh` (make it executable, and fix the `cd` path):

```sh
#!/bin/sh
cd /home/user/xmpp/prosody && \
docker compose exec -T prosody prosodyctl --root cert import /etc/letsencrypt/live && \
docker compose exec -T prosody prosodyctl reload
```

## 5. Edit `docker-compose.yml`

Publish the ports publicly, map HTTPS 443 to Prosody's 5281, and mount the Let's Encrypt certificates read-only:

```yaml
services:
  prosody:
    image: prosodyim/prosody:13.0
    container_name: prosody
    restart: unless-stopped
    ports:
      - "5222:5222"   # XMPP clients
      - "5269:5269"   # Federation (remove if s2s stays off)
      - "443:5281"    # HTTPS: web client, invites, uploads
    volumes:
      - ./prosody.cfg.lua:/etc/prosody/prosody.cfg.lua:ro
      - ./discord-theme.css:/etc/prosody/discord-theme.css:ro
      - ./sidebar-resize.js:/etc/prosody/sidebar-resize.js:ro
      - ./upload-links.js:/etc/prosody/upload-links.js:ro
      - ./password-change.js:/etc/prosody/password-change.js:ro
      - ./nickname.js:/etc/prosody/nickname.js:ro
      - ./modules:/etc/prosody/modules:ro
      - ./prompts:/etc/prosody/prompts:ro
      - ./data:/var/lib/prosody
      - ./certs:/etc/prosody/certs
      - /etc/letsencrypt:/etc/letsencrypt:ro
```

Keep the `discord-theme.css`, `sidebar-resize.js`, `upload-links.js`, `password-change.js` and `nickname.js` mounts. The config reads these files, and Prosody refuses to start if one is missing. If you drop the theme, also remove the `conversejs_tags` block from the config. The `modules` mount provides `mod_share_libjs`, which styles the invite and registration pages.

The `#llm` channel needs an LLM server that the VPS can reach (see [Connecting the LLM server](../docs/llm-channel.md#connecting-the-llm-server)). Without one, remove `"llm_channel"` from the `groups.` component's modules, `llm` from `default_bookmarks`, and the `create_channel llm` line from `setup.sh`. With one, also keep the `LLM_API_URL` and `extra_hosts` lines of the local compose file.

Then `mkdir -p certs`.

The local compose file uses `restart: "no"`, so the server only runs when you start it. For a VPS, use `restart: unless-stopped` as above, so it comes back after a reboot or crash.

## 6. Edit `prosody.cfg.lua`

Change these settings:

```lua
-- Top of file
local domain = "example.com"
local http_base = ENV_PROSODY_HTTP_BASE or "https://example.com/"
```

```lua
-- Federation: delete this line (or keep it to stay a closed island)
modules_disabled = { "s2s"; "dialback" }
```

```lua
-- Delete these two. Real HTTPS makes them unnecessary, and leaving them on is less safe.
consider_bosh_secure = true
consider_websocket_secure = true
```

```lua
-- HTTP: plain HTTP stays internal-only; HTTPS on 5281 (published as 443)
http_ports = {}
https_ports = { 5281 }
https_interfaces = { "*" }
http_host = domain
http_external_url = http_base
```

```lua
-- Channels: with federation on, outside users could join public rooms.
-- For a private community, make rooms members-only and invite people in:
muc_room_default_members_only = true
muc_room_default_public = false
```

If you set rooms to members-only, newly invited users must be made members of each channel. They can then join the default bookmarks. Grant membership with:

```sh
pshell "muc:room('general@groups.example.com'):set_affiliation(true, 'newuser@example.com', 'member')"
```

You can also keep `members_only = false` and leave s2s **disabled**. Then only accounts on your server can reach the channels, which is closest to Discord and needs no per-user step.

Rate limiting is already on in the base config: a bandwidth cap per connection (`limits`) and at most 5 failed logins per minute per IP (`limit_auth`). On the VPS, clients connect directly, so each IP gets its own budget. Locally, everyone shares Docker's proxy IP.

Clients can now connect directly on port 5222, so let invite pages offer native apps too. Delete this line:

```lua
site_apps_show = { "converse-js" }
```

Optional, recommended for a public server:

```lua
-- Push notifications for mobile clients (Conversations, Monal)
modules_enabled:append{ "cloud_notify" }
```

You don't need `tunnel.sh` on a VPS. The server is reachable directly at your domain.

## 7. First start on the VPS

```sh
cd ~/xmpp/prosody
mkdir -p data certs

# Import the certificates before the first start. This runs a one-off
# container, so the server doesn't need to be running yet.
docker compose run --rm -T prosody --root cert import /etc/letsencrypt/live
ls certs   # should list example.com.crt/.key, groups..., upload...

# Installs the pinned community modules, starts Prosody, and creates the
# admin account, the channels and a first invite.
DOMAIN=example.com ./setup.sh
```

`setup.sh` takes the domain from `DOMAIN`. It must match `domain` in the config and the `admins` entry (`admin@example.com`).

Run `setup.sh` before starting the server yourself. If Prosody is already running, `setup.sh` restarts it after installing modules, because a running server only loads newly installed modules on restart.

## 8. Verify

```sh
docker compose exec -T prosody prosodyctl check          # config, DNS, certs, ports
docker compose exec -T prosody prosodyctl check certs
docker compose logs prosody | grep -iE "error|warn"
```

From outside:
- Open `https://example.com/conversejs` and log in. There should be no certificate warning.
- Open an invite link on your phone, install Conversations (Android) or Monal (iOS) from the invite page, and register.
- Upload an image in `#general` from the phone and check that it shows on desktop.
- `https://compliance.conversations.im` gives a public feature and compliance report for your server.

## 9. Backups

All state is in `data/`: the SQLite database `prosody.sqlite` plus uploaded files under `upload%2eexample.com/`. Don't tar the database file while Prosody is writing to it. Take a consistent snapshot with SQLite's `.backup` first (needs `sqlite3` on the host). A simple nightly backup:

```sh
# crontab -e
0 4 * * *  cd /home/user/xmpp/prosody && sqlite3 data/prosody.sqlite ".backup data/backup.sqlite" && tar czf /backups/xmpp-$(date +\%F).tar.gz --exclude=prosody.sqlite data
```

---

## Behind an existing reverse proxy

If nginx or Caddy already owns port 443 on the VPS, keep Prosody's HTTP internal and proxy to it:

- `docker-compose.yml`: publish `127.0.0.1:5280:5280` instead of `443:5281`.
- Config: `http_ports = { 5280 }`, `https_ports = {}`, `http_external_url = "https://example.com/"`, and `trusted_proxies = { "127.0.0.1", "172.16.0.0/12" }` (the Docker network) so Prosody sees real client IPs. Without it, every web client login appears to come from the proxy, and one person's failed logins would lock out everyone using the web client (`limit_auth`).
- Proxy `/conversejs`, `/http-bind`, `/xmpp-websocket` (with WebSocket upgrade headers), `/share`, `/invites_page`, `/register`, `/register_apps`, and `/.well-known/host-meta` to `http://127.0.0.1:5280`. Caddy example:

  ```
  example.com {
      reverse_proxy /conversejs* /http-bind* /xmpp-websocket* /share/* /invites_page* /register* /.well-known/host-meta* 127.0.0.1:5280
  }
  ```

Prosody still needs its own certificates for XMPP on port 5222. Keep the certbot or `cert import` step, or point the import at your proxy's certificate directory.

## Adding voice/video later

1:1 calls (Conversations, Monal, Dino, Gajim) need a TURN server:

1. Add a `coturn` service (or install coturn on the host), with `use-auth-secret` and `static-auth-secret=<secret>`.
2. Open UDP/TCP 3478 and the coturn relay port range in the firewall.
3. In the Prosody config:

   ```lua
   modules_enabled:append{ "turn_external" }
   turn_external_secret = "<same secret>"
   turn_external_host = "example.com"
   ```

Discord-style group voice rooms are a separate service. The usual choice is a self-hosted Jitsi Meet instance, linked in a channel topic.
