# Contributing to Agent Meter

## Prerequisites

- macOS 14 or later
- Swift 6.1 or later
- Xcode Command Line Tools (`xcode-select --install`)

## Local workflow

Run all commands from the repository root:

| Command | Checks |
| --- | --- |
| `./scripts/test.sh` | Offline unit and UI-model tests. Pass `--filter <TestName>` to narrow a run. |
| `./scripts/check-docs.sh` | Markdown links, heading anchors, script/filter/env-var freshness, plus repository hygiene rules. |
| `./scripts/verify.sh` | Whitespace checks, all tests, release packaging, `Info.plist` validation, bundled licenses, and `codesign`. Takes no `--filter` flag. |

For visual changes, render synthetic screenshot suites into a temporary folder with `AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter <Suite>`. See [Development](docs/development.md "Screenshot suites, live panel probe, and installer checks") for the suite list and the live panel probe.

## Key rules

- Never commit credentials, emails, account IDs, raw provider responses, or conversation content.
- Keep missing provider data missing, and preserve the last good reading when a read fails.
- Do not poll Antigravity (`agy usage`) on a background timer. See [Antigravity source](docs/provider-data.md#antigravity-source "Why Antigravity updates only on demand").
- Running the live app uses the real provider CLIs on your Mac. Claude Code stores its login in the macOS keychain outside `HOME`, so a temporary `HOME` does not isolate live runs.
- `.build/Agent Meter.app` shares the installed app's bundle ID (`io.github.parteeksingh24.AgentMeter`) and preferences. Use `./scripts/package.sh --dev` for an isolated local build. See [Isolated development build](docs/development.md#isolated-development-build "Dev bundle ID, storage directory, and export behavior").

To add a new provider, follow the checklist in [Adding a provider](docs/architecture.md#adding-a-provider "Files and tests required to add a fifth provider").

## License

By submitting a contribution, you agree that your work is licensed under the project's [MIT license](LICENSE).
