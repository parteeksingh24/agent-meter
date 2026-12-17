# Native theme map

This page maps each original [Graphical](https://graphicalui.com) and Paper design role to its native SwiftUI definition. [`Theme.swift`](../../Sources/AgentTray/Theme.swift) owns the literal theme values. [`Components.swift`](../../Sources/AgentTray/Components.swift) holds the shared controls that consume them.

The [accepted design](accepted-design.md) overrides the original Graphical export. When a native value changes, update this page and `Theme.swift` together.

## Source

- Original Paper explorations ("Approved design" page, read October 7, 2026 at token hash `87c7371a`).
- Values came from `get_tokens`, `get_jsx`, and `get_computed_styles` on the accent specimens, Customize, Row states, Claude Code Limits and Tokens, and token chart views, in both appearances.
- [Graphical](https://graphicalui.com) theme **Untitled** and its component assignments (originally imported from Graphical's web export and now translated into `Theme.swift`) filled states that Paper did not draw, such as hover and disabled.

## How roles resolve

`ThemeColor` holds one sRGB value per appearance and conforms to `ShapeStyle`. It resolves from the SwiftUI environment's `colorScheme`, so `foregroundStyle`, `fill`, `background`, and `strokeBorder` follow Light, Dark, and the user's `AppearancePreference` without per-view branching. `color(for:)` returns a concrete `Color.Resolved` for APIs that need a `Color`, such as shadows and gradient stops.

The accent comes from `EnvironmentValues.accentChoice`. Set it once at the app boundary, next to the appearance.

## Colors

Paper's `-dark` tokens fold into the same Swift role.

| Paper / Graphical | Swift | Light | Dark |
| --- | --- | --- | --- |
| `neutral-1` … `neutral-10` | `Theme.Colors.neutral1` … `neutral10` | `#FFFFFF` … `#000000` | `#000000` … `#FFFFFF` |
| `color-1`, `color-1-dark` | `Theme.Colors.color1` | `#E0E709` | `#F4F83B` |
| `color-2`, `color-3`, `color-4` | `Theme.Colors.color2` … `color4` | `#76EF6B`, `#009FF0`, `#E864FF` | same |
| `success`, `warning`, `error` | `Theme.Colors.success`, `warning`, `error` | `#76EF6B`, `#FFA344`, `#FF5263` | same |
| `error-text` | `Theme.Colors.errorText` | `#C4303F` | `#FF5263` (Paper uses `error`) |
| `edge-light`, `edge-dark` | `Theme.Colors.edge` | black 10% | white 10% |
| `primaryForeground` | `Theme.Colors.primaryForeground` | `neutral-9` | `neutral-2` |
| `-transparent` | `ThemeColor.transparent()` | 20% opacity | 20% opacity |
| `opacity-wash` | `Theme.Opacity.wash` | 45% | 45% |

## Accent roles

`AccentChoice` is Neon (default), Teal, Blue, or Purple. Status colors, spend bars, and provider marks never change with the accent.

| Role | Swift | Light | Dark |
| --- | --- | --- | --- |
| Meter body, selected point | `accent.fill` | `color-1`, `usage-fill-teal`, `color-3`, `color-4` | `color-1-dark`, `usage-fill-teal`, `color-3`, `color-4` |
| Line, bridge dots, current point | `accent.ink` | `usage-ink-neon`, `-teal`, `-blue`, `-purple` | same as fill |
| 1 pt inset meter edge | `accent.fillEdge` | ink | none |

## Status

| Role | Swift | Light | Dark |
| --- | --- | --- | --- |
| Warning meter fill | `Theme.Status.warningFill` | `warning` | `warning` |
| Warning meter edge | `Theme.Status.warningEdge` | `usage-warning-edge` | none |
| Warning text and outage glyph | `Theme.Status.warningInk` | `usage-warning-edge` (5.0:1 on white) | `warning` (10.6:1 on black) |
| Exhausted meter track | `Theme.Status.exhaustedTrack` | `error` at 28% | `error` at 28% |
| Degraded pill fill and ink | `Theme.Status.degradedPillFill`, `degradedPillInk` | `warning` at 12%, `usage-warning-edge` (4.7:1 on the wash) | `warning` at 12%, `warning` (9.1:1) |
| Outage pill fill and ink | `Theme.Status.outagePillFill`, `outagePillInk` | `warning`, light `neutral-9` (7.7:1) | same |
| Pill hover edge, press wash | `Theme.Opacity.pillHoverEdge`, `pillPressTint` | the pill's ink at 30%, 12% | same |
| Pill geometry | `Theme.Layout.pillInsets`, `pillGlyph` | 1 × 7 pt around `label` text, 10 pt open-page glyph | same |
| Stale icon and marks | `Theme.Opacity.staleIcon`, `staleMark` | 50%, 40% | 50%, 40% |

## Typography

`Theme.TextStep` holds Graphical sizes and line heights:

| Step | Size / line height |
| --- | --- |
| `xxs` | 10 / 14 |
| `xs` | 12 / 16 |
| `s` | 14 / 20 |
| `m` | 16 / 24 |
| `l` | 24 / 32 |
| `xl` | 36 / 40 |
| `xxl` | 48 / 52 |

Weights are regular, medium, and heavy, meaning bold. `themeText(_:)` applies the whole bundle. It adds leading and vertical padding so each line reaches its step's line height with the resolved font.

| Preset | Bundle | Paper use |
| --- | --- | --- |
| `display` | ui, `xl`, medium, display tracking, tabular digits | Headroom value, balance, actual cost |
| `displaySmall` | ui, `l`, medium, display tracking, tabular digits | Donut center share |
| `heading` | ui, `m`, medium | Empty-state title |
| `title` | ui, `s`, medium | Nav title, provider name, selected tab |
| `body` | ui, `s`, regular | Row labels, unselected tab |
| `label` | ui, `xs`, medium | Section headers, compact Select and buttons |
| `caption` | ui, `xs`, regular | "left", "This machine", "Updated" |
| `value` | data, `s`, medium | Percentages and amounts in rows |
| `dataCaption` | data, `xs`, regular | Countdown, tooltip date |
| `dataLabel` | data, `xs`, medium | Customize glyph preview number |
| `axis` | data, `xxs`, regular | Axis labels, calendar days |
| `axisEmphasis` | data, `xxs`, medium | "today" |

Display tracking is Paper's `tracking-display`, -0.02em, applied as points at the step size.

### Fonts

The `ui` role is Inter and the `data` role is Geist Mono. The app bundles both, so every machine renders the Paper families:

- Inter 4.1 and Geist Mono 1.700 (from the Geist 1.7.2 release), static Regular, Medium, and Bold TTFs. Variable fonts are left out because weight matching on them is unreliable.
- Both are licensed under the SIL Open Font License 1.1. The files and their licenses live in `Sources/AgentTray/Resources/Fonts/`.
- SwiftPM copies them into `AgentTray_AgentTray.bundle`. `scripts/package.sh` places that bundle in `Contents/Resources/`.

[`AppFonts.register()`](../../Sources/AgentTray/AppFonts.swift) registers the files for the process with the synchronous per-file `CTFontManagerRegisterFontsForURL` call. `Theme.FontRole` calls `AppFonts.register()` lazily before checking each family once, so registration always runs before the first font lookup regardless of entry point. The call is idempotent.

If a family is unavailable, the log says so under subsystem `io.github.parteeksingh24.AgentMeter`, category `fonts`, and the role falls back to the system font. `ui` uses SF Pro through `NSFont.systemFont`. `data` uses SF Mono through `NSFont.monospacedSystemFont`. Sizes are fixed points, as in Paper.

## Spacing, radius, and borders

| Scale | Values (pt) |
| --- | --- |
| `Theme.Spacing` | zero 0, xxs 4, xs 8, s 12, m 16, l 24, xl 32, xxl 48 |
| `Theme.Radius` | zero 0, xs 3, s 6, m 9, l 17, xl 26. Use `Capsule` for `full`. |
| `Theme.Border` | none 0, s 1, m 1, l 2 |
| `Theme.Layout` | popover width 420 (`container-popover`), icon button 28, mark slot 22, meter height 6, row gap 10, control inset 10, state block top 20 |

`Theme.Layout.rowGap` is the 10 pt gap between a row's columns: mark, name, controls, and handle, and a meter row's label, meter, and value. `controlInset` is the 10 pt horizontal inset of the secondary button and the Select trigger. `markSlot` is the 22 pt square a provider mark draws in. Customize's accounts card keeps that height when it shows no mark. `stateBlockTop` is Paper's state block top, 20 pt from the nav bar or the tabs to the block's heading. The detail's loading skeleton and the empty overview start there too.

Other Paper structural values, such as 14 pt readout padding, stay at the layout site and are not theme tokens. These intentional exceptions also stay literal:

- The detail nav bar and the footer trail at 10 pt, not `Spacing.m`. Their last control is a 28 pt icon button, so its glyph sits about 18 pt in from the edge, mirroring the back glyph on the leading side.
- Customize's Favorites and Additional accounts cards pad 6 pt vertically around one-line rows. Codex account cards pad 8 pt (`Spacing.xs`) around two-line rows, a name over a caption.

## Surfaces and shadows

`themeSurface(_:)` draws the fill, clips content, adds an edge, and adds each shadow layer on its own shape so the layers do not compound.

| `Theme.Surface` | Fill | Radius | Edge | Shadow |
| --- | --- | --- | --- | --- |
| `popover` | `neutral-1` | l | `edge`, outside | window |
| `outline` | `neutral-1` | s | `neutral-4`, outside | none |
| `floating` | `neutral-1` | m | `edge`, outside | window |
| `menu` | `neutral-1`, `neutral-2` dark | s | `edge`, outside | window |
| `field` | `neutral-1` / `neutral-2` dark | s | `neutral-4`, outside | field |
| `primaryAction` | `color-1` | s | `edge`, inside | none |
| `tooltip` | `neutral-10` | s | none | tooltip |

| `Theme.Shadows` | Paper value |
| --- | --- |
| `window` | Light: `#00000038 0 18 48 -12`, `#0000000F 0 2 6`. Dark: `#00000099 0 18 48 -12`. |
| `field` | Light: `#0000000A 0 1 1`. Dark: none. |
| `tooltip` | `#00000040 0 6 16 -4` |
| `segmentThumb` | Light: `#0000001F 0 1 3`. Dark: `#00000059 0 1 3`. |

`themeDivider(_:color:width:)` draws a one-sided hairline inside the view. The default is `neutral-3`. Tabs use `neutral-4`.

## Charts

| Role | Swift | Value |
| --- | --- | --- |
| Top grid, dashed grid, baseline | `Theme.Chart.gridTop`, `gridLine`, `baseline` | `neutral-3`, `neutral-4` dashed 2/3, `neutral-4`, 1 pt |
| Daily bar, today's bar | `Theme.Chart.bar`, `barToday` | `neutral-7` / `neutral-6` dark, `neutral-10` / `neutral-9` dark |
| Axis labels | `Theme.Chart.axisLabel`, `axisLabelToday` | `neutral-7`, `neutral-10` |
| History line, current point | `Theme.Chart.lineWidth`, `currentPointRadius`, `currentPointRing` | 1.5 pt, 4 pt with a 2 pt surface ring |
| Quota estimate | `Theme.Chart.projection`, `projectionDash`, `projectionPointRadius` | 1 pt `neutral-5`, dashed 2/3, hollow 2.5 pt end point with a 1 pt `neutral-6` ring, labeled in `axis` `neutral-7` |
| Quota reset rule and label | `Theme.Chart.resetRule`, `resetDash`, `resetLabel` | `neutral-9` dashed 2/2, label `neutral-8` |
| Unsampled quota gap | `Theme.Chart.gapLine`, `gapDash`, `gapLineWidth` | `neutral-5` dotted 1/4, 1.5 pt |
| Quota bridge | `Theme.Chart.bridgeDash` with `accent.ink` and `lineWidth` | Round dots, dash 0/3.5 with round caps, 1.5 pt. Adapted from the "Connect the gaps" option approved inline on October 8, 2026. Paper draws no bridge. |
| Hover and focus date line | `Theme.Chart.selectionRule`, `selectionRuleWidth` | `neutral-10`, 1 pt in both appearances |
| Tooltip | `Theme.Chart.tooltipFill`, `tooltipSecondary`, `tooltipValue`, `tooltipInsets` | `neutral-10`; date `neutral-6` / `neutral-5` dark; value `neutral-1`; 7 pt vertical and 10 pt horizontal inset |
| Unknown meter | `Theme.Chart.unknownMeterOutline`, `unknownMeterDash` | `neutral-5`, dashed 2/2 |
| Variant header amount | `Theme.Chart.headerValue` | data, `l`, medium, as `GP-0` headers draw it |
| Donut | `donutInnerRadius`, `donutOuterRadius`, `donutHoverGrowth` | 46, 60, +4 |
| Donut peer slices | `Theme.Chart.donutPeerRamp` | `neutral-8`, `neutral-6`, `neutral-4`, `neutral-3` by total, largest first, each with a `neutral-7` edge |

### Daily bar geometry

`barWidth(days:)` is 20 pt at 7 days and 7 pt at 14, 21, and 30 days, with a 1.5 pt corner. Paper draws only the 7- and 30-day states.

Swift Charts accepts `ThemeColor` in `foregroundStyle` at typecheck. Gradients need concrete colors from `color(for:)`.

## Calendar intensity

The calendar uses the muted accent ramp below, approved on October 7, 2026 (see the accepted design). The study is on the Paper artboard "17 Calendar intensity, muted accent (approved Oct 7)".

`accent.calendarSwatch(level)` returns a fill and a per-level foreground for levels one to four. Each fill is `color-mix(in oklch, source (20·n)%, neutral-3)`, precomputed to sRGB. The source is the light `usage-ink-*` role, or the dark fill.

| Accent | Light L1–L4 | Dark L1–L4 |
| --- | --- | --- |
| Neon | `#D0D9C5` `#B1C19C` `#94AA72` `#779346` | `#4E4F37` `#74763F` `#9DA043` `#C7CB43` |
| Teal | `#C8D9D8` `#A0C2C0` `#77ACA9` `#4C9593` | `#334847` `#376765` `#368785` `#2CA9A6` |
| Blue | `#C7D8E6` `#9FC0DB` `#76A8CF` `#4B90C3` | `#30414E` `#315774` `#2E6F9C` `#2487C5` |
| Purple | `#E3CAE7` `#D5A3DE` `#C67BD3` `#B650C7` | `#4D3951` `#724579` `#9851A4` `#BF5BD1` |

Day numbers are `neutral-10` on every light level. In dark, they are `neutral-10` (white) through L2 for Neon and Teal and through L3 for Blue and Purple. Above that, they are `neutral-1` (black). Every level has at least 4.77:1 contrast.

The other cell states stay neutral and stay distinct:

- Zero is `neutral-3`, with `neutral-7` text.
- Missing is an empty cell with a dashed 1 pt `neutral-6` outline and `neutral-7` text. Unknown is never drawn as zero.
- Hover and focus use a 2 pt `neutral-1` gap and a 1 pt `neutral-10` ring (`Theme.Calendar.ring*`) in both appearances.
- Cells are 24 pt tall with a `xs` radius and a 4 pt gap.

No Increase Contrast variant is defined, because none has been verified.

## Motion

| `Theme.Motion` | Duration | Curve | Use |
| --- | --- | --- | --- |
| `small` | 150 ms | `cubic-bezier(0.2, 0.8, 0.2, 1)` | Controls, hover color, same-date chart value changes, menu close fade |
| `large` | 300 ms | `cubic-bezier(0.16, 1, 0.3, 1)` | Disclosure panels and navigation surfaces |

`animation(reduceMotion:)` returns nil under Reduce Motion, so values swap without movement. `popupScale` (0.96), `liftScale` (1.02, a dragged favorite row), `pressDistance` (1 pt), and `spinPeriod` (1 s per linear turn of the refresh glyph) are separate tokens. Keyboard actions are not animated.

Tab selection, segment selection, and button press change instantly. Only pointer hover color and a changed value for the same chart dates use the small curve, both through `animation(reduceMotion:)`.

A range change or a new day replaces the chart's dates, so it is a cut.

Buttons do not use `pressDistance`. A `ButtonStyle` can't tell a click from Space or Return, so press feedback is the `neutral-4` fill alone, and keyboard activation never moves anything. The favorite star's easter egg is the one exception: `ThemeButtonStyle.onPointerPress` checks the current event, so only the mouse moves it.

### Easter eggs

`Theme.Motion.Egg` holds the [accepted easter eggs](accepted-design.md#easter-eggs). Each is pointer-only and skipped under Reduce Motion, except the doze, which only fades. Springs are `duration` / `bounce`, and they keep their velocity when clicks come fast.

| Egg | Trigger | Motion |
| --- | --- | --- |
| Logo poke | Click the detail header's mark | Squish to 0.85 from the base in 0.12 s, then back on a 0.4 s / 0.35 spring |
| Star pop | Mouse press and release on the favorite star | 0.85 while held. Adding lifts to 1.08 in 0.18 s, then settles on a 0.35 s / 0.4 spring. Removing springs back in 0.3 s |
| Donut ripple | Click the share donut's hole | Each slice grows 4 pt in drawing order, 60 ms apart, on a 0.25 s / 0.2 spring, holds 180 ms, then settles on a 0.35 s spring. Hover is ignored until 0.35 s after the last slice settles |
| 0% doze | Click a real 0% headroom readout | Lean −10° and drop 4 pt on a 0.5 s / 0.2 spring. Two breaths of `scale(1.03, 0.93)` over 2.6 s. "left" at 40%. Four drawn 7 pt z's (1.5 pt `neutral-6` stroke, round caps), outside the lean. Each z's bottom-leading corner starts 4 pt in from the trailing edge of "0%" and 6 pt below the top of its line, so the rise stays clear of the provider name. Z number i starts at 0.3 s + 0.45 s × i and lives 1.1 s on one ease-in-out. At 0, 30, 88, and 100% of its eased life it sits at (0, 0), (4, −3), (13, −7), and (14, −8) pt, scaled 0.06, 1.05, 1.15, and 0.05, turned 0, 3°, −3°, and 0, mirrored for odd i. Wake after 2.9 s on a 0.45 s / 0.3 spring. Reduce Motion: nothing moves. One 8 pt z, its corner 2 pt in from the trailing edge and level with the top of the line, fades in over the first 15% of 2 s and out over the last 15% on CSS `ease`, while the digits dim to 55% |

## Shared controls

See [Native controls](native-controls.md) for control APIs, interaction states, menus, focus, panel sizing, and motion adaptations.

## Gaps

- **Primary action color.** `primaryAction` uses `color-1` under every accent, following Graphical's `primaryActionColor`. Paper only draws it under Neon.
- **Unrendered states.** Increase Contrast and vibrancy have not been rendered in the real popover. Hover, keyboard focus, light, and dark were rendered in the launched app on October 7, 2026.
- **Icon sizes.** SF Symbols stand in for Paper's line icons, at Paper's 8 to 15 pt sizes. The Graphical icon family is not included in the repo.
