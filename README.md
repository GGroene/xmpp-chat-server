# Discord-style XMPP server

A self-hosted chat community in Docker: persistent text channels, roles, file and image sharing, invite-link signups, and a Discord-themed web client. The same server is built twice, on two XMPP servers:

| Folder | Server | |
|---|---|---|
| [`prosody/`](prosody/README.md) | [Prosody 13](https://prosody.im) | The original. Community modules plus a few of our own in Lua |
| [`ejabberd/`](ejabberd/README.md) | [ejabberd 26.04](https://www.ejabberd.im) | A rebuild. Most features are built in, plus a few modules of our own in Erlang. Its README maps each Prosody piece to its ejabberd counterpart |

Each folder is self-contained: `cd` into it and run `./setup.sh`. Both use ports 5222 and 5280 by default, so run one at a time, or move either one to other ports (see its README).

Both are **local testing profiles**: everything listens on `127.0.0.1` only, and users are `name@localhost`.

**New here?** Start with the [introduction](docs/introduction.md): what you get, how to choose between the two, and how to set it up and use it.

Both have an `#llm` channel, where a local LLM answers. See [LLM channel](docs/llm-channel.md) for its commands and settings, and how to give it your own system prompt.

## Switching between the two

Stop one before starting the other, each from its own folder:

```sh
(cd prosody && docker compose stop)
(cd ejabberd && docker compose up -d --build)
```

`--build` matters after pulling changes: ejabberd's modules are compiled into its image, and it won't start if the config names a module the image doesn't have.

Their data is separate. Accounts, channels and history on one don't exist on the other, even though both use `localhost`.

To run both at once, move one of them to other ports in its folder's `.env` (`XMPP_PORT`, `HTTP_PORT` and the matching base URL; see the comment at the top of its `docker-compose.yml`). The examples use 15222/15280 for Prosody and 25222/25280 for ejabberd, so even both moved at once don't clash. A different port is also a different site to the browser, so the web clients don't share a cache.

## Troubleshooting

### The container runs, but the browser can't reach it

`docker ps` shows the container as `Up`, and its logs look normal, but http://localhost:5280 doesn't load. Check whether Docker actually published its ports:

```sh
docker port ejabberd   # or: docker port prosody
```

**No output** means the container has no published ports. This happens when it was started while the other server still held 5222/5280: the start can leave the container running without its port forwarding, and restarting it doesn't bring the forwarding back. Recreate it, from its folder:

```sh
docker compose up -d --force-recreate
```

Your data is kept: it lives in `prosody/data/` or ejabberd's Docker volumes, not in the container. To see what else is holding the ports first, run `ss -ltnp | grep -E ':(5222|5280|5281)\b'`.

### "Container name already in use" when starting Prosody

A Prosody container created before the files moved into `prosody/` belongs to the old Compose project, so `docker compose` in `prosody/` can't take it over. Remove it once (the data in `prosody/data/` stays), then start it again:

```sh
docker rm -f prosody
cd prosody && docker compose up -d
```
