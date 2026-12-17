import Foundation
import Testing
@testable import AgentTrayCore

@Suite("Estimated cost from local transcripts")
struct EstimatedCostTests {
    private let scope = UsageScope(id: "machine", kind: .machine, label: "This machine")
    private let pricing = ModelPricing(rates: [
        "anthropic": ["claude-sonnet-4-5": ModelRates(input: 3, output: 15, cacheRead: Decimal(string: "0.3")!, cacheWrite: Decimal(string: "3.75")!)],
        "openai": ["gpt-5": ModelRates(input: Decimal(string: "1.25")!, output: 10, cacheRead: Decimal(string: "0.125")!, cacheWrite: Decimal(string: "1.25")!)],
    ])

    private func iso(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    private func data(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

    private func claude(_ id: String, model: String, input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0) throws -> LocalTokenEvent {
        try #require(ClaudeLocalUsageSource.event(data([
            "type": "assistant", "timestamp": "2026-10-01T12:00:00Z", "requestId": id,
            "message": ["id": id, "model": model, "stop_reason": "end_turn", "usage": [
                "input_tokens": input, "output_tokens": output,
                "cache_read_input_tokens": cacheRead, "cache_creation_input_tokens": cacheWrite]]])))
    }

    private func batches(_ events: [LocalTokenEvent], pricedAs provider: String) throws -> (tokens: DailyRecord, cost: DailyBatch) {
        var scan = LocalTranscriptScan(since: iso("2026-10-01T00:00:00Z"))
        for event in events { scan.add(event) }
        let batches = try scan.batches(provider: provider == "openai" ? .codex : .claude, scope: scope, sourceID: "local",
                                       timeZoneID: "UTC", now: iso("2026-10-01T18:00:00Z"), pricedAs: provider, pricing: pricing)
        return (try #require(batches[0].records.first), batches[1])
    }

    @Test("A day with an unpriced model prices the rest and counts the unpriced tokens")
    func mixedModels() throws {
        let priced = try claude("m1", model: "claude-sonnet-4-5", input: 1_000_000, output: 100_000)
        let unpriced = try claude("m2", model: "claude-unlisted-9", input: 300_000, output: 0)
        let (tokens, cost) = try batches([priced, unpriced], pricedAs: "anthropic")
        #expect(tokens.value == 1_400_000)
        #expect(cost.series.key.metric == .estimatedCost(currency: "USD"))
        #expect(cost.series.key.dataset == "local-transcripts")
        #expect(cost.series.title == "Estimated cost · This machine")
        let day = try #require(cost.records.first)
        // 1M input at $3 plus 100K output at $15; the unlisted model adds nothing
        #expect(day.value == Decimal(string: "4.5"))
        #expect(day.pricing == PricingCoverage(pricedTokens: 1_100_000, unpricedTokens: 300_000))
        #expect(day.pricing?.pricedShare.map { ($0 * 1000).rounded() } == 786)
    }

    @Test("Cache reads and writes bill at their own rates")
    func cacheHeavyDay() throws {
        let event = try claude("m1", model: "claude-sonnet-4-5", input: 1_000, output: 500, cacheRead: 1_000_000, cacheWrite: 200_000)
        #expect(event.tokens == TokenBreakdown(input: 1_000, output: 500, cacheRead: 1_000_000, cacheWrite: 200_000))
        #expect(event.model == "claude-sonnet-4-5")
        let (tokens, cost) = try batches([event], pricedAs: "anthropic")
        #expect(tokens.value == 1_201_500)
        // 0.003 input + 0.0075 output + 0.3 cache read + 0.75 cache write
        #expect(cost.records.first?.value == Decimal(string: "1.0605"))
        #expect(cost.records.first?.pricing == PricingCoverage(pricedTokens: 1_201_500, unpricedTokens: 0))
    }

    @Test("Claude's 1-hour cache writes are split out of cache_creation_input_tokens")
    func claudeHourCacheWrites() throws {
        let event = try #require(ClaudeLocalUsageSource.event(data([
            "type": "assistant", "timestamp": "2026-10-01T12:00:00Z", "requestId": "r1",
            "message": ["id": "m1", "model": "claude-sonnet-4-5", "stop_reason": "end_turn", "usage": [
                "input_tokens": 0, "output_tokens": 0, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 1_000_000,
                "cache_creation": ["ephemeral_5m_input_tokens": 250_000, "ephemeral_1h_input_tokens": 750_000]]]])))
        #expect(event.tokens == TokenBreakdown(input: 0, output: 0, cacheWrite: 250_000, cacheWriteHour: 750_000))
        let (tokens, cost) = try batches([event], pricedAs: "anthropic")
        #expect(tokens.value == 1_000_000)
        // 0.9375 for 5-minute writes at $3.75, then 4.5 for 1-hour writes at $6
        #expect(cost.records.first?.value == Decimal(string: "5.4375"))
    }

    @Test("A completed all-unpriced day carries explicit absence, while a day without tokens is $0")
    func unpricedDayIsMissing() throws {
        var scan = LocalTranscriptScan(since: iso("2026-09-30T00:00:00Z"))
        scan.add(try claude("m1", model: "claude-unlisted-9", input: 1_000, output: 0))
        let batches = try scan.batches(provider: .claude, scope: scope, sourceID: "local", timeZoneID: "UTC",
                                       now: iso("2026-10-01T18:00:00Z"), pricedAs: "anthropic", pricing: pricing)
        #expect(batches[0].records.map(\.value) == [0, 1_000])
        #expect(batches[1].records.map(\.value) == [0, 0])
        #expect(batches[1].records.last?.pricing == PricingCoverage(pricedTokens: 0, unpricedTokens: 1_000))
        #expect(batches[1].records.first?.period.start == iso("2026-09-30T00:00:00Z"))
    }

    @Test("Codex cache writes inside input_tokens bill at the write rate")
    func codexCacheWrites() throws {
        var state = CodexTranscriptState()
        _ = state.consume(try data(["type": "session_meta", "timestamp": "2026-10-01T12:00:00Z", "payload": ["id": "s1"]]))
        _ = state.consume(try data(["type": "turn_context", "timestamp": "2026-10-01T12:00:01Z", "payload": ["model": "claude-sonnet-4-5"]]))
        _ = state.consume(try data(["type": "event_msg", "timestamp": "2026-10-01T12:01:00Z", "payload": ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 1_000_000, "cached_input_tokens": 500_000, "cache_write_input_tokens": 200_000,
                                  "output_tokens": 0]]]]))
        let completed = state.consume(try data(["type": "event_msg", "timestamp": "2026-10-01T12:02:00Z", "payload": ["type": "task_complete"]]))
        let event = try #require(completed)
        #expect(event.tokens == TokenBreakdown(input: 300_000, output: 0, cacheRead: 500_000, cacheWrite: 200_000))
        let (tokens, cost) = try batches([event], pricedAs: "anthropic")
        #expect(tokens.value == 1_000_000)
        // 0.9 uncached + 0.15 cache read + 0.75 cache write
        #expect(cost.records.first?.value == Decimal(string: "1.8"))
    }

    @Test("Codex cached input is inside input_tokens and reasoning inside output_tokens")
    func codexCachedInsideInput() throws {
        var state = CodexTranscriptState()
        _ = state.consume(try data(["type": "session_meta", "timestamp": "2026-10-01T12:00:00Z", "payload": ["id": "s1"]]))
        _ = state.consume(try data(["type": "turn_context", "timestamp": "2026-10-01T12:00:01Z", "payload": ["model": "gpt-5"]]))
        _ = state.consume(try data(["type": "event_msg", "timestamp": "2026-10-01T12:01:00Z", "payload": ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000,
                                  "reasoning_output_tokens": 40_000, "total_tokens": 1_100_000]]]]))
        let completed = state.consume(try data(["type": "event_msg", "timestamp": "2026-10-01T12:02:00Z", "payload": ["type": "task_complete"]]))
        let event = try #require(completed)
        #expect(event.tokens == TokenBreakdown(input: 200_000, output: 100_000, cacheRead: 800_000))
        #expect(event.model == "gpt-5")
        let (tokens, cost) = try batches([event], pricedAs: "openai")
        // The token series keeps input plus output, cache included
        #expect(tokens.value == 1_100_000)
        // 0.25 uncached input + 0.1 cached input + 1.0 output
        #expect(cost.records.first?.value == Decimal(string: "1.35"))
    }

    @Test("A Codex turn after a model switch is priced at the new model, and only its own tokens")
    func codexModelSwitch() throws {
        var state = CodexTranscriptState()
        func line(_ type: String, _ payload: [String: Any]) throws -> Data {
            try data(["type": type, "timestamp": "2026-10-01T12:00:00Z", "payload": payload])
        }
        func usage(_ input: Int, _ output: Int) throws -> Data {
            try line("event_msg", ["type": "token_count", "info": ["total_token_usage": ["input_tokens": input, "output_tokens": output]]])
        }
        _ = state.consume(try line("session_meta", ["id": "s1"]))
        _ = state.consume(try line("turn_context", ["model": "gpt-5"]))
        _ = state.consume(try usage(1_000_000, 0))
        let first = try #require(state.consume(try line("event_msg", ["type": "task_complete"])))
        _ = state.consume(try line("turn_context", ["model": "gpt-unlisted"]))
        _ = state.consume(try usage(1_500_000, 0))
        let second = try #require(state.consume(try line("event_msg", ["type": "task_complete"])))
        let (tokens, cost) = try batches([first, second], pricedAs: "openai")
        #expect(tokens.value == 1_500_000)
        #expect(cost.records.first?.value == Decimal(string: "1.25"))
        #expect(cost.records.first?.pricing == PricingCoverage(pricedTokens: 1_000_000, unpricedTokens: 500_000))
    }

    @Test("Coverage persists with the cost record and sums over the recorded days")
    func coverageRoundTrip() async throws {
        let db = try UsageDatabase()
        let connection = ProviderConnection(id: "claude-local", provider: .claude, title: "Claude Code")
        let binding = try await db.setActiveBinding(connection: connection, scopes: [scope])
        let now = iso("2026-10-02T18:00:00Z")
        let query = try DailyQuery(endDay: now, range: .seven, timeZoneID: "UTC")
        let descriptor = SeriesDescriptor(key: SeriesKey(provider: .claude, scopeID: scope.id, metric: .estimatedCost(currency: "USD"),
                                                         dataset: "local-transcripts", timeZoneID: "UTC"),
                                          scope: scope, sourceID: "local", title: "Estimated cost · This machine")
        let records = [
            DailyRecord(period: query.periods[5], value: 2, coverage: .partial, pricing: PricingCoverage(pricedTokens: 900, unpricedTokens: 100)),
            DailyRecord(period: query.periods[6], value: 1, coverage: .partial, pricing: PricingCoverage(pricedTokens: 1_000, unpricedTokens: 0)),
        ]
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "local", now: now)
        try await db.apply(attempt, updates: [], daily: [DailyBatch(series: descriptor, records: records, scanComplete: true)], receivedAt: now)
        let total = try #require(try await db.dailySeries(descriptor, query: query).recordedTotal)
        #expect(total.amount == 3)
        #expect(total.pricing == PricingCoverage(pricedTokens: 1_900, unpricedTokens: 100))
        #expect(total.pricing?.pricedShare == 0.95)
    }

    @Test("Coverage on a token series is rejected")
    func coverageOnlyOnCost() async throws {
        let db = try UsageDatabase()
        let connection = ProviderConnection(id: "claude-local", provider: .claude, title: "Claude Code")
        let binding = try await db.setActiveBinding(connection: connection, scopes: [scope])
        let now = iso("2026-10-02T18:00:00Z")
        let query = try DailyQuery(endDay: now, range: .seven, timeZoneID: "UTC")
        let descriptor = SeriesDescriptor(key: SeriesKey(provider: .claude, scopeID: scope.id, metric: .tokens(.inputOutputIncludingCache),
                                                         dataset: "local-transcripts", timeZoneID: "UTC"),
                                          scope: scope, sourceID: "local", title: "Tokens · This machine")
        let record = DailyRecord(period: query.periods[6], value: 5, coverage: .partial, pricing: PricingCoverage(pricedTokens: 5, unpricedTokens: 0))
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "local", now: now)
        await #expect(throws: UsageError.invalidValue) {
            try await db.apply(attempt, updates: [], daily: [DailyBatch(series: descriptor, records: [record], scanComplete: true)], receivedAt: now)
        }
    }
}
