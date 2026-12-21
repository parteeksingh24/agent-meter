import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

private actor SampleSource: UsageSource {
    nonisolated let connection = ProviderConnection(id: "test-connection", provider: .claude, title: "Claude Code")
    nonisolated let sourceID: String
    nonisolated let refreshPolicy: RefreshPolicy
    nonisolated let reportsAllowances: Bool
    var calls = 0
    var scopeID = "a"
    var switchDuringRead = false
    var delay: Duration = .zero
    var fail = false
    var identityFailure: SourceFailure?
    var collectionFailure: SourceFailure?
    var usedPercent = 10.0
    var resetsIn: TimeInterval?

    init(id: String = "limits", policy: RefreshPolicy = .scheduled(every: 300), reportsAllowances: Bool = false) {
        sourceID = id; refreshPolicy = policy; self.reportsAllowances = reportsAllowances
    }
    func configure(delay: Duration = .zero, switchDuringRead: Bool = false, fail: Bool = false) {
        self.delay = delay; self.switchDuringRead = switchDuringRead; self.fail = fail
    }
    func setUsedPercent(_ value: Double) { usedPercent = value }
    func setScope(_ id: String) { scopeID = id }
    func setResetsIn(_ value: TimeInterval?) { resetsIn = value }
    func setFailures(identity: SourceFailure? = nil, collection: SourceFailure? = nil) {
        identityFailure = identity; collectionFailure = collection
    }
    func resolveIdentity() async throws -> SourceIdentity {
        if let identityFailure { throw identityFailure }
        return SourceIdentity(connection: connection, scopes: [UsageScope(id: scopeID, kind: .account, label: "Account")])
    }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        calls += 1
        try await Task.sleep(for: delay)
        if fail { throw SourceFailure.timedOut }
        if let collectionFailure { throw collectionFailure }
        if switchDuringRead { scopeID = "b" }
        let key = MetricKey(provider: .claude, scopeID: identity.scopes[0].id, metric: sourceID)
        return SourceCollection(updates: [.reported(MetricReading(key: key, label: "Weekly", value: .allowance(try Allowance(usedPercent: usedPercent, resetsAt: resetsIn.map(now.addingTimeInterval))), observedAt: now))])
    }
}

@Test func samplerCoalescesManualRefreshAndUsesIndependentSourceCadence() async throws {
    let db = try UsageDatabase()
    let limits = SampleSource()
    let cost = SampleSource(id: "cost", policy: .scheduled(every: 86_400))
    await limits.configure(delay: .milliseconds(30))
    let sampler = UsageSampler(database: db, sources: [limits, cost])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.refresh(.user, now: start)
    await sampler.waitForIdle()
    #expect(await limits.calls == 1)
    await sampler.refresh(now: start.addingTimeInterval(300))
    await sampler.waitForIdle()
    #expect(await limits.calls == 2)
    #expect(await cost.calls == 1)
    #expect(try await db.snapshots().first?.metrics.count == 2)
}

@Test("Opening the panel re-reads limits older than the floor, never other sources or a failing one")
func panelOpenRereadsOldLimits() async throws {
    let db = try UsageDatabase()
    let limits = SampleSource(reportsAllowances: true)
    let failing = SampleSource(id: "failing", reportsAllowances: true)
    let cost = SampleSource(id: "cost", policy: .scheduled(every: 86_400))
    await failing.configure(fail: true)
    let sampler = UsageSampler(database: db, sources: [limits, failing, cost])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(60))
    await sampler.waitForIdle()
    #expect(await limits.calls == 1)
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(120))
    await sampler.waitForIdle()
    #expect(await limits.calls == 2)
    #expect(await failing.calls == 1)
    #expect(await cost.calls == 1)
}

@Test func samplerRejectsAccountSwitchDuringCollection() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    await source.configure(switchDuringRead: true)
    let sampler = UsageSampler(database: db, sources: [source])
    await sampler.refresh(.user)
    await sampler.waitForIdle()
    let snapshot = try #require(await db.snapshots().first)
    #expect(snapshot.scopes.first?.id == "b")
    #expect(snapshot.metrics.isEmpty)
}

