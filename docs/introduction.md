# Introduction

This project is a small, self-hosted alternative to Discord. You run it on your own computer with Docker, invite the people you want, and chat in channels from a browser or an app. Your accounts, messages and files stay on your machine.

It's built on XMPP, an open standard for chat. So you aren't tied to one app: any XMPP client can connect.

**On this page:** [What you get](#what-you-get) · [How it fits together](#how-it-fits-together) · [Prosody or ejabberd?](#prosody-or-ejabberd) · [Getting started](#getting-started) · [Using the chat](#using-the-chat) · [Running the server](#running-the-server) · [Privacy and security](#privacy-and-security) · [Limitations](#limitations) · [Words you'll come across](#words-youll-come-across) · [Where to read more](#where-to-read-more)

## What you get

- **Channels** with history that is kept forever and loads as you scroll up
- **Roles:** owners, admins, members and bans, per channel
- **File and image sharing,** up to 100 MB per file, with location and camera data removed from photos
- **Invite-only signup:** nobody can register without a link from you
- **A web client** with a Discord-style dark theme, and support for apps such as Gajim and Dino
- **An `#llm` channel,** where a language model on your own machine answers
- **Temporary sharing** with someone elsewhere, without opening ports or showing your IP address

Everyone who signs up gets these channels automatically:

| Channel | For |
|---|---|
| `#general` | General chat |
| `#nikke` | NIKKE |
| `#announcements` | Server news. Only moderators can post |
| `#llm` | Chatting with the local LLM |

## How it fits together

```text
 Browser ───────── web client, port 5280 ──┐
                                           ├── Prosody or ejabberd ─── LLM server
 Gajim, Dino ───── XMPP, port 5222 ────────┘   (in Docker)             (optional, on
                                                    │                   your machine)
                                                    │
                                               accounts, history, files
```

One container does all the work: chat, web client, uploads and invite pages. The LLM server is separate and optional. Without it, everything except the assistant in `#llm` works.

By default the server only listens on your own computer (`127.0.0.1`), and accounts look like `name@localhost`.

## Prosody or ejabberd?

The same chat server is built twice, on two different XMPP servers. You need only one. For the people chatting they're nearly the same, so if you have no preference, take **Prosody**: it's the original, and its guide for moving to a public server is the most detailed.

| | [Prosody](../prosody/README.md) | [ejabberd](../ejabberd/README.md) |
|---|---|---|
| Our own modules are in | Lua | Erlang |
| Data is stored in | the folder `prosody/data/` | Docker volumes |
| Admin tools | command line | command line and a web admin page |
| Upload space | 5 GB in total | 5 GB per user |
| Private chat history | kept for a year | kept until you delete it |
| Invite and signup pages | Discord-style | ejabberd's own look |

They don't share anything: accounts and messages on one don't exist on the other.

## Getting started

You need Docker with Compose, `bash`, `curl` and an internet connection. On Windows, use WSL2: see [the Windows instructions](../prosody/README.md#windows).

1. **Run the setup script** of the server you chose:

   ```sh
   cd prosody      # or: cd ejabberd
   ./setup.sh
   ```

   It starts the server, and creates the admin account and the channels. You can safely run it again later.

2. **Save the admin password.** The script prints it only once.

3. **Log in** at http://localhost:5280/conversejs/ as `admin@localhost`.

4. **Try a second account.** The script also prints an invite link. Open it in a private browser window and pick a username.

5. **Set up the assistant,** if you want one: [connect an LLM server](llm-channel.md#connecting-the-llm-server) and [write a system prompt](llm-channel.md#system-prompt).

Both servers use the same ports, so run one at a time, or [give one other ports](../README.md#switching-between-the-two). If you have already set other ports in the folder's `.env`, use those in the addresses on this page.

## Using the chat

**In the browser:** go to http://localhost:5280/conversejs/.

**In an app:** use [Gajim](https://gajim.org) or [Dino](https://dino.im) on the same computer. Fill in your account (`name@localhost`), server `localhost` and port `5222`, and accept the self-signed certificate.

Good to know:
- **Nickname:** in the web client, set it under Your Profile → Nickname. It applies to every channel.
- **Photos and files:** upload them from the message box. They're kept until they're deleted or the upload space runs out.
- **Deleting messages:** moderators can delete other people's messages.
- **`#llm`:** just type, and the assistant answers. `!reset` makes it forget the conversation. See [LLM channel](llm-channel.md).

## Running the server

Run these in the folder of your server:

| To | Run |
|---|---|
| Start it | `docker compose up -d` (ejabberd after an update: add `--build`) |
| Stop it | `docker compose stop` |
| Restart it, for example after changing the config | `docker compose restart` |
| Follow the log | `docker compose logs -f` |
| Share it with someone elsewhere | `./tunnel.sh` |

The server never starts by itself, not even after a reboot.

**Inviting people, resetting passwords, adding channels and moderators:** each server has its own commands for this. See the admin tasks for [Prosody](../prosody/README.md#admin-tasks) or [ejabberd](../ejabberd/README.md#admin-tasks).

**Sharing with someone elsewhere:** `tunnel.sh` makes a temporary web address through Cloudflare and prints an invite. It needs `cloudflared`, but no Cloudflare account. The address stops working when you press Ctrl+C, and it's different every time. Read [the details](../prosody/README.md#sharing-with-someone-remote-cloudflare-tunnel) before you share it.

**Backups:** git doesn't contain your data or settings. Back these up yourself:

| | Prosody | ejabberd |
|---|---|---|
| Accounts, messages and files | `prosody/data/` ([how](../prosody/README.md#storage)) | two Docker volumes ([how](../ejabberd/README.md#whats-different-or-missing)) |
| Your system prompt | `prosody/prompts/llm.txt` | `ejabberd/prompts/llm.txt` |
| Your ports and addresses, if you set any | `prosody/.env` | `ejabberd/.env` |

## Privacy and security

- **Your computer only.** Other devices can't connect unless you run `tunnel.sh`.
- **Invite-only.** An invite link works once and expires.
- **Photos are cleaned.** Location, camera details and similar data are removed from JPEG, PNG and WebP files. Other formats, such as HEIC, GIF and video, are stored as they are.
- **You can read what's on the server.** Channel messages aren't end-to-end encrypted by default, and whoever runs the server can read them in its database.
- **The LLM stays local** as long as `LLM_API_URL` points to your own machine. If you point it to an online service, everything said in `#llm` goes there.
- **Sharing goes through Cloudflare.** While `tunnel.sh` runs, Cloudflare could in principle read the traffic. The other person doesn't see your IP address.

More about this is in [Prosody's privacy section](../prosody/README.md#privacy).

## Limitations

These are the limits of the local setup:

- No voice or video calls.
- Phones and other computers can't connect directly. Through `tunnel.sh` they can, but only with the web client.
- Accounts can't talk to people on other XMPP servers.
- The web client needs internet access, because it loads Converse.js from the web.

To run it as a real public server with your own domain, follow the [VPS guide](../prosody/VPS.md) for Prosody or [the ejabberd version](../ejabberd/README.md#moving-to-a-vps).

## Words you'll come across

| Word | Meaning |
|---|---|
| XMPP | The open chat standard that both servers speak |
| JID | An XMPP address, such as `bob@localhost`, or `general@groups.localhost` for a channel |
| MUC, room | A channel ("multi-user chat") |
| Affiliation | Someone's lasting role in a channel: owner, admin, member, or outcast (banned) |
| MAM | The history kept on the server ("message archive management") |
| Converse.js | The web client |
| Tunnel | The temporary public address that `tunnel.sh` makes |
| System prompt | The instructions that tell the assistant how to behave |

## Where to read more

| Page | About |
|---|---|
| [LLM channel](llm-channel.md) | The assistant: commands, system prompt, settings and problems |
| [Prosody README](../prosody/README.md) | Everything about the Prosody version |
| [ejabberd README](../ejabberd/README.md) | Everything about the ejabberd version |
| [VPS guide](../prosody/VPS.md) | Moving to a public server |
| [Troubleshooting](../README.md#troubleshooting) | The browser can't reach the server, or a container name is already in use |
