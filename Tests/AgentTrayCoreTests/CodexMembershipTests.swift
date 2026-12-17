import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

private actor MembershipSource: UsageSource {
    nonisolated let connection: ProviderConnection
    nonisolated let sourceID: String
    private let percent: Double
    private let heldIdentity: Bool
    private let heldCollection: Bool
    private let scopeID: String
    private var failure: SourceFailure?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var resolves = 0
    private(set) var collections = 0
    private(set) var cancellations = 0

    init(_ id: String, percent: Double = 10, heldIdentity: Bool = false, heldCollection: Bool = false,
         sourceID: String = "codex.account-usage.v1", scopeID: String? = nil) {
        connection = ProviderConnection(id: id, provider: .codex, title: "Codex")
        self.percent = percent; self.heldIdentity = heldIdentity; self.heldCollection = heldCollection; self.sourceID = sourceID
        self.scopeID = scopeID ?? (sourceID == "codex.account-usage.v1" ? "shared" : "attributed-scope")
    }
    func fail(with failure: SourceFailure?) { self.failure = failure }
    func release() { gate?.resume(); gate = nil }
    private func cancelled() { cancellations += 1 }
    private func hold() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { gate = $0 }
        } onCancel: { Task { await self.cancelled() } }
    }
    func resolveIdentity() async throws -> SourceIdentity {
        resolves += 1
        if heldIdentity, resolves == 1 { await hold() }
        return SourceIdentity(connection: connection, scopes: [UsageScope(id: scopeID, kind: .account, label: "Account")])
    }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        collections += 1
        if heldCollection, collections == 1 { await hold() }
        if let failure { throw failure }
        let local = sourceID == "codex.local-transcripts.v1"
        return SourceCollection(updates: [.reported(MetricReading(
            key: MetricKey(provider: .codex, scopeID: identity.scopes[0].id, metric: local ? "tokens.local" : "allowance.weekly"),
            label: local ? "Tokens" : "Weekly",
            value: local ? .count(Int64(percent), unit: .tokens(.inputOutputIncludingCache), period: nil)
                : .allowance(try Allowance(usedPercent: percent)), observedAt: now))])
    }
}

