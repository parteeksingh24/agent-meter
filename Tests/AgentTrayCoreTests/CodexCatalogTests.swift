import Foundation
import Testing
@testable import AgentTrayCore

private struct CatalogFixture {
    let root: URL
    let conventional: AccountHome
    let alternate: AccountHome
    var preferencesURL: URL { root.appendingPathComponent("preferences/instances.json") }
    var environment: [String: String] { ["HOME": root.path, "CODEX_HOME": alternate.url.path] }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        conventional = try AccountHome(url: root.appendingPathComponent(".codex"))
        alternate = try AccountHome(url: root.appendingPathComponent("alternate"))
        for home in [conventional, alternate] {
            try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
        }
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func catalog(_ sampler: UsageSampler) throws -> AccountCatalog {
        try AccountCatalog(sampler: sampler, preferencesURL: preferencesURL, environment: environment,
                         executable: URL(fileURLWithPath: "/usr/bin/true"), timeZoneID: "UTC", providers: [.codex])
    }
}

extension AccountCatalog {
    /// The Codex accounts, the only tool these tests list
    func codex(in snapshots: [ProviderSnapshot]) -> [Account] { state(in: snapshots)[.codex] ?? [] }
}

private actor CatalogInventory {
    var result: AccountAvailability
    private var held = false
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var waiting = false
    init(_ result: AccountAvailability) { self.result = result }
    func set(_ result: AccountAvailability) { self.result = result }
    func holdNext() { held = true }
    func release() { gate?.resume(); gate = nil; waiting = false }
    func read(_ home: AccountHome) async -> AccountAvailability {
        let captured = result
        if held { held = false; waiting = true; await withCheckedContinuation { gate = $0 } }
        return captured
    }
}

@Suite("Codex instance catalog")
struct CodexCatalogTests {
    private let now = Date(timeIntervalSince1970: 1_791_360_000)

