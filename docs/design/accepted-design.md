# Accepted design contract

This page records the accepted UI decisions. The original explorations were created in Paper on the "Approved design" page (`p-2-0`).

A few accepted states live on the "Chart explorations" page (`p-A-0`) and are named where they apply. Replaced artboards live on the "Superseded" page (`p-B-1`) and are not part of the spec.

> This document and [Native theme](native-theme.md) are the active UI spec for contributors. Paper file references below record the original design explorations (last synced October 9, 2026, at token hash `87c7371a`).

> Earlier builds also read Cursor, Devin, Azure AI resources, and OpenCode. Their design specs live at tag `pre-provider-removal`. See [Retired providers](../architecture.md#retired-providers).

## Appearance and interaction

Build a native SwiftUI menu-bar app with Swift Charts. Use custom drawing for tiny glyphs and meters.

Use Canvas Option A. Neon is the default accent, with Teal, Blue, and Purple as alternatives.

Keep each accent recognizable in light and dark appearances, using contrast-safe ink and fill roles.

Label providers Claude Code, Codex, Grok, and Antigravity, using the active marks in [Provider artwork](assets/provider-marks/README.md).

Keep the unknown mini-chart and the dashed gaps. Unknown is not zero.

Use the label "no data."

Keep copy short. Values, dates, resource names, and plan variants in Paper are illustrative.

Reset times use the 24-hour clock Paper draws ("Thu 09:00", "14:20"). Row captions read "Weekly limit · resets in 14h" within a day and "Weekly limit · resets Thu 09:00" beyond it. Alone, the reset reads "Resets Thu 09:00". A caption never truncates at the panel width. A limit that has not started reads "Weekly limit · not started", then "Not started".

### Overview and favorites

Favorites are always visible. There is no toggle between providers and favorites.

The featured block shows the [featured limit](#menu-bar-item) in its provider's own units and detail visual. When the provider has no history, show its summary.

On first use, the provider whose [lead allowance](#lead-allowance-and-partial-limits) has the least left is starred once so the overview opens with a featured block. Removing it is permanent.

### Menu-bar item

The menu-bar item and the overview's featured block show one featured limit, chosen in Customize: [Automatic](#automatic-and-the-number), the default, or one pinned metric. Both read the same resolved reading, so they never disagree. The glyph choices are Meter, Arc, and Logo, plus a toggle for showing the number.

Every style takes one 18 × 16 slot, with the logo's 16 pt mark centered, so switching styles never moves the menu bar. The meter track is inset 1 pt from each side.

The featured block leads with the featured limit. Its header caption, headroom readout, and quota chart follow it, and the compact row shows the other window, which is also the meter's second bar. A model or other limit is captioned with its own name, such as "Fable". An allowance without a window leads the readout with no chart. Opening the featured block selects the same window, on the same account, in Limits.

A pin features that exact provider, account or resource, and metric, even when the provider is not a favorite. That provider then leaves the list below the featured block. A pin never switches to another metric, account, or provider:

- While its source is failing, it shows its last-good reading, dimmed as stale.
- When its account is signed out or no longer reports the metric, the featured block shows the provider's recovery state or "Not reporting", and the icon draws its missing state. Opening the featured block shows the same state on that account, never another window.
- When its account or resource is gone while others remain, the featured block and the detail it opens read "Not reporting", never a remaining account's recovery, and save no other account. The account chips stay: the pin's account comes first, selected, as the dashed "Pinned account · not reporting" chip, then the accounts that remain. Choosing one shows it and saves it as the provider's account, as a chip always does. The pin stays.

## Adaptations from the original Graphical theme

Agent Meter started from a [Graphical](https://graphicalui.com) theme export (**Untitled**) and adapted these details for native macOS:

- Inter and Geist Mono as the Paper font roles.
- Visible edges in dark appearance.
- Display tracking.
- Compact Select controls and options use the `xs` text role, matching Customize. Their menus reuse the accepted popover shadow.
- The compact coverage Popover also uses `xs` text and the accepted menu shadow. Tabs use neutral labels in both appearances, with a medium-weight selection and a 2 px underline.
- A shadow that approximates the system window shadow.
- These added roles: `usage-ink-neon`, `usage-ink-blue`, `usage-ink-purple`, `usage-fill-teal`, `usage-ink-teal`, and `usage-warning-edge`.

Paper's SVG gradient stops use literal values because of a Paper rendering limitation. Define the native values as named tokens.

Bundle Inter and Geist Mono (both SIL OFL 1.1) and register them lazily on first font lookup, so every machine renders the Paper type. System fonts remain the fallback if registration fails. Check proportional text, tabular digits, and the monospaced data roles in the real popover.

## Native adaptations

### Service status

Option B, "inline status", was chosen on October 12, 2026, from offscreen renders. Paper still draws the earlier Service status section on "Outage monitoring · proposal".

During an outage at a provider you use, the menu-bar glyph keeps its style and 18 × 16 slot but drops the template tint and draws in `Theme.Status.warningInk`. The ink follows the menu bar's appearance. The number beside it keeps the system color. VoiceOver adds the value "Service outage". Degraded service never changes the icon.

The overview has no Service status section. The affected provider's own row shows the state as a pill, option "B" of the pill renders, approved from offscreen renders. "Outage" is the solid `warning` fill, the icon's own color, with `neutral-9` ink that stays dark in both appearances. "Degraded" is the warning ink on a 12% `warning` wash, because degraded never tints the icon. The wash stays light enough to keep the light ink at 4.7:1. The pill uses the `label` role and never truncates.

In a row, the pill follows the name and the favorite star. When the whole name, the star, and the pill don't fit on one line, the pill moves to the start of the caption line instead, so the name never truncates for it. The caption then drops the window name first, "5-hour limit · ", and keeps the reset whole. A caption without a reset may truncate at its tail. The row opens the detail, so the pill there is not a button. Hovering it shows the vendor's summary. The featured block's header shows the same pill after the name. VoiceOver reads the state and the summary with the row.

The provider's detail puts the pill right after the name in the nav bar, with a small open-page glyph. It is a button that opens the vendor's status page. The name truncates before the pill does. Hover rings the pill in its own ink with the small theme curve, and a press washes the ink over the fill at once. Reduce Motion keeps both instant. VoiceOver reads it as "Open Codex status page", with the value "Degraded, " and the vendor's summary. The summary also shows on hover. There is no separate status line under the nav bar.

The nav bar is one row. Back, the 22 pt mark, the name with its pill, favorite, and open-page when the provider has a usage page all sit centered on the 28 pt buttons. The account's plan, then any resource chips, hang below the name and share its leading edge. The mark stays on the name row, so the row stays put whether they show or not. A long account name truncates and drops the provider, so hovering the name shows the full name, provider and account. VoiceOver's label stays the same. The layout was chosen from HTML mockups on Dec 10, option E. The Paper page "Detail header: mark + plan · proposal (Dec 9)" is outdated.

The account's plan hangs under the name in the detail nav, such as "Claude Ultra" or "ChatGPT Pro 200", in `caption` text in `neutral-7`. It shows on every detail tab, above any resource chips, and truncates at its tail. The mark stays on the name row and doesn't center against the plan. The plan never shares the name's row, because the status pill there never truncates and would push the plan out during an incident. Overview rows, the featured block, and the menu bar leave the plan out. A provider that names no plan, or a plan code the app has no name for, shows none and leaves no gap. A signed-out account has none either, since its last plan may no longer be its plan. VoiceOver reads the plan once, with the name, for example "Codex Personal, ChatGPT Pro 200 plan". The [provider data contract](../provider-data.md#plan-names) says where each name comes from.

The headroom readout doesn't show the plan. The number and "left" sit on the left. The reset, "Resets Sun 10:55", sits on the right over the countdown, "in 3d", and the countdown shares the number's baseline. An announced run-out takes the countdown's line, as [Quiet estimate](#quiet-estimate) describes. A limit with no reset keeps the same height.

All of these use only a status a check confirmed in the last 15 minutes, for providers you use. A retained outage older than that may be over, so it stops warning until a check confirms it again.

The Service status switch in Customize turns all of it off. It is on by default, because a warning you must opt into is missing when you need it. Off draws no tint and no words, and stops the status checks, so the app makes no status requests.

### Detail tabs

Every detail uses Limits, Tokens, and Cost, in that order, and hides a tab the provider does not report. One tab hides the bar.

Codex keeps Limits because it has quota windows, and Tokens and Cost because it has history.

Limits also stays while the source that reports the account's limits is failing and no last-good limit remains. It becomes the recovery state in [Account recovery](#account-recovery), and opens first when the account needs you.

### Automatic and the number

Automatic features the top favorite that has something to show. A favorite with allowances leads with its [lead allowance](#lead-allowance-and-partial-limits). A favorite that only reports values leads with its headline value and draws without a number: Logo shows its mark, and Meter and Arc show the dashed unbounded outline.

With no favorite to show, Automatic features the first provider with an allowance, on the icon and in the overview alike.

The number beside the icon is always a percent. Customize disables the number switch when the featured limit has none.

### Lead allowance and partial limits

An allowance is gating or partial. A gating allowance covers the account or its lead pool. Examples include Claude Code's and Codex's account windows, Antigravity's Gemini windows, and Grok's allowances. A partial allowance covers only some models or usage, such as Claude Code's Fable limit, a Codex additional limit, or Antigravity's Claude and GPT pool.

A provider leads with its tightest gating allowance. Only a provider that reports no gating allowance leads with the tightest of all. The overview row, the featured block, the menu-bar icon and its number, Automatic's title in Customize, the window Limits opens on, and the first-run star all follow this lead. A pin still features exactly its metric.

When a partial allowance is used up and the lead is not, the row's caption says so, because the lead's meter alone would hide it. The caption gives up the reset first, because the window's name says what the meter beside it measures: "Weekly limit · Fable at 0% · back Thu", then "Weekly limit · Fable at 0%", then "Weekly · Fable at 0%", then "Fable at 0% · back Thu", then "Fable at 0%". The short window name keeps the percent beside it from reading as the used-up limit's. The day is when the used-up limit is back, as an exhausted row names its own. Several used-up limits share one phrase in the meters' order, "Fable, Opus at 0%". A name cut for a narrow row is cut in the middle, so " at 0%", the news, always stays. When the lead is used up too, the row reads "Weekly limit · back Thu" and names no partial.

Under Automatic, the featured block's header caption reads "Weekly limit · Fable at 0%", or "Fable at 0%" when the name needs the room. VoiceOver reads "Fable at 0%" after the headroom. A pin names no other limit.

Partial limits that share a pool, the label before " · ", and report more than one window list as a pool. Antigravity's "Claude and GPT · 5 hours" and "Claude and GPT · Weekly" are one pool. A used-up pool reads by its name once. A lone model limit such as Fable is not a pool.

Antigravity meters its pools apart from Gemini's lead windows, so on a row its other pool is "other models", as in "5-hour limit · other models at 0%". The row's meter measures Gemini. [Antigravity](#antigravity) describes where each pool appears in Limits.

### Used-up rows say what still works

Proposed on the Paper page "Used-up rows, Antigravity, rounding · proposal (Dec 5)" (`p-M-0`), artboard A.

When the lead is used up, the row says when it's back and names what still works, if anything does. A limit with room "resets"; a used-up one is "back". "Reached" leaves the row, because the meter's 0% already says it. `ProviderModel.stillWorks` decides it in one place, the same way for every provider:

- A fresh credit balance above zero, in credits or in money, reads "credits available". OpenAI: "After you hit plan limits, usage draws from your credit balance." xAI pays for usage past Grok's weekly pool from prepaid credit, so a used-up Grok row with a prepaid balance reads the same.
- Claude's extra usage is billed monthly up to a cap you set, not prepaid, so it keeps Anthropic's name: "extra usage available" when enabled extra usage has a fresh, positive amount left under its cap. Uncapped extra usage reports no amount left and claims nothing.
- Without credits, a fresh banked reset reads "1 reset available", or "2 resets available". Credits come first because the provider spends them on its own. A reset needs you.
- Otherwise a provider that meters its pools apart from the lead, today only Antigravity, reads "other models available" while a pool has fresh room. Claude Code's and Codex's partial limits never count, because a used-up account window blocks them too.

Only fresh readings count, so a stale lead, balance, or pool never claims room.

The caption falls back longest first and never truncates: "Back Wed · credits available", then "Credits available". The day leads, beside the 0%, so it reads as the limit's return and not when the credits run out. With nothing to fall back on, the row reads "Weekly limit · back Tue", then "Back Tue". Within a day the return reads "back in 14h", and when that is too wide beside what still works, the clock time, "Back 20:55 · credits available", or the day once the reset passes midnight. "Back in 4h 59m · credits available" runs 190 pt, while every clock time with "credits available" or "1 reset available" fits, at 167.6 pt at most. Antigravity's "Back Wed · other models available" is wider than the row's 188 pt column, so its row shows "Other models available". The detail carries the rest: its headroom readout says when Gemini is back, and the pool sections in Limits carry each reset. Claude's "Back Wed · extra usage available" fits with about a point to spare, measured in Inter 12 pt for every weekday. Within a day, "Back in 14h · extra usage available" doesn't. A reset past midnight then reads "Back Wed · extra usage available", and a same-day one reads "Extra usage available", since only 27 clock times fit beside it. Antigravity's tail fits beside "Back Fri" and "Back Sat" only, and beside no clock time. With no reset time, a used-up row reads "Weekly limit".

Under Automatic, the featured header reads "Weekly limit · credits available", then "Credits available". VoiceOver adds ", weekly limit reached, credits available" after the headroom. Limits adds no line of its own: the detail header's usage-page button is where you buy credits or redeem a reset.

### Antigravity

Proposed on the same page, artboard B. Gemini's windows lead the full-width picker as "Gemini 5-hour" and "Gemini Weekly". Only Gemini's windows carry that prefix.

When the Claude and GPT pool has only a weekly window, it joins the picker as "Other models". Hover shows "Claude and GPT weekly limit". VoiceOver reads "Other models, Claude and GPT weekly limit". The Weekly limits rows are "Gemini" and "Claude and GPT". If several other pools appear in the picker, each uses its own name.

When both windows are active, "Claude and GPT models" has its own section under the chart with "5-hour" and "Weekly" rows. A single window in place of the picker gets a header naming its own pool and duration, such as "Gemini weekly limit" or "Claude and GPT weekly limit".

An untouched window reads 100% left with "Not started" where the reset would be. The command reports no plan, so the detail names none. Antigravity has no web usage page, so the detail has no open-page button, and no verified status feed, so it never shows a status pill.

### Percent left

Proposed on the same page, artboard C. Only a real 0 or 100 reads "0%" or "100%". Under 1% left, but above 0, reads "1%". Over 99% and under 100% reads "99%". Everything else rounds to a whole percent. Antigravity reports fractions such as 0.9963, so plain rounding would say "100% left" after use. The exhausted track and the doze follow `usedPercent >= 100`, so they always agree with "0%". Rows, the featured readout, the menu-bar number, chart tooltips, meters, and VoiceOver all use this rule. Estimates such as "~12%" and Last window keep plain rounding.

### Missing and failing sources

Failure states beyond "Signed out" have their own copy, such as "CLI not installed", "CLI needs an update", and "Timed out · retrying". The detail draws each in the [account recovery](#placement-and-sign-in-ownership) block, as it draws a sign-out, under the [wording rule](#the-wording-rule). Its heading names only the failure, "Timed out" or "Unavailable", because the sentence under it says "Agent Meter retries on its own." The overview row has no sentence, so it keeps "Timed out · retrying". An on-demand source isn't retried on its own, so it reads "Timed out" or "Unavailable", and the detail says "Refresh to try again." in place of "Agent Meter retries on its own." An unsupported response reads "The provider changed its answer." and then the same retry sentence. "Nothing to read yet" reads "Antigravity reports no limits for this account right now.", with the provider's name, and "No readings yet" reads "They appear after the next refresh." A missing CLI's row says what tracking needs, "Install the CLI to track", and falls back to "CLI not installed", which the detail keeps as its heading. An Antigravity CLI too old for `agy usage` reads "CLI needs an update". The detail gives each its step, as [Missing or outdated CLI](#missing-or-outdated-cli) says. A version or command marked as a code span in detail copy draws in the data face, and interpolated names and paths stay plain text. A command never breaks across lines, so a sentence wraps before `agy login`, not inside it.

A limit with no recorded samples yet reads "History starts when Agent Meter records this limit."

### Fact tiles

Values reported beside allowances, such as Codex credits, are fact tiles in the same grid as Window opened and Last window. More than three tiles wrap into rows of even length.

The Last window tile reads "~<n>% unused" from the last recorded reading in the immediately preceding window, or "All used" when that reading was 0% left. Hide it when the [quota history rules](../provider-data.md#quota-history) cannot establish that window.

The headroom readout follows the same rule as the row: a used-up window reads "Back 17:20" over "in 2h 29m", a window with room reads "Resets", and once the moment passes it reads "Reset" over "updating", or over how long ago it reset, "1 min ago", for an on-demand source. Rows in a limits list and the featured block's second window follow it too, from `AllowanceItem.resetPhrase`: "Back in 2h 29m", "Resets Thu 02:53", or "Not started". A section header's shared time reads "Back" only when every row under it is used up, and "Reset · updating" once it passes, as its rows would. An on-demand source's rows and headers read "Reset 1 min ago" instead, and its readout's caption reads "left before reset", as in "36% left before reset", so the dimmed number never reads as what is left now. VoiceOver reads the same caption. A window that has not started has no reset, so the headroom readout reads "Not started" over "Opens on first use" in its place, and Window opened is absent. Codex and Antigravity open a window on first use. The chart looks back over the window's length and ends at now, so a redeemed reset shows the week before it. This is artboard B on page "Codex unused window + refresh on open · proposal (Dec 6)".

Use after the last reading is unknown.

### Customize layout

Customize reads, top to bottom: Appearance, Accent, Menu bar icon, Featured limit, Favorites, Additional accounts, then Open at login and Quit. Each group sits under a `neutral-3` hairline with 12 pt above and below. The Accent row adds 3 pt each way, because the selected ring draws outside the swatch.

The Menu bar icon section holds what changes the icon: its heading, the glyph tiles 8 pt (`Spacing.xs`) below it, then 12 pt (`Spacing.s`) to the Number beside icon switch, and 12 pt to the Service status switch. Service status is captioned "Colors the icon when a provider you use is down."

Each glyph tile previews the menu-bar item as it will draw. The number sits 4 pt (`Spacing.xxs`) after the glyph, as in the menu bar, and only while Number beside icon is on.

Featured limit is its own row above Favorites, because it chooses what both the icon and the overview's featured block show.

While the featured limit is an on-demand source's, a caption under the row names its provider: "Antigravity doesn't update in the background." It uses the Service status caption's pattern: `caption` text in `neutral-7`, 4 pt (`Spacing.xxs`) under its row. Any other featured limit hides it, including Automatic resolving to a scheduled provider. Paper draws no caption here.

This is refine option B, chosen on October 12, 2026, from offscreen renders. Paper's Customize artboards still draw Featured limit inside the Menu bar icon section.

### Customize favorites

Customize's Favorites list shows only the favorites, in order, each with Paper's filled star and drag handle. A provider joins from the star on its own detail screen.

The caption reads "Automatic features the top favorite" under Automatic. Reordering favorites returns Featured limit to Automatic, by drag, the context menu, Option-Command-Up and Down, or VoiceOver, even when the top favorite stays. Starring or unstarring a provider keeps a pin. While pinned, the caption reads "Featured limit is pinned · Use Automatic". With no favorites it reads "Star a provider to add it", pinned or not. The list marks nothing about the menu bar.

Use Automatic is a link button that sets Featured limit to Automatic. It draws caption text in `neutral-10` with the shared `neutral-3` hover fill. VoiceOver reads it as "Use Automatic featured limit".

A dragged favorite lifts slightly, with the menu shadow. On drop the rows slide to their new places, and a new top favorite cross-fades the overview's featured block.

Both use the small theme curve. Keyboard, VoiceOver, and Reduce Motion changes are instant.

The menu-bar icon never animates.

### Featured limit menu

The Featured limit menu groups options under provider headers, so "Codex" heads "5-hour left" and "Weekly left". Headers use the `label` role in `neutral-7`, take a 24 pt row, and are never highlighted or chosen. Each Codex account heads its own group, such as "Codex Personal", and a pin names that account.

"Automatic" stays first and ungrouped, and names what it resolved to: "Automatic · Claude Code 5-hour". The trigger keeps the full "Codex · 5-hour left" title.

Featured limit offers percent metrics only. A value pinned before this rule stays listed under its provider until changed, and draws without a number.

Reordering favorites returns Featured limit to Automatic, so the icon, the glyph previews, and the featured block follow the new top favorite.

### Open at login and Quit

Customize ends with one section: the Open at login switch, then Quit Agent Meter, since a menu-bar-only app has no Dock menu. Quit is a secondary button, right-aligned under the switch, with ⌘Q.

Open at login registers the app as a login item through `SMAppService.mainApp`. macOS owns the setting, so Customize rereads it each time it opens. A registration macOS still holds for approval keeps the switch on, under the caption "Waiting for your approval in System Settings ›". The app won't open at login until the user allows it. The caption is a link button in `caption` text and `neutral-10`, like Use Automatic, and opens System Settings › General › Login Items. VoiceOver reads "Open at login is waiting for your approval in System Settings", with the hint "Opens System Settings". A change macOS refuses reads "macOS didn't accept the change." in the error text color.

### Refresh

The footer's refresh glyph spins while a refresh is running; Reduce Motion shows only the disabled state.

Opening the panel re-reads every limit last read two minutes or more ago, so a reset redeemed or credits bought on the provider's page show without waiting for the next poll. The panel shows the cached readings meanwhile, and the footer keeps the last read's age, "Updated 3 min ago", while the glyph spins. "Updating…" stands in only before a first read. A source that is failing keeps its retry schedule.

Antigravity is read only when you ask: at launch, when the panel opens, on Refresh, and once when a sign-in you started in the app finishes or you cancel it. A failing Antigravity read has no retry schedule, so opening the panel retries it. Opening the panel 30 seconds or more after a reset its last read reported reads it once, however recent that read. Nothing re-reads it until you do, so its copy never says "updating" or "retrying":

| State | Scheduled source | On-demand source |
| --- | --- | --- |
| Overview row past a reset | "5-hour limit reset · updating", then "Reset · updating" | "5-hour limit reset 1 min ago", then "Reset 1 min ago" |
| Limits readout caption past a reset | "36% left" | "36% left before reset" |
| Limits readout past a reset | "Reset" over "updating" | "Reset" over "1 min ago" |
| Limits row or section header past a reset | "Reset · updating" | "Reset 1 min ago" |
| Overview row after a failed read | "Limits updated 20 min ago · retrying" | "Timed out · updated 20 min ago", then "Timed out" |
| Footer after a failed read | "Updated 20 min ago · retrying" | "Timed out · Updated 20 min ago" |
| Footer after a failed first read | "Not updated yet" | "Not updated yet" |
| Row with nothing to show | "Timed out · retrying" | "Timed out" |
| Detail heading with nothing to show | "Timed out" | "Timed out" |
| Detail advice with nothing to show | "Agent Meter retries on its own." | "Refresh to try again." |
| Detail advice for an unsupported response | "The provider changed its answer. Agent Meter retries on its own." | "The provider changed its answer. Refresh to try again." |

Each row falls back to its shorter option when the longer one doesn't fit. A passed reset outranks a failed read in the overview row, since the room that came back is the more useful news, and the footer still names the failure. All of it stays in `neutral-7`. A failure that needs you, such as a sign-out, and a missing or outdated CLI read the same either way.

### Easter eggs

Four small rewards answer a click. They play only from the mouse and change no reading. Reduce Motion skips them, except the doze, which only fades. None adds a focus stop or a VoiceOver element.

- Clicking the mark in a detail header squishes it from its base, and it springs back.
- The favorite star shrinks while the mouse holds it. Adding a favorite lifts it slightly past full size on release. Space and Return toggle it without movement.
- Clicking the hole of the provider-shares donut ripples it: each slice grows by the hover growth in turn, then settles. Nothing rotates, and hover waits until the ripple ends.
- Clicking a real 0% headroom readout makes it doze: the digits lean back and breathe twice, and "left" dims. Four drawn z's, after Noto's animated sleeping face, grow out of the top corner of the "%" one at a time. Each drifts up and to the right, wobbles, and shrinks away. It wakes after about 3 seconds. Under Reduce Motion nothing moves: the digits dim while one z fades in and out above the "%". Missing data never dozes.

The values are named tokens in [Native theme](native-theme.md#easter-eggs).

## Screen map

| Screen | Paper node | Data shown |
| --- | --- | --- |
| Overview, light and dark | `DHX-1`, `DMR-1` | Top favorite plus short provider rows |
| Codex detail and selected time | `E2B-1`, `E4P-1` | Reported allowance and observed history |
| Row states | `KS-0` | Loading, unknown, exhausted, stale, disconnected, and empty |
| Customize | `NJ-0`, `FRX-1` | Appearance, accent, glyph, featured limit, and favorite order |
| Accent specimens | `39N-0` | Neon, Teal, Blue, and Purple in both appearances |
| Claude Code Limits, light and dark | `E78-1`, `E9V-1` | Five-hour and weekly limits, conditional model limits and extra usage |
| Claude Code range specimens | `3SK-0` | Open menu with all four ranges and a seven-day local token chart in both appearances |
| Claude Code Limits / Tokens / Cost | `ECR-1` | Separate views in light and dark, with quota and daily-token hover specimens |
| Claude Code Tokens views | `4L0-0` | Daily tokens, a numbered calendar, and a provider donut with hover specimens |
| Claude Code account recovery | `ERJ-1` | Signed out with local history, waiting for the browser, checking, cancelled, failed, and recovered, in light and dark |
| Sign in per provider | `F8G-1` (page "Chart explorations", `p-A-0`) | Codex signed out and waiting |
| Menu-bar icon slot and Automatic rule | `DAO-1` (page "Chart explorations", `p-A-0`) | The shared 18 × 16 slot for every style, and the icon following the top favorite |
| Overview with Codex accounts | `FVQ-0` (page "Codex profiles · proposal", `p-C-0`) | Each Codex account is its own row, named "Codex" and the account name |
| Customize with Codex accounts | `G54-0` (`p-C-0`) | The Accounts row ("Codex · 2 of 3 shown ›"), and Open at login above Quit |
| Accounts | `G7E-0` (`p-C-0`) | Show, rename, and reorder Codex homes, and add one. History: the "Final ·" artboards replace it |
| Additional accounts, final | "Final · a" to "Final · n", `KJH-0` to `LFV-0` (page `p-P-0`) | The reference for the accounts screen. One group per tool, the waiting row, code entry, a failed add, a missing CLI, the worst case, the row's context menu, each detail's Accounts row, and the "Use existing folder…" menu |
| Grok browser sign-in | "1", "2", and "4", `LHE-0`, `LKE-0`, `LPU-0` (page `p-Q-0`) | Grok waiting in the browser, checking the new account, and Add off while `GROK_AUTH_PATH` is set. Replaces "Final · f" to "Final · h". "3 · Same account, row kept" (`LN4-0`) is superseded by [Hiding and duplicates](#hiding-and-duplicates) |
| Binding notes | `3DF-0` | Data contract notes. Not product UI. |

Read the Paper MCP guide before you use its tools. Work from JSX, computed styles, tokens, and assets, then translate the JSX to SwiftUI. The historical theme comparisons and the "Archived placeholder" page are not part of the spec.

The range specimens are static Paper states. The 14-day and 21-day chart states are not drawn.

## Additional accounts

Claude Code, Codex, and Grok can each track more than one account. The "Final ·" artboards on page `p-P-0` are the reference for the screen, from "Final · a All empty" (`KJH-0`) to "Final · n Use existing folder menu" (`LFV-0`). Paper's numbers are illustrative.

Layout A on page "Codex profiles · proposal" (`p-C-0`) was chosen on October 12, 2026. Its decision notes are `GES-0`. The B artboards (`G0F-0`, `G9O-0`) were not chosen.

### Accounts are tool homes

An account is a tool's home folder, because each home has its own sign-in. Codex reads `CODEX_HOME`, Claude Code reads `CLAUDE_CONFIG_DIR`, and Grok reads `GROK_HOME`. The rest of this section says "home" for all three, and its examples use Codex. Two homes signed in to the same account count as one account, as [Hiding and duplicates](#hiding-and-duplicates) says. Grok's stored account is its folder, so a Grok home proves its account by the one-way login its read stores instead. Config profiles, API-key or custom-provider homes, and manual providers are not accounts: Codex reads limits from the home's ChatGPT sign-in whichever profile or provider is selected. They show in neither the overview nor Customize.

### Overview rows

Each shown account is its own overview row, favorite, and featured limit candidate, so the overview, Favorites, and Featured limit need no new components. The name line reads "Codex" in the title role, then the account name in regular `neutral-7`. When the line is too narrow for both, "Codex" drops out whole and the account name stands alone, truncating at its tail. The mark still says Codex, and VoiceOver still reads "Codex" and the account name. The default home without a name reads "Codex" alone.

A row reads only its own home's account and local history. Its failure, footer, and recovery block never come from another home, so one signed-out home marks only its own row. A signed-out home keeps its row, with its own sign-in, scoped to that home. After that sign-in returns, the app rereads the catalog, then collects the home.

### Accounts screen

One screen manages the accounts of every tool, and two doors open it. There is no account picker. This is "two doors, one room", approved from offscreen renders.

The first door is on the detail of Claude Code, Codex, and Grok ("Final · m", `LDU-0`). A full-width "Accounts" row sits at the bottom of the detail, under a hairline, above the footer. The label is on the left. The summary is on the right in `caption` `neutral-7`, then a chevron. With one home the summary reads "Add another". With several homes it names the shown accounts and counts the hidden ones: "Default, Client Work · 1 hidden". The unnamed default home reads "Default" here, as the accounts screen names it, because the detail has already named the tool. The summary truncates at its tail, and the label never does. VoiceOver reads "Accounts, " and the summary.

The second door is Customize's "Additional accounts" section, with no caption, because the cards explain themselves. Under it, each tool that lists a row has a card in the Favorites row shape, in panel order. A card holds the tool's mark, its name, the count, and a chevron. The count is of accounts, not homes. It reads "1 account" or "3 accounts" when every account is shown, and "2 of 3 shown" when some are hidden. Every card opens the same screen. VoiceOver reads "Codex accounts, 2 of 3 shown".

The main account is not an additional account. When no tool lists a row, a single card names no tool. It holds "None" in its `caption` `neutral-7` on the left, then the chevron. It keeps the card's size and place, and the mark's 22 pt height, so nothing moves when a second account arrives. VoiceOver reads "Additional accounts, None", with the hint "Opens Additional accounts, where you can add one".

A lone home that is switched off is still an additional account, so it can come back. The card keeps the Codex mark and name, and its count reads "Hidden".

The screen returns to the door it came from. Back and Escape go to the same detail, or to Customize. A detail whose account was hidden or removed meanwhile returns to the overview instead.

The screen is titled "Additional accounts", as the Customize section that opens it is, and is laid out as Customize is: generic copy at screen level, then one group per tool, in the order Claude Code, Codex, Grok. Screen-level text names no tool. One `caption` in `neutral-7` under the title hairline explains the screen and its switches for every tool, as Login Items' "Allow in the Background" section does: "Track several accounts per tool. Switched-off accounts leave the panel and stop updating." There is no column header.

Every group always shows, even with no row ("Final · a", `KJH-0`). The caption stays too. A group with no row is its header alone, and the main account never lists. Adding a tool's first additional account adds its first row under the header. Removing back to one shown home leaves the header alone again, and keyboard and VoiceOver focus move to that group's "Add account…". The screen stays open, and the change lands at once, as every add and remove on this screen does. A lone switched-off home lists as usual, so it can be switched back on.

The body has 16 pt (`Spacing.m`) at the top and sides, 24 pt (`Spacing.l`) at the bottom, and 24 pt between the caption and each group. A group stacks its parts 8 pt (`Spacing.xs`) apart.

Each group opens with a header: the tool's mark in its 22 pt slot, a 10 pt gap, the name in Customize's section-header treatment (`body`, `neutral-10`, a VoiceOver heading), then "Add account…" at the trailing edge. The button is the secondary button with a 12 pt plus glyph 4 pt before the label, 8 pt inside at the leading edge and 10 pt at the trailing edge. Then come the group's rows, the pinned note when there is one, and the group's message when there is one. The group names the tool once, so the rows carry no mark and the button no tool name. VoiceOver reads the button as "Add Codex account", since it can reach it without passing the header. The tooltip says how the add signs in: "Opens your browser to sign in to another Codex account.", with the tool's own name. The VoiceOver hint reads the same without the period.

A tool whose CLI isn't installed disables its "Add account…" ("Final · i", `KZU-0`). The group then ends with "Grok wasn’t found. Install it, then try again." in `caption` `neutral-7`. Gray, not red, as the panel's missing-CLI rows are.

"Use existing folder…" lives in a footer under a hairline, for every tool at once ("Final · n", `LFV-0`). The footer reads "Already signed in somewhere else?" in `caption` `neutral-7`, then the link in the medium-weight link treatment, underlined, with a chevron. The link opens a menu with one item per tool, "Claude Code…", "Codex…", and "Grok…". Each item opens the folder picker for that tool. Each account row is a `neutral-2` card with the name over a caption, then the show switch, and the drag handle when there is more than one row. Every row has its switch, even a lone one, so a hidden account can always come back. The switch's tooltip reads "Show in panel", and VoiceOver reads "Show <name> in panel". Cards sit 8 pt apart, with 8 pt inside above and below and 12 pt at each side. A hovered card steps up to the shared `neutral-3` hover fill with the small theme curve.

With more than one row, the rows reorder like Favorites, with the same motion: drag, Move Up and Move Down in the context menu, Option-Command-Up and Down, and VoiceOver. The menu moves are the single-pointer alternative to dragging that WCAG 2.2 SC 2.5.7 and the HIG's drag-and-drop guidance ask for; they are disabled at the ends of the list. VoiceOver reads the drag handle as "Reorder" and the account name, with the moves as its actions. A lone row has no handle, no drag, and no moves.

The switch is the only off state. A click slides it with the shared switch motion, as Customize's switches do, even though the saved value arrives after the catalog writes. A save that fails puts it back. The keyboard and VoiceOver flip it at once. Nothing else on the screen moves when an account is switched off, and its overview row is simply absent the next time the panel opens. Switching a lone hidden home back on, or removing back to one shown home, is different. The empty state replaces the list at once, and keyboard and VoiceOver focus move to "Add account…". A switch held by a Featured limit pin takes no press and gives no feedback, since the note and tooltip say why. A switched-off row keeps its name and caption undimmed, with no "Hidden" caption, as System Settings lists do.

The caption is the plan and the home: "ChatGPT Plus · ~/.codex". A plan the app has no name for reads "ChatGPT". Never an email, an account id, or a token. A signed-out home reads "Signed out · ~/.codex-client" in the error text color, and a registered folder that is gone reads "Folder not found · …", hidden or not. A hidden home isn't collected, so the app doesn't know its sign-in: it shows its home alone. The home truncates in the middle first, since homes differ at their ends. The plan or state truncates at its tail after that.

A shown home that is signed out ends its caption with a "· Sign in" link, in the link-button treatment with `label` text (medium weight) in `neutral-10`, underlined. Only "Signed out" takes the error text color. The separator and the folder stay `neutral-7`. The link runs that home's own browser sign-in, the same one its detail runs. [Grok's browser sign-in](#groks-browser-sign-in) says what Grok's row adds. While another sign-in to the same tool waits, on Codex or Grok, the link keeps its place, disabled, with the tooltip and hint [Waiting and checking](#waiting-and-checking) gives. While the browser sign-in waits, the row is the waiting row ("Final · c", `KLO-0`). Its fill goes, and a 1 pt dashed outline in the missing-data dash (`Calendar.missingOutline`, 3 on and 3 off) draws its edge, with the small radius. The caption reads "Waiting for sign-in…" and the home in `neutral-7`. A bordered "Cancel" takes the switch's place, and the row has no switch and no drag handle. Nothing in the row animates. Once Codex prints its sign-in page, a line under the caption reads "Open sign-in page" and "Copy link", 24 pt apart, underlined. Copy link is the detail's, so it reads "Copied" for two seconds in the width of its longer label.

Claude Code's waiting row shows the link "Sign in with a code instead" under the caption in place of that line, once the CLI prints its code page. The link opens the code entry in the row ("Final · d", `KNV-0`): the page links, then the code field and "Submit code", then the field's caption 4 pt under it. The entry follows the detail's [code entry](#waiting-and-checking). Codex and Claude Code open your browser themselves, so Agent Meter never opens the page unasked. Cancel keeps its place, so focus on it survives the page arriving. Open's tooltip reads "Opens the sign-in page in your browser." Copy link's reads "Copies the link, for another browser or profile." VoiceOver reads the waiting row as "Account 2, waiting for sign-in". It reads "Open sign-in page for <name>" with the hint "Opens it in your browser", "Copy sign-in link for <name>", and "Cancel sign-in to <name>" with the hint "Finish in your browser". Once the CLI finishes, the caption ends with "· Checking…", disabled, until the next collection reads the account. A sign-in under way shows its actions even before any collection says the home is signed out, as the one "Add account…" starts does. A hidden home never offers a sign-in, because its sign-in is unknown.

The name is the user's. The unnamed default home reads "Default" on this screen. The overview, Favorites, and Featured limit list every tool, so there it reads "Codex", and a named account reads "Codex" and its name. Inside the Codex group the tool is already said, which leaves the account's own name, and the default home has none. Never an email. A "Rename" link ends the caption while the row is hovered or holds keyboard focus. It fades with the small theme curve for the pointer. Focus changes, including leaving the field with Escape or Return, show and hide it at once, as Reduce Motion does. Hidden, it keeps its place in keyboard order but leaves the accessibility tree, so VoiceOver offers Rename as an action on the name. It also gives its room to the home first, so a home never truncates beside blank space. The link, a double-click on the name, and Rename in the context menu all edit it in place. The field opens on the shown name, "Default" for the unnamed default home, with the text selected, as Finder's rename does. It keeps the name's 20 pt line on the `field` fill with a 1 pt inside edge in the accent ink and the `xs` radius, so the name stays where it was. Return or leaving the field saves a changed name and writes nothing for an unchanged one. Escape cancels, and an empty name restores the default.

"Add account…" adds an account in one click, as adding an account does in any Mac app. It makes the next free folder, such as `~/.codex-2`, `~/.claude-2`, or `~/.grok-2` and up, skipping any path that already holds a folder, a file, or a link, and any path an account already lists, even when its folder is gone, with only you able to read it. It lists the folder last, named "Account" and the number it lists at, such as "Account 2", or the next number no account is named, and never after the folder. The name stays editable. It then starts that home's browser sign-in at once, so the row arrives already waiting, and keyboard and VoiceOver focus land on its Cancel, whose hint adds "or cancel to remove this new account". A tool's button is disabled while its own add runs. Codex's and Grok's are also disabled while any sign-in to that tool waits, as [Waiting and checking](#waiting-and-checking) says. Disabled for a waiting sign-in, its tooltip and hint say so in that section's words. The row lands at once, as every add here does.

Pressing Cancel changes the waiting row at once. The caption reads "Cancelling…" and the home, in the same `neutral-7` caption as "Checking account…". The dashed outline stays. Cancel, the page links, the code entry, the switch, and the drag handle go, as they do while the row checks who signed in. Nothing in the row animates. VoiceOver announces "Cancelling sign-in" once, and does not announce "Checking account". Pressing Cancel again does nothing. Keyboard focus moves to the row. When the row goes, focus returns to "Add account…". The reference is "5 · Cancelling, after Cancel is pressed" on page `p-Q-0`.

A sign-in that finishes keeps the account. A sign-in that ends cancelled or failed, before the tool saved a login there, takes the row, its name, and the folder away, with whatever the CLI wrote in it, and focus returns to "Add account…". Agent Meter deletes only a folder it made for that add, and never one holding a login. Codex's login is `auth.json`. Claude Code keeps its login in the keychain, so Agent Meter asks `claude auth status` with that folder's `CLAUDE_CONFIG_DIR`. A cancel says nothing more. A failure says why as the last item in that tool's group, in `caption` in the error text color, and VoiceOver announces it ("Final · e", `KQ2-0`): "Claude Code couldn’t finish signing in, so no account was added. Try again." A timeout, a CLI that finishes with no login, and a missing CLI each name their own cause. Removing the new account while it waits stops its sign-in.

The footer's "Use existing folder…" menu opens a folder picker over hidden folders, with no New Folder button, and registers the folder you choose, for a home you already keep, such as `~/.codex-work`. It starts no sign-in. The row's context menu reads Rename, Move Up (Option-Command-Up), Move Down (Option-Command-Down), a divider, then Remove for a registered home ("Final · l", `L8Y-0`). A change that doesn't save shows "That change didn't save. Try again." in the error text color, at the end of the body.

### Grok's browser sign-in

Grok signs in from your browser, as Claude Code and Codex do. Agent Meter runs `grok login --oauth` itself, so there is no command to copy. The artboards "1", "2", and "4" on the page "Grok browser sign-in + account check · proposal (Dec 8)" (`p-Q-0`) are the reference. They replace "Final · f", "Final · g", and "Final · h", which drew a terminal sign-in.

A Grok row waits as the others do ("1 · Grok waiting", `LHE-0`): the dashed row, "Waiting for sign-in…" and the home, Cancel, then "Open sign-in page" and "Copy link" once the CLI prints its page. One line more follows the links, 8 pt (`Spacing.xs`) under them, in `caption` `neutral-7`: "Your browser may reuse the account it’s signed in to. For a different one, copy the link into another browser or a private window." Grok's sign-in page asks for no account choice, so a browser already signed in adds the same account again. VoiceOver reads the line after the row's actions.

Agent Meter checks the folder before it starts. It signs in only to a folder it just made, that is empty, while no other Grok sign-in runs, because `grok login --oauth` clears the folder's login before the browser opens. A row's Sign in starts only when the folder holds no login at all. A folder whose login can't read limits, such as a company sign-in, keeps it. Sign in then starts nothing, and the detail reads, in the error style with no button: "Grok is signed in here with a login that can’t read limits, such as a company sign-in. Agent Meter keeps it instead of signing you out." The default home adds " To use your own Grok account, run `grok login --oauth` in Terminal, then refresh." It leaves that out when Agent Meter was opened with `GROK_HOME` or `GROK_AUTH_PATH` set, because a bare command in another terminal would act on a different folder.

Once the CLI finishes, the row stays dashed and reads "Checking account…" and the home, with no Cancel and no links ("2 · Checking who signed in", `LKE-0`). Agent Meter reads the new account's limits once, and that read also says who signed in. VoiceOver announces "Checking account". A cancel does not read "Checking account…". It keeps "Cancelling…" until the new account is gone.

An add that signs in to an account another Grok row already shows ends as Claude Code's and Codex's do: the row stays, hidden, captioned "Same account as Default", as [Hiding and duplicates](#hiding-and-duplicates) describes. The group adds no message. This replaces "3 · Same account, row kept" (`LN4-0`) and its gray note. A Grok folder registered with "Use existing folder…" or signed in again later is held hidden the same way.

A sign-in whose login lands as Cancel is pressed counts as finished, because the browser says "Signed in" a moment before the CLI saves the login. The row then reads "Checking account…", and VoiceOver announces "Checking account".

When Agent Meter was opened with `GROK_AUTH_PATH` set, every Grok folder would use that one login, so Grok's "Add account…" is disabled ("4 · Add is off", `LPU-0`). The group ends with "GROK_AUTH_PATH is set, so a new folder would use the same login. Quit Agent Meter and open it without that variable." in `caption` `neutral-7`. Gray, not red, as the missing-CLI line is. The tooltip and VoiceOver hint read the same.

The "Accounts polish + naming" proposal (page `p-G-1`) set the caption links, "Additional accounts", and "Featured limit". The "Additional accounts (PR #29)" page (`p-I-0`) set the per-tool group header with its mark, the markless rows, and "Default". The "Final ·" artboards on page `p-P-0` set everything else here and win where the earlier pages differ.

### Hiding and duplicates

Hiding an account stops its collection. While Featured limit is pinned to an account, that account's switch is held on: drawn on, with its accent track and edge at wash strength (`Theme.Opacity.wash`), and not clickable. Its tooltip reads "Featured limit is pinned to this account, so it stays shown." VoiceOver reads it as dimmed, and its hint gives the reason. The list adds "Featured limit is pinned to the Personal account, so it stays shown. Choose another featured limit to hide it." A pin never moves to another account, and a hidden account's pin reads as not reporting.

Two homes that prove the same account are one account. A Claude Code or Codex home proves it by its account scope, a Grok home by the login its last good read stored. A read without limits, a failed first read, or a sign-out proves nothing. The first enabled home in order keeps the overview row. The other stays hidden, its switch disabled, captioned "Same account as Personal". Its tooltip and VoiceOver hint say why it stays hidden. It still lists on the accounts screen, so it can be removed. A newly registered home lists last, so a new sign-in to an account already shown is the one held hidden.

A duplicate never counts as an account or as hidden. With `~/.codex` and `~/.codex-work` signed in to one account, Customize's card reads "1 account" and the detail's Accounts row reads "Default". The screen lists both homes, so the card keeps the Codex mark. A hidden home isn't collected, so it is never proven a duplicate and always counts as its own account.

## Claude Code views

### Tabs and chart views

Limits contains the allowances the account reports, their resets, and conditional extra usage. Most accounts report a five-hour and a weekly allowance. A verified Claude Ultra account reports no five-hour allowance, so its tab leads with the weekly one. Tokens contains local token history.

Cost contains the estimate at API rates. The range Select is shared and sits in the readout.

Do not repeat token history under Limits.

The tabs use the native Tabs control ([Native controls](native-controls.md)) with neutral labels and a clear selected underline. The main Claude Code detail opens on Limits.

Tokens has Daily, Calendar, and Providers. Cost has Daily and Calendar.

Both share one range.

### Quota line and selection

Quota history draws a thinned path: only the samples the line needs to stay within 1 point of every reading, so a long axis holds points spaced like Paper's instead of a staircase of 5-minute steps. Every sample still answers hover and keyboard selection.

Straight segments, never smoothed, with no area fill. A run ends at a gap longer than three sampling intervals; a failed poll is not a gap.

A reset sits at the time the provider reported, and a window first opening is not a reset.

### Dotted connections

Inside one window, round dots in the line's ink and width join the readings on either side of a gap. This is the "Connect the gaps" option, approved inline on October 8, 2026, from `agent-meter-quota-continuity-visuals-20261008/comparison.html`.

It replaces Paper's area wash and its gap treatment. The Paper file is unchanged.

Dots join two readings only when both report the same reset instant and window duration, neither has reached that reset, and no reset was detected between them. A reset, a gap that may cross one, the stretch before the first reading, and the stretch from the last reading to now keep the dotted "no data" floor.

Dots carry no values. Hover and keyboard selection stop only on recorded readings, and VoiceOver adds "Dotted connections were not sampled" when a chart has them.

### Quota domain

A window of at most a week, the five-hour window included, spans the chart from its opening to its reset. Earlier windows' samples are neither drawn nor selectable.

A chart of six hours or less ticks each hour, beside "now" and the reset. When the current window cannot be established, use the look-back domain defined in the [quota history rules](../provider-data.md#quota-history).

### Quiet estimate

The chart carries the window's average rate so far to its reset, or to the floor when the allowance runs out first. The [estimate rules](../provider-data.md#estimate) own the rate, when the estimate appears, and when a run-out is announced.

A 1 pt `neutral-5` dashed line runs from the current point to a small hollow point at the reset, labeled "~77%" in the `axis` role in `neutral-7`. Its trailing edge sits 8 pt before the point, preferring 4 pt below and flipping above when below would pass the plot's bottom. Above or below, it stays 4 pt clear of every mark under its width: the dash, the current point's ring, and the recorded line. Late in a window that lifts it over the current point and curve; only where lifting would pass the plot's top is it omitted visually, while VoiceOver still reads it. A `neutral-1` knockout reaching 2 pt past the text on each side clears the gridlines and dashes it crosses, as the "History starts" caption's does. This is "P4 Estimate label · below-left + knockout" on page `p-G-1`.

When the rate hits 0% at or before the reset, the same dash ends at that moment on the floor, with the same hollow point and no label. The plot never shows "~0%" or a clock time.

An announced run-out appears in the headroom readout, on the overview and in Limits. The countdown moves up beside the reset, and the second line says when: "Resets 17:00 · in 2h" over "0% around 15:45". The countdown is then in the `caption` role in `neutral-7`, and the second line in `dataCaption` in `neutral-7`. The column keeps its two lines and its height. Otherwise the readout keeps the reset over its countdown. Neither the dash nor the readout animates. This is "05 · Council Winner · Silent Floor Ray + ReadoutSide" on page "Quota projection · proposal (Dec 16)".

No other caption or fact tile repeats the estimate.

VoiceOver reads "About 77% left at reset at this window's rate" in the chart's value. For an announced run-out it reads "At this window's rate, runs out around 15:45, before the 17:00 reset", and the headroom readout adds "resets 17:00, in 2h, 0% around 15:45". An unannounced one reads "About 0% left at reset at this window's rate". The quiet estimate is "5 · Fix + quiet estimate", approved in Paper on October 9, 2026 (page `p-A-0`, artboard `C2Z-1`).

### Captions and hover

No caption sits under the quota chart. Its dotted "no data" stretch already shows time the app did not record.

With no caption row in any window, switching windows never moves what sits below.

Quota hover selects a recorded observation without changing the current allowance readout. Daily-token hover shows the date and count, preserving the distinct treatment for today.

Both are static Paper specimens.

### Provider comparison

Providers is available only in Tokens.

> Open question: Should Providers always compare this machine's transcripts with the header "Token usage · This machine", or prefer account history when compatible token series exist?

## Account recovery

Local token history can stay current while the account behind the readings is signed out. The screen says so instead of going blank.

The `ERJ-1` specimens draw Claude Code's states. "8 Sign in · per provider" (page "Chart explorations", `p-A-0`, artboard `F8G-1`, approved in Paper on October 9, 2026) extends the same block to every provider.

### Placement and sign-in ownership

The block sits under the tabs: a `heading` title, an optional `body` sentence in `neutral-8`, and at most one action. A title that needs you uses the error text color. Its heading starts 20 pt under the tabs or the nav bar (`Theme.Layout.stateBlockTop`), and it leaves 24 pt below it.

A provider whose account limits come from the failing source keeps Limits for it. Without any tab to show, the block stands alone under the nav bar. Every state the detail shows in place of readings draws this block, not only a sign-out. A missing CLI, a timeout, and "Nothing to read yet" read the same way. A first read that hasn't answered is not a state, so it shows the loading skeleton instead. The skeleton starts at the block's 20 pt, so a failed first read draws its heading where the skeleton began.

Each provider's own CLI owns the sign-in and stores the login. Agent Meter never stores, logs, or transmits tokens; for file-based Codex logins, it inspects `$CODEX_HOME/auth.json` only in memory to verify account identity. It reads the CLI's output only for the sign-in page, on that provider's own sign-in host, and for Claude Code's answer to a code. A code you paste for Claude Code goes to the CLI's stdin and nowhere else. Agent Meter keeps no copy and never logs it.

Refresh never starts a sign-in.

### The wording rule

Artboards E, F, and G on Paper page `PaU` draw it. G, "Picked: one new fact per provider", is the wording chosen on December 11, 2026.

1. The heading names the state. Nothing else on the screen repeats it.
2. The sentence adds one fact the heading and the button don't say, and never repeats the button's label. When there is no such fact, there is no sentence, and the action sits 16 pt under the heading, where it would sit under a sentence.
3. The button names the step. Its caption says what pressing it does.

When the block changes to an error, VoiceOver announces the heading and the first sentence, such as "Signed out. Codex couldn’t finish signing in.", because a sign-in that fails goes from "Waiting for sign-in…" back to "Signed out" and the reason is only in the sentence. Other changes announce the heading alone. The sign-in button's VoiceOver hint is "Opens your browser", since its label already names what you sign in to.

### Signed out

Signed out says only facts the heading and the button don't. A provider whose sign-in uses an account with another name says so first, as in "Codex signs in with your ChatGPT account." Antigravity's is "Antigravity signs in with your Google account." When the tabs show this Mac's token history, "Token history on this Mac keeps updating." follows. With neither, as for Claude Code or Grok with no history, the block is the heading and the button. Paper rejected "Claude Code signs in with your Claude account." and "Grok signs in with your Grok account." because they repeat the name. The primary button reads "Sign in to <tool>", with the caption "Opens your browser".

Sign-in commands now live in the [provider data contract](../provider-data.md#sign-in). The table retains each tool name, app command, and Terminal fallback.

### Executable and environment

Each CLI runs with the executable, configuration directory, and login user its collector uses. `NO_OPEN_BROWSER` and other app variables never reach the CLI.

### Waiting and checking

While the CLI waits, the title reads "Waiting for sign-in…" in `neutral-10`, over "Finish in your browser." An outline Cancel replaces the button, and pressing again does nothing.

Pressing Cancel changes the title to "Cancelling…" at once. The detail reads "You can close the sign-in tab.", because the page buttons are gone and the tab in the browser can no longer finish the sign-in. The outline Cancel is disabled, and Open sign-in page, Copy link, and the code field are hidden. Pressing Cancel again does nothing. The reference is "6 · Detail, cancelling after Cancel is pressed" on page `p-Q-0`.

Once the CLI prints its sign-in page, the detail still reads "Finish in your browser." The row holds a primary **Open sign-in page**, then outline **Copy link** and **Cancel**. Beside the primary button, the outline buttons take its 32 pt height (`Spacing.xs` vertical padding) and inside edge, 8 pt apart. Copy link reads "Copied" for two seconds, in the width of its longer label, so Cancel never moves. VoiceOver reads "Open Grok sign-in page", "Copy sign-in link", and "Cancel sign-in", and announces "Sign-in link copied". This state has no Paper specimen; it composes the block's existing buttons.

Claude Code opens your browser itself. The page it prints is its fallback, which ends at a code you paste back, so Agent Meter never opens it unasked. Its detail reads "Finish in your browser." too. Before the page is printed, Cancel stands alone. After that, the link "Sign in with a code instead" follows Cancel, 12 pt (`Spacing.s`) apart, in the caption link treatment. VoiceOver reads the link by its visible words, so Voice Control can name it, with the hint "Shows the sign-in page and a field for the code it gives you".

The link opens the code entry in place, with no motion. First comes the same Open sign-in page, Copy link, and Cancel row as above. A field and an outline **Submit code** share the next row, 8 pt (`Spacing.xs`) under it and 8 pt apart. One caption line follows, 4 pt (`Spacing.xxs`) under the field. The field takes the rest of the row at the buttons' 32 pt height. It uses the `field` surface, with a 1 pt inside edge in `neutral-4` at rest and in the accent ink while it holds focus, and `caption` text inset 10 pt, as the compact controls are. Its placeholder reads "Paste the code", and VoiceOver reads it as "Sign-in code". The button reads "Submit code", because "Sign in" would read as starting another sign-in beside "Open sign-in page". Submit code is disabled while the field is empty.

Keyboard focus moves into the field when it appears. Return submits. Before a code is sent, Escape folds the entry back to the link and focus returns to the link. After that, the entry stays open, so a sent or turned-down code is never hidden behind the link. Escape in the field then goes back from the detail, as Escape does elsewhere in the panel. The sign-in keeps waiting.

The caption says where the code stands. At rest it reads "Sign in on the page, then paste the code it shows." in `neutral-7`. Agent Meter sends only a code shaped like the page's, two parts joined by one `#`. Anything else stays in the field, unsent, and the caption reads "That isn’t a full code. Copy the whole code from the page." in the error text color until the code changes. A sent code disables the field and Submit code, and the caption reads "Checking code…" in `neutral-7`. When Claude Code turns a code down and keeps waiting, the caption reads "That code didn’t work. Copy the full code and try again." in the error text color. The field takes focus again with the code selected, so the next paste replaces it. VoiceOver announces every caption except the one at rest. A code that is well formed but wrong makes Claude Code exit. The sign-in then ends as a code that didn’t work, as [Cancelled, failed, or timed out](#cancelled-failed-or-timed-out) says. When the sign-in stops waiting, the entry and its code go with it, and the next attempt starts at the link with an empty field.

When the CLI finishes, the title reads "Checking your <tool> account…", over "Sign-in finished. Limits appear once the account answers." The readings return only after the next collection reads the account.

A CLI that finishes but still reports no login says so.

One Codex sign-in waits at a time, and one Grok sign-in. Claude Code's don't end each other, so its rows never wait. Antigravity has one row, and a row runs one sign-in at a time, so it needs no hold. A second Grok sign-in would open a second browser page, and the wrong one can be finished. Codex's login server stops whatever already listens on its port, and its login signs the home out first, so a second Codex sign-in, from another account or Terminal, ends the first. While one waits, or while "Add account…" makes the folder whose sign-in starts next, every other Codex Sign in is disabled, on the detail and on the accounts screen. The detail's caption then reads "Another Codex sign-in is waiting" in place of "Opens your browser". The tooltip reads "Another Codex sign-in is waiting. Finish or cancel it first.", and the VoiceOver hint reads the same without the period. Grok reads the same with its own name, as "Another Grok sign-in is waiting". Other tools never wait on Codex or Grok.

### Cancelled, failed, or timed out

Cancelled, failed, and timed-out sign-ins each keep "Signed out" and say what happened, such as "Codex couldn’t finish signing in.", with "Sign in to <tool>" or "Try again". The sentence never says "try again", because the button does. Each then adds "To sign in from Terminal, run `codex login`, then refresh.", with the command in the data face and the terminal you chose. A CLI that finishes but still reports no sign-in reads "Codex finished, but still reports no sign-in." with the same tail, except Claude Code's, which reads "To check from Terminal, run `claude auth status`." A CLI gone by the time you sign in reads "Codex wasn’t found. Install it first."

An Antigravity CLI older than `1.5.28` has no `agy login`. Its sign-in reads "Signing in here needs Antigravity CLI `1.5.28` or later. Run `agy update` in Terminal first." with "Try again". The version is `AntigravityUsageSource.signInMinimumVersion`, and Terminal is the terminal you chose. Paper artboard F draws it in the column "CLI 1.5.22 to 1.5.27".

A sign-in whose CLI exits while a sent code awaits its answer reads "That code didn’t work. Each sign-in gives a new code." with "Try again". It names no Terminal command, because a new sign-in brings a new code.

A login from elsewhere, such as Terminal, ends a waiting sign-in once a collection reads the account. The readings return with no cancelled message.

Quitting stops a waiting sign-in before the app exits.

### Missing or outdated CLI

Paper artboard F (`aO3O`) on page `PaU` draws both, in the columns "CLI not installed" and "CLI older than 1.5.22". Every provider reads the same, with or without tabs.

A missing CLI reads "CLI not installed" in `neutral-10` over "Limits come from `claude`, the Claude Code CLI. Agent Meter didn’t find it on your shell’s PATH or in the usual install folders.", with the CLI's own binary as a code span: `claude`, `codex`, `grok`, or `agy`. Saying where it looked answers "but I have Antigravity installed", which is the desktop app. When Limits shows this Mac's token history, "Token history on this Mac keeps updating." follows. The action is a compact outline **Install guide**, 24 pt tall as Reconnect is, with the caption "Opens code.claude.com" 12 pt (`Spacing.s`) after it. It opens the vendor's page that shows the install command, a link rather than a command because install commands differ by package manager. The caption is that page's host, so the two can't drift. VoiceOver's hint is "Opens the install guide in your browser", and VoiceOver reads the caption after the button, so the host is heard too.

| Provider | Install guide |
| --- | --- |
| Claude Code | https://code.claude.com/docs/en/quickstart |
| Codex | https://learn.chatgpt.com/docs/codex/cli |
| Grok | https://docs.grok.com/build/overview |
| Antigravity | https://antigravity.google/docs/getting-started/?tab=cli |

Only Antigravity's CLI can be too old, for `agy usage`. It reads "CLI needs an update" over "Limits need Antigravity CLI `1.5.22` or later.", the version `AntigravityUsageSource.minimumVersion` names. The action row holds the command `agy update` in the `code` chip, an outline **Copy**, and the caption "Run in Terminal, then refresh", with the terminal you chose. The chip draws `dataCaption` text with ligatures off on `neutral-2`, with the small radius and a 1 pt inside edge, 10 pt from its text and 32 pt tall. It never wraps. Copy takes the chip's height and inside edge, 8 pt from it, and reads "Copied" for two seconds in the width of its longer label, as Copy link does. The caption sits 12 pt after Copy. When the row doesn't fit, the caption drops 8 pt under it. VoiceOver reads Copy as "Copy agy update" with the hint "Run it in Terminal, then refresh", and announces "Command copied".

### Motion and transient failures

Button press feedback is the shared instant fill change, and state changes are instant. Nothing in the block animates, so Reduce Motion changes nothing.

A transient failure keeps the last-good limits, dimmed once stale, rather than a recovery block.

### Freshness footer

A detail with no tabs is the state block alone, and the block already names the failure, so the footer gives only the age: "Updated 6 min ago", "This machine updated just now", or "Not updated yet", which reads "Updating…" while a refresh runs. It never names the failure or says "retrying".

With tabs, Tokens and Cost don't show the block, so the footer names a failure that needs you in the error color, then the age of the sources that are still succeeding: "Signed out · This machine updated just now". With none, it gives the age of the readings on screen, or the failure alone. That age survives signing out and back in to the same account.

On the overview, a provider that retries a transient failure on its own leads in gray: "Codex retrying · Updated just now". Two or more providers read "2 providers retrying · Updated just now". The age truncates before the provider name. VoiceOver reads the same text. A failure that needs you, such as signed out, stays on that provider's row.

A local scan never makes a failed account look fresh. While an account retries beside a working local scan, the footer names the account readings and the age of their last read: "Limits updated 6 min ago · retrying", or "Limits not updated yet · retrying" before any read. An on-demand source that failed names its failure in gray instead, as a missing CLI does: "Timed out · Updated 20 min ago".

## Claude Code bindings

In Automatic, the overview shows the tightest account window. A used-up model limit rides in its caption, as [Lead allowance and partial limits](#lead-allowance-and-partial-limits) describes. Model rows follow the reported windows and reset times.

Fable is the example on the checked account.

Model limits appear only when reported. Limits shows extra usage spend when the collector reports the amount and currency. Enabled extra usage with a cap also shows the remaining budget.

The quota chart uses sampled observations, with resets and gaps. Keep its vertical reset rules.

Omit the horizontal current-window bracket. The Weekly tab reuses the chart over seven days.

That state is not drawn.

The window picker always lists every model or other limit that has a window, after the account windows and under its own name: "5-hour", "Weekly", "Fable". Model limits follow the meters' order. Whether a limit is featured changes only which segment Limits opens on, never the segments. A model limit's chart draws that limit's own history.

Show the weekly reset once above the All models and model-specific meters, as on the checked account. Verify the collector's reset values when binding.

Keep extra usage separate.

Constrain the native popover to the available screen height. Scroll tall content rather than shrinking the type.

## Local token history

### Scope and ranges

Use the heading "Token usage" with a small "This machine" scope label. History depth depends on retained records.

Use the native Select control ([Native controls](native-controls.md)) with 7, 14, 21, and 30-day ranges. The default is 30 days.

In the native app, selection updates the bars and date axis while preserving missing-data gaps.

### Daily and Calendar

Daily leaves missing days and recorded zeros empty at rest, with no standalone legend. Invisible per-date interaction regions show the date and "no data" for missing readings or "0 tokens" for recorded zero on hover or keyboard focus.

The date line uses the contrast-safe neutral foreground role, dark in light appearance and light in dark appearance, with matching thickness, position, and behavior. Calendar uses seven weekday columns, numbered days, and one compact scale row.

Its hover and keyboard focus show the exact date and tokens, preserving missing data and recorded zero.

Calendar intensity uses the muted accent study approved on October 7, 2026. Each accent has four increasing intensity steps; zero stays neutral and missing stays dashed.

The exact light and dark values are named native tokens documented in [Native theme](native-theme.md).

Keep system menu motion. Use the small theme curve for chart transitions.

With Reduce Motion, swap the data without movement.

### Provider shares

Provider shares use each provider's recorded days. Each provider contributes one token series with the same unit as the shown series.

A provider's total sums the days it recorded in the selected range, and partial days count. Its share is that total over the sum of every included provider's total.

A provider with no records in the range is left out. When the current provider or every other provider has no records, the view shows "Nothing to compare" with "Fewer than two providers have token records in this range."

### Donut interaction

The donut center shows the current provider's share and name. Hover updates the center and grows the hovered slice outward by 4 pt.

The other slices stay as drawn in Paper's hover specimen. The current provider keeps its accent.

With Reduce Motion, the values update without growth or easing.

Other providers take a neutral ramp by total, largest first: `neutral-8`, `neutral-6`, `neutral-4`, then `neutral-3`. Every peer keeps Paper's `neutral-7` edge, which clears 3:1 against the panel where the lighter fills do not.

Legend swatches use the same fill and edge as their slice.

### Coverage popover

A short coverage control reads "<n> providers" and opens a native Popover ([Native controls](native-controls.md)) titled "Recorded days". It lists each provider with "<days> of <range> days", in legend order, then reads "Percentages use each provider's recorded days." It adds "Coverage differs by provider." when the counts differ.

Paper's fixture, "28 of 30 days" with 37.7M and 8.8M tokens, predates this rule.

## Chart references

The native design adapts BK Lit's [custom center](https://github.com/bklit/bklit-ui/blob/5d699897b2dde26374cf15501dbaadbc52cea982/packages/ui/src/charts/pie-center.tsx) and [slice growth](https://github.com/bklit/bklit-ui/blob/5d699897b2dde26374cf15501dbaadbc52cea982/packages/ui/src/charts/pie-slice.tsx). Native controls and theme roles come from [Native theme](native-theme.md). Native charts use Swift Charts.

## Out of scope

- New themes, glyphs, or shaders.
- Web components from BK Lit charts, Mobbin, Cursor, Vercel, or Paper shaders. They informed the design but are not native dependencies.
- Universal provider totals or request and spend views without verified, comparable sources.
