import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

@Test("Brief competing reader and writer locks wait instead of losing a write", arguments: [false, true])
func busyTimeoutWaitsForShortCompetingLock(reader: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    try await competing.writeWithoutTransaction { db in
        #expect(try String.fetchOne(db, sql: "PRAGMA journal_mode") == "delete")
        try db.execute(sql: reader ? "BEGIN DEFERRED" : "BEGIN IMMEDIATE")
        if reader { _ = try Int.fetchOne(db, sql: "SELECT value FROM revision") }
    }
    let release = Task {
        try await Task.sleep(for: .milliseconds(300))
        try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
    }
    let clock = ContinuousClock()
    let start = clock.now
    let connection = ProviderConnection(id: "fixture", provider: .codex, title: "Codex")
    let binding = try await database.setActiveBinding(connection: connection, scopes: [])
    #expect(clock.now - start >= .milliseconds(250))
    try await release.value
    #expect(try await database.activeBinding(connectionID: connection.id) == binding)
    #expect(await database.storageFailed == false)
}

@Test func sqliteBusyWriteFailureIsNotHiddenBySuccessfulReads() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    let connection = ProviderConnection(id: "fixture", provider: .codex, title: "Codex")
    let binding = try await database.setActiveBinding(connection: connection, scopes: [])
    try await competing.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") }
    do {
        _ = try await database.beginAttempt(binding: binding, sourceID: "fixture", now: Date())
        Issue.record("The competing writer should prevent a write")
    } catch let error as DatabaseError {
        #expect(error.resultCode == .SQLITE_BUSY)
    }
    #expect(try await database.activeBinding(connectionID: connection.id) == binding)
    #expect(await database.storageFailed == true)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
    _ = try await database.beginAttempt(binding: binding, sourceID: "fixture", now: Date())
    #expect(await database.storageFailed == false)
}

@Test func obsoleteAttemptsAndInvalidInputDoNotReportStorageFailure() async throws {
    let database = try UsageDatabase()
    let connection = ProviderConnection(id: "fixture", provider: .codex, title: "Codex")
    let scope = UsageScope(id: "fixture-account", kind: .account, label: "Account")
    let binding = try await database.setActiveBinding(connection: connection, scopes: [scope])
    let attempt = try await database.beginAttempt(binding: binding, sourceID: "fixture", now: Date())
    _ = try await database.setActiveBinding(connection: connection, scopes: [])
    await #expect(throws: UsageError.obsoleteAttempt) { try await database.apply(attempt, updates: []) }
    await #expect(throws: UsageError.invalidValue) {
        try await database.beginAttempt(binding: binding, sourceID: "fixture", now: Date(timeIntervalSince1970: .infinity))
    }
    #expect(await database.storageFailed == false)
}

@Test func samplerSnapshotReadFailurePreservesLastGoodStateAndRecovers() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    let connection = ProviderConnection(id: "fixture", provider: .codex, title: "Codex")
    _ = try await database.setActiveBinding(connection: connection, scopes: [])
    let sampler = UsageSampler(database: database, sources: [])
    var states = sampler.updates.makeAsyncIterator()
    await sampler.refresh()
    let initial = try #require(await states.next())
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    try await competing.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }
    await sampler.refresh()
    let failed = try #require(await states.next())
    #expect(failed.storageFailed == true)
    #expect(failed.snapshots == initial.snapshots)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
    await sampler.refresh()
    #expect(await states.next() == initial)
}

@Test func storageMaintenanceLockContentionDoesNotMarkStorageFailed() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let database = try UsageDatabase(url: url)
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    let competing = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? competing.close() }
    try await competing.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }
    let now = Date(timeIntervalSince1970: 1_791_000_000)
    let first = await database.maintainStorage(now: now, minimumFreelistPages: 0)
    #expect(first == false)
    #expect(await database.storageFailed == false)
    // A second unforced idle tick within the cooldown window must skip immediately without blocking on the lock
    let start = ContinuousClock.now
    let second = await database.maintainStorage(now: now.addingTimeInterval(15), minimumFreelistPages: 0)
    let elapsed = ContinuousClock.now - start
    #expect(second == false)
    #expect(elapsed < .seconds(2))
    #expect(await database.storageFailed == false)
    try await competing.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
}