private func membershipEventually(_ predicate: () async -> Bool) async throws {
    for _ in 0..<1_000 {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw SourceFailure.timedOut
}

@Suite("Native Codex membership")
struct CodexMembershipTests {
    private let now = Date(timeIntervalSince1970: 1_791_360_000)

    private func seed(_ source: MembershipSource, database: UsageDatabase) async throws {
        let identity = try await source.resolveIdentity()
        let binding = try await database.setActiveBinding(connection: identity.connection, scopes: identity.scopes)
        let attempt = try await database.beginAttempt(binding: binding, sourceID: source.sourceID, now: now)
        let value = try await source.collect(identity: identity, now: now)
        try await database.apply(attempt, updates: value.updates, receivedAt: now)
    }

    @Test("Disabling an owner makes the remaining alias due and keeps canonical history")
    func ownerHandoff() async throws {
        let db = try UsageDatabase()
        let owner = MembershipSource("owner", percent: 10)
        let alias = MembershipSource("alias", percent: 20)
        try await seed(owner, database: db)
        let sampler = UsageSampler(database: db, sources: [owner, alias])
        await sampler.refresh(now: now); await sampler.waitForIdle()
        #expect(await alias.collections == 0)
        try await sampler.replaceAccountSources([alias])
        await sampler.refresh(now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        #expect(snapshots.map(\.id) == ["alias"])
        #expect(snapshots.first?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 20)))
        let key = MetricKey(provider: .codex, scopeID: "shared", metric: "allowance.weekly")
        #expect(try await db.quotaHistory(key, from: now, through: now.addingTimeInterval(2), staleAfter: 900).count == 3)
    }

    @Test("A healthy alias refreshes quota after the owner becomes unavailable", arguments: [SourceFailure.unavailable, .timedOut])
    func failedOwnerHandoff(failure: SourceFailure) async throws {
        let db = try UsageDatabase()
        let owner = MembershipSource("owner", percent: 10)
        let alias = MembershipSource("alias", percent: 35)
        try await seed(owner, database: db)
        let sampler = UsageSampler(database: db, sources: [owner])
        await owner.fail(with: failure)
        await sampler.refresh(now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.metrics.first?.outcome == .unavailable(failure))
        try await sampler.replaceAccountSources([owner, alias])
        await sampler.refresh(now: now.addingTimeInterval(2)); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        #expect(snapshots.map(\.id) == ["alias", "owner"])
        #expect(snapshots.allSatisfy { $0.metrics.first?.lastGood?.observedAt == now.addingTimeInterval(2) })
        let expected = MetricValue.allowance(try Allowance(usedPercent: 35))
        #expect(snapshots.allSatisfy { $0.metrics.first?.lastGood?.value == expected })
        #expect(snapshots.first { $0.id == "alias" }?.sources.first?.lastSuccess == now.addingTimeInterval(2))
        let key = MetricKey(provider: .codex, scopeID: "shared", metric: "allowance.weekly")
        let history = try await db.quotaHistory(key, from: now, through: now.addingTimeInterval(2), staleAfter: 900)
        #expect(history.map { $0.reading?.value } == [.allowance(try Allowance(usedPercent: 10)), nil, .allowance(try Allowance(usedPercent: 35))])
    }

    @Test("Owner retirement preserves other homes' deadlines, backoff, and retained sources")
    func unrelatedHomeSchedulesSurviveHandoff() async throws {
        let db = try UsageDatabase()
        let owner = MembershipSource("owner", percent: 10)
        let alias = MembershipSource("alias", percent: 20)
        let other = MembershipSource("other-account", percent: 45, scopeID: "other-account")
        let local = MembershipSource("other-local", percent: 55, sourceID: "codex.local-transcripts.v1", scopeID: "shared")
        let retry = MembershipSource("retry-account", percent: 65, scopeID: "retry-account")
        try await seed(owner, database: db)
        await retry.fail(with: .unavailable)
        let sampler = UsageSampler(database: db, sources: [owner, alias, other, local, retry])
        await sampler.refresh(now: now); await sampler.waitForIdle()
        await sampler.refresh(now: now.addingTimeInterval(60)); await sampler.waitForIdle()
        try await sampler.replaceAccountSources([alias,
            MembershipSource("other-account", percent: 99, scopeID: "other-account"), local, retry])
        await sampler.refresh(now: now.addingTimeInterval(61)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first { $0.id == "alias" }?.metrics.first?.lastGood?.value
            == .allowance(try Allowance(usedPercent: 20)))
        #expect(await other.collections == 1)
        #expect(await local.collections == 1)
        #expect(await retry.collections == 2)
        await sampler.refresh(now: now.addingTimeInterval(300)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first { $0.id == "other-account" }?.metrics.first?.lastGood?.value
            == .allowance(try Allowance(usedPercent: 45)))
        let localReading = try await db.snapshots().first { $0.id == "other-local" }?.metrics.first { $0.key.metric == "tokens.local" }?.lastGood
        #expect(localReading?.value == .count(55, unit: .tokens(.inputOutputIncludingCache), period: nil))
        #expect(localReading?.observedAt == now.addingTimeInterval(300))
        #expect(await other.collections == 2)
        #expect(await local.collections == 2)
        #expect(await retry.collections == 2)
        await sampler.refresh(now: now.addingTimeInterval(360)); await sampler.waitForIdle()
        await retry.fail(with: nil)
        await sampler.refresh(now: now.addingTimeInterval(420)); await sampler.waitForIdle()
        #expect(await retry.collections == 3)
        await sampler.refresh(now: now.addingTimeInterval(660)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first { $0.id == "retry-account" }?.metrics.first?.lastGood?.value
            == .allowance(try Allowance(usedPercent: 65)))
        #expect(await retry.collections == 4)
    }

    @Test("Startup retires prior-process owners but leaves another provider source partition alone")
    func startupOwner() async throws {
        let db = try UsageDatabase()
        try await seed(MembershipSource("prior-process", percent: 7), database: db)
        let alias = MembershipSource("current", percent: 30)
        let attributed = MembershipSource("attributed", sourceID: "codex.other-partition.v1")
        let sampler = UsageSampler(database: db, sources: [alias, attributed])
        try await sampler.replaceAccountSources([alias])
        await sampler.refresh(now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        #expect(Set(snapshots.map(\.id)) == ["current", "attributed"])
        #expect(snapshots.first { $0.id == "current" }?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 30)))
        #expect(await attributed.collections == 1)
    }

    @Test("A cancelled suspended resolver cannot recreate a retired binding")
    func lateResolver() async throws {
        let db = try UsageDatabase()
        let source = MembershipSource("late", heldIdentity: true)
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(now: now)
        try await membershipEventually { await source.resolves == 1 }
        let removal = Task { try await sampler.replaceAccountSources([]) }
        try await membershipEventually { await source.cancellations == 1 }
        await source.release(); try await removal.value
        #expect(try await db.activeBinding(connectionID: "late") == nil)
        try await sampler.replaceAccountSources([source])
        await sampler.refresh(now: now); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 10)))
    }

    @Test("Restart retires bindings saved before the first attempt, including empty API scopes")
    func bindingOnlyRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("usage.sqlite")
        let scope = UsageScope(id: "shared", kind: .account, label: "Account")
        do {
            let db = try UsageDatabase(url: databaseURL)
            try await seed(MembershipSource("history", percent: 7), database: db)
            for (id, scopes) in [("before-attempt", [scope]), ("api-before-attempt", [])] {
                _ = try await db.setActiveBinding(connection: ProviderConnection(id: id, provider: .codex, title: "Codex"),
                    scopes: scopes, sourceID: "codex.account-usage.v1", replacing: nil)
            }
            _ = try await db.setActiveBinding(connection: ProviderConnection(id: "attributed", provider: .codex, title: "Other partition"),
                scopes: [scope], sourceID: "codex.other-partition.v1", replacing: nil)
        }
        let db = try UsageDatabase(url: databaseURL)
        let sampler = UsageSampler(database: db, sources: [])
        try await sampler.replaceAccountSources([])
        #expect(try await db.activeBinding(connectionID: "before-attempt") == nil)
        #expect(try await db.activeBinding(connectionID: "api-before-attempt") == nil)
        #expect(try await db.snapshots().map(\.id) == ["attributed"])
        let key = MetricKey(provider: .codex, scopeID: scope.id, metric: "allowance.weekly")
        #expect(try await db.quotaHistory(key, from: now, through: now, staleAfter: 900).first?.reading?.value
            == .allowance(try Allowance(usedPercent: 7)))
    }

    @Test("The v1 migration identifies native orphan bindings without retiring attributed history")
    func legacyOrphanMigration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("usage.sqlite")
        let home = URL(fileURLWithPath: "/synthetic/legacy-codex")
        let account = CLIUsageSupport.connection(provider: .codex, home: home, local: false)
        let empty = CLIUsageSupport.connection(provider: .codex, home: URL(fileURLWithPath: "/synthetic/legacy-empty"), local: false)
        let local = CLIUsageSupport.connection(provider: .codex, home: home, local: true)
        let attributed = ProviderConnection(id: "attributed", provider: .codex, title: "Other partition", subtitle: "This machine")
        let accountScope = UsageScope(id: "shared", kind: .account, label: "Account")
        let machineScope = UsageScope(id: "legacy-machine", kind: .machine, label: "This machine")
        let series = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: machineScope.id,
            metric: .tokens(.inputOutputIncludingCache), dataset: "local-transcripts", timeZoneID: "UTC"),
            scope: machineScope, sourceID: "codex.local-transcripts.v1", title: "Tokens · This machine")
        let period = try CLIUsageSupport.providerDay("2026-10-01")
        do {
            let db = try UsageDatabase(url: databaseURL)
            try await seed(MembershipSource("history", percent: 7), database: db)
            _ = try await db.setActiveBinding(connection: account, scopes: [accountScope])
            _ = try await db.setActiveBinding(connection: empty, scopes: [])
            _ = try await db.setActiveBinding(connection: attributed, scopes: [accountScope])
            let binding = try await db.setActiveBinding(connection: local, scopes: [machineScope])
            let attempt = try await db.beginAttempt(binding: binding, sourceID: series.sourceID, now: now)
            try await db.apply(attempt, updates: [], daily: [DailyBatch(series: series,
                records: [DailyRecord(period: period, value: 42, coverage: .partial)], scanComplete: true)], receivedAt: now)
        }
        try await DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: "DELETE FROM source WHERE connection = ?", arguments: [local.id])
            try db.execute(sql: "DELETE FROM owner WHERE connection = ?", arguments: [local.id])
            try db.execute(sql: "DROP TABLE binding_source")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'binding-sources-v1'")
        }
        let db = try UsageDatabase(url: databaseURL)
        let sampler = UsageSampler(database: db, sources: [])
        try await sampler.replaceAccountSources([])
        #expect(try await db.snapshots().map(\.id) == [attributed.id])
        for connection in [account, empty, local] { #expect(try await db.activeBinding(connectionID: connection.id) == nil) }
        let key = MetricKey(provider: .codex, scopeID: accountScope.id, metric: "allowance.weekly")
        #expect(try await db.quotaHistory(key, from: now, through: now, staleAfter: 900).first?.reading?.value
            == .allowance(try Allowance(usedPercent: 7)))
        let query = try DailyQuery(from: period.start, through: period.start, timeZoneID: "UTC")
        #expect(try await db.dailySeries(series, query: query).recordedTotal?.amount == 42)
    }

    @Test("Overlapping disable and enable finish retirement before the new membership can collect")
    func disableEnableRace() async throws {
        let db = try UsageDatabase()
        let source = MembershipSource("racing", percent: 42, heldCollection: true)
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(now: now)
        try await membershipEventually { await source.collections == 1 }
        let removal = Task { try await sampler.replaceAccountSources([]) }
        try await membershipEventually { await source.cancellations == 1 }
        let addition = Task { try await sampler.replaceAccountSources([source]) }
        await source.release()
        try await removal.value; try await addition.value
        await sampler.refresh(now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        #expect(await source.collections == 2)
        let snapshot = try #require(await db.snapshots().first)
        #expect(snapshot.id == "racing")
        #expect(snapshot.metrics.first?.lastGood?.observedAt == now.addingTimeInterval(1))
        #expect(snapshot.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 42)))
        #expect(snapshot.sources.first?.failure == nil)
    }

    @Test("Recollection waiting on removed work cannot relaunch that connection")
    func removedRecollection() async throws {
        let db = try UsageDatabase()
        let source = MembershipSource("removed", heldCollection: true)
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(now: now)
        try await membershipEventually { await source.collections == 1 }
        let recollect = Task { await sampler.recollect(connectionID: "removed") }
        let removal = Task { try await sampler.replaceAccountSources([]) }
        try await membershipEventually { await source.cancellations == 1 }
        await source.release(); try await removal.value; await recollect.value
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        #expect(await source.collections == 1)
        #expect(try await db.activeBinding(connectionID: "removed") == nil)
        try await sampler.replaceAccountSources([MembershipSource("new", percent: 60)])
        await sampler.refresh(now: now); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 60)))
    }

    @Test("Unchanged memberships retain their source object and deadline")
    func unchangedMembership() async throws {
        let db = try UsageDatabase()
        let source = MembershipSource("retained", percent: 11)
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(now: now); await sampler.waitForIdle()
        try await sampler.replaceAccountSources([MembershipSource("retained", percent: 99)])
        await sampler.refresh(now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        #expect(await source.collections == 1)
        await sampler.refresh(.user, now: now.addingTimeInterval(2)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 11)))
        #expect(await source.collections == 2)
    }
}
