# Security policy

## Reporting a vulnerability

Report suspected security issues privately through GitHub [private vulnerability reporting](https://github.com/parteeksingh24/agent-meter/security/advisories/new "Open a private GitHub security advisory") rather than opening a public issue.

## Scope and trust boundaries

- **Credentials and privacy.** Agent Meter runs installed provider CLIs in a filtered environment without ambient API keys or tokens, never reads macOS Keychain items, and inspects `$CODEX_HOME/auth.json` locally in memory only to verify Codex account identity claims. See [What it reads, stores, and sends](README.md#what-it-reads-stores-and-sends "Data reads, storage paths, and network calls") and [Scope and privacy](docs/provider-data.md#scope-and-privacy "Export privacy contract").
- **Local storage.** Fresh SQLite databases and account preference files use owner-only permissions (`0600`) without altering existing parent directories or databases. The `usage.json` export directory (`~/.agent-usage`) is enforced to `0700` on each write. See [What it reads, stores, and sends](README.md#what-it-reads-stores-and-sends "Storage paths and permission rules").
- **Automatic updates.** `./scripts/install.sh --auto` builds and installs commits from `origin/main` with the local user's privileges. Enable it only for a repository and branch you trust.
