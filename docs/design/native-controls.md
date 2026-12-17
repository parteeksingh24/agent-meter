# Native controls

This page describes the shared native controls and their Graphical mappings. [Native theme](native-theme.md) owns the token values. [Accepted design](accepted-design.md) owns screen behavior.

## Control map

| Control | Graphical source |
| --- | --- |
| `ThemeButtonStyle` (`.themePrimary`, `.themeSecondary`, `.themeIcon`) | Button primary, outline, ghost |
| `UsageMeter(percent:tone:accessibilityLabel:)` | Meter, Paper usage meter |
| `UnderlineTabs(selection:tabs:accessibilityLabel:)` | Tabs |
| `SegmentedControl(selection:segments:accessibilityLabel:)` | Segmented control |
| `SelectField(selection:options:accessibilityLabel:)` | Select |
| `ChartTooltip`, `AxisLabelRow` | Chart tooltip, axis |
| `themeText`, `themeSurface`, `themeDivider` | Foundations |
| `AppearancePreference` | Customize |

## ThemeButtonStyle

`ThemeButtonStyle` wraps native `Button`, so keyboard activation, focus, and VoiceOver are unchanged. Disabled labels use `neutral-6`.

Disabled primary and secondary edges use `neutral-4` at 20%.

## UsageMeter

`UsageMeter` takes the provider's reported percentage as `Double?`. `nil` or non-finite draws the dashed "no data" outline and reads "no data". The meter does not animate.

## UnderlineTabs

`UnderlineTabs` is generic over any `Hashable` selection. Labels are neutral.

The selection has medium weight and a 2 pt `neutral-10` underline. The list line uses `neutral-4`.

Left and right arrows move selection, and move focus with it when keyboard navigation is on. Without it, buttons cannot hold focus, and focus stays where it was.

Selected, focused, and hovered labels are `neutral-10`. Disabled labels are `neutral-4`.

Only hover eases. Selected tabs carry the `isSelected` trait.

## SegmentedControl

The control uses a `Theme.Segmented` track and raised thumb. Arrow keys move selection.

A hovered segment fills `neutral-3`, or `neutral-4` on the dark track. Disabled labels are `neutral-6`. `verticalPadding` is 4 pt, and 3 pt in Customize.

The control is used for appearance, limit windows, and chart views.

## SelectField

### Trigger

The trigger uses the `field` surface and `label` text.

Hover turns the edge `neutral-5`.

Disabled is a `neutral-3` fill, a `neutral-6` label, and a `neutral-4` edge at 20%.

The trigger hugs its title and truncates at `maxWidth` (200 pt), unless `reservesWidestOption` reserves the widest option.

### Menu rows

Options open Paper's menu in a `MenuPanel` child window 4 pt below the trigger.

The menu uses the `menu` surface and `caption` rows 24 pt tall.

It is at most the popover's width, and longer titles truncate at the tail.

Highlighted rows are `neutral-3`.

The selected row is `neutral-2` with a 12 pt check.

### Keys and dismissal

Arrows, Home, End, Return, Space, Escape, and type-select work, and outside clicks dismiss.

### Section headers

An option's `section` groups consecutive options under a header row: `label` text in `neutral-7`, 24 pt tall, bottom-aligned in the option titles' lane, with no hover or highlight.

Arrows, type-select, and clicks skip headers.

Type-select also matches the section name.

### Labels and details

The trigger and VoiceOver value read "Section · title", and the spoken highlight reads "Section, title".

An option's `detail` follows the title as " · detail" in `neutral-7` on the trigger, as one line that truncates together, and as plain text in the menu and VoiceOver value. `ScopeChips` uses the same menu.

## ChartTooltip

`ChartTooltip` uses the tooltip surface roles. Axis labels are drawn in the chart overlay so edge labels are never truncated.

## themeText

These helpers apply typography bundles, surfaces, and dividers. `themeText` makes each line box exactly the step's line height. A taller font, such as Inter at `xl`, overhangs it evenly.

## AppearancePreference

`AppearancePreference` supports System, Light, and Dark. `nsAppearance` sets `NSApp.appearance`; `colorScheme` serves previews.

