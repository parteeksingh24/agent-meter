# Agent Meter

Agent Meter is a native macOS 14+ menu-bar app built with SwiftUI, Swift Charts, SwiftPM, and GRDB. It tracks quota for Claude Code, Codex, Grok, and Antigravity, plus estimated cost and local activity for the first three. See [PRODUCT.md](PRODUCT.md) for product principles.

## Verification by change type

Run these from the repository root.

| Change | Check |
| --- | --- |
| Swift code or tests | `./scripts/test.sh --filter <Suite>`, then `./scripts/verify.sh` |
| UI or layout | Matching screenshot suite (`AGENT_TRAY_SCREENSHOTS=<dir> ./scripts/test.sh --filter <Suite>`) or [live panel probe](docs/development.md#inspect-the-live-panel), then `./scripts/verify.sh` |
| Docs or agent instructions | `./scripts/check-docs.sh` |
| Shell scripts | Run `zsh -n <script>` for each changed script (use `bash -n scripts/check-docs.sh` for the docs checker), then `./scripts/verify.sh`. |

The [release check](docs/development.md#verify-the-release) passes arguments to both `swift test` and `swift build`. Omit `--filter` when running `./scripts/verify.sh`.

## Read before changing

| Change | Read first |
| --- | --- |
| New provider | [Adding a provider](docs/architecture.md#adding-a-provider) |
| Codex homes or `accounts.json` | [Codex instances](docs/codex-instances.md) |
| Collection, history storage, schedules, or subprocesses | [Architecture](docs/architecture.md) |
| Provider sources, sign-in, cost, charts, or `usage.json` | [Provider data contract](docs/provider-data.md) |
| Installer, updater, screenshot suites, or live probe | [Development](docs/development.md) |
| Anything on screen | [Accepted design](docs/design/accepted-design.md), then [Native theme](docs/design/native-theme.md) |

## UI

- Build all UI in native SwiftUI and Swift Charts using named tokens in `Sources/AgentTray/Theme.swift`.
- Keep keyboard navigation, VoiceOver, Increase Contrast, and Reduce Motion working.

## Provider data and privacy

- Verify provider metrics against real CLI output; keep committed fixtures synthetic.
- Keep missing data missing, and keep the last good reading when a read fails.
- Keep `AntigravityUsageSource` on `RefreshPolicy.onDemand`. The app reads at launch and on [user requests](docs/provider-data.md#antigravity-source). Google asked tools not to poll `agy usage` unattended.
- Keep credentials, emails, raw account records, and conversation content out of commits, logs, and history storage.

## Pitfalls

- Running the live app invokes real provider CLIs with your real logins. Claude Code keeps its login in the macOS keychain outside `HOME`, so a scratch `HOME` does not isolate it.
- Keep default `UsageStore` tests offline by calling `store.startOffline()` or injecting a disabled or synthetic `ServiceStatusMonitor`.
- `.build/Agent Meter.app` uses the installed app's bundle ID (`io.github.parteeksingh24.AgentMeter`), so running it shares the installed app's preferences and data. Use `./scripts/package.sh --dev` to build `.build/Agent Meter Dev.app` (`io.github.parteeksingh24.AgentMeter.dev`) with isolated preferences, storage, and no `usage.json` export.
- Swift targets, resource bundles, and `AGENT_TRAY_*` variables keep the Agent Tray name. Renaming them is its own change. `usage.json` keeps `"writer": "agent-tray"` for schema 1 compatibility.

## Docs

- Update `README.md` when user-facing behavior or commands change.
- Keep one home per fact and link to it rather than copying details across files.
