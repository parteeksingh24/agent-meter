# Verify and inspect a local build

Run these commands from the repository root. For installation, see [Install and update](../README.md#install-and-update).

## Verify the release

Run `./scripts/verify.sh` for the local release check. It checks whitespace, shell script syntax (`bash -n` and `zsh -n`), runs tests, and packages the release build. It verifies the bundle metadata, executable, pricing snapshot, licenses, and code signature, then checks the binary for local build paths. It accepts shared SwiftPM build arguments.

In GitHub Actions, the Checks workflow checks committed whitespace on every pull request and runs `./scripts/verify.sh` on `macos-15` for pushes to `main` and non-draft pull requests touching Swift, packaging, `scripts/` (other than `scripts/check-docs.sh`), or the `checks.yml` and `release.yml` workflows. The Docs workflow runs `./scripts/check-docs.sh` on `ubuntu-latest` for every pull request and push to `main`. Run `./scripts/verify.sh` and `./scripts/check-docs.sh` locally before opening a PR.

After it passes, check the packaged app by hand:

1. Check provider readings.
2. Check keyboard navigation.
3. Check both appearances.
4. Check Reduce Motion.

## Automatic updates

For maintainers and contributors dogfooding `main`, run `./scripts/install.sh --auto` after the first install.

Auto mode keeps a separate clone and checks `origin/main` at login and every four hours (00:00, 04:00, 08:00, 12:00, 16:00, and 20:00 local time). Builds run at background priority. While plugged in, they run at any charge, including a Mac with no battery reading. On battery, they run at 20 percent or above. They defer when Low Power Mode is on, when the thermal state is not nominal, or when the power source cannot be read. Every install opens the app for a five-second startup check; if the app was closed before an automatic update, the updater closes it after the check.

Auto mode builds and installs whatever lands on `main` with your user's privileges. Enable it only for a repository you trust.

Read `~/Library/Logs/Agent Meter Updater.log` for results. To disable automatic updates, run `./scripts/install.sh --uninstall-auto`. That removes the LaunchAgent, updater clone, runner, and stop stamps while keeping the installed app and rollback backup.

## Installer state and checks

The installer reads the checkout's bundle ID before an automatic build and the packaged app's identity before installation. Paths below use `<bundle-id>` and `<bundle-name>` for those values:

- Rollback backup, installed commit and app path, transaction journal, and shared lock: `~/Library/Application Support/AgentMeterInstaller.noindex/`. This directory stays the same across app renames. The backup is `last-good.app`, outside Launchpad and Spotlight.
- Auto-mode clone: `~/Library/Caches/<bundle-id>/updater`. Auto mode needs a home directory path without spaces.
- LaunchAgent: `~/Library/LaunchAgents/<bundle-id>.updater.plist`.
- Update log: `~/Library/Logs/<bundle-name> Updater.log`. Logs rotate at 1 MiB, keeping one previous file. Build output is capped while it streams, keeping up to 1 MiB of recent output in `~/Library/Caches/<bundle-id>/verify.log`.

The updater refuses a dirty clone or a changed origin URL. It fetches without interactive authentication, checks out the exact `origin/main` commit, and runs `./scripts/verify.sh` through `taskpolicy -b` subject to the power and thermal guards in [Automatic updates](#automatic-updates). HTTPS fetches use `gh auth git-credential` when `gh` is available. Git and GitHub CLI prompts are disabled. Fetch and clone each have a 120-second deadline. A network failure or timeout keeps the installed app.

The worker holds a shared `zsystem flock` lock through installation and recovery. Overlapping installs and updates skip. Uninstall waits up to ten seconds for the lock, then exits non-zero without removing auto mode if it remains busy. The LaunchAgent allows 120 seconds for shutdown.

Rerunning the installer recovers an interrupted swap. If recovery finishes an already-committed install or rollback, the request is not repeated. The updater runs from an immutable copy and copies the checkout's installer over its runner for the next launch when that file exists.

The startup check verifies that the opened process stays alive for five seconds. It does not check provider readings or migrate app data. Rollback replaces the app bundle only. A checkout with local changes records no installed commit, so the next auto check rebuilds `main`. A failed startup check rolls back and records a rejected SHA. Automatic updates skip that SHA until `origin/main` moves. A bundle-ID mismatch writes a stop stamp before building. Rerun `--auto` for the new ID after a manual rename install.

To check a change to the installer:

1. Run `zsh -n scripts/install.sh`.
2. Run `./scripts/install.sh`, then `./scripts/install.sh --rollback`.
3. Reinstall, then run `./scripts/install.sh --auto`.
4. Inspect `launchctl print gui/$(id -u)/<bundle-id>.updater` and the update log.
5. Run `launchctl kickstart gui/$(id -u)/<bundle-id>.updater` again. An unchanged `main` logs `up to date`.
6. Run `./scripts/install.sh --uninstall-auto` to remove auto mode.

## Isolated development build

To run a local build side by side without touching the installed app's preferences, SQLite history, `accounts.json`, or `~/.agent-usage/usage.json`, package a development bundle:

```sh
./scripts/package.sh --dev
```

This creates `.build/Agent Meter Dev.app` with bundle ID `io.github.parteeksingh24.AgentMeter.dev`, stores data under `~/Library/Application Support/io.github.parteeksingh24.AgentMeter.dev`, skips Agent Tray migration, and disables `usage.json` export. Provider CLIs still use the logins on your Mac.

## Universal archives and releases

`./scripts/package.sh` defaults to a single host-architecture build so local iteration stays fast. To build a universal Apple Silicon and Intel archive with a verified SHA-256 checksum:

```sh
./scripts/package.sh --universal --archive
```

This builds `arm64-apple-macosx` and `x86_64-apple-macosx`, combines the executables with `lipo`, strips local debug symbol paths, bundles required license notices in `Contents/Resources/Licenses/`, verifies both architectures and bundled resource files, ad-hoc signs `.build/Agent Meter.app`, and writes `.build/AgentMeter-<version>-macos-adhoc.zip` plus its `.sha256` file.

Pushing a `v*` tag that matches `CFBundleShortVersionString` in `Resources/Info.plist` runs `.github/workflows/release.yml` on `macos-15`. Manual `workflow_dispatch` runs execute only the `build` job (`contents: read`) and upload a 7-day workflow artifact without touching signing secrets or GitHub Releases. On tag pushes, the `publish` job signs with Developer ID, notarizes, staples, and publishes `AgentMeter-<version>-macos.zip` when all five Apple secrets (`APPLE_CERTIFICATE_P12_BASE64`, `APPLE_CERTIFICATE_PASSWORD`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`, `APPLE_API_KEY_P8`) are configured; when none are set, it publishes `AgentMeter-<version>-macos-adhoc.zip` with a Gatekeeper notice. Partial secret sets fail fast.

## Inspect the live panel

Set `AGENT_TRAY_PROBE` to a comma-separated list of steps, then run the bundle's executable. This checks the live panel without touching the mouse or keyboard.

The app opens its own panel and steps through screens every 700 ms. It prints the panel's window number and each step's window height, then quits.

| Step | Opens |
| --- | --- |
| `overview` | Overview |
| `customize` | Customize |
| A provider, such as `claude` | Provider detail |
| `limits`, `tokens`, `cost` | Detail tab |

```sh
AGENT_TRAY_PROBE=claude,tokens,cost,limits,overview ".build/Agent Meter.app/Contents/MacOS/AgentMeter"
```

> Using another app closes the panel. The probe then stops early.

## Screenshot adding a Codex account

The live app runs every provider's CLI, and each CLI uses its own login. Claude Code keeps its login in the macOS keychain, outside `HOME`, so a scratch home can't isolate the live app. To see "Add account…" without touching a real account, render the panel over a temporary `HOME` and a fixture `codex`:

```sh
AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter CodexAccountsScreenshots
```

It writes PNGs of the screen before adding, while waiting for sign-in with the sign-in page offered in both appearances, after cancelling, after signing in to the account already shown, and after a failed sign-in.

## Screenshot the accounts screen

Render each state of the Additional accounts screen for Claude Code, Codex, and Grok. Fixture accounts run one fake CLI for all three tools, collect no real account, and never touch the pasteboard:

```sh
AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter AccountsScreenshots
```

The suite writes dark PNGs and a light version of `b-some-exist`.

| Screen | Filenames without `.png` |
| --- | --- |
| Account list | `a-all-empty`, `b-some-exist`, `b-some-exist-light`, `i-cli-not-installed`, `k-worst-case` |
| Claude Code sign-in | `c-claude-pending`, `d-pending-code-entry`, `e-sign-in-failed` |
| Grok sign-in | `grok-1-waiting`, `grok-2-checking`, `grok-3-same-account`, `grok-4-add-off`, `grok-5-cancelling` |
| Accounts row in each detail | `m-detail-claude`, `m-detail-codex`, `m-detail-grok` |

## Screenshot the sign-in wait

Render a signed-out detail before its sign-in starts, with and without token history on this Mac, while it waits, with and without the page the CLI printed, after it fails, when Grok keeps a login that can't read limits, and while it checks the account, in both appearances. Antigravity's files show it waiting with its Google page, cancelled, checking, failed, and with a CLI too old to sign in. A fixture account runs no CLI and opens no browser:

```sh
AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter SignInScreenshots
```

To diagnose a sign-in or a Cancel click in the live app, stream its sign-in log:

```sh
log stream --level info --predicate 'subsystem == "io.github.parteeksingh24.AgentMeter" && category == "sign-in"'
```

## Screenshot worst-case panels

Render the panel with scripted accounts in states a real account rarely shows at once:

```sh
AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter WorstCaseScreenshots
```

It writes PNGs of used-up and untouched windows, long limit names, a stale read, a first read still loading, a failed first read, a sign-out, and a missing or outdated CLI with its step, for the overview and each provider's detail. Every command caption names Terminal. The `ondemand-` and `scheduled-` files show Antigravity past a reset, after a failed read, and after an answer it can't read, read on demand and on a schedule, plus Antigravity leading the featured block and Customize with Antigravity featured and with Automatic. The suite runs only when `AGENT_TRAY_SCREENSHOTS` is set.

## Screenshot daily history

Run the history suite to switch ranges in an open panel using synthetic records. It runs without provider CLIs or status checks.

```sh
AGENT_TRAY_SCREENSHOTS=/tmp/agent-meter-shots ./scripts/test.sh --filter HistoryScreenshots
```

The suite writes `history-<tab>-<view>-<days>.png` for every Tokens and Cost view and range. It also captures the overview, 14 days in dark mode, and daily and calendar scales for costs under a dollar. It doesn't cover hover.

## Screenshot the README hero

Regenerate the synthetic light and dark overview hero images committed under `docs/images/`:

```sh
TZ=UTC AGENT_TRAY_SCREENSHOTS="$PWD/docs/images" ./scripts/test.sh --filter ShowcaseScreenshots
```

This renders `overview-light.png` and `overview-dark.png` with four synthetic providers, seeded quota history, zero live status requests, and no real account data.

## Refresh model pricing

Run `./scripts/update-model-pricing.sh`, review the diff, and run the tests. See [Estimated cost](provider-data.md#estimated-cost) for the snapshot, pricing coverage, and failure rules.