@Test func stoppingSamplerCancelsWorkWithoutRecordingProviderFailure() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    await source.configure(delay: .seconds(30))
    let sampler = UsageSampler(database: db, sources: [source])
    await sampler.refresh(.user)
    for _ in 0..<100 {
        if await source.calls > 0 { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await source.calls == 1)
    await sampler.stop()
    #expect(try await db.snapshots().first?.sources.isEmpty == true)
    #expect(try await db.snapshots().first?.metrics.isEmpty == true)
}

@Test func samplerPreservesLastGoodValuesOnTransientCollectionFailure() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    let sampler = UsageSampler(database: db, sources: [source])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await source.configure(fail: true)
    await sampler.refresh(.user, now: start.addingTimeInterval(1))
    await sampler.waitForIdle()
    let metric = try #require(await db.snapshots().first?.metrics.first)
    #expect(metric.lastGood?.observedAt == start)
    #expect(metric.outcome == .unavailable(.timedOut))
}

@Test func transientIdentityFailurePreservesValuesButConfirmedSignoutDetaches() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    let sampler = UsageSampler(database: db, sources: [source])
    await sampler.refresh(.user)
    await sampler.waitForIdle()
    await source.setFailures(identity: .timedOut)
    await sampler.refresh(.user)
    await sampler.waitForIdle()
    #expect(try await db.snapshots().first?.metrics.first?.visibleReading != nil)
    #expect(try await db.snapshots().first?.metrics.first?.outcome == .unavailable(.timedOut))
    await source.setFailures(collection: .signedOut)
    await sampler.refresh(.user)
    await sampler.waitForIdle()
    #expect(try await db.snapshots().first?.scopes.isEmpty == true)
    #expect(try await db.snapshots().first?.metrics.isEmpty == true)
}

@Test("Signed out and back in to the same account, a failed read keeps that account's last good reading")
func failedReadAfterSigningBackInKeepsLastGood() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    let sampler = UsageSampler(database: db, sources: [source])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(.user, now: start)
    await sampler.waitForIdle()
    await source.setFailures(collection: .signedOut)
    await sampler.refresh(.user, now: start.addingTimeInterval(60))
    await sampler.waitForIdle()
    await source.setFailures(collection: .timedOut)
    await sampler.refresh(.user, now: start.addingTimeInterval(120))
    await sampler.waitForIdle()
    let snapshot = try #require(await db.snapshots().first)
    #expect(snapshot.scopes.map(\.id) == ["a"])
    let metric = try #require(snapshot.metrics.first)
    #expect(metric.lastGood?.observedAt == start)
    #expect(metric.outcome == .unavailable(.timedOut))
}

@Test("Signed out and back in to another account, a failed read shows none of the first account's readings")
func failedReadAfterSwitchingAccountsShowsNoReadings() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    let sampler = UsageSampler(database: db, sources: [source])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(.user, now: start)
    await sampler.waitForIdle()
    await source.setFailures(collection: .signedOut)
    await sampler.refresh(.user, now: start.addingTimeInterval(60))
    await sampler.waitForIdle()
    await source.setScope("b")
    await source.setFailures(collection: .timedOut)
    await sampler.refresh(.user, now: start.addingTimeInterval(120))
    await sampler.waitForIdle()
    let snapshot = try #require(await db.snapshots().first)
    #expect(snapshot.scopes.map(\.id) == ["b"])
    #expect(snapshot.metrics.isEmpty)
    #expect(snapshot.sources.first?.failure == .timedOut)
}

@Test("Failed reads retry after 1, 5, 10, then 15 minutes, capped by the source interval",
      arguments: [(300.0, [60.0, 300, 300, 300]), (900.0, [60.0, 300, 600, 900])])
func failedReadsRetrySoonThenEaseOff(interval: TimeInterval, waits: [TimeInterval]) async throws {
    let source = SampleSource(policy: .scheduled(every: interval))
    await source.configure(fail: true)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [source])
    var failedAt = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: failedAt)
    await sampler.waitForIdle()
    for (index, wait) in waits.enumerated() {
        await sampler.refresh(now: failedAt.addingTimeInterval(wait - 1))
        await sampler.waitForIdle()
        #expect(await source.calls == index + 1, "retry \(index + 1) ran before \(Int(wait)) s")
        failedAt = failedAt.addingTimeInterval(wait)
        await sampler.refresh(now: failedAt)
        await sampler.waitForIdle()
        #expect(await source.calls == index + 2, "retry \(index + 1) did not run at \(Int(wait)) s")
    }
}

