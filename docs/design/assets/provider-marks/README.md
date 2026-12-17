# Provider artwork

These four SVG marks are the reference shapes compiled into [`ProviderMarks.swift`](../../../../Sources/AgentTray/ProviderMarks.swift). The `.svg` files themselves are not copied into the app bundle. Label the Codex, Grok, and Antigravity rows by product name, not by vendor.

| File | Provider | Original source |
| --- | --- | --- |
| [openai-blossom.svg](openai-blossom.svg) | Codex (OpenAI) | [OpenAI Realtime Agents](https://github.com/openai/openai-realtime-agents/blob/6f5f0de/public/openai-logomark.svg) |
| [xai-mark.svg](xai-mark.svg) | Grok (xAI) | `docs.x.ai` light and dark favicon SVG, served October 5, 2026 |
| [antigravity-mark.svg](antigravity-mark.svg) | Antigravity (Google) | Silhouette from the lobe-icons Antigravity icon, as shipped in T3 Code's marketing assets, saved December 5, 2026 |
| [claude-spark.svg](claude-spark.svg) | Claude Code | [Claude favicon](https://claude.ai/favicon.svg), unaltered spark saved October 7, 2026 |

[paths.json](paths.json) holds the inline path data. Use each mark only for its own provider.

The Claude SVG matches the first-party favicon byte for byte. Its SHA-256 is `b150888bc7257af83e3b85d3c2be4294f88986026f8168f6c12fc1fde6697350`.

## Usage terms and attribution

- These marks belong to their respective owners (Anthropic, OpenAI, xAI, and Google) and are excluded from the project's MIT license grant.
- Use each mark unmodified and only to identify its supported provider inside the app UI. Never combine a mark with Agent Meter's own branding or imply vendor endorsement or affiliation.
- Upstream MIT notices for SVG path data (`openai/openai-realtime-agents` and `lobehub/lobe-icons`) and the bundled trademark notice live in [THIRD-PARTY-NOTICES.txt](../../../../Resources/Licenses/THIRD-PARTY-NOTICES.txt) and ship inside the packaged `.app` bundle.
- Vendor brand guidelines (such as [Anthropic's trademark guidelines](https://www.anthropic.com/legal/trademark-guidelines)) reserve trademark rights to each vendor; brand owners may request removal or replacement through repository issues or [SECURITY.md](../../../../SECURITY.md).
