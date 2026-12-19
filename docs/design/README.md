# Design references

This folder holds the native UI decisions, theme tokens, control rules, and artwork used to build Agent Meter in SwiftUI and Swift Charts.

## What is here

| Material | Location | Use |
| --- | --- | --- |
| Accepted decisions | [Accepted design](accepted-design.md) | Canvas, favorites, charts, icons, and typography |
| Native tokens | [Native theme](native-theme.md) | SwiftUI colors, typography, controls, and motion |
| Native control behavior | [Native controls](native-controls.md) | APIs, interaction states, menus, and native adaptations |
| Provider marks | [Provider artwork](assets/provider-marks/README.md) | Four SVGs and the inline path data compiled into `ProviderMarks.swift` |
| Data limits | [Provider data contract](../provider-data.md) | Which screens have a real data source |

## Design origin

Agent Meter began with the **Untitled** theme in [Graphical](https://graphicalui.com). The Paper mockups adapted its colors and component roles for macOS. Graphical supplied states the mockups omitted, including hover and disabled controls.

The native SwiftUI implementation replaced the web export. [Theme.swift](../../Sources/AgentTray/Theme.swift) defines the tokens. [Native theme](native-theme.md) maps them to the original roles and documents the [fonts](native-theme.md#fonts).
