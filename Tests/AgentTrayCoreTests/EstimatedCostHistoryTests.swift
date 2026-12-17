import Foundation
import Testing
@testable import AgentTrayCore

@Suite("Estimated cost history repair")
struct EstimatedCostHistoryTests {
    private let scope = UsageScope(id: "synthetic-machine", kind: .machine, label: "This machine")
    private let now = ISO8601DateFormatter().date(from: "2026-10-02T18:00:00Z")!
    private let since = ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z")!

    private func pricing(_ provider: MeterProvider, rate: Decimal = 3) -> ModelPricing {
        ModelPricing(rates: [provider == .claude ? "anthropic" : "openai": ["fixture-model":
            ModelRates(input: rate, output: rate, cacheRead: rate, cacheWrite: rate)]])
    }

    private func writeTranscript(_ provider: MeterProvider, to root: URL, tokens: Int = 1_000_000, unfinished: Bool = false) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let timestamp = "2026-10-01T12:00:00Z"
        let records: [[String: Any]]
        if provider == .claude {
            records = [["type": "assistant", "timestamp": timestamp, "requestId": "fixture-request",
                        "message": ["id": "fixture-message", "model": "fixture-model", "stop_reason": "end_turn",
                                    "usage": ["input_tokens": tokens, "output_tokens": 0]]]]
        } else {
            records = [
                ["type": "session_meta", "timestamp": timestamp, "payload": ["id": "fixture-session"]],
                ["type": "turn_context", "timestamp": timestamp, "payload": ["model": "fixture-model"]],
                ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "token_count", "info": [
                    "total_token_usage": ["input_tokens": tokens, "output_tokens": 0]]]],
                ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "task_complete"]],
            ]
        }
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record)); data.append(10)
        }
        if unfinished { data.append(Data("{\"unfinished\":".utf8)) }
        let file = root.appendingPathComponent("fixture.jsonl")
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    }

    private func scan(_ provider: MeterProvider, root: URL) throws -> LocalTranscriptScan {
        if provider == .claude {
            return try LocalTranscriptReader.scan(roots: [root], since: since, cache: LocalTranscriptCache<Void>(), initial: ()) { line, _ in
                ClaudeLocalUsageSource.event(line)
            }
        }
        return try LocalTranscriptReader.scan(roots: [root], since: since, cache: LocalTranscriptCache<CodexTranscriptState>(),
                                              initial: CodexTranscriptState()) { line, state in state.consume(line) }
    }

    private func batches(_ provider: MeterProvider, scan: LocalTranscriptScan, pricing: ModelPricing) throws -> [DailyBatch] {
        try scan.batches(provider: provider, scope: scope, sourceID: "local", timeZoneID: "UTC", now: now,
                         pricedAs: provider == .claude ? "anthropic" : "openai", pricing: pricing)
    }

    private func apply(_ batches: [DailyBatch], db: UsageDatabase, binding: ActiveBinding) async throws {
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "local", now: now)
        try await db.apply(attempt, updates: [], daily: batches, receivedAt: now)
    }

    @Test("Completed unpricing replaces stored cost, survives reopening, and rejects stale resurrection", arguments: [MeterProvider.claude, .codex])
    func authoritativeAbsence(_ provider: MeterProvider) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcripts = root.appendingPathComponent("transcripts")
        try writeTranscript(provider, to: transcripts)
        let db = try UsageDatabase(url: root.appendingPathComponent("history.sqlite"))
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "fixture", provider: provider, title: "Fixture"), scopes: [scope])
        let priced = try batches(provider, scan: scan(provider, root: transcripts), pricing: pricing(provider))
        let descriptor = priced[1].series
        let query = try DailyQuery(from: since, through: now, timeZoneID: "UTC")
        try await apply(priced, db: db, binding: binding)
        #expect(try await db.dailySeries(descriptor, query: query).recordedTotal?.amount == 3)
        let stale = try await db.beginAttempt(binding: binding, sourceID: "local", now: now)
        let completed = try scan(provider, root: transcripts)
        #expect(completed.complete)
        let unpriced = try batches(provider, scan: completed, pricing: ModelPricing(snapshot: Data(#"{"providers":{}}"#.utf8)))
        try await apply(unpriced, db: db, binding: binding)
        let missing = try await db.dailySeries(descriptor, query: query)
        #expect(missing.days[0].value == .missing)
        #expect(missing.days[1].value == .recorded(0, coverage: .partial))
        #expect(missing.recordedTotal?.amount == 0)
        #expect(missing.recordedTotal?.partialDays == 1)
        let onlyUnpriced = try DailyQuery(from: since, through: since, timeZoneID: "UTC")
        #expect(try await db.dailySeries(descriptor, query: onlyUnpriced).recordedTotal == nil)
        await #expect(throws: UsageError.obsoleteAttempt) {
            try await db.apply(stale, updates: [], daily: priced, receivedAt: now)
        }
        #expect(try await db.dailySeries(descriptor, query: query) == missing)
        let reopened = try UsageDatabase(url: root.appendingPathComponent("history.sqlite"))
        #expect(try await reopened.dailySeries(descriptor, query: query) == missing)
        let staleAbsence = try await reopened.beginAttempt(binding: binding, sourceID: "local", now: now)
        try await apply(priced, db: reopened, binding: binding)
        await #expect(throws: UsageError.obsoleteAttempt) {
            try await reopened.apply(staleAbsence, updates: [], daily: unpriced, receivedAt: now)
        }
        #expect(try await reopened.dailySeries(descriptor, query: query).days[0].value == .recorded(3, coverage: .partial))
        #expect(try await reopened.dailySeries(descriptor, query: query).recordedTotal?.partialDays == 2)
    }

    @Test("Incomplete and unreadable scans keep the last-good cost", arguments: [MeterProvider.claude, .codex])
    func incompleteScans(_ provider: MeterProvider) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try writeTranscript(provider, to: root)
        let db = try UsageDatabase()
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "fixture", provider: provider, title: "Fixture"), scopes: [scope])
        let priced = try batches(provider, scan: scan(provider, root: root), pricing: pricing(provider))
        try await apply(priced, db: db, binding: binding)
        let query = try DailyQuery(from: since, through: now, timeZoneID: "UTC")
        let original = try await db.dailySeries(priced[1].series, query: query)
        try writeTranscript(provider, to: root, unfinished: true)
        let unfinished = try scan(provider, root: root)
        #expect(!unfinished.complete)
        let partial = try batches(provider, scan: unfinished, pricing: ModelPricing(rates: [:]))
        #expect(partial[0].records.first?.value == 1_000_000)
        #expect(partial[1].records.allSatisfy { $0.pricing?.unpricedTokens == 0 })
        try await apply(partial, db: db, binding: binding)
        #expect(try await db.dailySeries(priced[1].series, query: query) == original)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        let unreadable = try scan(provider, root: root)
        #expect(!unreadable.complete)
        #expect(try batches(provider, scan: unreadable, pricing: ModelPricing(rates: [:])).allSatisfy { $0.records.isEmpty })
        try await apply(batches(provider, scan: unreadable, pricing: ModelPricing(rates: [:])), db: db, binding: binding)
        #expect(try await db.dailySeries(priced[1].series, query: query) == original)
    }

    @Test("Pricing load failure preserves estimates while a completed scan updates tokens",
          arguments: [MeterProvider.claude, .codex], ["missing", "unreadable", "invalid"])
    func pricingFailure(_ provider: MeterProvider, failure: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTranscript(provider, to: root)
        let db = try UsageDatabase()
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "fixture", provider: provider, title: "Fixture"), scopes: [scope])
        let priced = try batches(provider, scan: scan(provider, root: root), pricing: pricing(provider))
        try await apply(priced, db: db, binding: binding)
        let query = try DailyQuery(from: since, through: now, timeZoneID: "UTC")
        let original = try await db.dailySeries(priced[1].series, query: query)
        try writeTranscript(provider, to: root, tokens: 2_000_000)
        let bundle = root.appendingPathComponent("pricing.bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let resource = bundle.appendingPathComponent("model-pricing.json")
        if failure != "missing" {
            try Data((failure == "invalid" ? "{invalid" : #"{"providers":{}}"#).utf8).write(to: resource)
        }
        if failure == "unreadable" {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: resource.path)
        }
        let failed = try batches(provider, scan: scan(provider, root: root), pricing: ModelPricing.load(bundle: bundle))
        #expect(failed[1].records.isEmpty)
        try await apply(failed, db: db, binding: binding)
        #expect(try await db.dailySeries(priced[0].series, query: query).days[0].value == .recorded(2_000_000, coverage: .partial))
        #expect(try await db.dailySeries(priced[1].series, query: query) == original)
        try await apply(batches(provider, scan: scan(provider, root: root), pricing: pricing(provider)), db: db, binding: binding)
        #expect(try await db.dailySeries(priced[1].series, query: query).days[0].value == .recorded(6, coverage: .partial))
    }

    @Test("Unpricing leaves complete records and dates outside the scan window intact")
    func retentionAndCompleteGuard() async throws {
        let db = try UsageDatabase()
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "fixture", provider: .claude, title: "Fixture"), scopes: [scope])
        var scan = LocalTranscriptScan(since: since)
        scan.add(LocalTokenEvent(id: "fixture", timestamp: since, tokens: TokenBreakdown(input: 100, output: 0)!, model: "unlisted"))
        let unpriced = try batches(.claude, scan: scan, pricing: pricing(.claude))
        let query = try DailyQuery(endDay: now, range: .seven, timeZoneID: "UTC")
        let records = [
            DailyRecord(period: query.periods[0], value: 9, coverage: .partial),
            DailyRecord(period: query.periods[5], value: 3, coverage: .complete),
        ]
        try await apply([DailyBatch(series: unpriced[1].series, records: records, scanComplete: true)], db: db, binding: binding)
        try await apply(unpriced, db: db, binding: binding)
        let result = try await db.dailySeries(unpriced[1].series, query: query)
        #expect(result.days[0].value == .recorded(9, coverage: .partial))
        #expect(result.days[5].value == .recorded(3, coverage: .complete))
        #expect(result.recordedTotal?.amount == 12)
    }

    @Test("Known free and quiet days stay zero, mixed pricing stays recorded, and legacy metadata is optional")
    func zeroMixedAndLegacy() async throws {
        let db = try UsageDatabase()
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "fixture", provider: .claude, title: "Fixture"), scopes: [scope])
        var scan = LocalTranscriptScan(since: since)
        scan.add(LocalTokenEvent(id: "free", timestamp: since, tokens: TokenBreakdown(input: 100, output: 0)!, model: "fixture-model"))
        let free = try batches(.claude, scan: scan, pricing: pricing(.claude, rate: 0))
        try await apply(free, db: db, binding: binding)
        let query = try DailyQuery(from: since, through: now, timeZoneID: "UTC")
        let zero = try await db.dailySeries(free[1].series, query: query)
        #expect(zero.days.map(\.value) == [.recorded(0, coverage: .partial), .recorded(0, coverage: .partial)])
        #expect(zero.days[0].pricing == PricingCoverage(pricedTokens: 100, unpricedTokens: 0))
        scan.add(LocalTokenEvent(id: "unpriced", timestamp: since, tokens: TokenBreakdown(input: 50, output: 0)!, model: "unlisted"))
        try await apply(batches(.claude, scan: scan, pricing: pricing(.claude, rate: 0)), db: db, binding: binding)
        #expect(try await db.dailySeries(free[1].series, query: query).days[0].value == .recorded(0, coverage: .partial))
        let mixed = try batches(.claude, scan: scan, pricing: pricing(.claude))
        try await apply(mixed, db: db, binding: binding)
        let result = try await db.dailySeries(free[1].series, query: query)
        #expect(result.days[0].value == .recorded(Decimal(string: "0.0003")!, coverage: .partial))
        #expect(result.recordedTotal?.pricing == PricingCoverage(pricedTokens: 100, unpricedTokens: 50))
        let legacy = DailyRecord(period: query.periods[0], value: 0, coverage: .partial)
        try await apply([DailyBatch(series: free[1].series, records: [legacy], scanComplete: true)], db: db, binding: binding)
        #expect(try await db.dailySeries(free[1].series, query: query).days[0].value == .recorded(0, coverage: .partial))
    }
}