@Test func successfulReadResetsTheRetryWait() async throws {
    let source = SampleSource(policy: .scheduled(every: 900))
    await source.configure(fail: true)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [source])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await sampler.refresh(now: start.addingTimeInterval(60))
    await sampler.waitForIdle()
    await source.configure()
    await sampler.refresh(now: start.addingTimeInterval(360))
    await sampler.waitForIdle()
    #expect(await source.calls == 3)
    await sampler.refresh(now: start.addingTimeInterval(1_259))
    await sampler.waitForIdle()
    #expect(await source.calls == 3)
    await source.configure(fail: true)
    await sampler.refresh(now: start.addingTimeInterval(1_260))
    await sampler.waitForIdle()
    #expect(await source.calls == 4)
    await sampler.refresh(now: start.addingTimeInterval(1_320))
    await sampler.waitForIdle()
    #expect(await source.calls == 5)
}

/// Asserts the 15-second tick reads `source` exactly at `due`: not a second before, and at it
private func expectNextRead(_ sampler: UsageSampler, _ source: SampleSource, at due: Date, _ label: String) async {
    let before = await source.calls
    await sampler.refresh(now: due.addingTimeInterval(-1))
    await sampler.waitForIdle()
    #expect(await source.calls == before, "\(label) read before \(due)")
    await sampler.refresh(now: due)
    await sampler.waitForIdle()
    #expect(await source.calls == before + 1, "\(label) did not read at \(due)")
}

/// Ticks every 15 seconds for a day after `start`, as the sampler's loop does while the Mac stays awake
private func idleDay(_ sampler: UsageSampler, from start: Date) async {
    for tick in stride(from: 15.0, through: 86_400, by: 15) {
        await sampler.refresh(now: start.addingTimeInterval(tick))
        await sampler.waitForIdle()
    }
}

@Test("Over an idle day an on-demand source is read once, at launch, while a scheduled one keeps its cadence")
func onDemandSourceIgnoresTheClock() async throws {
    let scheduled = SampleSource(id: "scheduled")
    let onDemand = SampleSource(id: "on-demand", policy: .onDemand)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [scheduled, onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 1)
    await idleDay(sampler, from: start)
    #expect(await onDemand.calls == 1)
    #expect(await scheduled.calls == 1 + 86_400 / 300)
}

@Test("Waking the Mac re-reads scheduled sources at once, but an on-demand source waits for the user")
func wakeSkipsOnDemandSources() async throws {
    let scheduled = SampleSource(id: "scheduled")
    let onDemand = SampleSource(id: "on-demand", policy: .onDemand)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [scheduled, onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await sampler.refresh(.afterWake, now: start.addingTimeInterval(10))
    await sampler.waitForIdle()
    #expect(await scheduled.calls == 2)
    #expect(await onDemand.calls == 1)
}

@Test("Refresh reads an on-demand source every time it is pressed")
func refreshReadsOnDemandSources() async throws {
    let onDemand = SampleSource(policy: .onDemand)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await sampler.refresh(.user, now: start.addingTimeInterval(5))
    await sampler.waitForIdle()
    await sampler.refresh(.user, now: start.addingTimeInterval(10))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 3)
}

@Test("Opening the panel reads an on-demand source last read two minutes or more ago, never a fresher one")
func panelOpenReadsOldOnDemandLimits() async throws {
    let onDemand = SampleSource(policy: .onDemand, reportsAllowances: true)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(119))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 1)
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(120))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2)
}

@Test("Opening the panel re-reads an on-demand source once its reported reset passes, even inside two minutes, and once")
func panelOpenRereadsOnDemandAfterItsReset() async throws {
    let onDemand = SampleSource(policy: .onDemand, reportsAllowances: true)
    await onDemand.setResetsIn(60)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(60))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 1, "no read before the reset and its 30 s grace")
    // The provider still reports the reset that passed, as it does before it opens the new window
    await onDemand.setResetsIn(-30)
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(90))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2, "the reset passed, so the panel reads inside two minutes")
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(100))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2, "one read per passed reset")
}

@Test("A Refresh inside the grace after a reset leaves that reset for the next panel open")
func refreshInsideTheGraceKeepsTheReset() async throws {
    let onDemand = SampleSource(policy: .onDemand, reportsAllowances: true)
    await onDemand.setResetsIn(60)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    // Five seconds after the reset the provider still reports it, having not opened the new window
    await onDemand.setResetsIn(-5)
    await sampler.refresh(.user, now: start.addingTimeInterval(65))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2)
    await onDemand.setResetsIn(-35)
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(95))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 3, "the read at 65 s came before the provider could have opened the new window")
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(100))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 3, "one read after the grace per passed reset")
}

