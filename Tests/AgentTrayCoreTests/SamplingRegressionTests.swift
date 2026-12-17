import Foundation
import Testing
@testable import AgentTrayCore

private let regressionTime = Date(timeIntervalSince1970: 1_790_000_000)
private let regressionScope = UsageScope(id: "regression-a", kind: .account, label: "A")
private func regressionReading(_ scope: UsageScope = regressionScope, now: Date = regressionTime, value: Double = 20) throws -> MetricReading {
    MetricReading(key: MetricKey(provider: .codex, scopeID: scope.id, metric: "weekly"), label: "Weekly",
                  value: .allowance(try Allowance(usedPercent: value)), observedAt: now)
}
private enum RegressionWaitError: Error { case timeout }
private func waitForCondition(_ condition: () async -> Bool) async throws {
    for _ in 0..<1_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    throw RegressionWaitError.timeout
}

private actor IdentityFailureSource: UsageSource {
    nonisolated let connection: ProviderConnection
    nonisolated let sourceID = "limits"
    private let scope: UsageScope
    private var resolutionFailure: SourceFailure?
    private(set) var calls = 0
    init(_ id: String, scope: UsageScope = regressionScope, failure: SourceFailure? = nil) {
        connection = ProviderConnection(id: id, provider: .codex, title: id)
        self.scope = scope; resolutionFailure = failure
    }
    func resolveIdentity() async throws -> SourceIdentity {
        if let resolutionFailure { throw resolutionFailure }
        return SourceIdentity(connection: connection, scopes: [scope])
    }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        calls += 1
        return SourceCollection(updates: [.reported(try regressionReading(scope, now: now))])
    }
}

@Test func transientAliasFailureCannotClaimVacantOwnership() async throws {
    let db = try UsageDatabase()
    let healthy = IdentityFailureSource("regression-healthy")
    let alias = IdentityFailureSource("regression-alias", failure: .timedOut)
    let a = try await db.setActiveBinding(connection: healthy.connection, scopes: [regressionScope])
    _ = try await db.setActiveBinding(connection: alias.connection, scopes: [regressionScope])
    let initial = try await db.beginAttempt(binding: a, sourceID: "limits", now: regressionTime)
    try await db.apply(initial, updates: [.reported(try regressionReading())], receivedAt: regressionTime)
    _ = try await db.setActiveBinding(connection: healthy.connection, scopes: [])

    let failedAlias = UsageSampler(database: db, sources: [alias])
    await failedAlias.refresh(.user, now: regressionTime)
    await failedAlias.waitForIdle()
    #expect(await alias.calls == 0)
    let restoredOwner = UsageSampler(database: db, sources: [healthy])
    await restoredOwner.refresh(.user, now: regressionTime)
    await restoredOwner.waitForIdle()
    await restoredOwner.refresh(.user, now: regressionTime)
    await restoredOwner.waitForIdle()
    let healthyCalls = await healthy.calls
    #expect(healthyCalls == 2)
    let snapshot = try #require(await db.snapshots().first(where: { $0.id == healthy.connection.id }))
    #expect(snapshot.metrics.first?.outcome == .reported)
    #expect(snapshot.sources.first?.failure == nil)
}

private actor CancellationFailureSource: UsageSource {
    nonisolated let connection = ProviderConnection(id: "regression-cancellation", provider: .codex, title: "Cancellation")
    nonisolated let sourceID = "limits"
    private var failure: SourceFailure?
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    private(set) var cancellations = 0
    func arm(_ failure: SourceFailure) { self.failure = failure }
    func release() { waiter?.resume(); waiter = nil }
    private func cancelled() { cancellations += 1 }
    func resolveIdentity() async throws -> SourceIdentity {
        SourceIdentity(connection: connection, scopes: [regressionScope])
    }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        calls += 1
        if let failure {
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter = $0 }
            } onCancel: { Task { await self.cancelled() } }
            throw failure
        }
        return SourceCollection(updates: [.reported(try regressionReading(now: now))])
    }
}

@Test func cancellationTakesPrecedenceOverProviderErrors() async throws {
    for failure in [SourceFailure.timedOut, .signedOut] {
        let db = try UsageDatabase()
        let source = CancellationFailureSource()
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(.user, now: regressionTime)
        await sampler.waitForIdle()
        await source.arm(failure)
        await sampler.refresh(.user, now: regressionTime)
        try await waitForCondition { await source.calls == 2 }
        let stop = Task { await sampler.stop() }
        try await waitForCondition { await source.cancellations == 1 }
        await source.release()
        await stop.value
        let snapshot = try #require(await db.snapshots().first)
        #expect(snapshot.scopes == [regressionScope], "Cancelled \(failure) must not detach identity")
        #expect(snapshot.metrics.first?.outcome == .reported, "Cancelled \(failure) must not change metric outcome")
        #expect(snapshot.sources.first?.failure == nil, "Cancelled \(failure) must not become a provider failure")
    }
}
