# Architecture

| Layer | Owns |
| --- | --- |
| `AgentTray` | Native SwiftUI interface and Swift Charts |
| `AgentTrayCore` | Usage types, provider collectors, subprocess transport, sampling, and SQLite history |

## Usage ownership

```mermaid
flowchart LR
    App[App lifecycle] --> Sampler[UsageSampler]
    Sampler --> Source[UsageSource]
    Source --> CLI[Provider CLI with its own login, or local session files]
    Sampler --> DB[UsageDatabase]
    DB --> UI[Provider snapshots and chart queries]
    Sampler --> Export[~/.agent-usage/usage.json]
```

A connection selects a login. A scope identifies an account, organization, resource, or this-machine dataset.

Two connections can point to the same scope. Canonical metric and series keys exclude connection names, so aliases do not duplicate consumption.

### Collection and identity

- `UsageSampler` schedules each source independently and coalesces manual refreshes. A source's `refreshPolicy` says when the sampler may read it on its own. See [Source schedules](#source-schedules).
- After a sign-in, it waits for any attempt that started before it, then collects that connection once more.
- Account resolution happens before and after collection.
- Installing a resolved identity uses compare-and-swap against the generation captured before the asynchronous read.
- Transient failures preserve the proven binding; confirmed sign-out detaches it.
- One connection owns each canonical source scope, so aliases share its observations and cannot replace its outcome with credential-specific errors. `UsageDatabase` assigns a binding generation when the identity changes and rejects results from superseded generations.
- Cancellation stops work without recording a provider failure.

### Metric updates

| Update | Effect |
| --- | --- |
| Reported | Reports a metric update |
| Unavailable | Preserves the last-good value and its original timestamp |
| Unsupported | Removes current eligibility |
| Omitted | The metric was not attempted. Its timestamp does not advance. |
| Omitted under a prefix the read lists in full | Unsupported. A source names the prefixes whose metrics it lists in every answer, as Claude Code does for the windows it names itself. One it stops listing has ended, so it no longer shows |

## History

A single GRDB `DatabaseQueue` serializes writes. The database stores typed usage metadata, never provider responses, credentials, or conversation content.

Preferences remain separate.

### Quota observations

Quota observations include unchanged successful polls and failed attempts. Queries split segments at overdue intervals and resets, not at failed polls.

The quota chart joins an overdue interval inside one reported window with dots that carry no values. High-frequency observations expire after 90 days; daily provider history remains stored separately.

Revision tickets use a single durable counter.

### Daily records

Daily records are keyed by provider, scope, metric, dataset, timezone, and date. Newer fetches replace earlier totals instead of adding to them.

Incomplete scans cannot replace complete records.

### Calendar queries

Queries return every requested calendar date, including missing dates. Recorded zero remains distinct from missing.

A query uses the existing `(series, start)` index to read the requested dates in one pass. A record with different day boundaries or a different time zone counts as missing.

`UsagePeriod.day(containing:in:timeZoneID:)` sets the boundaries for queries, record validation, and local scans. In Santiago and Cairo, a clock change can make a day start at 01:00 and end at midnight. Adding a calendar day to 01:00 would put the next boundary an hour late.

### Connection changes

Connection changes detach current state while retaining the previous account's scoped history. A source's status, including its last success, belongs to the binding and goes with it. A reading keeps its read time under its account's scope, and the row captions date what they show from that. The footer does too when no source is succeeding. A local scan that is succeeding gives the footer its own age, so the row caption is what dates an older limit beside it.

### Storage and interface

`UsageStore` exposes snapshots and chart queries to the interface. App launch starts sampling, and wake and manual refresh share the same in-flight work. Opening the panel re-reads the allowance sources last read two minutes or more ago, the cadence CodexBar's adaptive refresh keeps after its menu opens. It also re-reads an on-demand source once the reset its last read reported has passed, at any age. Wake skips on-demand sources.

