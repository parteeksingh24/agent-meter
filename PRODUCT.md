# Product

> The [accepted design](docs/design/accepted-design.md) and the [provider data contract](docs/provider-data.md) take precedence over this file.

## Register

product

## Users

Agent Meter is a native macOS utility for developers who use several AI coding agents and want a quick view of quota, estimated cost, recent activity, and provider health without opening each agent.

## Product purpose

Provide a compact, trustworthy menu-bar view of Claude Code, Codex, Grok, and Antigravity. Each provider shows the metrics it actually reports.

Success means the user can identify current usage, reset timing, estimated cost, recent activity, and stale or unavailable data in a few seconds.

## Brand personality

Calm, precise, compact. Copy is direct and operational.

The interface should feel native to macOS and visually quiet during repeated daily use.

## Anti-references

Avoid a generic web dashboard inside a popover, nested cards, decorative glass effects, terminal cosplay, excessive gradients, and provider branding that overwhelms the data.

## Design principles

- Make freshness and data provenance obvious.
- Prefer one readable hierarchy over a wall of metrics.
- Treat unavailable data as a normal, useful state.
- Preserve familiar macOS behaviors and controls.
- Read usage metadata without collecting conversation content or secrets.

## Accessibility and inclusion

Accessibility requirements:

- Support VoiceOver and keyboard navigation.
- Support increased contrast and Reduce Motion.
- Use status indicators that work without color.
- Keep layouts readable at macOS accessibility text sizes.
