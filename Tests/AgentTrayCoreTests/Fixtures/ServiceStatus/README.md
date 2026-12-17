# Service status fixtures

Captured from the vendors' public feeds on October 12, 2026. Each returned HTTP 200 with `AgentTray/1.0` as the User-Agent. Fixtures retain fields the parsers read. Account data and credentials are absent.

| Fixture | Source | Trimmed fields |
| --- | --- | --- |
| `openai.json` | <https://status.openai.com/api/v2/status.json> | `status` |
| `claude.json` | <https://status.claude.com/api/v2/status.json> | `status` |
| `xai.xml` | <https://status.x.ai/feed.xml> | Channel metadata and the first two items' titles, dates, and categories |

Tests add synthetic active xAI items, unknown states, and malformed responses to cover cases absent from these captures. Those mutations are test scenarios, not captured incidents.
