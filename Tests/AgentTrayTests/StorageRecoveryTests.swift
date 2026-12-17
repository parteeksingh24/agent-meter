import Foundation
import GRDB
import Testing
@testable import AgentTray
@testable import AgentTrayCore

@MainActor
@Test("Chart read failures persist until a successful read", arguments: [false, true])
func chartStorageFailureRecoversAfterLockReleases(quota: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    let store = UsageStore(database: database, sources: [])
    let scope = UsageScope(id: "fixture-account", kind: .account, label: "Account")
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scope.id, metric: .tokens(.providerReported),
                                                     dataset: "account", timeZoneID: "UTC"),
                                      scope: scope, sourceID: "fixture", title: "Tokens")
    let query = try DailyQuery(endDay: Date(), range: .seven, timeZoneID: "UTC")
    let metric = MetricState(key: MetricKey(provider: .codex, scopeID: scope.id, metric: "weekly"), sourceID: "fixture",
                             lastGood: nil, outcome: .unsupported, attemptedAt: Date())
    func readChart() async {
        if quota { _ = await store.quotaHistory(metric, from: .distantPast) }
        else { _ = await store.dailySeries(descriptor, query: query) }
    }
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    await readChart()
    #expect(store.storageFailed == false)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }
    await readChart()
    #expect(store.storageFailed == true)
    await readChart()
    #expect(store.storageFailed == true)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
    await readChart()
    #expect(store.storageFailed == false)
}

@MainActor
@Test func snapshotReadRecoveryClearsChartWarningWithUnchangedSnapshots() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    let connection = ProviderConnection(id: "fixture", provider: .codex, title: "Codex")
    _ = try await database.setActiveBinding(connection: connection, scopes: [])
    let store = UsageStore(database: database, sources: [])
    store.startOffline()
    for _ in 0..<100 where store.snapshots.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.snapshots.count == 1)
    await store.sampler.stop()
    let initial = store.snapshots
    let metric = MetricState(key: MetricKey(provider: .codex, scopeID: "fixture-account", metric: "weekly"), sourceID: "fixture",
                             lastGood: nil, outcome: .unsupported, attemptedAt: Date())
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    try await competing.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }
    _ = await store.quotaHistory(metric, from: .distantPast)
    #expect(store.storageFailed == true)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
    await store.sampler.refresh()
    for _ in 0..<100 where store.storageFailed { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.storageFailed == false)
    #expect(store.snapshots == initial)
}
