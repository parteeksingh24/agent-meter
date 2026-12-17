import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

private final class TrayMigrationFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let oldDomain = "migration-old-" + UUID().uuidString
    let newDomain = "migration-new-" + UUID().uuidString
    let defaults = UserDefaults()
    var storage: AgentMeterStorage { AgentMeterStorage(applicationSupport: root) }
    var oldDirectory: URL { root.appendingPathComponent("Agent Tray", isDirectory: true) }
    var oldURL: URL { oldDirectory.appendingPathComponent("usage.sqlite") }
    var oldCatalog: URL { oldDirectory.appendingPathComponent("codex-instances.json") }
    var newURL: URL { storage.databaseURL }

    init() throws {
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
    }

    deinit {
        defaults.removePersistentDomain(forName: oldDomain)
        defaults.removePersistentDomain(forName: newDomain)
        try? FileManager.default.removeItem(at: root)
    }

    func run() throws {
        try storage.migrateFromAgentTray(oldDefaultsDomain: oldDomain, defaultsDomain: newDomain)
    }

    func database(at url: URL, wal: Bool = false) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        if wal { configuration.journalMode = .wal }
        let database = try DatabaseQueue(path: url.path, configuration: configuration)
        try database.write { db in
            try db.execute(sql: "CREATE TABLE history (value INTEGER NOT NULL); INSERT INTO history VALUES (42)")
        }
        return database
    }

    func values(at url: URL) throws -> [Int] {
        var configuration = Configuration()
        configuration.readonly = true
        let database = try DatabaseQueue(path: url.path, configuration: configuration)
        defer { try? database.close() }
        return try database.read { try Int.fetchAll($0, sql: "SELECT value FROM history ORDER BY value") }
    }
}

@Suite("Migrate the previous app's data")
struct AgentTrayMigrationTests {
    @Test("Usage history survives the rename and the original database is unchanged")
    func usageHistory() async throws {
        let fixture = try TrayMigrationFixture()
        let old = try UsageDatabase(url: fixture.oldURL)
        let connection = ProviderConnection(id: "fixture", provider: .codex, title: "Codex")
        let scope = UsageScope(id: "fixture-account", kind: .account, label: "Account")
        let binding = try await old.setActiveBinding(connection: connection, scopes: [scope])
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let reading = MetricReading(key: MetricKey(provider: .codex, scopeID: scope.id, metric: "weekly"),
                                    label: "Weekly", value: .allowance(try Allowance(usedPercent: 42)), observedAt: now)
        let attempt = try await old.beginAttempt(binding: binding, sourceID: "fixture", now: now)
        try await old.apply(attempt, updates: [.reported(reading)])
        let original = try Data(contentsOf: fixture.oldURL)

        try fixture.run()

        let new = try UsageDatabase(url: fixture.newURL)
        #expect(try await new.snapshots().first?.metrics.first?.lastGood == reading)
        #expect(try await new.quotaHistory(reading.key, from: now, through: now, staleAfter: 300).count == 1)
        #expect(try Data(contentsOf: fixture.oldURL) == original)
        #expect(try await old.snapshots().first?.metrics.first?.lastGood == reading)
    }

    @Test("Copy each missing app preference and preserve both domains' other values")
    func settings() throws {
        let fixture = try TrayMigrationFixture()
        let source: [String: Any] = [
            "AgentTray.accent": "blue", "AgentTray.showsServiceStatus": false, "AgentTray.activityRange": 7,
            "AgentTray.favorites": ["codex", "claude"], "AgentTray.future": Data([1, 2]), "unrelated": "old"
        ]
        fixture.defaults.setPersistentDomain(source, forName: fixture.oldDomain)
        fixture.defaults.setPersistentDomain(["AgentTray.accent": "purple", "other": "keep"], forName: fixture.newDomain)

        try fixture.run()
        try fixture.run()

        var expected = source
        expected.removeValue(forKey: "unrelated")
        expected["AgentTray.accent"] = "purple"
        expected["other"] = "keep"
        let actual = try #require(fixture.defaults.persistentDomain(forName: fixture.newDomain))
        #expect(actual["unrelated"] == nil)
        #expect(NSDictionary(dictionary: actual.filter { expected[$0.key] != nil }).isEqual(to: expected))
        let original = try #require(fixture.defaults.persistentDomain(forName: fixture.oldDomain))
        #expect(NSDictionary(dictionary: original).isEqual(to: source))
    }

