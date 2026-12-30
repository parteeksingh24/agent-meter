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

    @Test("Codex token_usage_record prices per response, falls back on mixed turns, and deduplicates across forks")
    func codexResponseRecords() throws {
        func line(_ type: String, _ payload: [String: Any], at ts: String = "2026-10-01T12:00:00Z") throws -> Data {
            try data(["type": type, "timestamp": ts, "payload": payload])
        }
        var parent = CodexTranscriptState()
        _ = parent.consume(try line("session_meta", ["id": "s1"]))
        _ = parent.consume(try line("turn_context", ["model": "gpt-5"]))
        let r1 = try #require(parent.consume(try line("token_usage_record", [
            "response_id": "resp-1", "model": "gpt-5",
            "usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]])))
        // Cumulative token_count + task_complete for the same turn must not double-count
        _ = parent.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]]]))
        #expect(parent.consume(try line("event_msg", ["type": "task_complete"])) == nil)
        // A later turn in the same session lacking token_usage_record still falls back cleanly to cumulative deltas
        _ = parent.consume(try line("turn_context", ["model": "gpt-5"]))
        _ = parent.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 1_200_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]]]))
        let fallbackTurn = try #require(parent.consume(try line("event_msg", ["type": "task_complete"])))
        // A forked child session copying resp-1 deduplicates by response_id
        var fork = CodexTranscriptState()
        _ = fork.consume(try line("session_meta", ["id": "s2", "forked_from_id": "s1"]))
        let copied = try #require(fork.consume(try line("token_usage_record", [
            "response_id": "resp-1", "model": "gpt-5",
            "usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]])))
        var scan = LocalTranscriptScan(since: iso("2026-10-01T00:00:00Z"))
        for event in [r1, fallbackTurn, copied] { scan.add(event) }
        let result = try scan.batches(provider: .codex, scope: scope, sourceID: "local", timeZoneID: "UTC",
                                      now: iso("2026-10-01T18:00:00Z"), pricedAs: "openai", pricing: pricing)
        // 1,100,000 from resp-1 + 200,000 from fallbackTurn = 1,300,000; $1.35 + $0.25 = $1.60
        #expect(result[0].records.first?.value == 1_300_000)
        #expect(result[1].records.first?.value == Decimal(string: "1.6"))
        // Mixed turns also stay exact when a response turn omits token_count (or ends on turn_aborted),
        // carries a thread_token_usage that excludes earlier legacy turns, and alternates fallback -> response -> fallback
        var noTokenCount = CodexTranscriptState()
        _ = noTokenCount.consume(try line("session_meta", ["id": "s3"]))
        _ = noTokenCount.consume(try line("turn_context", ["model": "gpt-5"]))
        _ = noTokenCount.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 200_000, "cached_input_tokens": 0, "output_tokens": 0]]]))
        let legacyFirst = try #require(noTokenCount.consume(try line("event_msg", ["type": "task_complete"])))
        _ = noTokenCount.consume(try line("turn_context", ["model": "gpt-5"]))
        let responseMiddle = try #require(noTokenCount.consume(try line("token_usage_record", [
            "response_id": "resp-2", "model": "gpt-5",
            "usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000],
            "thread_token_usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]])))
        // Duplicate response_id in the same file must not advance the watermark twice
        _ = noTokenCount.consume(try line("token_usage_record", [
            "response_id": "resp-2", "model": "gpt-5",
            "usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000],
            "thread_token_usage": ["input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]]))
        #expect(noTokenCount.consume(try line("event_msg", ["type": "turn_aborted"])) == nil)
        _ = noTokenCount.consume(try line("turn_context", ["model": "gpt-5"]))
        _ = noTokenCount.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 1_400_000, "cached_input_tokens": 800_000, "output_tokens": 100_000]]]))
        let legacyLast = try #require(noTokenCount.consume(try line("event_msg", ["type": "task_complete"])))
        var mixedScan = LocalTranscriptScan(since: iso("2026-10-01T00:00:00Z"))
        for event in [legacyFirst, responseMiddle, legacyLast] { mixedScan.add(event) }
        let mixed = try mixedScan.batches(provider: .codex, scope: scope, sourceID: "local", timeZoneID: "UTC",
                                          now: iso("2026-10-01T18:00:00Z"), pricedAs: "openai", pricing: pricing)
        // 200k ($0.25) + 1.1M ($1.35) + 200k ($0.25) = 1.5M tokens, $1.85
        #expect(mixed[0].records.first?.value == 1_500_000)
        #expect(mixed[1].records.first?.value == Decimal(string: "1.85"))
    }

    @Test("Legacy Codex turn_aborted flushes pending tokens without leaking into the next turn")
    func codexTurnAborted() throws {
        var state = CodexTranscriptState()
        func line(_ type: String, _ payload: [String: Any]) throws -> Data {
            try data(["type": type, "timestamp": "2026-10-01T12:00:00Z", "payload": payload])
        }
        _ = state.consume(try line("session_meta", ["id": "s1"]))
        _ = state.consume(try line("turn_context", ["model": "gpt-5"]))
        _ = state.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 400_000, "output_tokens": 0]]]))
        let aborted = try #require(state.consume(try line("event_msg", ["type": "turn_aborted"])))
        _ = state.consume(try line("turn_context", ["model": "gpt-unlisted"]))
        _ = state.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 600_000, "output_tokens": 0]]]))
        let next = try #require(state.consume(try line("event_msg", ["type": "task_complete"])))
        let (tokens, cost) = try batches([aborted, next], pricedAs: "openai")
        #expect(tokens.value == 600_000)
        // Only the 400k aborted gpt-5 tokens are priced ($0.50); the 200k unlisted turn is unpriced
        #expect(cost.records.first?.value == Decimal(string: "0.5"))
        #expect(cost.records.first?.pricing == PricingCoverage(pricedTokens: 400_000, unpricedTokens: 200_000))
    }

    @Test("Oversized non-usage lines do not mark a transcript scan incomplete or block unpriced coverage")
    func oversizedNonUsageLinesKeepCompleteness() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blob = String(repeating: "a", count: 1_100_000)
        let claudeFile = root.appendingPathComponent("claude.jsonl")
        let claudeLines = [
            #"{"type":"user","timestamp":"2026-10-01T11:00:00Z","content":"\#(blob)"}"#,
            #"{"type":"assistant","timestamp":"2026-10-01T12:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-unlisted","stop_reason":"end_turn","usage":{"input_tokens":500,"output_tokens":100}}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(claudeLines.utf8).write(to: claudeFile)
        let now = iso("2026-10-01T18:00:00Z")
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: claudeFile.path)
        let scan = try LocalTranscriptReader.scan(roots: [root], since: iso("2026-10-01T00:00:00Z"),
                                                  cache: LocalTranscriptCache<Void>(), initial: (),
                                                  isRelevant: ClaudeLocalUsageSource.isRelevant) { line, _ in
            ClaudeLocalUsageSource.event(line)
        }
        #expect(scan.complete)
        let result = try scan.batches(provider: .claude, scope: scope, sourceID: "local", timeZoneID: "UTC",
                                      now: now, pricedAs: "anthropic", pricing: pricing)
        #expect(result[0].records.first?.value == 600)
        #expect(result[1].records.first?.pricing == PricingCoverage(pricedTokens: 0, unpricedTokens: 600))
        // Codex oversized event_msg item_completed lines also stay complete
        let codexDir = root.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        let codexFile = codexDir.appendingPathComponent("codex.jsonl")
        let codexLines = [
            #"{"type":"event_msg","timestamp":"2026-10-01T11:00:00Z","payload":{"type":"item_completed","data":"\#(blob)"}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-10-01T12:00:00Z","payload":{"response_id":"r1","model":"gpt-unlisted","usage":{"input_tokens":500,"output_tokens":100}}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(codexLines.utf8).write(to: codexFile)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: codexFile.path)
        let codexScan = try LocalTranscriptReader.scan(roots: [codexDir], since: iso("2026-10-01T00:00:00Z"),
                                                       cache: LocalTranscriptCache<CodexTranscriptState>(), initial: CodexTranscriptState(),
                                                       isRelevant: CodexLocalUsageSource.isRelevant) { line, state in
            state.consume(line)
        }
        #expect(codexScan.complete)
        let codexResult = try codexScan.batches(provider: .codex, scope: scope, sourceID: "local", timeZoneID: "UTC",
                                                now: now, pricedAs: "openai", pricing: pricing)
        #expect(codexResult[0].records.first?.value == 600)
        #expect(codexResult[1].records.first?.pricing == PricingCoverage(pricedTokens: 0, unpricedTokens: 600))
    }

    @Test("Codex ignores foreign subagent thread_id watermarks and keeps unrecorded tokens inside a turn")
    func codexSubagentAndPartialRecordTurn() throws {
        func line(_ type: String, _ payload: [String: Any]) throws -> Data {
            try data(["type": type, "timestamp": "2026-10-01T12:00:00Z", "payload": payload])
        }
        var state = CodexTranscriptState()
        _ = state.consume(try line("session_meta", ["id": "sub-1"]))
        _ = state.consume(try line("turn_context", ["model": "gpt-5"]))
        // Foreign thread_id record emits for global dedup without advancing sub-1's cumulative watermark
        let foreign = try #require(state.consume(try line("token_usage_record", [
            "response_id": "parent-resp", "thread_id": "parent-1", "model": "gpt-5",
            "usage": ["input_tokens": 500_000, "output_tokens": 0],
            "thread_token_usage": ["input_tokens": 900_000, "output_tokens": 0]])))
        // Own response covers 100k of a 300k turn; task_complete captures the remaining 200k instead of dropping it
        let own = try #require(state.consume(try line("token_usage_record", [
            "response_id": "sub-resp", "thread_id": "sub-1", "model": "gpt-5",
            "usage": ["input_tokens": 100_000, "output_tokens": 0]])))
        _ = state.consume(try line("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 300_000, "output_tokens": 0]]]))
        let remainder = try #require(state.consume(try line("event_msg", ["type": "task_complete"])))
        let (tokens, _) = try batches([foreign, own, remainder], pricedAs: "openai")
        // 500k foreign + 100k own + 200k remainder = 800k
        #expect(tokens.value == 800_000)
    }

    @Test("jsonLineTypes extracts top-level and payload types safely across edge cases")
    func jsonLineTypesEdgeCases() {
        let cases: [(String, String?, String?)] = [
            (#"{"type":"event_msg","payload":{"type":"item_completed","nested":{"type":"token_count"}}}"#, "event_msg", "item_completed"),
            (#"{"text":"escaped \"type\":\"fake\"","type":"user"}"#, "user", nil),
            (#"{"items":[{"type":"ignored"}],"type":"event_msg","payload":{"arr":[1,2],"type":"token_count"}}"#, "event_msg", "token_count"),
            (#"{"type":"unterminated"#, nil, nil),
            (#"{"message":{"id":"m1","content":"\#(String(repeating: "x", count: 4200))"},"type":"assistant"}"#, nil, nil),
            (#"{"parentUuid":null,"message":{"role":"assistant","content":"hi"},"type":"assistant"}"#, "assistant", nil),
        ]
        for (raw, expectedTop, expectedPayload) in cases {
            let prefix = Data(raw.utf8).prefix(4_096)
            let parsed = LocalTranscriptReader.jsonLineTypes(in: Data(prefix))
            #expect(parsed.topLevel == expectedTop)
            #expect(parsed.payload == expectedPayload)
        }
        // Real Claude key order with >4 KiB message returns nil -> isRelevant fails safe (true)
        let bigClaude = Data(#"{"message":{"id":"m1","content":"\#(String(repeating: "x", count: 4200))"},"type":"assistant"}"#.utf8).prefix(4_096)
        #expect(ClaudeLocalUsageSource.isRelevant(Data(bigClaude)))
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
