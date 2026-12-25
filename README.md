# rex-agent-usage

A live dashboard of your AI coding subscription limits, inside [Rex](https://www.superlogical.com/rex/docs).

Open the command palette, run **Agent Usage**, and see how much of your Claude, Codex and Cursor limits you have used, when they reset, and whether you are burning through them faster than the window allows.

<p align="center">
  <img src="docs/preview.svg" alt="The Agent Usage dashboard, shown with sample data" width="640">
</p>

<p align="center"><sub>Preview rendered from the built-in demo mode. The numbers are sample data.</sub></p>

## Features

- **Every limit in one place.** Session and weekly limits for Claude, including per-model limits, and for Codex, plus Cursor's monthly usage.
- **Pace marker.** A tick on each bar shows how far through the window you are, with a plain reading beside it: `13 pts over pace` or `23 pts under pace`.
- **Colour that means something.** Each provider has its own colour. A bar turns amber at 75% and red at 90%.
- **Limit resets.** Lists the resets you can still use, what each one is, and when it expires.
- **Extra usage.** Shows what you have spent beyond your plan, including Cursor's on-demand spend.
- **Live.** Refreshes on its own, and keeps the last good numbers on screen when a provider can't be reached.
- **Fits any pane.** Redraws when the pane changes size, with a compact layout for narrow panes and Rex for iOS.
- **One file, nothing to install.** A single Lua module that uses only Rex's own API and tools that ship with macOS.

<p align="center">
  <img src="docs/preview-phone.svg" alt="The dashboard's narrow layout, shown with sample data" width="300">
</p>

## Requirements

| | |
| --- | --- |
| **Rex** | A version with custom actions and floating layers. Developed against Rex Server 1.0.1, Rex for Mac 1.0.2, and Rex for iOS 1.0.4. |
| **macOS** | The Rex server that loads the module must run on a Mac. Claude Code's sign-in is read from the macOS keychain. |
| **Claude** | [Claude Code](https://code.claude.com) installed and signed in with a subscription. |
| **Codex** | The [Codex CLI](https://github.com/openai/codex) installed and signed in with a ChatGPT plan. |
| **Cursor** | The [Cursor](https://cursor.com) app signed in on the same Mac. |

You need only one of the providers. Claude and Codex show a short message in place of their numbers when they aren't set up. Cursor has no section at all on a Mac where it was never installed.

## Install

1. Download the module into your Rex configuration directory:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/timothygithinji/rex-agent-usage/main/agent_usage.lua \
     -o ~/.config/rex/agent_usage.lua
   ```

2. Load it from `~/.config/rex/init.lua`, and bind a key if you want one:

   ```lua
   require("agent_usage")

   rex.bind("ctrl+cmd+u", "agent_usage")
   ```

3. Reload the configuration:

   ```sh
   rex config reload
   ```

To track updates with git instead, clone the repository anywhere and symlink the file:

```sh
git clone https://github.com/timothygithinji/rex-agent-usage.git
ln -s "$PWD/rex-agent-usage/agent_usage.lua" ~/.config/rex/agent_usage.lua
```

## Usage

Open the dashboard in any of these ways:

- **Command palette:** search for **Agent Usage**.
- **Keyboard:** the key you bound, such as <kbd>Ctrl</kbd>+<kbd>Cmd</kbd>+<kbd>U</kbd>.
- **Command line:** `rex do agent_usage`.

Inside the dashboard:

| Key | Action |
| --- | --- |
| <kbd>r</kbd> | Refresh now |
| Any other key | Close |

The action also takes arguments, for scripts and for trying it out:

| Command | Result |
| --- | --- |
| `rex do agent_usage demo=true` | Opens the dashboard with sample data. No account needed. |
| `rex do agent_usage print=true --json` | Prints the current numbers as JSON instead of opening the dashboard. |

## Reading the dashboard

```
Weekly · all models                                              62%
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┃━━━━━━━━━━━━━━━━━━━━━━━━━
resets in 2d 5h · Sun 21:38                         6 pts under pace
```

- The **percentage** is how much of the limit you have used.
- The **bar** fills to that percentage.
- The **tick** marks how much of the window has passed. If the bar ends before the tick, you are using the limit more slowly than an even pace, and you will not run out before it resets at this rate.
- **Pace** is the gap between the two, in percentage points.

## How it works

The module defines one Rex action. Running it opens a floating terminal pane that asks the action for a new frame on a timer and whenever the pane is resized.

| Provider | Source | Refresh |
| --- | --- | --- |
| **Claude** | Anthropic's usage endpoint, `api.anthropic.com/api/oauth/usage`, called with the sign-in that Claude Code stores in the macOS keychain. | At most once a minute, with a five-minute pause after a rate-limit refusal. |
| **Codex** | Codex's local app server (`codex app-server`), which uses Codex's own sign-in. Falls back to the last rate-limit report in `~/.codex/sessions`. | Every 15 seconds. |
| **Cursor** | cursor.com's usage summary, `cursor.com/api/usage-summary`, called with the sign-in that the Cursor app stores in its settings database. | At most once a minute. |

Cursor keeps its sign-in in `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`. Newer versions of Cursor encrypt it with a key held in the macOS keychain under **Cursor Safe Storage**. The first time the dashboard reads it, macOS asks whether to allow access. Choose **Always Allow**, or the dashboard will ask again after ten minutes.

Claude's last answer is cached in `~/.cache/rex/agent-usage-claude.json`, so several open dashboards share one request, and the numbers survive a configuration reload.

## Privacy and security

- Your Claude sign-in token is read from the keychain when a request is made, passed to `curl` on standard input so that it never appears in a process list, and sent only to `api.anthropic.com`. It is never written to disk or logged.
- Your Cursor sign-in token is read from Cursor's settings database, decrypted with Cursor's key from the keychain when needed, held in memory, and sent only to `cursor.com`, also on standard input. It is never written to disk or logged. While it is being decrypted, the derived AES key is passed to `openssl` as an argument, so for a few milliseconds another process running as you could see it in the process list.
- Codex's credentials are never read. The module asks Codex's own app server, which handles its sign-in.
- Nothing is sent anywhere else. There is no telemetry.
- The cache directory `~/.cache/rex` holds usage numbers and the last drawn frame. It holds no credentials.

## Limitations

- **Unofficial interfaces.** Neither provider documents these interfaces for third-party use. Either can change or stop working without notice. This project is not affiliated with or endorsed by Anthropic, OpenAI, or Superlogical.
- **Request identity.** Anthropic reports limit resets only to Claude Code, so the Claude request identifies itself as the Claude Code CLI. If you would rather not do that, remove the `x-app` and `user-agent` lines in `claude_usage`; you will lose the resets section and keep everything else.
- **Rate limits.** Anthropic rate-limits the usage endpoint. The one-minute floor is a conservative choice, and the actual limit isn't published.
- **Cursor is new.** Cursor support follows how other open-source trackers read Cursor's usage, and its decryption and layout are tested, but it hasn't yet been confirmed end to end against a live Cursor account. Please open an issue if its numbers look wrong.
- **Cursor plans.** Cursor support covers the usage summary that current individual plans report: overall, Auto and API percentages, included usage, and on-demand spend. Legacy request-based plans and team budgets aren't read yet, and an expired Cursor sign-in isn't renewed; open Cursor once to renew it.
- **macOS only for Claude and Cursor.** Reading their sign-ins on Linux isn't supported yet.
- **Other providers.** Gemini and Copilot aren't covered yet. Open an issue if you want one.

## Configuration

There is no configuration file. The values most worth changing are constants near the top of the relevant section in `agent_usage.lua`:

| Constant | Default | Meaning |
| --- | --- | --- |
| `EVERY` (in the pane script) | `15` | Seconds between refreshes of the dashboard. |
| `CLAUDE_EVERY` | `60` | Minimum seconds between requests to Anthropic. |
| `CLAUDE_BACKOFF` | `300` | Seconds to wait after Anthropic refuses a request. |
| `bounds_for` | 60% × 76% | Size and position of the floating pane. Rex for iOS gets nearly the full window. |

## Troubleshooting

| You see | Cause and fix |
| --- | --- |
| `No Claude Code sign-in found in the keychain` | Claude Code isn't signed in on the Mac running the Rex server. Run `claude` and sign in. |
| `Sign-in expired. Run Claude Code once to refresh it` | The stored token has expired. Start Claude Code once, and it renews the token. |
| `Anthropic is rate-limiting usage checks · showing 4m ago` | Anthropic refused a request. The dashboard shows the last good numbers and tries again within five minutes. |
| `Couldn't get usage from Codex. Check that it is signed in.` | The `codex` command wasn't found, or it isn't signed in. Run `codex login`. |
| `Allow access to "Cursor Safe Storage" in the keychain…` | macOS asked for permission to read Cursor's key and didn't get it. Wait up to ten minutes for the next prompt, or run `rex config reload` to be asked at once, then choose **Always Allow**. |
| `Cursor's sign-in has expired. Open Cursor once to renew it.` | The stored token is out of date. Open the Cursor app, and it renews the token. |
| The action isn't in the palette | Run `rex config check` to see errors, then `rex config reload`. |

## Development

Rex can run the action straight from the file, without reloading your configuration:

```sh
rex do ./agent_usage.lua --action agent_usage demo=true
```

The preview images are generated from the demo frame:

```sh
rex do agent_usage render=true demo=true cols=76 rows=0
python3 scripts/ansi2svg.py ~/.cache/rex/agent-usage.ansi docs/preview.svg 76
```

Bug reports and requests are welcome as [issues](https://github.com/timothygithinji/rex-agent-usage/issues), especially for new providers. Pull requests are closed to outside contributors for now.

## License

[MIT](LICENSE)