`HistoryCache` keeps 30 days per series. The overview and detail screens load the data once. Each chart takes the last 7, 14, 21, or 30 days from that series, so switching ranges needs no database query.

Each series refreshes when its local day changes or its source records a new successful collection. A failed read leaves the last good result in place and retries on the next load. If two loads overlap, an older result cannot overwrite a newer one.

The database lives at `~/Library/Application Support/io.github.parteeksingh24.AgentMeter/usage.sqlite`.

### `usage.json` export

After each pass, when its snapshots changed, `UsageSampler` hands them to `UsageExportFile`, which writes `~/.agent-usage/usage.json` for bots and scripts. The file carries plan-limit windows only, for Claude Code, Codex, and Grok. Antigravity stays out of schema 1. See the [`usage.json` export](provider-data.md#usagejson-export) for the schema.

An earlier JSON writer, `SnapshotCache`, wrote `~/Library/Application Support/AgentTray/snapshots.json`. It was removed during the native rebuild so the app would not run two persistence systems for the same readings. That rule still holds. SQLite stays the only store the app reads. `usage.json` is a one-way projection of it for outside readers, and the app never reads it back.

### Retired providers

Cursor, Devin, Azure AI resources, and OpenCode were removed before the public release. `UsageDatabase.snapshots()` skips any binding whose provider this build doesn't know, so an old database still opens; their stored observations still participate in schema migrations and the 90-day retention window.

`UsageDatabase.retiredSourceIDs` lists sources this build no longer runs for a provider it still meters. A connection that only a retired source collected reads as absent. Today the list holds `grok.billing.v1`, so its private-endpoint readings never return as a Grok quota bar.

### Dependency

GRDB is pinned to [7.11.1](https://github.com/groue/GRDB.swift/tree/v7.11.1). It requires a Swift 6.1 or later compiler.

The root manifest's tools version remains 5.10, which is compatible when a supported compiler resolves the dependency.

## Source schedules

[`ProviderSources.standard()`](../Sources/AgentTrayCore/ProviderSources.swift) defines the source registry. Account and local sources have distinct connections. Each source declares a `RefreshPolicy`: `.scheduled(every:)` with its interval, or `.onDemand`. It registers seven sources:

| Provider | Account source | Local source |
| --- | --- | --- |
| Claude Code | `ClaudeUsageSource`, every 5 minutes | `ClaudeLocalUsageSource`, every 15 minutes |
| Codex | `CodexUsageSource`, every 5 minutes | `CodexLocalUsageSource`, every 15 minutes |
| Grok | `GrokUsageSource` (`grok.agent-billing.v1`), every 5 minutes | `GrokLocalUsageSource` (`grok.local.v1`), every 5 minutes |
| Antigravity | `AntigravityUsageSource` (`antigravity.agy-usage.v1`), on demand | None |

Each additional Claude Code, Codex, or Grok home adds its own account and local source.

The 15-second tick reads a scheduled source when its next read is due. When a bounded local transcript scan hits its per-pass byte budget while making forward progress, it publishes the newly covered days immediately and schedules a continuation pass after a short pause (250 ms) instead of waiting for the full 15-minute interval. Background backfill stays out of `UsageRuntimeState.refreshing` (so `⌘R` remains responsive) and publishes its active source keys in `backfillingSources` so the Tokens and Cost headers show "reading older days" until backfill completes. After a failed read, a scheduled source retries after one minute, then five, ten, and fifteen minutes, never waiting longer than its normal interval. A five-minute source retries after one minute, then every five minutes.

A window that resets before a scheduled source's next regular read is re-read 30 seconds after its reset. Until that read lands, the panel draws the old number dimmed and says the limit is updating, because the number belongs to the window that just ended.

A successful read restores the normal schedule. Retries never hide the original reading time.

An on-demand source is read only when you ask for it:

| Trigger | Scheduled source | On-demand source |
| --- | --- | --- |
| App launch, the first tick | Reads | Reads |
| 15-second tick | Reads when due | Never |
| 30 seconds after a reported reset | Reads | Never |
| Retry after a failed read | Reads | Never. The next trigger you start retries it |
| Wake from sleep | Reads | Never |
| Opening the panel, for a limits source last read two minutes or more ago | Reads, unless it is retrying a failure | Reads, even after a failure |
| Opening the panel, 30 seconds or more after a reset the last read reported | The 15-second tick has read it | Reads, once per reset, however recent the last read |
| Refresh | Reads | Reads |
| After a sign-in, or a cancelled one on a provider row | Reads | Reads |
| A read superseded by an account change | Reads at the next tick | Never |

Between your reads, an on-demand reading stays on screen. After 15 minutes it dims and its row gives its age, such as "Limits updated 3h ago". Once its window resets, the number dims and the row says "5-hour limit reset 1 min ago", not "Reset · updating", because no read follows the reset on its own.

The sampler keeps the soonest reset each on-demand read reported, the same `soonestReset` a scheduled source's next read follows. Opening the panel reads the source once that reset is 30 seconds past, even inside the two-minute floor. Every on-demand read replaces the kept reset with its own, or clears it after a failure, so one passed reset brings one read.

### Additional accounts

The core `AccountCatalog` tracks the homes of Claude Code, Codex, and Grok. `AccountProvider.all` lists each tool's home variable, the folder prefix "Add account…" uses, how it signs in, and how a login is found. Antigravity has no entry. The catalog identifies a home separately from the authenticated account scope.

The catalog saves each tool's registered homes, shown state, names, and order in `accounts.json`, in the app's Application Support folder beside `usage.sqlite`, keyed by tool. The file is `0600`. The first launch without it copies the Codex homes from `codex-instances.json` and leaves that file for an earlier build to read. A file that doesn't parse, or has a later version, leaves the catalog off. Each tool then keeps its one default row over the default sources. The file holds folder paths and names. It never holds a login, an email, or an account ID.

`UsageStore` owns the catalog and publishes `ProviderAccounts` for each tool. It gives each enabled home its own overview row unless the home proves the same account as an earlier one. A home proves its account by the login its read stored with the binding, which only Grok's read names, else by its account scope. Callers ask `ProviderAccounts` for rows and labels rather than counting homes.

A home has one account source and one local source. Different homes that prove the same account share canonical quota history. The existing default connection, scope, source, and series keys stay unchanged.

Changing catalog membership drains removed attempts before retiring their bindings, source status, and owner rows. Canonical metric, observation, series, and daily rows remain. Retiring a previous owner lets a remaining alias collect without rewriting history. Unchanged sources keep their caches and scheduling state. A source that reads another login than the catalog's gives way to it. The app's default source for a home Add made is one: it's built before the catalog knows the home is Add's, so it lacks the home's own profile folder.

The `binding_source` metadata table records source membership atomically with runtime bindings. Its migration backfills source and owner associations and recognizes orphan native bindings by their fixed v1 connection format. This lets startup retire a removed home even if the process stopped before its first collection attempt. Homes that leave all discovery roots release their collectors after retirement.

A healthy alias can take over after the current owner records a source failure. Revision and ownership checks discard old tickets across the handoff. Retirement makes only aliases of the retired owner due; unrelated home schedules and backoff stay intact.

See [Codex instances](codex-instances.md) for the pinned configuration evidence and core contract.

## Subprocesses and checks

`ProcessRunner` owns each process on a utility worker. It drains both pipes while writing stdin, bounds captured output, and uses a monotonic deadline.

Timeout and cancellation terminate, then kill and reap the direct child. Inherited descendant descriptors cannot keep a completed request open. `UsageStore` owns a running sign-in's CLI, and the app delegate holds a normal quit until each one is stopped and reaped. No sign-in starts once quitting begins, so an "Add account…" still making its folder removes it instead of opening the browser.

A crash or `SIGKILL` skips that.

Its JSON-lines exchange API lets collectors wait for an initialization response before sending account requests. Finishing an exchange means the requested responses arrived; termination status alone does not establish protocol success.

The runner never starts a conversation itself.

### Checks

`./scripts/test.sh` runs dependency-aware Swift Testing checks through SwiftPM. Tests cover real pipe pressure, cancellation, process deadlines, account switches, partial updates, SQLite reopening, daily revisions, and missing dates. `./scripts/package.sh` builds and ad-hoc signs the native app. See [Verify the release](development.md#verify-the-release) for local release checks and GitHub Actions workflows.

## Adding a provider

Provider registration is explicit rather than plugin-based. Adding a provider requires updating these files in one wave:

1. `Sources/AgentTrayCore/UsageModels.swift`: add the `MeterProvider` case and display name.
2. `Sources/AgentTrayCore/<Provider>UsageSource.swift`: implement `UsageSource` with explicit `RefreshPolicy`, identity resolution, bounded subprocess or local parsing, and sanitized failure mapping.
3. `Sources/AgentTrayCore/ProviderSources.swift`: register the source in `ProviderSources.standard()`.
4. `Sources/AgentTrayCore/Accounts.swift`: register multi-account support in `AccountProvider.all` if the CLI supports separate home directories.
5. `Sources/AgentTrayCore/ServiceStatusProvider.swift`: add a public status feed if the vendor publishes one.
6. `Sources/AgentTrayCore/UsageExport.swift`: keep schema 1 unchanged unless updating the documented export contract.
7. `Sources/AgentTray/ProviderMarks.swift` and `Sources/AgentTray/ProviderModel.swift`: add the provider mark, optional web usage page URL, and UI display rules.
8. `Sources/AgentTray/DetailView.swift`: check the sign-in button label in `signInName`, set `signInAccount` when the account name differs from the product name (or `nil` otherwise), and set `installGuide` to the vendor's CLI installation page.
9. `Tests/AgentTrayCoreTests/` and `Tests/AgentTrayTests/`: add fixture tests covering normal readings, sign-out, missing CLI, and malformed responses. Never commit real credentials or account data.

## T3 Code as a reference

[T3 Code](https://github.com/pingdotgg/t3code/tree/521f5b5a5682b18f2d59cf95226fc203cd314240) reads usage for several providers. Use it as a reference for read paths, not as a runtime dependency. These links are pinned to commit `521f5b5`:

- [Codex](https://github.com/pingdotgg/t3code/blob/521f5b5a5682b18f2d59cf95226fc203cd314240/apps/server/src/provider/CodexProvider.ts) and [Claude](https://github.com/pingdotgg/t3code/blob/521f5b5a5682b18f2d59cf95226fc203cd314240/apps/server/src/provider/ClaudeProvider.ts) read account data without sending a prompt.
- [Shared limits handling](https://github.com/pingdotgg/t3code/blob/521f5b5a5682b18f2d59cf95226fc203cd314240/apps/server/src/provider/providerUsageLimits.ts) keeps useful readings when a probe fails.
- The [ACP registry](https://github.com/pingdotgg/t3code/blob/521f5b5a5682b18f2d59cf95226fc203cd314240/packages/contracts/src/acpRegistry.ts) and [ACP runtime](https://github.com/pingdotgg/t3code/blob/521f5b5a5682b18f2d59cf95226fc203cd314240/apps/server/src/provider/acp/AcpRuntimeModel.ts) carry different information. See [ACP and source stability](provider-data.md#acp-and-source-stability).

The collectors implement these read paths in Swift without depending on T3's server runtime or database. ACP session telemetry is not collected; it would need a real event source.

Sources: early Agent Tray history at commit `15233f2` and [GRDB 7.11.1](https://github.com/groue/GRDB.swift/tree/v7.11.1).