@Test("A failed on-demand read after a reset spends that reset, and a scheduled source's reset leaves the panel's floor alone")
func panelOpenAfterResetReadsOnceAndOnlyOnDemand() async throws {
    let onDemand = SampleSource(id: "on-demand", policy: .onDemand, reportsAllowances: true)
    let scheduled = SampleSource(id: "scheduled", reportsAllowances: true)
    await onDemand.setResetsIn(60)
    await scheduled.setResetsIn(60)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand, scheduled])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await onDemand.configure(fail: true)
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(90))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2)
    #expect(await scheduled.calls == 1, "the 15-second tick reads a scheduled source after its reset")
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(100))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2, "a failed read spends the reset; the next panel open after two minutes retries")
}

@Test("A reported reset schedules no read for an on-demand source")
func resetSchedulesNoOnDemandRead() async throws {
    let onDemand = SampleSource(policy: .onDemand)
    await onDemand.setResetsIn(100)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await idleDay(sampler, from: start)
    #expect(await onDemand.calls == 1)
}

@Test("A failed on-demand read never retries on its own, and the next panel open retries it")
func failedOnDemandReadWaitsForTheUser() async throws {
    let onDemand = SampleSource(policy: .onDemand, reportsAllowances: true)
    await onDemand.configure(fail: true)
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [onDemand])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await idleDay(sampler, from: start)
    #expect(await onDemand.calls == 1)
    await sampler.refreshLimits(olderThan: 120, now: start.addingTimeInterval(86_400))
    await sampler.waitForIdle()
    #expect(await onDemand.calls == 2)
}

@Test("Claude Code, Codex, and Grok keep the next-read times they had before, and only Antigravity reads on demand")
func registeredSourcesKeepTheirSchedules() async throws {
    let policies = Dictionary(uniqueKeysWithValues: ProviderSources.standard().map { ($0.sourceID, $0.refreshPolicy) })
    #expect(policies == [
        "claude.account-usage.v1": .scheduled(every: 300), "claude.local-transcripts.v1": .scheduled(every: 900),
        "codex.account-usage.v1": .scheduled(every: 300), "codex.local-transcripts.v1": .scheduled(every: 900),
        "grok.agent-billing.v1": .scheduled(every: 300), "grok.local.v1": .scheduled(every: 300),
        "antigravity.agy-usage.v1": .onDemand,
    ])
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    for (sourceID, policy) in policies {
        guard case .scheduled(let interval) = policy else { continue }
        let source = SampleSource(id: sourceID, policy: policy)
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [source])
        await sampler.refresh(now: start)
        await sampler.waitForIdle()
        // A success reads again one interval later
        var last = start.addingTimeInterval(interval)
        await expectNextRead(sampler, source, at: last, "\(sourceID) after a success")
        // A window resetting before then is re-read 30 s after its reset
        await source.setResetsIn(100)
        last = last.addingTimeInterval(interval)
        await expectNextRead(sampler, source, at: last, "\(sourceID) before reporting a reset")
        await source.setResetsIn(nil)
        last = last.addingTimeInterval(130)
        await expectNextRead(sampler, source, at: last, "\(sourceID) after a reset")
        // Failures retry after 1, 5, 10, then 15 minutes, never later than the interval
        await source.configure(fail: true)
        last = last.addingTimeInterval(interval)
        await expectNextRead(sampler, source, at: last, "\(sourceID) before failing")
        for wait in [60.0, 300, 600, 900, 900] {
            last = last.addingTimeInterval(min(wait, interval))
            await expectNextRead(sampler, source, at: last, "\(sourceID) retry after \(Int(wait)) s")
        }
    }
}

private actor HeldCollectionSource: UsageSource {
    nonisolated let connection = ProviderConnection(id: "held", provider: .codex, title: "Codex")
    nonisolated let sourceID: String
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private(set) var calls = 0
    private(set) var cancellations = 0
    init(_ id: String) { sourceID = id }
    private func cancelled() { cancellations += 1 }
    func release(_ index: Int) { waiters.removeValue(forKey: index)?.resume() }
    func resolveIdentity() async throws -> SourceIdentity {
        SourceIdentity(connection: connection, scopes: [UsageScope(id: "account", kind: .account, label: "Account")])
    }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        calls += 1
        let index = calls
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiters[index] = $0 }
        } onCancel: { Task { await self.cancelled() } }
        return SourceCollection()
    }
}

