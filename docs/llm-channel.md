# LLM channel

Everything said in `#llm` goes to a local LLM, which answers as `assistant`. This works the same on [Prosody](../prosody/README.md) and [ejabberd](../ejabberd/README.md). Each has its own `mod_llm_channel`, which talks to any OpenAI-compatible server, such as `llama-server`.

## Using it

Join `#llm` and type. By default the assistant answers every message, and there's no need to mention it.

- Everyone in the channel shares one conversation, and the model sees their nicknames.
- It sees the 20 most recent messages (the `history` setting).
- It answers one message at a time. Messages sent meanwhile are answered together afterwards.
- If you edit or delete a message, it changes for the model too. The same goes for messages a moderator deletes. Neither triggers a new answer.
- It can't read end-to-end encrypted (OMEMO) messages, and ignores them.
- Each user gets 10 messages per minute. While `tunnel.sh` runs, the people you invited can use your GPU too.
- Questions and answers stay in the channel history forever, like in any other channel.

## Commands

| Command | What it does |
|---|---|
| `!reset` | Makes the assistant forget the conversation so far, and stops the answer it's working on. It confirms with "Starting over: I've forgotten the conversation so far." |

- Send it as a message of its own, in lowercase. In a longer message it's ordinary text.
- Anyone who can post in the channel can use it, and it resets the conversation for everyone.
- It only clears what the model remembers. The channel's history stays, and so do its settings.
- Restarting the server makes the assistant forget the conversation too.

This is the only command. Everything else is a setting: see [Settings per channel](#settings-per-channel).

## System prompt

The system prompt tells the assistant how to behave. Yours goes in a text file that git ignores, so it never ends up in the repo:

| Server | File |
|---|---|
| Prosody | `prosody/prompts/llm.txt` |
| ejabberd | `ejabberd/prompts/llm.txt` |

To add or change it:

1. Write the prompt in the file, as plain text. Quotes, blank lines and symbols need no escaping. For example:

   ```text
   You are a grumpy pirate who happens to know a lot about computers.

   - Keep your answers under five sentences.
   - Never admit that you enjoy helping.
   ```

2. If you use both servers, do the same for the other one. They don't share the file:

   ```sh
   cp prosody/prompts/llm.txt ejabberd/prompts/llm.txt
   ```

3. Restart the server, from its own folder:

   ```sh
   docker compose restart
   ```

4. Send `!reset` in the channel if people chatted since the restart, so that old answers don't influence the new style.

To check that git ignores the files, run this in the repo's root folder. It should print both paths:

```sh
git check-ignore prosody/prompts/llm.txt ejabberd/prompts/llm.txt
```

Good to know:
- **Without the file,** the assistant gets a short, neutral prompt.
- **A prompt set in the channel's form wins** over the file. If a change to the file does nothing, empty the "System prompt" field in the form (see below).
- **Git doesn't back these files up.** A fresh clone doesn't have them, so keep a copy somewhere.
- **The file must be readable for the container's user.** Normal permissions (`chmod 644`) are fine. If it isn't readable, the server uses the neutral prompt.
- **The file is only for `#llm`.** For another channel, set the prompt in that channel's form. It's then stored with the server's data, which isn't in git either.

## Settings per channel

A channel's owners can change the settings in the web client: channel menu → **Configure**, under "LLM assistant". Changes apply from the next message, and emptying a field goes back to the default. The same form turns the assistant on in any other channel.

| Setting | Name in the config | Default in `#llm` |
|---|---|---|
| Let the assistant answer in this channel | `enabled` | on (off in other channels) |
| Only answer when its nickname is mentioned | `mention_only` | off |
| Nickname | `nick` | `assistant` |
| System prompt (the form drops blank lines) | `system_prompt` | from `prompts/llm.txt` |
| Model name | `model` | the server-wide model |
| Temperature, 0 to 2 | `temperature` | 0.7 |
| Top P, 0 to 1 | `top_p` | 0.95 |
| Maximum reply length in tokens, including thinking | `max_tokens` | 1000 |
| Number of recent messages it sees, 1 to 200 | `history` | 20 |
| Think before answering (slower, needs a higher maximum length) | `thinking` | off |

The defaults are in each server's config file, which needs a restart after a change:

| | Prosody (`prosody.cfg.lua`) | ejabberd (`ejabberd.yml`, under `mod_llm_channel`) |
|---|---|---|
| Settings per channel | `llm_channels` | `channels` |
| Model | `llm_model` | `model` |
| Messages per user per minute | `llm_rate_limit` | `rate_limit` |

## Connecting the LLM server

The container reaches this machine at `host.docker.internal`, which is Docker's bridge address (`172.17.0.1`), so an LLM server that listens only on `127.0.0.1` is out of reach. Make `llama-server` listen on both:

```sh
llama-server --host 127.0.0.1,172.17.0.1 --port 9931 ...
```

Other machines still can't connect to it the normal way, but all your Docker containers can. Don't use `0.0.0.0`, which opens it to your whole network.

For another address or port, set `LLM_API_URL` in the `.env` file in the server's folder, then run `docker compose up -d` there. The default is `http://host.docker.internal:9931/v1`. The model name in the config must be one that `<LLM_API_URL>/models` lists.

## When it doesn't answer

| What you see | What to check |
|---|---|
| "Sorry, I can't reach the language model right now." | Is the LLM server running, and listening on `172.17.0.1` too? |
| "Sorry, the language model returned an error." | Often a wrong model name. The server's log has the details: `docker compose logs` |
| "Sorry, the language model took too long to answer." | There was no answer within 10 minutes |
| "Sorry, I ran out of space before I got to an answer." | Raise the maximum reply length, or turn off thinking |
| "You're sending messages faster than I can answer." | You reached the limit per minute. Only you see this message |
| Nothing at all | Is the assistant turned on in this channel, and does it only answer when mentioned? |