    @Test("Clearing a migrated pin keeps the reading automatic on the next launch")
    func clearedPin() throws {
        let fixture = try TrayMigrationFixture()
        let defaults = try #require(UserDefaults(suiteName: fixture.newDomain))
        fixture.defaults.setPersistentDomain(["AgentTray.tracked": Data([1])], forName: fixture.oldDomain)
        try fixture.run()
        #expect(defaults.data(forKey: "AgentTray.tracked") == Data([1]))
        defaults.removeObject(forKey: "AgentTray.tracked")

        try fixture.run()
        #expect(defaults.object(forKey: "AgentTray.tracked") == nil)
    }

    @Test("Restart after publishing history preserves new history and imports the catalog")
    func restartAfterDatabase() throws {
        let fixture = try TrayMigrationFixture()
        let writer = try fixture.database(at: fixture.oldURL)
        defer { try? writer.close() }
        try FileManager.default.createDirectory(at: fixture.oldCatalog, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try fixture.run() }
        #expect(!FileManager.default.fileExists(atPath: fixture.storage.catalogURL.path))
        try FileManager.default.removeItem(at: fixture.oldCatalog)
        try writer.write { try $0.execute(sql: "INSERT INTO history VALUES (99)") }
        var catalog = CodexPreferenceDocument()
        catalog.registrations = [try AccountHome(path: "/fixture/work")]
        try JSONEncoder().encode(catalog).write(to: fixture.oldCatalog)
        let original = try Data(contentsOf: fixture.oldCatalog)

        try fixture.run()

        #expect(try fixture.values(at: fixture.newURL) == [42])
        #expect(try fixture.values(at: fixture.oldURL) == [42, 99])
        #expect(try CodexPreferenceDocument.read(fixture.storage.catalogURL) == catalog)
        #expect(try Data(contentsOf: fixture.storage.catalogURL) == original)
        #expect(try Data(contentsOf: fixture.oldCatalog) == original)
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.storage.catalogURL.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    @Test("Restart after publishing the catalog keeps catalog edits and imports history")
    func restartAfterCatalog() throws {
        let fixture = try TrayMigrationFixture()
        let original = CodexPreferenceDocument()
        try JSONEncoder().encode(original).write(to: fixture.oldCatalog)
        try fixture.run()
        #expect(try CodexPreferenceDocument.read(fixture.storage.catalogURL) == original)
        var edited = original
        edited.registrations = [try AccountHome(path: "/fixture/personal")]
        try JSONEncoder().encode(edited).write(to: fixture.storage.catalogURL)
        try fixture.database(at: fixture.oldURL).close()

        try fixture.run()

        #expect(try fixture.values(at: fixture.newURL) == [42])
        #expect(try CodexPreferenceDocument.read(fixture.storage.catalogURL) == edited)
        #expect(try CodexPreferenceDocument.read(fixture.oldCatalog) == original)
    }

    @Test("A failed backup leaves history unpublished and a later launch retries")
    func retryFailedBackup() throws {
        let fixture = try TrayMigrationFixture()
        let corrupt = Data("invalid database".utf8)
        try corrupt.write(to: fixture.oldURL)
        #expect(throws: DatabaseError.self) { try fixture.run() }
        #expect(!FileManager.default.fileExists(atPath: fixture.newURL.path))
        #expect(try Data(contentsOf: fixture.oldURL) == corrupt)

        try FileManager.default.removeItem(at: fixture.oldURL)
        try fixture.database(at: fixture.oldURL).close()
        try fixture.run()
        #expect(try fixture.values(at: fixture.newURL) == [42])
    }

    @Test("The pre-October data folder is ignored even when it contains both files")
    func staleMeterDirectory() throws {
        let fixture = try TrayMigrationFixture()
        let stale = fixture.root.appendingPathComponent("Agent Meter")
        let staleURL = stale.appendingPathComponent("usage.sqlite")
        try fixture.database(at: staleURL).close()
        let original = try Data(contentsOf: staleURL)
        let catalog = Data("stale catalog".utf8)
        let staleCatalog = stale.appendingPathComponent("codex-instances.json")
        try catalog.write(to: staleCatalog)

        try fixture.run()

        #expect(fixture.newURL.deletingLastPathComponent().lastPathComponent == "io.github.parteeksingh24.AgentMeter")
        #expect(!FileManager.default.fileExists(atPath: fixture.newURL.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.storage.catalogURL.path))
        #expect(try Data(contentsOf: staleURL) == original)
        #expect(try Data(contentsOf: staleCatalog) == catalog)
    }

    @Test("A live WAL writer's committed rows are copied without its uncommitted rows")
    func pendingWAL() throws {
        let fixture = try TrayMigrationFixture()
        let writer = try fixture.database(at: fixture.oldURL, wal: true)
        defer { try? writer.close() }
        try writer.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0; PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try writer.write { try $0.execute(sql: "INSERT INTO history VALUES (43)") }
        let walURL = URL(fileURLWithPath: fixture.oldURL.path + "-wal")
        let original = try Data(contentsOf: fixture.oldURL)
        let wal = try Data(contentsOf: walURL)
        #expect(!wal.isEmpty)

        try writer.writeWithoutTransaction { db in
            try db.execute(sql: "BEGIN IMMEDIATE; INSERT INTO history VALUES (99)")
            defer { try? db.execute(sql: "ROLLBACK") }
            try fixture.run()
        }

        #expect(try fixture.values(at: fixture.newURL) == [42, 43])
        #expect(try fixture.values(at: fixture.oldURL) == [42, 43])
        #expect(try Data(contentsOf: fixture.oldURL) == original)
        #expect(try Data(contentsOf: walURL) == wal)
        #expect(!FileManager.default.fileExists(atPath: fixture.newURL.path + "-wal"))
    }

    @Test("Development storage isolates paths, skips Agent Tray migration, and leaves production files untouched")
    func developmentStorageIsolation() async throws {
        let fixture = try TrayMigrationFixture()
        let devDomain = "migration-dev-" + UUID().uuidString
        defer { fixture.defaults.removePersistentDomain(forName: devDomain) }

        try fixture.database(at: fixture.oldURL).close()
        try Data("legacy-catalog".utf8).write(to: fixture.oldCatalog)
        try fixture.database(at: fixture.newURL).close()
        try Data("prod-accounts".utf8).write(to: fixture.storage.accountsURL)
        let oldDBBefore = try Data(contentsOf: fixture.oldURL)
        let prodDBBefore = try Data(contentsOf: fixture.newURL)
        let prodAccountsBefore = try Data(contentsOf: fixture.storage.accountsURL)
        fixture.defaults.setPersistentDomain(["AgentTray.accent": "blue"], forName: fixture.oldDomain)
        fixture.defaults.setPersistentDomain(["AgentTray.accent": "purple"], forName: fixture.newDomain)

        let devStorage = AgentMeterStorage(applicationSupport: fixture.root, isDevelopment: true)
        #expect(devStorage.databaseURL.deletingLastPathComponent().lastPathComponent == AgentMeterStorage.devBundleIdentifier)
        #expect(devStorage.accountsURL.deletingLastPathComponent().lastPathComponent == AgentMeterStorage.devBundleIdentifier)
        #expect(devStorage.catalogURL.deletingLastPathComponent().lastPathComponent == AgentMeterStorage.devBundleIdentifier)

        try devStorage.migrateFromAgentTray(defaults: fixture.defaults, oldDefaultsDomain: fixture.oldDomain, defaultsDomain: devDomain)
        try devStorage.migrateFromAgentTray(defaults: fixture.defaults, oldDefaultsDomain: fixture.oldDomain, defaultsDomain: devDomain)

        #expect(!FileManager.default.fileExists(atPath: devStorage.databaseURL.path))
        #expect(!FileManager.default.fileExists(atPath: devStorage.catalogURL.path))
        #expect(fixture.defaults.persistentDomain(forName: devDomain) == nil)

        let devDB = try UsageDatabase(url: devStorage.databaseURL)
        #expect(try await devDB.snapshots().isEmpty)
        #expect(FileManager.default.fileExists(atPath: devStorage.databaseURL.path))
        #expect(try Data(contentsOf: fixture.oldURL) == oldDBBefore)
        #expect(try Data(contentsOf: fixture.newURL) == prodDBBefore)
        #expect(try Data(contentsOf: fixture.storage.accountsURL) == prodAccountsBefore)
        #expect(fixture.defaults.persistentDomain(forName: fixture.newDomain)?["AgentTray.accent"] as? String == "purple")
    }
}
