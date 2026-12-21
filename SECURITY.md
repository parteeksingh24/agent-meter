# Security policy

## Reporting a vulnerability

Report suspected security issues through [GitHub private vulnerability reporting](https://github.com/parteeksingh24/agent-meter/security/advisories/new). Keep the details out of public issues.

Security fixes land on `main`. Older builds are not patched.

## Scope and trust boundaries

- **Credentials and privacy.** Agent Meter runs provider CLIs in a [filtered environment](docs/provider-data.md#process-environment) without ambient API keys or tokens. It never reads macOS keychain items. For Codex, it reads `$CODEX_HOME/auth.json` locally in memory to decode JWT identity claims (account ID, user ID, and email) from `id_token` and `access_token`, and never sends, logs, or stores tokens or emails.
- **Local storage.** Agent Meter uses `0600` (owner read and write only) when it creates `usage.sqlite` and each time it writes `accounts.json`. It creates their parent directory with mode `0700`. Existing parent directories and databases keep their permissions.
- **Usage export.** On each write, Agent Meter sets `~/.agent-usage` to `0700` and atomically replaces `usage.json` with a file set to `0600`. See [export scope and privacy](docs/provider-data.md#scope-and-privacy).
- **Automatic updates.** `./scripts/install.sh --auto` builds and installs commits from `origin/main` with the local user's privileges. Enable it only for a repository and branch you trust.
