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
| `./scripts/check-docs.sh` | Broken links and anchors, stale script names, test filters, and env vars, and stray local paths. |
| `./scripts/verify.sh` | Run the full [release check](docs/development.md#verify-the-release) without `--filter`. |

For visual changes, render synthetic screenshot suites into a temporary folder with `AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter <Suite>`. See [Development](docs/development.md) for the suite list and the live panel probe.

## Key rules

- Never commit credentials, emails, account IDs, raw provider responses, or conversation content.
- Running the live app uses the real provider CLIs on your Mac. Claude Code stores its login in the macOS keychain outside `HOME`, so a temporary `HOME` does not isolate live runs.

See [AGENTS.md](AGENTS.md) for the full project rules and required checks.

## License

By submitting a contribution, you agree that your work is licensed under the project's [MIT license](LICENSE).
