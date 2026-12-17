# Codex instances

## Verified configuration contract

These findings use Codex CLI 0.160.1 at [`d27764b`](https://github.com/openai/codex/tree/d27764b82f7118f674371e6d6e76271d9d606edb). The reference checkout's HEAD is newer, so it is not the version used here.

| Setting or source | Meaning in 0.160.1 |
| --- | --- |
| `--profile name`, `-p name` | Layers `$CODEX_HOME/name.config.toml` over the base user config. The filename convention used by the first Agent Tray is real. |
| `[profiles.name]` | Legacy profile definitions remain in the config schema. An unrelated table can remain, but a matching table blocks selection of the file profile. |
| `profile = "name"` | A legacy selector that runtime config rejects. A field's presence in the schema does not prove runtime support. |
| `config_profile_v2` | An internal CLI field for `--profile`. It is not a supported `profile_v2` TOML selector. |
| `ConfigLayerSource.User.profile` | Provenance identifying a profile file layer, rather than an account or a selection command. |
| `CODEX_HOME` | The config, login storage, and transcript boundary. It defaults to `~/.codex`; an explicit home must exist and is canonicalized. |

Sources: [`shared_options.rs:34`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/utils/cli/src/shared_options.rs#L34), [`config/mod.rs:3379`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/core/src/config/mod.rs#L3379), [`loader/mod.rs:299`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/config/src/loader/mod.rs#L299), [`config.rs:78`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/app-server-protocol/src/protocol/v2/config.rs#L78), and [`home-dir/lib.rs:5`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/utils/home-dir/src/lib.rs#L5).

### App-server limits

The stock 0.160.1 CLI rejects `--profile` with both `app-server` and `login`. Its app-server launch supplies default loader overrides. No supported TOML or RPC selector for a file profile was found. The first Agent Tray's `codex --profile name app-server --stdio` command therefore conflicts with this version's source.

`config/read` returns effective config, origins, and optional layers for the server's requested context. It is more authoritative than reading one TOML file because user, system, managed, project, and session settings can differ.

A config-only probe with installed `codex-cli 0.160.1` and a synthetic home confirmed that the response includes `model_provider`, `cli_auth_credentials_store`, unused legacy `profiles`, and `model_providers`. Initialization reported the expected home. The probe requested no account data and created no conversation.

Sources: [`main.rs:1869`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/cli/src/main.rs#L1869), [`main.rs:1263`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/cli/src/main.rs#L1263), [`config_manager_service.rs:119`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/app-server/src/config_manager_service.rs#L119), and early `CodexStatsProvider.swift:108` at commit `15233f2`.

### Login and quota identity

File credentials live in each home's `auth.json`. Keyring storage also derives its namespace from the canonical home. Profiles can change auth policy and credential storage settings, but a profile name does not create a separate login store.

Explicit `auth_mode` takes precedence over the stored `OPENAI_API_KEY`. A ChatGPT browser login can contain an exchanged key as well as its tokens. That key does not make the login API-only. Ambient credentials remain outside the sanitized app-server child environment.

`model_provider` selects the model API. It does not select an account quota. The account rate-limit and usage RPCs read the active auth manager and require Codex backend authentication. Direct OpenAI API-key and Bedrock auth do not meet that condition. A custom provider such as Azure can coexist with a ChatGPT login, so a successful account RPC does not prove that custom provider has ChatGPT quota.

Sources: [`storage.rs:238`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/login/src/auth/storage.rs#L238), [`manager.rs:1763`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/login/src/auth/manager.rs#L1763), [`server.rs:831`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/login/src/server.rs#L831), [`model-provider-info/lib.rs:145`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/model-provider-info/src/lib.rs#L145), [`auth.rs:54`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/protocol/src/auth.rs#L54), and [`account_processor.rs:1119`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/app-server/src/request_processors/account_processor.rs#L1119).

The metering rule follows from these contracts. Collect each home independently, then share quota history only when the authenticated account identity is proven to match. Model-only profiles share that quota. An API provider has local activity rather than a ChatGPT allowance.

### Local activity

Profiles within one home share `sessions` and `archived_sessions`. Rollout metadata records a model provider but does not partition files by profile name. Its creator account stays fixed when a session resumes, so it cannot establish the account for every later turn. Local activity remains a home dataset and must not be relabeled as account history.

Sources: [`recorder.rs:935`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/rollout/src/recorder.rs#L935), [`protocol.rs:3124`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/protocol/src/protocol.rs#L3124), and early `CodexStatsProvider.swift:324` at commit `15233f2`.

## Core design

A Codex instance identifies a normalized home. Its display name, order, and enabled state are user preferences. Its account kind and readings are derived from collection.

The home is the collection unit. Each home has an account source and a local source. The catalog doesn't discover file profiles. They share their home's login and local activity, and Codex 0.160.1 can't select them for quota reads. No collector starts a coding session to work around that restriction.

An implicit default home can collect and offer first-time sign-in before `~/.codex` exists. It leaves `CODEX_HOME` unset so Codex can create that directory. Other missing homes remain unavailable. Codex refuses an explicit `CODEX_HOME` that doesn't exist ([`home-dir/lib.rs:9`](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/utils/home-dir/src/lib.rs#L9)), so the app's "Add account…" makes the next free `~/.codex-N` (mode 0700) before registering it, then signs in there. A fresh home needs no `config.toml`, because `cli_auth_credentials_store` defaults to `file`. A browser login then writes `auth.json`. Without `auth.json` after a cancelled or failed first sign-in, the app unregisters the home and deletes the folder it made.

| Shape | Decision | Reason |
| --- | --- | --- |
| Codex catalog over existing connections and scopes | Chosen | Adds instance identity and preferences while preserving account deduplication and default history. |
| Instance IDs in canonical history keys | Rejected | Duplicates shared accounts and home-local records, and requires rewriting stored history. |
| Generic all-provider runtime and settings tables | Rejected | Changes every provider for one integration and mixes preferences with usage history. |
| Per-profile app-server processes or copied configs | Rejected | Stock 0.160.1 cannot select profiles for app-server. Copying or flattening config would invent a different context. |

The app runs the catalog. Each enabled Codex home with a distinct proven account gets an overview row, and Customize lists the homes. API-provider homes have no row. The [accepted design](design/accepted-design.md#additional-accounts) records the UI. Without a readable preference file, the app falls back to one Codex row over the default sources.

### UI-facing model

[`AccountCatalog`](../Sources/AgentTrayCore/AccountCatalog.swift) returns each tool's ordered `Account` values from `state(in:)` for Claude Code, Codex, and Grok. The caller supplies the snapshots from its existing sampler stream. The catalog creates no second stream.

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | `AccountID` | Stable setup identity, independent of display name or login. For Codex it equals the earlier `CodexInstanceID`. |
| `provider` | `MeterProvider` | The tool. |
| `home` | `AccountHome` | Normalized absolute file URL. |
| `displayName` | `String` | User override or discovered name. |
| `enabled` | `Bool` | Persisted collection intent. |
| `order` | `Int` | Position in the returned array. |
| `origins` | `Set<AccountOrigin>` | Default, environment, or registration. |
| `availability` | `AccountAvailability` | Present, missing, or unavailable. |
| `kind` | `AccountKind` | Quota state, API provider, or unresolved reason. |
| `accountConnectionID` | `String` | The opaque account connection. |
| `localConnectionID` | `String` | The opaque home-local connection. |
| `localSnapshot` | `ProviderSnapshot?` | Home-wide local series and source status. |

The account snapshot's connection carries the `planType` from `account/read`, such as `plus`, with the name the UI shows, "ChatGPT Plus". [Plan names](provider-data.md#plan-names) lists the table. It is absent until the account is read and after sign-out.

`AccountKind.quota` carries `AccountKind.QuotaState`, which distinguishes pending, signed out, readings, and failure with optional last-good data. The API variant carries an optional provider name and has no quota payload. The unresolved variant identifies disabled homes, missing homes, uncollected data, or configuration failures.

A home that wasn't listed before `register(home:for:)` joins the end of its tool's saved order. The caller awaits `start()`, `refreshDiscovery()`, `register(home:for:)`, `unregister(home:for:)`, `setEnabled(_:for:)`, `setDisplayName(_:for:)`, and `setOrder(_:for:)`. Sign-in and recollection use the typed account ID. The default preference file is `Application Support/io.github.parteeksingh24.AgentMeter/accounts.json`, separate from `usage.sqlite`. It keeps one section per tool. Earlier builds kept the Codex homes in `codex-instances.json` beside it. The first launch without `accounts.json` copies that file's homes, names, shown state, and order into the `codex` section, then never writes the old file, so an earlier build still opens it.

Quota and daily queries use the existing metric and series keys returned in each snapshot. Two homes on the same proven account share account keys. Local token and cost series stay scoped to each home on this machine.

Runtime bindings save their source association in a `binding_source` metadata table in the same transaction. The migration backfills existing source and owner associations and recognizes orphan native bindings by their fixed v1 connection format. Canonical usage rows and keys stay unchanged. Retirement can therefore remove a departed home's live binding after a crash before its first attempt. Unregistered homes also release their collectors and transcript caches once retirement finishes.

A proven alias takes over when the current owner has recorded a failure. Old tickets cannot overwrite the new owner's readings, including after ownership returns. Unrelated homes keep their schedules and backoff.

Discovery refresh is caller-driven. After sign-in returns, call `refreshDiscovery()` before `recollect(_:)` so the directory availability updates with the account state. A preference file from an earlier build can list `knownProfiles`, and the catalog ignores it. Corrupt or future preference documents make catalog initialization fail without overwriting the file; the existing default sampler sources remain available. The UI keeps a signed-out home's row with its own sign-in, and labels a registered folder that is gone "Folder not found". Each row's model reads only its home's account and local connections, so one home's failure never marks another.

### Verification scope

An October 12, 2026 read-only probe of the installed Codex 0.160.1 account protocol confirmed the expected home, supported effective config, ChatGPT account type, weekly quota schema, credits schema, and daily token schema. The account and relevant config stayed unchanged across the read. No account identifiers or balances were recorded, and no conversation was created.

Runtime behavior is covered by offline fixture suites (`CodexCatalogTests`, `CodexCatalogHistoryTests`, `CodexAccountConfigurationTests`, `CodexMembershipTests`, and `AccountDocumentTests`) run by `./scripts/test.sh` and `./scripts/verify.sh`.