private enum SamplerTestError: Error { case timedOut }
private func eventually(_ predicate: () async -> Bool) async throws {
    for _ in 0..<1_000 {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw SamplerTestError.timedOut
}

@Test func refreshDuringStopCannotOrphanOrDuplicateTasks() async throws {
    let db = try UsageDatabase()
    let a = HeldCollectionSource("a")
    let b = HeldCollectionSource("b")
    let sampler = UsageSampler(database: db, sources: [a, b])
    await sampler.refresh(.user)
    try await eventually { let ac = await a.calls; let bc = await b.calls; return ac == 1 && bc == 1 }
    let stopping = Task { await sampler.stop() }
    try await eventually { let ac = await a.cancellations; let bc = await b.cancellations; return ac == 1 && bc == 1 }
    await a.release(1)
    for _ in 0..<100 {
        await sampler.refresh(.user)
        await Task.yield()
    }
    #expect(await a.calls == 1)
    await b.release(1)
    await stopping.value
    await sampler.refresh(.user)
    try await eventually { let ac = await a.calls; let bc = await b.calls; return ac == 2 && bc == 2 }
    await sampler.refresh(.user)
    #expect(await a.calls == 2)
    await a.release(2)
    await b.release(2)
    await sampler.waitForIdle()
}

private actor StateRecorder {
    private(set) var states: [UsageRuntimeState] = []
    func append(_ state: UsageRuntimeState) { states.append(state) }
}

private func record(_ sampler: UsageSampler) -> (StateRecorder, Task<Void, Never>) {
    let recorder = StateRecorder()
    let consumer = Task { for await state in sampler.updates { await recorder.append(state) } }
    return (recorder, consumer)
}

/// Completes one held collection at `start`, then returns once the consumer has recorded the idle state
private func settledHeldSampler(start: Date) async throws -> (HeldCollectionSource, UsageSampler, StateRecorder, Task<Void, Never>) {
    let source = HeldCollectionSource("held")
    let sampler = UsageSampler(database: try UsageDatabase(), sources: [source])
    let (recorder, consumer) = record(sampler)
    await sampler.refresh(now: start)
    try await eventually { await source.calls == 1 }
    await source.release(1)
    await sampler.waitForIdle()
    try await eventually { await recorder.states.last.map { !$0.refreshing && !$0.snapshots.isEmpty } ?? false }
    return (source, sampler, recorder, consumer)
}

@Test func idleRefreshDoesNotPublishUnchangedState() async throws {
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    let (source, sampler, recorder, consumer) = try await settledHeldSampler(start: start)
    defer { consumer.cancel() }
    let settled = await recorder.states.count
    await sampler.refresh(now: start.addingTimeInterval(15))
    await sampler.refresh(now: start.addingTimeInterval(30))
    // A forced refresh flips the flag, so its arrival proves the consumer has seen everything yielded before it
    await sampler.refresh(.user, now: start)
    try await eventually { await recorder.states.last?.refreshing == true }
    #expect(await recorder.states.dropFirst(settled).map(\.refreshing) == [true])
    await source.release(2)
    await sampler.waitForIdle()
}

@Test func sampleThatChangesReadingPublishes() async throws {
    let db = try UsageDatabase()
    let source = SampleSource()
    let sampler = UsageSampler(database: db, sources: [source])
    let (recorder, consumer) = record(sampler)
    defer { consumer.cancel() }
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    await sampler.refresh(now: start)
    await sampler.waitForIdle()
    await source.setUsedPercent(42)
    await sampler.refresh(.user, now: start)
    await sampler.waitForIdle()
    try await eventually {
        guard let state = await recorder.states.last, !state.refreshing,
              case .allowance(let allowance) = state.snapshots.first?.metrics.first?.visibleReading?.value else { return false }
        return allowance.usedPercent == 42
    }
}

@Test func refreshingFlipsPublishEvenWithIdenticalSnapshots() async throws {
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    let (source, sampler, recorder, consumer) = try await settledHeldSampler(start: start)
    defer { consumer.cancel() }
    let settled = await recorder.states.count
    let idle = try #require(await recorder.states.last)
    // The same clock reading rewrites identical source status, so only the flag can change
    await sampler.refresh(.user, now: start)
    try await eventually { await recorder.states.last?.refreshing == true }
    await source.release(2)
    await sampler.waitForIdle()
    try await eventually { await recorder.states.last?.refreshing == false }
    let flips = await recorder.states.dropFirst(settled)
    #expect(flips.map(\.refreshing) == [true, false])
    #expect(flips.allSatisfy { $0.snapshots == idle.snapshots })
}

@Test func samplerStorageFailureRecoversAfterCompetingWriterReleasesLock() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    let source = SampleSource()
    let sampler = UsageSampler(database: database, sources: [source])
    var states = sampler.updates.makeAsyncIterator()

    await sampler.refresh(.user)
    await sampler.waitForIdle()
    #expect(await states.next()?.storageFailed == false)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") }
    await sampler.refresh(.user)
    await sampler.waitForIdle()
    #expect(await states.next()?.storageFailed == true)
    #expect(try await database.snapshots().first?.metrics.first?.visibleReading != nil)

    await sampler.refresh(.user)
    await sampler.waitForIdle()
    #expect(await states.next()?.storageFailed == true)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
    await sampler.refresh(.user)
    await sampler.waitForIdle()
    #expect(await states.next()?.storageFailed == false)
    #expect(try await database.snapshots().first?.sources.first?.failure == nil)
}

