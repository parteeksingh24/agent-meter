# Agent Meter

See how much quota you have left and when it resets, right in your Mac's menu bar. Agent Meter works with Claude Code, Codex, Grok, and Antigravity.

[Install from source](#install-and-update) · [Supported providers](#supported-providers) · [Privacy](#what-it-reads-stores-and-sends)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/overview-light.png">
  <img alt="Sample readings with 62% of the Claude Code five-hour limit left and weekly limits for Codex, Grok, and Antigravity" src="docs/images/overview-light.png" width="420">
</picture>

## Install and update

Requires macOS 14 or later, Swift 6.1 or later, and write access to `/Applications`. Install Xcode Command Line Tools with `xcode-select --install` if needed.

```sh
git clone https://github.com/parteeksingh24/agent-meter.git
cd agent-meter
./scripts/install.sh
```

The installer runs tests, builds the app, and opens `/Applications/Agent Meter.app`. If startup fails, it restores the previous version. Agent Meter uses your existing CLI logins or starts each CLI's [sign-in flow](docs/provider-data.md#sign-in) from the app.

<details>
<summary>Update, roll back, automatic updates, and uninstall</summary>

Update from source:

```sh
git pull --ff-only && ./scripts/install.sh
```

Restore the previous app without changing your data:

```sh
./scripts/install.sh --rollback
```

**Automatic updates** build and install commits from `origin/main` with your user privileges. Enable [automatic updates](docs/development.md#automatic-updates) only if you trust that branch.

**Uninstall**

1. If you enabled automatic updates, run `./scripts/install.sh --uninstall-auto`.
2. Turn off **Open at login** in **Customize**, then quit Agent Meter.
3. Move `/Applications/Agent Meter.app` to the Trash.
4. To remove history, account settings, backups, cached files, logs, and exports, delete any of these paths that remain:
   - `~/Library/Application Support/io.github.parteeksingh24.AgentMeter`
   - `~/Library/Application Support/AgentMeterInstaller.noindex`
   - `~/Library/Application Support/Agent Tray` (if you used Agent Tray, the earlier name of this app, and want to stop reimport)
   - `~/Library/Caches/io.github.parteeksingh24.AgentMeter`
   - `~/Library/Logs/Agent Meter Updater.log*` (if you enabled automatic updates)
   - `~/.agent-usage/usage.json`
5. To clear app preferences, run `defaults delete io.github.parteeksingh24.AgentMeter`. If you reinstall, Agent Meter can import old Agent Tray preferences again.

</details>

## Supported providers

| Provider | What you can check |
| --- | --- |
| **Claude Code** | Five-hour, weekly, and model limits, plus extra usage |
| **Codex** | Account limits, credits, and available resets |
| **Grok** | Weekly or plan limits and prepaid balance |
| **Antigravity** | Limits for Gemini and the shared Claude and GPT pool |

- **Refresh and pace.** Checks Claude Code, Codex, and Grok every five minutes, and [Antigravity on demand](docs/provider-data.md#antigravity-source). A failed check keeps the last good reading and its timestamp. The countdown shows time until reset. Once enough window time passes, the chart [estimates](docs/provider-data.md#estimate) whether quota will last until reset.
- **Accounts and menu bar.** Add extra Claude Code, Codex, or Grok accounts in **Customize** ([Additional accounts](docs/provider-data.md#additional-accounts)), and pin any window with **Featured limit**.
- **Local history and cost.** Review 7, 14, 21, or 30 days of token use and estimated cost on this Mac for those three providers. Claude Code and Codex estimates use [API rates](docs/provider-data.md#estimated-cost), and Grok supplies its own estimate.

## What it reads, stores, and sends

- **Reads.** Your installed CLIs and local session files. Never sends prompts or reads macOS keychain items. For Codex, reads `$CODEX_HOME/auth.json` in memory only to [verify account identity](SECURITY.md#scope-and-trust-boundaries) (never sends, logs, or stores tokens or emails).
- **Stores.** Usage history in `usage.sqlite`, account names and paths in `accounts.json`, and pruned public model prices in `model-pricing-cache.json` under `~/Library/Application Support/io.github.parteeksingh24.AgentMeter/`. Never saves chats, credentials, provider emails, or raw account IDs. See [file permissions](SECURITY.md#scope-and-trust-boundaries).
- **Network.** Each vendor CLI makes its own account requests. Agent Meter checks public status feeds for OpenAI, Claude, and xAI without credentials (turn off via **Service status** in **Customize**), and periodically refreshes public list rates from `models.dev` without credentials using conditional ETag requests.

<details>
<summary>Read limits from a script (<code>~/.agent-usage/usage.json</code>)</summary>

Agent Meter writes default-account limits for Claude Code, Codex, and Grok to `~/.agent-usage/usage.json`. Check `status` and `read_at` before trusting a reading. See the [export schema](docs/provider-data.md#usagejson-export) for fields and error behavior.

</details>

## Docs

[Development](docs/development.md) · [Architecture](docs/architecture.md) · [Provider data](docs/provider-data.md) · [Design](docs/design/README.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

## Credits and license

Built on early work by [Jeff Haynie](https://x.com/jhaynie). The [design](docs/design/README.md#design-origin) began in [Graphical](https://graphicalui.com).

Released under the [MIT license](LICENSE). Product names and provider marks belong to their respective owners, are used solely to identify supported tools, and do not imply affiliation or endorsement. See [third-party notices](Resources/Licenses/THIRD-PARTY-NOTICES.txt).
