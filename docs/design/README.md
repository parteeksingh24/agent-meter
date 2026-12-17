# Design references

This folder holds the native UI decisions, theme tokens, control rules, and artwork used to build Agent Meter in SwiftUI and Swift Charts.

## What is here

| Material | Location | Use |
| --- | --- | --- |
| Accepted decisions | [Accepted design](accepted-design.md "Accepted UI layout, copy, and interaction rules") | Canvas, favorites, charts, icons, and typography |
| Native tokens | [Native theme](native-theme.md "SwiftUI colors, typography, controls, and motion tokens") | SwiftUI colors, typography, controls, and motion |
| Native control behavior | [Native controls](native-controls.md "Control APIs, interaction states, focus, and sizing") | APIs, interaction states, menus, and native adaptations |
| Provider marks | [Provider artwork](assets/provider-marks/README.md "Four provider SVGs and compiled path data") | Four SVGs and the inline path data compiled into `ProviderMarks.swift` |
| Data limits | [Provider data contract](../provider-data.md "Verified provider sources, sign-in, and chart rules") | Which screens have a real data source |

## Design origin

Agent Meter's initial visual direction, color scale, and component roles started from a [Graphical](https://graphicalui.com "Graphical visual design system builder") theme export (**Untitled**) alongside explorations in Paper. Every active color, typography, spacing, radius, border, and motion token now lives natively in `Sources/AgentTray/Theme.swift` and [Native theme](native-theme.md "SwiftUI colors, typography, controls, and motion tokens").

The original Graphical web export (`GUI.md`, `gui/`, and its web skills) was removed after migrating those tokens into SwiftUI so contributors and coding agents have one native source of truth. In repositories retaining full history, `git show bddc66c:gui/themes/untitled-components.md` retrieves the archived reference.

Graphical named GT Standard M and Sidebar Geist Mono. Agent Meter bundles Inter and Geist Mono (SIL OFL 1.1) instead and registers them lazily on first use, with system proportional and monospaced fonts as fallbacks. See [Typography](native-theme.md#typography "Native font families, weights, and type scale").