private actor MidnightCrossingSource: UsageSource {
    nonisolated let connection = ProviderConnection(id: "codex-midnight", provider: .codex, title: "Codex")
    nonisolated let sourceID = "limits"
    nonisolated let refreshPolicy: RefreshPolicy = .scheduled(every: 300)
    nonisolated let reportsAllowances = true
    let nextDay: UsagePeriod
    let delay: Duration

    init(nextDay: UsagePeriod, delay: Duration) {
        self.nextDay = nextDay
        self.delay = delay
    }

    func resolveIdentity() async throws -> SourceIdentity {
        SourceIdentity(connection: connection, scopes: [UsageScope(id: "account", kind: .account, label: "Account")])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        try await Task.sleep(for: delay)
        let scope = identity.scopes[0]
        let key = MetricKey(provider: .codex, scopeID: scope.id, metric: "allowance.window.5h")
        let reading = MetricReading(key: key, label: "5 hours", value: .allowance(try Allowance(usedPercent: 15)), observedAt: now)
        let series = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scope.id, metric: .tokens(.providerReported),
                                                     dataset: "provider-calendar-dates", timeZoneID: "UTC"),
                                      scope: scope, sourceID: sourceID, title: "Tokens · provider dates")
        let batch = DailyBatch(series: series, records: [DailyRecord(period: nextDay, value: 42, coverage: .partial)], scanComplete: true)
        return SourceCollection(updates: [.reported(reading)], daily: [batch])
    }
}

@Test func samplerAcceptsNewUTCDayBucketWhenCollectionCrossesMidnight() async throws {
    let db = try UsageDatabase()
    // 2020-01-02T00:00:00Z also verifies retention stays anchored to the injected clock
    let midnight = Date(timeIntervalSince1970: 1_577_923_200)
    let nextDay = try UsagePeriod(start: midnight, end: midnight.addingTimeInterval(86_400), timeZoneID: "UTC")
    let source = MidnightCrossingSource(nextDay: nextDay, delay: .milliseconds(100))
    let sampler = UsageSampler(database: db, sources: [source])

    await sampler.refresh(.user, now: midnight.addingTimeInterval(-0.05))
    await sampler.waitForIdle()

    let snapshot = try #require(await db.snapshots().first)
    #expect(snapshot.sources.first?.failure == nil)
    #expect(snapshot.metrics.first?.visibleReading != nil)
    let series = try #require(snapshot.series.first)
    let query = try DailyQuery(from: midnight, through: midnight, timeZoneID: "UTC")
    #expect(try await db.dailySeries(series, query: query).days.last?.value == .recorded(42, coverage: .partial))
    let key = try #require(snapshot.metrics.first?.key)
    let history = try await db.quotaHistory(key, from: midnight.addingTimeInterval(-60),
                                            through: midnight.addingTimeInterval(60), staleAfter: 900)
    #expect(history.count == 1)
}
