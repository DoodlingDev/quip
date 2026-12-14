# quip

Slack in your terminal, as you.

quip is a terminal Slack client that acts as **you** — there is no bot in any
channel. It authenticates with a Slack user OAuth token, so messages you send
are sent by you, and you see exactly what you see in the Slack apps.

## Features

- Full-screen TUI: channel sidebar, message list, threads, compose
- Real-time updates via Slack Socket Mode (with background polling as fallback)
- Read and send messages, open threads, reply in threads
- Message formatting: code blocks, links (openable from the UI), `@mentions`,
  and reactions
- Compose typeahead: `@` for people, `#` for channels, `:` for emoji
  (Enter or Tab completes)
- Sidebar of pinned channels, organized into named groups
- Per-user stable color coding and per-emoji colors
- Filter, pin/unpin, and regroup channels from the keyboard

## Requirements

- macOS or Linux with a modern terminal (256-color recommended)
- Ruby 3.4+ or 4.0+ (see `.tool-versions`; note Ruby 4.0.0/4.0.1/4.0.6,
  3.4.10 and 3.3.5 have known issues — 3.4.13 and 4.0.10 are confirmed good)
- A Slack workspace where you can create (or ask an admin to create) a Slack
  app

## Install

```sh
git clone https://github.com/doodlingdev/quip.git
cd quip
bundle install
```

## Slack app setup

quip needs two tokens from a Slack app:

1. Go to <https://api.slack.com/apps> and **Create New App** (from scratch).
2. Under **Socket Mode**, enable it and generate an **App-Level Token** with
   the `connections:write` scope. This is your `SLACK_APP_TOKEN` (starts with
   `xapp-`).
3. Under **OAuth & Permissions**, add the bot token scopes you need (at
   minimum `channels:history`, `channels:read`, `groups:history`,
   `groups:read`, `im:history`, `im:read`, `mpim:history`, `mpim:read`,
   `users:read`, `chat:write`). `emoji:read` is required for the `:`
   typeahead: quip loads the emoji list at startup — your workspace's
   custom emoji plus Slack's built-in Unicode set — so without it the
   emoji menu says "emoji unavailable". Then install the app to your
   workspace (**Install App → Install to Workspace**) and copy the
   **User OAuth Token** shown — this is your `SLACK_USER_TOKEN` (starts
   with `xoxp-`).
4. Invite the app (as a bot) to any private channels you want quip to read.

> Note: quip uses the *user* token for all reads and posts. The bot is only
> a transport for Socket Mode events; it never posts to channels.

## Configure

Copy the example env file and fill in your tokens:

```sh
cp .env.example .env
```

```sh
SLACK_APP_TOKEN=xapp-...
SLACK_USER_TOKEN=xoxp-...
```

`.env` is gitignored — never commit it. Your tokens are yours; quip only
reads them from the environment.

## Usage

```sh
bin/quip              # or: bundle exec ruby bin/quip — opens the TUI
bin/quip tui          # same thing
bin/quip spike        # show who you are and list conversations
bin/quip history <channel-id>      # dump recent messages of a channel
bin/quip send <channel-id-or-name> <message>   # post a message as you
bin/quip version      # show version
```

Run `bin/quip spike` first to find channel IDs, then pin the channels you
care about in the TUI.

### TUI keys

| Key | Action |
| --- | ------ |
| `j` / `k`, arrows | move selection |
| `i` or `Enter` | compose a message (or thread reply) |
| `/` | filter the message list (Enter on empty filter = unfiltered) |
| `t` | open thread for selected message |
| `o` | open links in selected message (picker if multiple) |
| `r` | reload current channel |
| `a` | pin a channel |
| `x` | unpin selected channel |
| `g` | regroup selected channel into a named group |
| `A` | toggle sidebar mode (all channels vs. pinned) |
| `Esc` / `q` | back / quit |
| `Ctrl-C` | quit |

### Configuration & state files

- Sidebar config: `~/.config/quip/config.yml` — pinned channels and groups.
  Edited in-app with the pin/unpin/regroup keys, or by hand. Entries may be
  channel IDs or names (`general`, `#random`, `@someone`).
- Read state: `~/.local/state/quip/state.yml` — last-seen message per
  channel (managed by quip).
- Override locations with `QUIP_CONFIG` and `QUIP_STATE` env vars.

Example config:

```yaml
channels:
  - C0123456789
groups:
  - name: teams
    channels:
      - "#engineering"
      - "#design"
```

## Development

```sh
bundle exec rspec
```

## License

MIT — see [LICENSE](LICENSE).