    @Test("Canonical roots merge discovery origins and only the selected home starts enabled")
    func discovery() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let link = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.alternate.url)
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try fixture.catalog(sampler)
        try await catalog.start()
        let initial = await catalog.codex(in: [])
        #expect(initial.map(\.displayName) == ["Codex", "Codex · .codex"])
        #expect(initial.map(\.enabled) == [true, false])
        #expect(initial.map(\.origins) == [[.environmentHome], [.defaultHome]])
        try await catalog.register(home: AccountHome(url: link), for: .codex)
        let merged = await catalog.codex(in: [])
        #expect(merged.count == 2)
        #expect(merged[0].origins == [.environmentHome, .registeredHome])
        #expect(merged[0].home == fixture.alternate)
        #expect(await sampler.accountSources().count == 2)
        await sampler.stop()
    }

    @Test("Default and environment aliases merge even when URLs have different directory spelling")
    func defaultEnvironmentAlias() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let link = fixture.root.appendingPathComponent("default-alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.conventional.url)
        let spelledAsDirectory = try AccountHome(url: URL(fileURLWithPath: fixture.conventional.url.path, isDirectory: true))
        let spelledAsFile = try AccountHome(url: URL(fileURLWithPath: fixture.conventional.url.path, isDirectory: false))
        #expect(Set([spelledAsDirectory, spelledAsFile, try AccountHome(url: link)]).count == 1)
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL,
                                      environment: ["HOME": fixture.root.path, "CODEX_HOME": link.path], providers: [.codex])
        try await catalog.start()
        let rows = await catalog.codex(in: [])
        #expect(rows.count == 1)
        #expect(rows.map(\.enabled) == [true])
        #expect(rows[0].origins == [.defaultHome, .environmentHome])
        #expect(await sampler.accountSources().count == 2)
    }

    @Test("Enabled intent, names, order, and registrations survive reopening")
    func preferencesReopen() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let catalog = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await catalog.start()
        let before = await catalog.codex(in: [])
        let selected = before[0].id, conventional = before[1].id
        try await catalog.register(home: fixture.conventional, for: .codex)
        try await catalog.setEnabled(false, for: selected)
        try await catalog.setDisplayName("  Work  ", for: conventional)
        try await catalog.setOrder([conventional, selected], for: .codex)
        let reopened = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await reopened.start()
        let after = await reopened.codex(in: [])
        #expect(after.map(\.displayName) == ["Work", "Codex"])
        #expect(after.map(\.enabled) == [true, false])
        #expect(after.map(\.order) == [0, 1])
        #expect(after[0].id == conventional)
        #expect(after[0].origins == [.defaultHome])
        try await reopened.unregister(home: fixture.conventional, for: .codex)
        #expect(await reopened.codex(in: []).first { $0.id == conventional }?.origins == [.defaultHome])
    }

    @Test("An unreadable home keeps collecting from its last known presence; a confirmed absence retires collection")
    func incompleteDiscovery() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let inventory = CatalogInventory(.present)
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        func catalog() throws -> AccountCatalog {
            try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: fixture.environment,
                             providers: [.codex], inventory: { await inventory.read($0) })
        }
        let first = try catalog()
        try await first.start()
        let id = try #require(await first.codex(in: []).first { $0.home == fixture.alternate }?.id)
        #expect(await sampler.accountSources().count == 2)
        await inventory.set(.unavailable(.permissionDenied))
        try await first.refreshDiscovery()
        #expect(await first.codex(in: []).first { $0.id == id }?.availability == .unavailable(.permissionDenied))
        #expect(await sampler.accountSources().count == 2)
        let reopened = try catalog()
        try await reopened.start()
        #expect(await reopened.codex(in: []).first { $0.id == id }?.enabled == true)
        #expect(await sampler.accountSources().count == 2)
        await inventory.set(.missing)
        try await reopened.refreshDiscovery()
        #expect(await reopened.codex(in: []).first { $0.id == id }?.kind == .unresolved(.homeMissing))
        #expect(await sampler.accountSources().count == 0)
        await inventory.set(.present)
        try await reopened.refreshDiscovery()
        #expect(await reopened.codex(in: []).first { $0.id == id }?.enabled == true)
        #expect(await sampler.accountSources().count == 2)
    }

    @Test("A folder reads as present, a missing path as missing, and a file as unavailable")
    func homeAvailability() throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(AccountAvailability.read(fixture.alternate) == .present)
        #expect(AccountAvailability.read(try AccountHome(url: fixture.root.appendingPathComponent("missing"))) == .missing)
        #expect(AccountAvailability.read(try AccountHome(url: file)) == .unavailable(.unavailable))
    }

    @Test("An empty environment home selects the conventional default")
    func emptyEnvironmentHome() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let catalog = try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []),
            preferencesURL: fixture.preferencesURL, environment: ["HOME": fixture.root.path, "CODEX_HOME": ""], providers: [.codex])
        try await catalog.start()
        let rows = await catalog.codex(in: [])
        #expect(rows.count == 1)
        #expect(rows[0].home == fixture.conventional)
        #expect(rows[0].enabled)
        #expect(rows[0].origins == [.defaultHome])
    }

    @Test("A newly registered home lists last even when its path sorts first, and re-registering a listed home keeps its place")
    func registeredHomeListsLast() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let early = try AccountHome(url: fixture.root.appendingPathComponent(".a-early"))
        try FileManager.default.createDirectory(at: early.url, withIntermediateDirectories: true)
        let catalog = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await catalog.start()
        #expect(await catalog.codex(in: []).map(\.home) == [fixture.alternate, fixture.conventional])
        try await catalog.register(home: early, for: .codex)
        #expect(await catalog.codex(in: []).map(\.home) == [fixture.alternate, fixture.conventional, early])
        try await catalog.register(home: fixture.conventional, for: .codex)
        #expect(await catalog.codex(in: []).map(\.home) == [fixture.alternate, fixture.conventional, early])
    }

    @Test("Registering an existing home preserves its saved disabled intent")
    func idempotentRegistration() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let catalog = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await catalog.start()
        try await catalog.register(home: fixture.alternate, for: .codex)
        let id = try #require(await catalog.codex(in: []).first { $0.home == fixture.alternate }?.id)
        try await catalog.setEnabled(false, for: id)
        try await catalog.register(home: fixture.alternate, for: .codex)
        let reopened = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await reopened.start()
        #expect(await reopened.codex(in: []).first { $0.id == id }?.enabled == false)
    }

    @Test("Corrupt and future preference documents cannot be overwritten by initialization")
    func preferenceReadFailure() throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.preferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corrupt = Data("{broken".utf8)
        try corrupt.write(to: fixture.preferencesURL)
        #expect(throws: (any Error).self) { try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: [])) }
        #expect(try Data(contentsOf: fixture.preferencesURL) == corrupt)
        let saved = Data(#"{"version":2,"accounts":[]}"#.utf8); try saved.write(to: fixture.preferencesURL)
        #expect(throws: AccountCatalogError.unsupportedPreferenceVersion) { try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: [])) }
        #expect(try Data(contentsOf: fixture.preferencesURL) == saved)
    }

    @Test("A Codex file that lists profiles from an earlier build keeps its names, order, and enabled intent")
    func earlierProfileDocument() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let selected = AccountID(provider: .codex, home: fixture.alternate), conventional = AccountID(provider: .codex, home: fixture.conventional)
        let earlier = """
        {"instances":{"\(selected.rawValue)":{"enabled":false},"\(conventional.rawValue)":{"displayName":"Work","enabled":true}},
         "knownProfiles":[{"home":"\(fixture.alternate.url.path)","names":["fast"]}],
         "order":["\(conventional.rawValue)","\(selected.rawValue)"],"registrations":["\(fixture.conventional.url.path)"],"version":1}
        """
        try FileManager.default.createDirectory(at: fixture.preferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(earlier.utf8).write(to: fixture.preferencesURL.deletingLastPathComponent().appendingPathComponent("codex-instances.json"))
        let catalog = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await catalog.start()
        let rows = await catalog.codex(in: [])
        #expect(rows.map(\.id) == [conventional, selected])
        #expect(rows.map(\.displayName) == ["Work", "Codex"])
        #expect(rows.map(\.enabled) == [true, false])
    }

    @Test("Preference write failure preserves the prior name and saved bytes")
    func preferenceWriteFailure() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let catalog = try fixture.catalog(UsageSampler(database: try UsageDatabase(), sources: []))
        try await catalog.start()
        let id = try #require(await catalog.codex(in: []).first?.id)
        try await catalog.setDisplayName("Original", for: id)
        let saved = try Data(contentsOf: fixture.preferencesURL)
        let oversized = String(repeating: "x", count: 1_048_577)
        await #expect(throws: AccountCatalogError.invalidPreferences) { try await catalog.setDisplayName(oversized, for: id) }
        #expect(await catalog.codex(in: []).first?.displayName == "Original")
        #expect(try Data(contentsOf: fixture.preferencesURL) == saved)
    }

    @Test("Home validation rejects relative paths and non-file URLs")
    func validation() throws {
        #expect(throws: AccountCatalogError.invalidHome) { try AccountHome(path: "relative") }
        #expect(throws: AccountCatalogError.invalidHome) { try AccountHome(url: URL(string: "https://fixture.invalid")!) }
        let home = try AccountHome(path: "/synthetic/home/../home")
        #expect(home.url.path == "/synthetic/home")
        #expect(AccountID(provider: .codex, home: home).rawValue.count == 64)
    }

    @Test("A Codex account keeps the id earlier builds saved, so its favorite, name, and place carry over")
    func savedCodexID() throws {
        let id = AccountID(provider: .codex, home: try AccountHome(path: "/Users/example/.codex-2"))
        #expect(id.rawValue == "e78f05716e378ce32131ba45a03bed24f1110e9ad7c2b2a7ea51d0e909979b46")
    }

    @Test("Overlapping settings wait for discovery and preserve all accepted intent")
    func overlappingCommands() async throws {
        let fixture = try CatalogFixture(); defer { fixture.remove() }
        let inventory = CatalogInventory(.present)
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL,
            environment: ["HOME": fixture.root.path], providers: [.codex], inventory: { await inventory.read($0) })
        try await catalog.start()
        let id = try #require(await catalog.codex(in: []).first?.id)
        await inventory.holdNext()
        let discovery = Task { try await catalog.refreshDiscovery() }
        for _ in 0..<1_000 {
            if await inventory.waiting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await inventory.waiting)
        let disable = Task { try await catalog.setEnabled(false, for: id) }
        let rename = Task { try await catalog.setDisplayName("Kept", for: id) }
        await inventory.release()
        try await discovery.value; try await disable.value; try await rename.value
        try await catalog.refreshDiscovery()
        let state = await catalog.codex(in: [])
        #expect(state.map(\.displayName) == ["Kept"])
        #expect(state.map(\.enabled) == [false])
        #expect(await sampler.accountSources().count == 0)
    }
}
