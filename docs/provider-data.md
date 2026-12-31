# Provider data contract

This page lists the usage sources verified for Claude Code, Codex, Grok, and Antigravity, and the rules that usage charts must follow. The Claude Code and Codex sources returned real readings in read-only checks on October 7, 2026, using existing sign-ins. Grok's weekly limit was checked live with Grok CLI 1.0.92 on November 23, 2026. Antigravity's limits were checked live with Antigravity CLI 1.5.24 on December 5, 2026, and with 1.5.29 on December 11, 2026.

The native app registers these sources through `ProviderSources.standard()`. Account readings and local activity have separate identities and freshness.

Earlier builds also read Cursor, Devin, Azure AI resources, and OpenCode before those providers were retired. Unknown provider bindings are skipped on open, while stored observations remain subject to schema migrations and 90-day retention. See [Retired providers](architecture.md#retired-providers).

Unsupported fields stay hidden; failed reads retain their last-good values.

## Provider overview

| Provider | Readings |
| --- | --- |
| Claude Code | Reported quota windows, reset times, extra usage spend, and remaining extra usage budget, plus token activity and estimated cost on this machine |
| Codex | Account quota windows, reset times, credits, and daily account tokens, plus token activity and estimated cost on this machine |
| Grok | The weekly or plan-period quota and the prepaid credit balance the Grok CLI's agent reports, plus token activity and estimated cost on this machine |
| Antigravity | Active 5-hour and weekly windows for Gemini and the Claude and GPT pool, from `agy usage --json` |

## Vendor service status

`UsageSampler.serviceStatuses` exposes a separate `ServiceStatusMonitor`. It polls the three vendors with a feed, including providers without a connected account. Antigravity has no verified public status feed, so `ServiceStatusProvider.monitored` leaves it out and it never shows a status. The sampler starts and stops the monitor with its own lifecycle. Wake and manual refreshes also request status checks. `setEnabled(false)` follows the Service status switch in Customize: it cancels checks in flight, stops polling until it is enabled again, and publishes an empty array. Enabling republishes the retained readings and resumes polling at the normal cadence.

Consume `ServiceStatusMonitor.updates` from one task to bind the latest array of `ProviderServiceStatus` values. Read `snapshots` for the current array, ordered by `ServiceStatusProvider.monitored`. This stream and state are separate from usage snapshots and SQLite history.

| Provider | Public status feed |
| --- | --- |
| Codex, through OpenAI | [OpenAI status](https://status.openai.com/api/v2/status.json) |
| Claude Code | [Claude status](https://status.claude.com/api/v2/status.json) |
| Grok, through xAI | [xAI RSS](https://status.x.ai/feed.xml) |

These are vendor-wide reports. They do not establish the health of a particular account, region, resource, or model.

`ServiceAvailability` reports `operational`, `degraded`, `outage`, or `unknown`. Statuspage indicators map `none` to operational, `minor` to degraded, and `major` or `critical` to outage. An outage can affect only part of a vendor's service. The [Statuspage public API](https://status.atlassian.com/api/v2) documents these indicators.

xAI's RSS categories distinguish active incidents from resolved history. Active `outage` or `partial outage` is an outage. Active `disruption` or `degraded` is degraded. The most severe active incident wins. Unrecognized or contradictory categories fail the check.

A failed check keeps the last accepted state, summary, status page URL, and `checkedAt`. It updates `attemptedAt` and a sanitized `failure`. Before any accepted reading, the state stays unknown and `checkedAt` stays absent. Cancellation leaves the reading unchanged.

Normal checks run every five minutes. Manual and wake checks share in-flight work and never start more than once per minute per vendor. The original monitor at commit `15233f2` used a one-minute refresh by default. Failed checks keep the five-minute cadence.

Public requests send no account credentials. They use an ephemeral session without cookies or stored credentials, reject redirects, cap responses at 1 MiB, and time out after 12 seconds. Summaries are plain text, capped at 160 characters. The monitor retains only its latest readings in memory.

[Trimmed fixtures](../Tests/AgentTrayCoreTests/Fixtures/ServiceStatus/README.md) record the public responses captured on October 12, 2026. Tests cover those responses and explicitly labeled synthetic cases.

The app shows status only for providers you use. A provider counts once a row has readings or a failed source other than a missing CLI. The menu-bar icon turns the warning color only for an outage. The affected provider's overview row, and the featured block when it features that provider, read "Outage" or "Degraded" after the name. The provider's detail links to the vendor's status page.

## Plan names

The detail nav names the account's plan under the account's name, such as "Claude Ultra", on every detail tab. Each source builds the plan where it reads the provider's answer:

1. If the provider sends a display name, the app shows that name.
2. If the provider sends only a code, a table in the source turns the code into a name.
3. If the code is not in the table, or the provider names no plan, the detail shows none.

| Provider | Read from | Example | Shown as |
| --- | --- | --- | --- |
| Claude Code | `account.subscriptionType` in the `initialize` response. `planTier`, or else `subscriptionType`, from `claude auth status --json` is the code | `max_20x`, "Claude Ultra" | Claude Ultra |
| Codex | `planType` from `account/read` | `pro` | ChatGPT Pro 200 |
| Grok | `subscription_tier` from `x.ai/billing` | "SuperGrok" | SuperGrok |
| Antigravity | Nothing. `agy usage --json` names no plan | | None |

Claude Code sends its own name, so a renamed tier needs no app update. Anthropic renamed Max 20x to Ultra on [Oct 30, 2026](https://claude.com/changelog/ultra-plan), and the code stayed `max_20x`. A CLI that answers `subscriptionType` with a lowercase code such as `max` sends no name, so the detail shows no plan.

Codex sends only a code. The table copies the labels in openai/codex's [`subscription.rs` at `b2a81ed`](https://github.com/openai/codex/blob/b2a81ed/codex-rs/tui/src/subscription.rs), with "ChatGPT" in front. Two of them are easy to get backwards: `business` is the Enterprise plan, and `team` is the Business plan. `pro` is "Pro 200", because `prolite` is "Pro 100" and `promax` is "Pro 500". `sci` and `sci_plus` take their names from [`auth.rs`](https://github.com/openai/codex/blob/b2a81ed/codex-rs/protocol/src/auth.rs): "Academic Researchers" and "Academic Researchers Plus". `hc_consumption`, `law`, and `finserv` are Enterprise. When OpenAI adds a plan, add its code to `planNames` in `CodexUsageSource`.

A name is kept only when it is at most 64 characters of letters, digits, spaces, and `+-.()`. A code is kept only when it is lowercase letters, digits, and underscores (for Grok, which sends a display name rather than a code, the validated display name also fills `plan` in `usage.json`). Anything else is dropped. The plan is stored with the account's binding, beside the account it came from. Codex names it with the identity; Claude Code and Grok name it in the usage read. A read that fails, or a relaunch, keeps the plan the same account last stored. An answer that names the plan and names none clears it, even when another part of the read then fails. For Codex that answer is `account/read`. For Claude Code it is the session's `initialize`, stored when `get_usage` answers or fails to answer. A malformed `get_usage` answer fails the whole read, so the stored plan stays until the next read that works. A confirmed sign-out drops it, so an account that signs in next never shows the previous account's plan.

## Verified sources

### Codex source

The local app server reports account allowance windows, used percentage, reset times, and credits.

Account collection reads the app-server's effective configuration before account requests and checks it again afterward. Only the OpenAI provider, file-based ChatGPT login, and default ChatGPT backend can report account quota. A proven API-key or API-provider setup detaches account readings while local collection continues. Unsupported or failed reads preserve last-good history.

The core [account catalog](codex-instances.md) supports separate homes for Claude Code, Codex, and Grok. It doesn't discover Codex file profiles, which Codex 0.160.1 can't select for app-server quota reads. The overview shows one row per enabled home with a distinct proven account. The account's plan comes from `account/read`. [Plan names](#plan-names) says how it is shown.

Daily account token buckets use provider dates with an unspecified timezone. Local transcript history is a separate this-machine series.

Show only reported windows. The checked account returned a weekly window and no five-hour window.

A window starts on first use. After a banked reset was redeemed on December 6, 2026, the unused weekly window reported a reset exactly one week after each read, so the instant moved five minutes with every poll. Once Codex was used, the reset stayed fixed one week after that first use. A window at 0% used whose reset lies within two minutes of one window after the read has therefore not started, and the reading carries no reset, as Antigravity's epoch does. The detail reads "Not started" over "Opens on first use" in place of the reset, and the chart looks back over the past week.

Credits are not dollars. `rateLimitResetCredits.availableCount` is the number of earned usage limit resets the user can redeem from Codex's `/usage` menu, so the detail shows it as a "Resets available" tile over the count. It is a count, not a credit balance. A successful read without `rateLimitResetCredits` marks the count unsupported, so a redeemed reset never lingers.

Codex app-server 0.171.0 reports `rateLimits.credits` as `{hasCredits, unlimited, balance}` and `rateLimitResetCredits.availableCount` ([`account.rs` at `ccf9be8`](https://github.com/openai/codex/blob/ccf9be8cc458bd6b8336fe84d68d8893f2691a5e/codex-rs/app-server-protocol/src/protocol/v2/account.rs#L358-L462)). OpenAI's help, updated December 4 and 5, 2026, sets what they mean once a limit is used up:

- "Your plan's included usage is used first. After you hit plan limits, usage draws from your credit balance." Codex says "available credits can be used automatically." ([Credits](https://help.openai.com/en/articles/12642688))
- A banked reset is redeemed by hand, from Usage settings or `/usage`, with "Redeem reset". "When a reset restarts a usage period, the new schedule replaces the old one." ([Usage limit resets](https://help.openai.com/en/articles/20001498))
- API platform credits do not apply.

So a used-up Codex row with a fresh balance above zero says "credits available". Without credits, a fresh reset count above zero says "1 reset available". Credits come first because Codex spends them on its own, and a reset needs you. A stale balance or count never counts, and neither does a stale lead window, which may have reset already. The same caption applies to a fresh positive prepaid balance from Grok. Claude's remaining extra usage reads "extra usage available", Anthropic's name for it.

### Antigravity source

`AntigravityUsageSource` (`antigravity.agy-usage.v1`) runs `agy usage --json` once per collection. Antigravity CLI 1.5.22, released December 2, 2026, added the command to report account quota without starting a conversation. Agent Meter runs the unmodified CLI rather than calling internal APIs.

Agent Meter reads Antigravity only when you ask: at app launch, when you open the panel and the last read is two minutes or more old or a reset it reported has passed, and when you press Refresh. A sign-in you start in the app is a request too, so it reads once when that sign-in finishes or you cancel it. Only a read can tell whether a login landed just before your Cancel. It never reads Antigravity on a timer, on its own after a reset, on wake, or to retry a failure. Each `agy usage` run makes Google refresh the quota live, and a Google collaborator asked third-party tools not to poll the command unattended, since Google publishes no safe interval. See [antigravity-cli#2053](https://github.com/google-antigravity/antigravity-cli/issues/2053). [Source schedules](architecture.md#source-schedules) lists every trigger.

The CLI makes the request with its own login. Agent Meter never reads `~/.gemini` credential files, never calls a Google endpoint, and finds `agy` through the [standard executable lookup](#executables-and-retained-environment). Each run, a read or a sign-in, gets the usual child environment plus `AGY_CLI_DISABLE_AUTO_UPDATE=true`, so neither starts an auto-update. A read times out after 30 seconds, and a sign-in after 10 minutes, as every sign-in does.

CLI 1.5.24 answered this shape in a read-only check on December 5, 2026, with `num_turns: 0` and every token count 0. Values here are illustrative:

```json
{"conversation_id":"","status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
  {"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-06T12:00:00Z"}, …]},
  {"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}, …]}]}}}
```

The answer maps to readings by these rules:

- `status` must be `SUCCESS`, `command.name` must be `usage`, and `command.data.groups` must exist. `num_turns` must be 0 and `conversation_id` empty, so a run that started a conversation is never accepted.
- A warning line before the JSON is skipped. The last line that parses as an object with a `command` is the answer.
- `window` `5h` is a 300-minute window, "5 hours". `weekly` is a 10,080-minute window, "Weekly". Other windows are skipped. A bucket with `"disabled": true` is unmetered, so its window reads as unsupported and its last reading clears, where [Orca at `468a6ad`](https://github.com/stablyai/orca/blob/468a6ad2b126fa9aa31e49fc34ba7b7c86a7a3f4/src/main/rate-limits/providers/antigravity/antigravity-usage-response.ts#L96-L119) skips it. Two buckets for one window fail as an unsupported response.
- `remaining_fraction`, a number from 0 through 1, becomes `usedPercent = (1 - fraction) × 100`. The CLI writes zero values, so a missing fraction is a changed answer, not proto3 dropping a used-up 0. It fails as an invalid response.
- `reset_time` is ISO 8601. The Unix epoch, or any time through January 2, 1970, means the window has not started, so the reading has no reset, as [T3 Code at `4b9f2a6`](https://github.com/pingdotgg/t3code/blob/4b9f2a628cb393cf69e5a56b9135d0dfe49c5edc/apps/server/src/provider/antigravityUsageLimits.ts#L31-L111) reads it. CLI 1.5.29, checked on December 11, 2026, leaves `reset_time` out of such a bucket instead, so a missing or null reset also reads as no reset and the bucket keeps its percent. A reset that is present but not a time fails as an invalid response.
- The group whose bucket ids start with `gemini-` gives `allowance.five-hour` and `allowance.weekly`, which gate Gemini. A window missing from a successful answer is unsupported.
- Every other group is a partial pool, `allowance.group.<hash of the group name>.<window>`, labeled "Claude and GPT · 5 hours" with a trailing " models" dropped.

Failures:

- Signed out, the CLI exits 1 and prints "Please sign in to view account usage." on stderr. That is a confirmed sign-out. The detail offers **Sign in to Antigravity**, which runs `agy login`, as [Sign-in](#sign-in) says.
- A CLI older than 1.5.22 prints `unexpected argument "usage"`. That reads "CLI needs an update", and the detail offers `agy update` to copy and run.
- Any other non-zero exit is unavailable. It isn't retried on its own; the next panel open or Refresh tries again. Output that is not JSON is an invalid response.

The command names no account and no plan, so Antigravity's scope is the Antigravity home, `~/.gemini`, and the detail shows no plan. No environment override for the home is known, so none is read.

The two groups can have different active windows. A December 17, 2026 check returned active `gemini-5h`, `gemini-weekly`, and `3p-weekly` buckets with `3p-5h` disabled. Only the weekly window then counts toward the Claude and GPT pool. Gemini's windows still lead. See [Antigravity in Limits](design/accepted-design.md#antigravity) for the single-window and two-window layouts.

Antigravity has no web usage page, so its detail has no open-page button.

### Claude Code source

The CLI's experimental `get_usage` control request sends no prompt. It returns the account's five-hour, weekly, and model-scoped windows, and its [extra usage](#claude-extra-usage).

The interface is experimental. Local activity and token records cover this machine only. The CLI's own `auth status` names the account. See [Account identity](#account-identity).

Show only reported windows. The plan decides which windows an account has. The plan's name does not tell them apart. Both accounts checked below are `max_20x`, "Claude Ultra".

| Plan | Five-hour limit | Weekly limit |
| --- | --- | --- |
| Free, Pro, Max, and Team | Yes | Yes |
| Ultra, verified | None | Yes, and a second one for Fable |
| Ultra, not yet verified | "A temporary limit", which the CLI reports as a five-hour window | Yes, and a second one for Fable |
| Enterprise, usage-based | None | None |

The table follows Anthropic's help pages: [usage limits](https://support.claude.com/en/articles/11647753), the [Ultra plan](https://support.claude.com/en/articles/17728952-what-is-the-ultra-plan), the [Team plan](https://support.claude.com/en/articles/9266767-what-is-the-team-plan), and the [Enterprise plan](https://support.claude.com/en/articles/9797531-what-is-the-enterprise-plan), read on December 10, 2026. "Verified Ultra accounts don't have a five-hour limit." Anthropic verifies an Ultra account on its own, and removes the temporary limit when it does. A seat-based Enterprise plan has usage limits that those pages do not name. Only the two Ultra accounts were checked live.

Claude Code 2.1.341 answered this shape for a verified Ultra account in a read-only check on December 10, 2026. Values here are illustrative:

```json
{"rate_limits_available":true,"rate_limits":{"five_hour":null,"seven_day":{"utilization":99,"resets_at":"2026-12-12T23:59:59Z"},
	"limits":[
		{"kind":"weekly_all","group":"weekly","percent":99,"resets_at":"2026-12-12T23:59:59Z","scope":null},
		{"kind":"weekly_scoped","group":"weekly","percent":100,"resets_at":"2026-12-12T23:59:59Z","scope":{"model":{"display_name":"Fable"}}}],
	"extra_usage":{"is_enabled":false,"monthly_limit":null,"used_credits":null,"currency":null}}}
```

The second Ultra account still has the temporary limit. It answered the same shape with a five-hour window: `five_hour` held a `utilization`, and `limits` opened with a `session` entry. The app last read a five-hour window for the verified account on October 30, 2026, the day Max 20x became Ultra.

The answer maps to readings by these rules:

- `rate_limits_available` must be a boolean. `false` marks the five-hour window, the weekly window, and both extra usage readings unavailable, so they keep their last-good values.
- A non-empty `limits` list is the only source of windows. `session` is `allowance.five-hour`, "5 hours". `weekly_all` is `allowance.weekly`, "Weekly". `weekly_scoped` is a model window labeled with `scope.model.display_name`, such as "Fable". Any other `kind` is its own window.
- A five-hour or weekly window that `limits` leaves out is unsupported, so the app hides it and its last reading.
- Without `limits`, the source reads `five_hour`, `seven_day`, `model_scoped`, and every other field that holds a `utilization`. A `null` `five_hour` or `seven_day` is unsupported. A missing one reads as an invalid response and keeps its last-good value.
- A model window or other named window that an answer stops listing has ended.

The source does not read these fields. Claude's own usage page, **Settings > Usage**, draws rows from them that Agent Meter does not show:

| Field | What it holds | On Claude's usage page |
| --- | --- | --- |
| `seven_day_breakdown.rows` | The weekly limit split by product: Claude Code, Chats, Cowork, and Other | The "Claude Code" row under "This week" |
| `weekly_scoped_shares` | A model limit's share of the weekly limit | "Up to 50% of your weekly limit" |
| `spend` | The usage credits used. Its `limit`, `cap`, `balance`, and `auto_reload` were `null` with usage credits off | The "Usage credits" section. [Extra usage](#claude-extra-usage) comes from `extra_usage` alone, and `CLIUsageSourceTests` checks that `spend` reports no money |
| `severity` and `meter` | Claude's warning level for each limit, and the thresholds behind it | Not confirmed |
| `is_active` | A flag on each limit. Its meaning is not established | Not confirmed |

With usage credits off, `pace` was `null`. The answer held nothing for the page's pace line, its "Limit resets", or its monthly spend limit.

### Grok source

Grok's plan limits come from the Grok CLI's own agent. `GrokUsageSource` (`grok.agent-billing.v1`) runs `grok agent --no-leader stdio` once per collection, every five minutes. `--no-leader` starts a fresh agent instead of joining the shared leader daemon. Agent Meter sends the Agent Client Protocol (ACP) JSON-RPC `initialize`, then the extension methods `_x.ai/billing` and `_x.ai/auth/info`. It reads the answers and lets the process exit.

The Grok CLI makes the billing request with its own login. Agent Meter never reads `~/.grok/auth.json` and never calls an xAI billing or account endpoint itself (the only direct xAI request is the public status RSS feed when Service status is enabled).

Grok CLI 1.0.92 answered this shape in a live check on November 23, 2026, shortened here:

```json
{"config":{"creditUsagePercent":75.0,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"…","end":"…"},"isUnifiedBillingUser":true},"subscription_tier":"SuperGrok"}
```

The answer maps to readings by these rules:

- A weekly period becomes `allowance.weekly`, a 10,080-minute window that resets at the period's end.
- A monthly or other period becomes `allowance.period`, with no window length.
- A missing `currentPeriod`, as in the legacy billing shape, reports no window. It never reads as 0%.
- A missing `creditUsagePercent` beside a period means 0%, because proto3 JSON omits zero values.
- A malformed period or percent fails as an invalid response, and the last good reading stays.
- JSON-RPC error -32000, ACP's `auth_required`, is a confirmed sign-out. Any other error reads as unavailable.
- `config.prepaidBalance`, `{"val": <USD cents>}`, becomes `credits.balance`, a USD balance labeled "Prepaid balance". proto3 JSON omits a zero `val`, so `{}` is $0.
- A missing `prepaidBalance`, as in the legacy billing shape, or a top-level `on_demand_enabled` of `false`, reports no balance.
- A `prepaidBalance` that is not an object, or whose `val` is not a whole number of cents at or above 0, fails that metric alone as an invalid response. The window still reports.

The balance shape is pinned in xai-org/grok-build's [`billing.rs` at `2bdd1d6`](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-shell/src/extensions/billing.rs#L19-L109): "Remaining prepaid (purchased) credit balance, positive", "absent in the legacy billing shape", and `on_demand_enabled` "when `false`, the pager should hide on-demand controls". No live answer with a balance has been captured yet. xAI's [Additional Usage](https://docs.grok.com/x-subscription/extra-usage) page says "Additional Usage is paid from prepaid top-up credit", the usage past the weekly pool. It also says a monthly cap can stop Additional Usage "even when credit remains". The same struct carries `onDemandCap` and `onDemandUsed`, which may be that cap, but no captured answer shows them, so Agent Meter does not read them yet. A used-up Grok row with a fresh balance above zero reads "credits available" by the same rule as Codex.

When `isUnifiedBillingUser` is true, X Subscription shares one weekly pool across the Grok apps, Grok on X, and Grok Build. The plan is always `subscription_tier`, such as "SuperGrok". The detail nav shows it under the name. A monthly period has no window, so Limits lists it under Included usage. Unified billing adds the pool's name, X Subscription, which the Limits tab shows over the window. The answer names no X tier or price. Either way the window is labeled by its cadence: "Weekly", "Monthly", or "Plan period".

`x.ai/billing` is first-party. The official TUI's `/usage` reads it, and xai-org/grok-build defines it in `crates/codegen/xai-grok-shell/src/extensions/billing.rs`. It is not in the [public CLI reference](https://docs.x.ai/build/cli/reference), so it can change without notice.

Grok's account scope is the Grok home, `~/.grok` or `$GROK_HOME`. Switching accounts inside one home continues the same history.

The scope can't tell two Grok homes on one account apart, so each read also asks `_x.ai/auth/info` who is signed in. It names the principal and its team. Agent Meter reads only `principalId` and `teamId` and keeps a one-way SHA-256 hash of the two, the read's login. It never reads the email the answer also carries, and it never stores or logs either ID. The login is stored with the account's binding in `usage.sqlite`, beside the plan, so a relaunch knows it before the first read. It never reaches `usage.json`. Two Grok homes whose reads name the same login are one account, as two Claude Code or Codex homes are, and the later one is hidden as "Same account as" the first. See [Additional accounts](#additional-accounts).

A read names a login only when billing answered with limits in the same run, because the agent still names the principal of an expired login (`auth.rs` answers from `current_or_expired`). A billing answer with no limits in it, such as `{}`, an `auth/info` that errors or names no principal, a failed read, and a sign-out name none, and a home without a login matches no other. A read that names none clears the stored login. A failed read keeps the last one, as it keeps the plan. A sign-out drops it. An `auth/info` error never fails the read. Billing is asked first, so its limits still land.

Signed out, Grok's detail runs the browser sign-in. See [Sign-in](#sign-in).

`GrokLocalUsageSource` (`grok.local.v1`) reads completed turns in `~/.grok/sessions` every five minutes and groups them into local calendar days in the Mac's timezone (matching Claude Code and Codex). It provides this machine's token history and estimated USD cost, converted from 10 billion ticks per dollar. When a local source switches timezone, a complete scan replaces the superseded timezone series in SQLite while keeping the previous series intact if a read fails.

The overview row shows the weekly meter, titled "Weekly limit" as every provider's is. On unified billing the detail names the pool once, "X Subscription", over the line "Shared with the Grok apps, Grok on X, and Grok Build". The detail has Limits, Tokens, and Cost. Without a weekly window, such as when the CLI is missing or signed out with no last reading, Grok shows this Mac's token history. It never shows an empty or 0% bar.

Leftover rows from the retired source `grok.billing.v1`, which called a private billing endpoint, read as absent. `UsageDatabase.retiredSourceIDs` lists it, so an old reading never returns as a quota bar.

## Codex account configuration

Codex supports an absolute `CODEX_HOME` with file credentials and the default ChatGPT backend. Other selected profiles, stores, or backend overrides report unavailable.

## Claude Code

The signed-in [usage page](https://claude.ai/settings/usage), checked October 7, 2026, shows a separate weekly limit for Fable. It shows no Sonnet limit on this account.

Model-specific rows depend on the account, so derive their labels from the reported windows.

### Account identity

Agent Meter reads the account from the CLI, never from its login token. `claude auth status --json` must report `authMethod` `claude.ai` and `apiProvider` `firstParty`, plus `email`, `orgId`, and a `configDirectory` that matches the collector's home. That email and organization must match `oauthAccount` in `~/.claude.json`. Any mismatch makes the account unavailable.

Agent Meter doesn't run `security find-generic-password`, doesn't read `~/.claude/.credentials.json`, and doesn't refresh tokens. It also doesn't call `api.anthropic.com/api/oauth/profile`. The CLI refreshes and uses its own login.

Usage still comes from the `get_usage` control request on a `claude -p` stream-json session. Collection checks that the session's `init` response reports the same `account.email` and `apiProvider` `firstParty`. It resolves the account again after the read, and a changed account counts as a sign-out.

### Browser sign-in

**Sign in to Claude** runs `claude auth login --claudeai` with the same executable, configuration, and login user as collection. A CLI that already reports a login is left alone.

Claude Code 2.1.299 opens the browser itself. Without a terminal it also prints a fallback URL on stdout, "If the browser didn't open, visit:", and a "Paste code here if prompted >" line, every time, even when the browser opens.

The printed URL is the manual flow's. It is on `claude.com`, or a short link on `claude.ai` from Claude Code 2.1.337, and ends at a code to paste. Agent Meter never opens it unasked. It shows the page only behind "Sign in with a code instead", with a field for the code (see [Sign-in pages](#sign-in-pages)).

A code you paste goes to the CLI's stdin and nowhere else. Agent Meter keeps no copy and never logs it. It sends the code only after a local check that, trimmed, it holds one `#` with text on both sides and only printable characters with no spaces. That is the `code#state` shape. Anything else stays in the field, unsent.

Claude Code 2.1.299 answers a line without a `#` with "Invalid code" on stderr and keeps waiting. Agent Meter shows that as a code turned down and lets you paste again. A well-formed code that is wrong makes the CLI exit 1 ("Login failed: Request failed with status code 400"). The sign-in then ends with "That code didn’t work. Each sign-in gives a new code." and Try again.

The sign-in stops after 10 minutes, when you cancel it, or when a collection reads the account because it signed in elsewhere. Quitting Agent Meter stops it too, and the app exits only after the CLI is reaped.

Exit 0 only means the CLI finished; the next collection decides whether the account is readable.

### Account configuration

Collection reads only the default claude.ai login, so a variable that selects another credential, account, endpoint, or provider, such as `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`, makes the account unavailable, while the session variables Claude Code exports to its own shells, such as `CLAUDE_CODE_SESSION_ID`, are ignored. `CLAUDE_SECURESTORAGE_CONFIG_DIR`, even empty, and a nonempty `CLAUDE_CODE_CUSTOM_OAUTH_URL` move where the login is kept. Each additional account runs with them unset. When Agent Meter starts with either one, the default account reads as unavailable, with no sign-in and no readings, because `claude` in that shell reads a login Agent Meter doesn't. A variable that selects another credential does the same to the default account. Additional accounts never see it, because each CLI gets only the [retained environment](#executables-and-retained-environment), so their sign-in and "Add account…" still work. See [Sign-in](#sign-in).

A set `CLAUDE_CONFIG_DIR` selects its own login. Claude Code 2.1.337 names its keychain item `Claude Code-credentials` when the variable is unset. When the variable is set, the name ends with the first 8 hex digits of the SHA-256 of the variable's exact value. The folder's account record then lives in `<folder>/.claude.json`, not `~/.claude.json`. The collector reads that record, and checks that `claude auth status --json` reports the same `configDirectory`. It never reads the keychain item.

The hash covers the exact string, so `~/.claude` set explicitly is a different login from the unset default. When Agent Meter starts with `CLAUDE_CONFIG_DIR` set, the default account keeps that exact value, even when it names `~/.claude`. It is then the login `claude` reads in the shell that started the app. Otherwise `~/.claude` runs with the variable unset. Each additional Claude Code account runs with the variable set to its folder's path.

### Local history labels

Label local history "Token usage" with a visible "This machine" scope. Keep it in Tokens, separate from Limits. Estimated cost belongs in Cost.

The web UI's usage split by product is not a token total.

## Sign-in

A signed-out Claude Code, Codex, Grok, or Antigravity screen starts that tool's own login. Every CLI uses the executable, configuration directory, and login user used by its collector. The [environment rules](#acp-and-source-stability) keep the login where the next collection reads it.

The [accepted design](design/accepted-design.md#account-recovery) defines the recovery block and its copy.

| Provider | Tool name | The button runs | Run in Terminal yourself |
| --- | --- | --- | --- |
| Claude Code | Claude | `claude auth login --claudeai` | `claude auth login` |
| Codex | Codex | `codex login` | `codex login` |
| Grok | Grok | `grok login --oauth` | `grok login --oauth` |
| Antigravity | Antigravity | `agy login` | `agy login` |

Antigravity CLI 1.5.28 added `agy login`, and Agent Meter runs the unmodified CLI through that command. On 1.5.27 the command exits 2 with `Error: unexpected argument "login".` on stderr. The sign-in reads that line, so the detail says signing in needs 1.5.28 or later and to run `agy update` first. Any other failed exit is a sign-in that couldn't finish. The `usage` read still needs only 1.5.22.

Recovery copy names the command to run yourself only for a provider row or a tool's default home, and only when Agent Meter started with none of that tool's login variables set: its home variable, or one the table below pins unset. A bare command in a shell signs in to the login `HOME` selects, so an additional account's copy, or any account's when Agent Meter started with such a variable, says only what happened and leaves the step to its Try again button.

Each CLI runs with the variables that pick its login set or unset, from one list per tool. Collection and sign-in use the same list.

| Provider | Variables every run pins | Source |
| --- | --- | --- |
| Claude Code | `CLAUDE_CONFIG_DIR`, or `HOME` when it is unset; `ANTHROPIC_CONFIG_DIR` inside added homes. `CLAUDE_SECURESTORAGE_CONFIG_DIR` and `CLAUDE_CODE_CUSTOM_OAUTH_URL`, unset. `USER`, set to the login user | Claude Code 2.1.337's bundle: the keychain item's name (`VX`), its account (`uW`), and the folder `.claude.json` is in |
| Codex | `CODEX_HOME`, or `HOME` when it is unset | [`home-dir/src/lib.rs`](https://github.com/openai/codex/blob/38e42cdb210b6cfed3ff89728ae419492c33baf6/codex-rs/utils/home-dir/src/lib.rs#L13-L18) |
| Grok | `GROK_HOME`, or `HOME` when it is unset. `GROK_AUTH_PATH`, unset | [`xai-dirs/src/lib.rs`](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-dirs/src/lib.rs#L49-L58) and [`storage.rs`](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-login/src/storage.rs#L44-L56) |

xAI's CLI saves its login to a nonempty `GROK_AUTH_PATH` before `GROK_HOME`. When Agent Meter was opened with it set, every new Grok folder would use that one login, so Grok's "Add account…" is off. Claude Code's `CLAUDE_SECURESTORAGE_CONFIG_DIR` and `CLAUDE_CODE_CUSTOM_OAUTH_URL` hold Add back the same way. They also make Claude Code's default account unavailable, as [Account configuration](#account-configuration) says.

### Additional accounts

Claude Code, Codex, and Grok each keep their login in a home folder that one variable selects:

| Provider | Variable | Default home | Folder "Add account…" makes | Login check before a failed add's folder is deleted |
| --- | --- | --- | --- | --- |
| Claude Code | `CLAUDE_CONFIG_DIR` | `~/.claude`, with the variable unset unless Agent Meter started with it set | `~/.claude-2` and up | `claude auth status --json` with that folder's variable, because the login is in the keychain |
| Codex | `CODEX_HOME` | `~/.codex` | `~/.codex-2` and up | `auth.json` exists |
| Grok | `GROK_HOME` | `~/.grok` | `~/.grok-2` and up | The folder's agent answers billing. Only `auth_required` with the message for no stored login counts as none. The sign-in leaves an `auth.json` as soon as it starts (Grok 1.0.106), so the file says nothing |

Before deleting a failed add's folder, Agent Meter never reads a login file's contents. Codex's cleanup check only tests whether `auth.json` exists. Only a check that finds no login lets the folder go. A missing CLI, a status it can't read, or a file it can't look for keeps the folder and its account.

Each additional home has its own account source and local source, built as the default's are with the variable set to the home. A Grok home's local history gets its own connection, since the default keeps `grok-local`.

Each tool adds an account through browser sign-in. Because `grok login --oauth` clears the folder's login before opening the browser, Agent Meter adds a Grok account only in a new, empty folder while no other Grok sign-in is running.

Before any Grok sign-in, Agent Meter asks the folder's agent for billing. It starts sign-in only if billing returns `auth_required` with the exact message "Authentication required to fetch billing data". A company login can return the same code with a message that starts with "Billing data requires auth with grok.com" ([`auth_gate.rs`](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-shell/src/extensions/auth_gate.rs#L5-L18), messages in `extensions/billing.rs`). The `_x.ai/auth/info` response cannot distinguish these cases because an external login sets no profile field (`xai-grok-login/src/external_auth.rs`).

For any other `auth_required` message, even an unknown one, Agent Meter keeps the login and reports that it cannot read limits. Skipping a valid sign-in costs a terminal command. Starting one by mistake erases a login. If a login has returned since the last read, Agent Meter reads it instead.

Once the CLI finishes, the row reads "Checking account…" while the app reads the new account's limits once. A new account that turns out to be one another row already shows stays, with its name and folder, hidden as "Same account as" that row. Claude Code, Codex, and Grok all work this way, and a Grok folder registered with "Use existing folder…" or signed in again later is held hidden the same way. Grok's match comes from the login each read stores, as [Grok source](#grok-source) says. A hidden Grok home is still read, so once it signs in to another account it shows again. Agent Meter never deletes a folder that holds a login.

A login that lands just as you press Cancel counts as finished, and the app reads it the same way.

### One Codex or Grok sign-in at a time

Codex's login server asks whatever already listens on port 1455 to cancel, with `GET /cancel`, before it binds. Two Codex homes signing in at once therefore cancel each other, and so does a `codex login` in Terminal. Codex also signs the home out before it starts (`login_with_chatgpt` runs `logout_with_revoke` on that `CODEX_HOME`). Both behaviors come from the rust-v0.162.1 source.

While one Codex sign-in waits, or while "Add account…" is making the folder whose sign-in starts next, every other Codex Sign in is disabled. Grok works the same way, because a second Grok sign-in opens a second browser page and either could finish. A held-back Sign in reads "Another Grok sign-in is waiting". Other tools never wait on Codex or Grok.

Antigravity has no additional accounts, so it has one row, and a row never starts a second sign-in while its first waits. It needs no hold. Two runs of `agy login` 1.5.29 listened on different localhost ports, as [Sign-in evidence](#sign-in-evidence) says. Whether an `agy login` in Terminal at the same time ends the one in the app isn't known.

### Executables and retained environment

| Provider | Kept beyond the base set | Found in |
| --- | --- | --- |
| Claude Code | `CLAUDE_CONFIG_DIR` (and `ANTHROPIC_CONFIG_DIR` for added homes) | The shared search below |
| Codex | `CODEX_HOME` | The shared search below, then Codex's native binary inside an npm install |
| Grok | `GROK_HOME` | The shared search below |
| Antigravity | None (sets `AGY_CLI_DISABLE_AUTO_UPDATE=true`) | The shared search below |

Every CLI is searched for the same way, in this order:

1. The app's own `PATH`. Launched from Finder or at login, that is launchd's short default.
2. The installers' folders: `~/.local/bin`, `~/.grok/bin`, `~/.claude/local`, `~/.claude/bin`, volta, bun, pnpm, `~/.npm-global/bin`, mise and asdf shims, then Homebrew, `/usr/local/bin`, and `/usr/bin`.
3. npm installs under nvm, newest Node first.
4. The `PATH` the user's login shell builds. Agent Meter runs `$SHELL -ilc` once per launch with stdin closed and Oh My Zsh's update check off, reads `PATH` from between two markers, and gives up after 5 seconds. The shell gets only the variables a CLI gets, listed under [Process environment](#process-environment).

A CLI none of these finds reads "Install the CLI to track", or "CLI not installed" where that won't fit, in gray, with the provider's name dimmed and the dashed meter of a row that reports nothing. It's gray, not red, because it may simply be a tool the user doesn't use. An outdated CLI reads "CLI needs an update" the same way. The detail names the CLI and where Agent Meter looked, then links the vendor's install guide, or offers the update command to copy. A CLI that was found but fails to launch reads "Unavailable · retrying" instead, so "not installed" means only that no CLI was found.

### Sign-in pages

The app runs each CLI without a terminal. It reads both output streams only for the first `https` URL on that provider's sign-in host, and keeps it with the waiting sign-in. CLI output is untrusted, so a URL on any other host, or one that names a user or a port, is never shown or opened. Each CLI opens the browser itself, so Agent Meter never opens the page on its own. Opening it would add a second tab.

| Provider | Sign-in host | Agent Meter opens it | Evidence |
| --- | --- | --- | --- |
| Claude Code | `claude.com`, `claude.ai` | No. Offered behind “Sign in with a code instead” | Claude Code 2.1.299 without a terminal prints `https://claude.com/cai/oauth/authorize?code=true&…` with redirect `platform.claude.com/oauth/code/callback`, which ends at a code. Claude Code 2.1.337 shortens that link to `https://claude.ai/oauth/authorize?…` (`Jkt` in its bundle). It opens the automatic localhost-redirect page itself |
| Codex | `auth.openai.com` | No | `codex-rs/login/src/server.rs` builds `{issuer}/oauth/authorize` on `https://auth.openai.com` and calls `webbrowser::open` with no terminal check |
| Grok | `auth.x.ai`, `accounts.x.ai` | No | grok-build's `xai-grok-login` opens the issuer's authorize endpoint on `auth.x.ai` itself and prints it to stderr under "Open this URL to sign in:". With stdin closed it skips its paste prompt and waits up to 10 minutes. It prints "Signed in as" and an email when done, which Agent Meter never keeps or shows |
| Antigravity | `accounts.google.com` | No | Antigravity CLI 1.5.29 without a terminal opens the browser itself, prints an `accounts.google.com` link whose redirect is on localhost, and waits. Cancel stops it with SIGTERM, and it prints "Error: login cancelled" and exits 1. Agent Meter asked it to stop, so that reads as cancelled, not failed |

### Terminal-only flows

Agent Meter writes to a CLI's stdin only for a code you paste on Claude Code's code page. Grok's and Antigravity's sign-ins run with stdin closed. Every other flow that needs input finishes in Terminal.

Codex's `--device-auth` needs no pasted code, because you type the code it shows into the browser. It is beta and off by default, so Agent Meter doesn't use it.

Exit 0 only means the CLI finished. The sign-in counts once the next collection reads the account.

### Sign-in evidence

The installed help for Codex 0.160.1 and Grok 1.0.106 confirms these commands and flags. Grok's `--oauth` forces the browser login over device-code sign-in. None of these sign-ins has been run against a real account from the app yet. Antigravity's `agy login` was observed with CLI 1.5.27 and 1.5.29 on December 11, 2026, outside the app.

The same day, a test drove Agent Meter's own sign-in twice against `agy login` 1.5.29, each time in a temporary HOME with no login and with the browser blocked. Both times the CLI printed an accounts.google.com page whose redirect named a localhost port, and the CLI was listening on that port. The two runs used different ports. In the first run, opening the page in a headless browser reached Google's sign-in page for Google Antigravity. Cancel then ended the CLI, one read followed, and it still read signed out, so no login was saved. In the second run, the test sent the CLI's callback the `access_denied` answer Google sends when you cancel on its page. The CLI answered "Sign-in was not completed.", exited within a second, and the app's sign-in ended as failed. No sign-in was finished, so a login landing after Google's page is still unobserved.

On October 14, 2026, Claude Code 2.1.299 was run without a terminal in an empty temporary HOME, with the browser blocked. The Codex port behavior comes from the rust-v0.162.1 source.

## Estimated cost

Claude Code and Codex each add an "Estimated cost · This machine" series beside their local token series. Its caption reads "at API rates", and adds "92% of tokens priced" (or "<1% of tokens priced" for a positive sliver under 1%, never "0% of tokens priced") while some of the range's tokens have no price. Positive totals and day values below one cent read "<$0.01" rather than rounding to "$0.00".

It is an API-equivalent value, not your bill. A subscription, a discount, or included usage changes what you actually pay.

### Rates

Agent Meter prices each completed response or turn at the model's USD list rates per million tokens.

Uncached input, output, cache reads, and cache writes each use their own rate. A cache rate the snapshot omits uses the input rate. Single-request events (Claude assistant responses and Codex `token_usage_record` responses) apply context-length tiers when models.dev defines them (such as OpenAI's >272k tier or Claude Haiku 5.5's >100k tier), based on the request's total input tokens including cache. Multi-response aggregates stay on base rates.

### Claude cache writes

Claude reports `input_tokens`, `cache_read_input_tokens`, and `cache_creation_input_tokens` separately, and `message.model` names the model. `cache_creation_input_tokens` is the sum of `cache_creation.ephemeral_5m_input_tokens` and `ephemeral_1h_input_tokens`.

Anthropic's [pricing table](https://platform.claude.com/docs/en/about-claude/pricing) (checked December 30, 2026) bills 5-minute cache writes at 1.25× and 1-hour cache writes at 2× the active input rate. 5-minute writes use the snapshot's `cache_write` rate, and 1-hour writes use twice the active input rate, which models.dev does not list.

On the checked machine's last 30 days, 1-hour writes were 106.9M of 297.2M cache-write tokens, and pricing them as 5-minute writes undercounted the estimate by 6.7%.

### Codex categories

Codex `input_tokens` already include `cached_input_tokens`, and `output_tokens` include reasoning, as in Codex 0.160.1's `TokenUsage::non_cached_input`. `cache_write_input_tokens` also comes from the Responses API's `input_tokens_details`, so it is inside `input_tokens` too and uses the cache-write rate. Uncached input is what remains.

When a session writes top-level `token_usage_record` entries, Agent Meter reads each per-response `usage`, `model`, `response_id`, and `timestamp` directly, capturing compaction responses and aborted turns without double-counting cumulative `task_complete` records. Older sessions without `token_usage_record` fall back to `turn_context` + `token_count` cumulative deltas flushed on `task_complete` and `turn_aborted`.

For legacy cumulative sessions, a context-window reset (`fill_to_context_window`) zeroes the counters. The scan then ignores the session's totals until their sum passes the old high point, so the old and new deltas both undercount the tokens used since the reset. Past that point, a category still below its old value adds nothing, so the per-category sum can then exceed the old single delta.

### Unmodeled pricing

Subscriptions, discounts, batch pricing, fast/priority service tiers, regional data-residency premiums (1.1×), OpenAI 12-hour cache writes (2.5×), and Claude compaction or advisor `usage.iterations` are not modeled.

### Missing prices and revisions

A day whose tokens all come from unpriced models has no reported cost value, so it reads as missing, never as $0, and chart tooltips label it "unpriced" rather than "no data". A completed day scan with a valid pricing snapshot replaces any older estimate for that day with explicit unpriced coverage.

The stored revision prevents older results from restoring it. An incomplete scan preserves the last-good estimate for unread days and withholds quiet-$0 or all-unpriced rows at or before an incomplete file. Days with priced tokens still write with `scanComplete: false` (so complete records stay protected) rather than freezing Cost updates, and days strictly after every incomplete file update normally.

A day without tokens and a known zero-rate model remain recorded $0 values. In the UI, a legacy recorded $0 without pricing coverage while the companion token series is positive reads as "unpriced", and a stale zero-coverage `(0, 0)` row beside positive companion tokens hides the headline rather than printing a false "$0.00".

### Pricing coverage and model lookup

A model the catalog does not list is unpriced. Its tokens are counted, never guessed.

Each day's cost record carries `PricingCoverage`, its priced and unpriced token counts, and `RecordedTotal.pricing` sums them over all days in a range (including explicitly unpriced missing days). Its `pricedShare` is priced tokens over all tokens. `ModelPricing` in `AgentTrayCore` owns the lookup:

1. Lowercase and trim the id, and drop a bracketed variant such as `[1m]`.
2. Use an exact match under the provider: `anthropic` for Claude Code, `openai` for Codex.
3. Otherwise use an explicit alias. Each alias cites the provider's price for the transcript's id. Dates and other suffixes are never stripped generically.

### Bundled snapshot and live refresh

The bundled fallback prices come from `Sources/AgentTrayCore/Resources/model-pricing.json`. It is a pruned [models.dev](https://models.dev) snapshot with only the `anthropic` and `openai` providers and only their rate and context-tier fields.

Its header records the source, the `dev` branch commit when fetched, the fetch date, and the MIT license. The site does not say which commit built `api.json`, so the commit is the closest record.

At runtime, `ModelPricingCatalog` refreshes `https://models.dev/api.json` with an ephemeral session (no cookies, no credentials, no redirects, 32 MiB cap, 20-second timeout) using `If-None-Match` ETag validation on a 24-hour TTL, with a 15-minute cooldown when a local scan sees a previously unchecked unlisted real model (each checked model ID is skipped until the 24-hour TTL resets or rates change) and a 5-minute cooldown on manual Refresh. A remote payload is accepted only when both `anthropic` and `openai` pass plausibility validation against the bundled baseline; accepted rates merge over the active catalog so upstream removals never drop historical models, and the pruned result is cached atomically at mode `0600` in `model-pricing-cache.json` beside `usage.sqlite`. Shipping a newer bundled snapshot commit supersedes an older cache. When updated rates arrive, local transcript collectors re-price immediately from their in-memory caches. Network failures keep the last valid rates silently. Tests and offline stores use `ModelPricingCatalog.offline`.

Run `./scripts/update-model-pricing.sh` to refresh the bundled snapshot, then review the diff and run the tests. The app reads the snapshot from `AgentTray_AgentTrayCore.bundle` in its Resources.

A missing, unreadable, or invalid snapshot withholds cost updates while token collection continues, preserving last-good estimates. A valid snapshot without a matching model instead establishes unpriced tokens. `./scripts/verify.sh` checks that the packaged app contains the bundle.

### Grok cost

Grok's estimated cost is the Grok CLI's own figure from its transcripts, not this snapshot, so its chart has no "at API rates" caption. Completed turn deduplication prefers `_meta.eventId` over `prompt_id` so restarted prompt counters in one session do not collide, while forked turns still deduplicate by prompt and totals fingerprint.

## Usage pages

Each detail screen's open-page button goes to the page that shows the same numbers, checked signed in on October 8, 2026:

| Provider | Page | Shows |
| --- | --- | --- |
| Claude Code | `https://claude.ai/settings/usage` | Session, weekly, and model windows with reset times |
| Codex | `https://chatgpt.com/settings/usage?tab=overview` | Weekly limit, credits, available resets. The old `/codex/settings/usage` path redirects home |
| Grok | `https://grok.com/?_s=usage` | Weekly SuperGrok limit and reset |
| Antigravity | None | No web usage page exists, so the button is hidden |

## `usage.json` export

`UsageExportFile` writes `~/.agent-usage/usage.json` for bots and scripts that must not open the app's SQLite database or call a provider. It is a one-way projection of the snapshots the app publishes. The app never reads the file back.

### Writes

- After each sampler pass, when the snapshots changed, the sampler writes the file from the same snapshots it publishes. Under normal operation the file and the panel agree; after a sign-out, an in-memory cache in `UsageExportFile` can keep the last good windows beside `status: "signed_out"` even after the panel clears them.
- Each write goes to a temporary file in the same folder, mode `0600`, renamed over the old file. A reader never sees a partial file.
- The folder `~/.agent-usage` is forced to `0700` on every write.
- A failed write is logged. The next publish tries again.

### Schema 1

| Field | Value |
| --- | --- |
| `schema_version` | `1` |
| `writer` | `"agent-tray"` |
| `written_at` | When this file was written |
| `providers` | Exactly `claude`, `codex`, and `grok`. Antigravity stays out of schema 1 |

Each provider entry has these fields:

| Field | Value |
| --- | --- |
| `source` | The read path, as a fixed string. See the table below |
| `read_at` | The oldest reading time among the written windows. It is never the write time, and it is `null` with no windows |
| `status` | `ok`, `unavailable`, `signed_out`, or `error` |
| `plan` | The shared pool's name when the plan draws from one, such as "X Subscription". Otherwise the provider's plan code, such as `max_20x` or `pro`, or the provider's own name when it sends no code, such as "SuperGrok". `null` when unknown. Match on this field. `plan_name` is the one to show |
| `plan_name` | The plan as the provider names it. The detail nav shows it under the account's name, such as "Claude Ultra" or "ChatGPT Pro 200". Left out when the plan has no known name |
| `windows` | The windows from the source's last successful read |
| `error` | A short reason, present only when `status` isn't `ok` |

Each window has these fields:

| Field | Value |
| --- | --- |
| `id` | A stable id. See the table below |
| `label` | The label the app shows |
| `window_minutes` | The window length, or `null` when the provider names none |
| `used_percent` | 0 to 100, rounded to one decimal |
| `resets_at` | The reset time, or `null` |

Every time is ISO 8601 in UTC, such as `2026-11-28T23:59:59+00:00`.

| Provider | `source` | Window ids |
| --- | --- | --- |
| `claude` | `claude get_usage (stream-json control request)` | `five_hour`, `seven_day`, and `weekly_<model>` with the label "Weekly <Model>". Any other window uses its label as a lowercase slug |
| `codex` | `codex app-server account/rateLimits/read` | `codex.<minutes>`, such as `codex.10080`. An additional limit is `<limit name slug>.<minutes>` |
| `grok` | `grok agent stdio x.ai/billing (ACP extension)` | `grok.10080`, labeled "Weekly", with `plan` "X Subscription" on unified billing. A monthly or other period is `grok.<label slug>` |

### Status and failures

| Source failure | `status` |
| --- | --- |
| None | `ok` |
| Signed out | `signed_out` |
| CLI not installed, outdated, or unavailable | `unavailable` |
| Permission denied, timed out, or invalid response | `error` |

A provider the app hasn't read yet is `unavailable` with no windows.

A window the provider doesn't report is left out. It is never written as 0%.

On a failed read, the last good windows stay in the file with their original `read_at`, and `status` names the failure. This holds for a sign-out too while the app keeps running: a sign-out detaches the account in SQLite so the windows leave the panel snapshot, while `UsageExportFile` retains the last good windows in memory beside `signed_out` until relaunch. The plan does not stay. `plan` and `plan_name` come only from the account's stored binding, so after a sign-out, or when another account's first read fails, `plan` is `null` and `plan_name` is left out.

### Scope and privacy

The file exports only each provider's default-home login: `~/.claude`, `~/.codex`, and `~/.grok`, or the folder that `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, or `GROK_HOME` names. Additional accounts of every tool are left out, because schema 1 has no field to tell two accounts of one tool apart.

The file holds no email, account ID, token, cost, or prompt.

On November 23, 2026, the file matched independent reads of all three providers exactly.

## Chart rules

### 1. Quota observations

Save timestamped quota observations while the app runs. A successful unchanged poll counts as coverage.

Preserve resets and gaps.

A reading starts a new segment when its used percent falls more than one point below the previous reading's, or its reset time moves more than 60 seconds (or transitions between present and absent). Whole-point providers can dip by one point from rounding, while a reset falls much further.

A reading more than the source's stale interval after the previous one also starts a segment. A failed poll is kept as an observation but does not split the readings around it. `UsageDatabase.quotaHistory` owns the rule.

The quota chart draws its own gaps from the sampling cadence. It joins a gap's two readings with dots only when both report the same reset instant within 60 seconds and the same window duration, both come before that reset, and no reset was detected between them.

Every other gap stays "no data". A matching reset instant is evidence that the provider reported one window for both readings.

It says nothing about use between them, so the dots report no use and no values, and selection never stops on them.

### 2. History sources

Build history from provider daily records or account events first. When you use local activity records, label the chart as covering this machine only.

### 3. Selected-time values

Show selected-time values only when a real series exists. Otherwise, show the summary and the accepted no-data state.

### 4. Aggregation and provider shares

Aggregate only values with matching units, currency, periods, and coverage. Deduplicate accounts and resellers.

An allowance percentage cannot become a request count or a dollar amount. Provider token shares are the one relaxation.

Each provider's total sums the days it recorded in the range in the same unit, partial days included, so coverage differs by provider and the view shows each provider's recorded days. A provider with no record in the range is left out.

[`ProviderShares`](../Sources/AgentTrayCore/ProviderShares.swift) owns the rule. Only the first series per provider with the anchor's token metric counts. Shares require a recorded day for the anchor and at least one other provider, and a positive combined total.

## Quota history

`QuotaHistory` owns the chart domain, estimate, and Last window value. Reset segmentation and dotted connections follow [chart rule 1](#chart-rules).

### Chart domain

For a window of at most a week, the domain runs from its opening to its reset when its reported reset is ahead of now by at most one window. A stale allowance keeps this domain, since its dimmed headline already marks the reading as old.

Readings before the opening still locate resets and gaps that cross into the domain, but are not selectable points. Otherwise the chart looks back from now over the window's length, capped at seven days, and ends at now. A five-hour window looks back five hours. An unknown duration uses seven days.

### Estimate

The estimate needs a fresh current reading and the current window's domain. Every window opens at 0% used, so its rate is the current use over the time since the window opened, its reset minus its duration. An unused or used-up window has no estimate: use must be above 0% and below 100%.

The overshoot is used × window ÷ elapsed − 100, in points.

| Overshoot | The estimate ends at | Percent left there |
| --- | --- | --- |
| Below 0 | The reset | 100 − used × window ÷ elapsed |
| 0 or above | The run-out, left × elapsed ÷ used after the current reading (capped at the reset) | 0 |

It waits until the greater of 30 minutes or a tenth of the window has elapsed, because early use says little about the rest. A five-hour window waits 30 minutes. A weekly window waits about 16.8 hours.

A run-out time is announced in steps of 5 minutes for a window of up to a day, and of one hour for a longer one. It always rounds down, to the start of the local hour for the longer window, so it never promises time the rate doesn't have. Announcing it needs both of these:

- The run-out is at least two steps after both the current reading and now.
- Replaying the window's readings in order since the latest reset turns the announcement on at an overshoot of at least 5 points (with two steps of lead), holds it while overshoot stays at or above 2 points, and turns it off below 2 points until a later reading reaches 5 again.

The rule reads recorded history and keeps no state of its own. When the current headline allowance is already 0% or 100% used, any cached estimate is suppressed immediately.

### Last window

The tile uses the last recorded reading from the window immediately before the current one. It requires a fresh current reading with a duration. With a reset time, the current window's opening is its reset minus its duration, and a reading that reports a reset within 60 seconds of that opening, taken before its own reset, is the last window's.

Codex windows start on first use, and a banked reset ends one early, so neither leaves such a reading. Then the reading just before the newest drop in use stands in, but only when the next reading came less than one window later. A longer gap could hide a whole unrecorded window. Without either, the tile is absent. A last window used up reads "All used".

The reading can precede the window's close by hours or days. Use after that reading is unknown, so the value is approximate.

## ACP and source stability

ACP registry data describes an agent's identity, installation, and discovery. It does not guarantee account limits or billing.

The Grok collector uses ACP only to reach the Grok CLI's own `_x.ai/billing` and `_x.ai/auth/info` extension methods. Those methods are xAI's, not part of ACP.

Session telemetry does not report account limits. In [T3 Code](architecture.md#t3-code-as-a-reference), `usage_update.used` measures how much of the context window is in use, and `size` gives its capacity. Neither measures subscription usage.

Read usage through each provider's own source. Never start a coding session or send a prompt only to read usage.

### Process environment

Spawned processes (`claude`, `codex app-server`, `grok agent`, `agy`, each sign-in, and the login shell asked for `PATH`) get only these variables. API keys and tokens in the app's environment never reach them. The login shell also gets `ZDOTDIR` and `DISABLE_AUTO_UPDATE=true` so zsh loads startup files without triggering Oh My Zsh update checks.

| Kind | Variables |
| --- | --- |
| Base | `PATH`, `HOME`, `TMPDIR`, `LANG`, `USER` (always the login user's name, never an inherited value) |
| Proxy and certificates | `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY`, `ALL_PROXY` and their lowercase forms, `SSL_CERT_FILE`, `SSL_CERT_DIR`, `REQUESTS_CA_BUNDLE`, `NODE_EXTRA_CA_CERTS`, `CODEX_CA_CERTIFICATE` |
| Locale | `LC_ALL`, `LC_CTYPE`, `LC_MESSAGES` |
| Login selection and tool flags | The home's variable (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, or `GROK_HOME`), `ANTHROPIC_CONFIG_DIR` for added Claude homes, and `AGY_CLI_DISABLE_AUTO_UPDATE=true` for `agy`. Variables that would pick another login stay unset, as [Sign-in](#sign-in) lists |

Claude Code picks its own keychain item by `$USER`. Without it, the CLI reports signed out while still signed in. Agent Meter itself reads no keychain.

### Claude extra usage

Claude Code 2.1.337's `get_usage` response schema defines `rate_limits.extra_usage` as optional overage spend for the billing period. An absent or null object clears both extra usage tiles.

- `used_credits` and `monthly_limit` are nullable integers in minor units of the optional `currency`, such as cents for USD. Agent Meter uses the currency's ISO 4217 minor digits unless the response includes an integer `decimal_places`.
- **Extra spent** shows `used_credits` when both the amount and currency are present, even if extra usage has since been disabled.
- **Extra left** shows the monthly limit minus the spend, floored at zero. A null spend counts as zero for this calculation. The tile requires a currency, a cap, and `is_enabled` set to true. Claude Code sets it to false when extra usage cannot cover sends.
- Claude Code displays a null monthly limit as “Unlimited”. Agent Meter omits the remaining budget in that case. Only a fresh, positive remaining amount lets a used-up row say “extra usage available”.

The nullable `utilization` field is a percentage. Agent Meter derives both money readings from the amounts. A malformed field fails only the readings that depend on it.

### Local transcript scans

Local transcript scans cover the longest chart range, 30 days. For Claude Code and Codex, scans read the newest files first, cap each pass at 1 GiB of new bytes (a started `.jsonl.zst` archive finishes even if its decoded size crosses the remaining pass budget), reuse unchanged files, resume growing files where the last pass stopped, reread files rewritten in place from the start, skip oversized (>1 MiB) non-usage lines (such as base64 user blobs, `api-request-blob`, `response_item`, `compacted`, and `event_msg` `item_completed`) without marking the scan incomplete, and mark a file incomplete only when an oversized usage-capable record or unterminated trailing line occurs. For Codex, scans also stream-decode compressed `.jsonl.zst` rollouts in `sessions` and `archived_sessions` via a vendored decode-only Zstandard v1.6.0 reader (8 MiB window limit), preferring a plain `.jsonl` sibling whenever both exist and marking any archive that fails to decode or cannot be opened unread so stored history stays intact. A day is reported only after every file that could hold its records has been read, so a first scan shows recent days first and fills older days on later passes.

For Grok, `GrokLocalUsageSource` enumerates `updates.jsonl` files in sorted path order, caps each file at 32 MiB, caches parsed 30-day records by inode/size/modification time, rereads changed files in full, and processes trailing data. When any file read or parse fails, Grok withholds daily batch replacements so existing stored daily totals stay intact.

Every local day, including today, is marked partial. Modern Codex sessions emit per-response `token_usage_record` entries counted immediately as each response lands; older sessions without response records fall back to counting turns on `task_complete` and `turn_aborted`.

Its `input_tokens` already include `cached_input_tokens`, so input plus output is the cache-inclusive total. Codex account buckets also remain partial because their reporting timezone and posting guarantees are unspecified.

Provider shares accept these partial days under chart rule 4.

### Collector stability

Claude's `get_usage` is experimental. Grok's `x.ai/billing` is not in the public CLI reference. Antigravity's `agy usage` is new in 1.5.22.

When you implement a collector, revalidate its schema, pagination, freshness, and permissions.

## Limits and caveats

- [Local activity](#local-transcript-scans) covers only records still on this Mac. [Codex account dates](#codex-source) can differ from local dates.
- [Estimated cost](#estimated-cost) uses API rates for Claude Code and Codex. [Grok](#grok-cost) supplies its own estimate. See [missing prices](#missing-prices-and-revisions) and [how to refresh model pricing](development.md#refresh-model-pricing).
- [Quota history](#quota-history) starts when Agent Meter runs. Scheduled sampling continues with the panel closed. Failed reads keep the last good value and timestamp. See [gaps in coverage](#1-quota-observations) and [Last window](#last-window).
- [Grok](#grok-source) and [Antigravity](#antigravity-source) track quota by home folder.

## Evidence

The October checks used T3 Code at `521f5b5` and these installed CLIs: Codex 0.160.1, Claude Code 2.1.292, and Grok 1.0.46. The Grok billing check on November 23, 2026, used Grok CLI 1.0.92. The Antigravity check on December 5, 2026, used Antigravity CLI 1.5.24 with a minimal environment, and a signed-out run with an empty HOME.

- [T3 usage documentation](https://github.com/pingdotgg/t3code/blob/521f5b5a5682b18f2d59cf95226fc203cd314240/docs/user/usage.md) explains account limits, local activity, and estimated cost.
- [Grok CLI reference](https://docs.x.ai/build/cli/reference) lists the public commands. It does not list `x.ai/billing`.

This page omits live balances, account identifiers, and raw records. The checks changed no billing or account settings.

The CLIs made routine writes to their own caches.