## Native adaptations

### Window shadow

SwiftUI shadows have no spread. Each layer uses a radius of half the CSS blur, so the -12 and -4 spreads are lost.

The MenuBarExtra window draws its own system shadow, so `popover` is for in-content specimens and floating panels.

### Panel height

The MenuBarExtra window fits its content. When a screen gets shorter, the panel resizes its window in the same update, keeping the top edge fixed.

Otherwise the window shrinks a frame late, and for that frame the shorter screen draws centered in the old window, half the height change too low.

### Edges

`0 0 0 1px` box shadows become a 1 pt stroke outside the shape. Inset edges use `strokeBorder`.

### Focus

Controls keep the system focus ring instead of Graphical's `focus-ring-outline`. It follows the user's accent and contrast settings.

Charts are the exception: a click focuses them for arrow-key stepping, and the selected sample or day and its tooltip show that focus instead of a ring around the plot.

### Hover

Graphical's ghost hover is `neutral-3` at 20%, which is invisible on `neutral-1`. Icon and secondary buttons use solid `neutral-3` on hover and `neutral-4` on press, both existing theme roles.

### Tab rest color

Paper uses `neutral-7` for unselected tabs, which overrides Graphical's `neutral-6`. Hover uses Graphical's `neutral-10`.

### Menus

The Select menu is Paper's, not the system's. It is a borderless child panel of the popover window, so it moves with the popover.

The popover stays key, and event monitors deliver keys and outside clicks to the menu. It hangs from the trigger's trailing edge when the trigger ends its row, as Paper's range menu does, and from the leading edge otherwise.

It opens below the trigger, or above when it fits only there. It stays 12 pt inside the screen's visible frame.

A list that fits neither way scrolls inside the surface, below the trigger unless that leaves under 160 pt and above has more room. Keys and type-select scroll the highlighted row into view instantly, with its section header.

Hover never scrolls. It opens instantly.

A pointer close fades over `Motion.small`. Keyboard and Reduce Motion closes are instant.

The panel keeps VoiceOver focus on the trigger, so it announces the highlighted option.

### Coverage popover

A pointer open fades in and scales from `popupScale` over `Motion.small`, anchored at the popover's bottom-leading corner, nearest the trigger. A pointer close only fades.

Space, Return, Escape, and Reduce Motion open and close it instantly.

### Favorites and Accounts reorder

Paper draws no drag state. The drag image is the row at `liftScale` on the `menu` surface, keeping the row's `neutral-2` fill, so it carries the menu shadow.

A pointer drop or context-menu move slides the rows over `Motion.small`. Keyboard, VoiceOver, and Reduce Motion moves land at once. An Accounts move waits for the catalog to save the order, so the slide runs on the update that brings it.

`keyboardReorder` moves a row with Option-Command-Up and Down, from the row or any control in it. Rows take focus only through keyboard navigation, as buttons do, and their focus ring follows the row's `s` radius. `DragHandle` is the shared handle: VoiceOver reads "Reorder" and the row's name, with Move up and Move down as its actions.

A new featured provider cross-fades the overview's featured block, opacity only, over `Motion.small`; Reduce Motion swaps it.

### Disabled switch

Paper draws none. It uses Graphical's Switch assignments: a `neutral-3` track and a `neutral-6` thumb, without the accent edge.

The thumb stays where the value left it.

A held switch (`ThemeSwitchStyle(held: true)`) is disabled but stays drawn on, because something else holds its value. Its accent track and edge drop to wash strength (`Theme.Opacity.wash`), so it reads as on and as not this switch's to change. A pinned account's show switch uses this style across additional accounts. The caller sets the reason as the tooltip and the VoiceOver hint.

### Refresh progress

Paper draws no busy state. While a refresh runs, the disabled footer glyph turns once per `spinPeriod`, even after ⌘R, because the collectors can take about 20 s.

Reduce Motion keeps only the disabled dim.

### Line height

SwiftUI has no line-height property. `themeText` adds leading and padding from the resolved font's default line height.

### Tiny values

A meter fill is never narrower than its height, so a small reported value still shows as a dot.
