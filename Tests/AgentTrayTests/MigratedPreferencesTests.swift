import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

@Test("Preferences use migrated favorites and Featured reading on their first initialization")
@MainActor
func preferencesReadMigratedSettings() throws {
    let oldDomain = "preferences-old-" + UUID().uuidString
    let newDomain = "preferences-new-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: newDomain))
    defer {
        defaults.removePersistentDomain(forName: oldDomain)
        defaults.removePersistentDomain(forName: newDomain)
    }
    let tracked = MetricKey(provider: .codex, scopeID: "fixture", metric: "weekly")
    defaults.setPersistentDomain([
        "AgentTray.favorites": ["codex", "claude"], "AgentTray.tracked": try JSONEncoder().encode(tracked),
        "AgentTray.scopeSelection": ["codex": "fixture"], "AgentTray.glyph": "arc", "AgentTray.showsNumber": false
    ], forName: oldDomain)
    let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    let storage = AgentMeterStorage(applicationSupport: absent)
    try storage.migrateFromAgentTray(oldDefaultsDomain: oldDomain, defaultsDomain: newDomain)
    let preferences = Preferences(defaults: defaults)

    #expect(preferences.favorites == [.provider(.codex), .provider(.claude)])
    #expect(preferences.featured == .pinned(tracked))
    #expect(preferences.scopeSelection == ["codex": "fixture"])
    #expect(preferences.glyph == .arc)
    #expect(!preferences.showsNumber)
}

@Test("A provider-wide Claude favorite moves to the default account, wherever it sorts, and a provider-wide row reads only that account")
@MainActor
func providerFavoriteMovesToDefaultAccount() async throws {
    let fixture = try ToolHomeFixture(.claude)
    let other = try AccountHome(url: fixture.root.appendingPathComponent(".claude-2"))
    let main = try AccountHome(url: fixture.root.appendingPathComponent(".claude"))
    let otherID = AccountID(provider: .claude, home: other), mainID = AccountID(provider: .claude, home: main)
    for home in [other, main] { try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true) }
    var document = AccountDocument()
    document[.claude] = .init(registrations: [other], instances: [otherID.rawValue: .init(enabled: true)], order: [otherID, mainID])
    try document.write(fixture.preferences)
    let domain = "preferences-accounts-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    defaults.set(["claude"], forKey: "AgentTray.favorites")
    let preferences = Preferences(defaults: defaults)
    #expect(preferences.favorites == [.provider(.claude)])
    try await fixture.run { store in
        let adoption = preferences.adoptAccounts(from: store)
        defer { adoption.cancel() }
        #expect(store.accounts[.claude]?.overviewRows.first == .account(.claude, otherID))
        try await until { preferences.favorites == [.account(.claude, mainID)] }
        let owned = try #require(store.accounts[.claude]?.account(id: mainID)?.instance)
        #expect(Set(store.snapshots(for: .provider(.claude)).map(\.id)).isSubset(of: [owned.accountConnectionID, owned.localConnectionID]))
    }
}

@Test("Development bundle ID isolates storage and disables usage.json export")
@MainActor
func developmentRuntimeDisablesExport() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let sentinel = root.appendingPathComponent("usage.json")
    let store = try UsageStore.production(
        bundleIdentifier: AgentMeterStorage.devBundleIdentifier,
        applicationSupport: root,
        sources: [Local(.codex)],
        accountEnvironment: ["HOME": root.path],
        accountProviders: [],
        pricing: .offline,
        export: UsageExportFile(url: sentinel, accounts: [.codex: "codex-local"])
    )
    store.startOffline()
    try await until { !store.snapshots.isEmpty }
    await store.sampler.stop()

    let devDB = root
        .appendingPathComponent(AgentMeterStorage.devBundleIdentifier, isDirectory: true)
        .appendingPathComponent("usage.sqlite")
    let prodDir = root.appendingPathComponent(AgentMeterStorage.bundleIdentifier, isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: devDB.path))
    #expect(!FileManager.default.fileExists(atPath: prodDir.path))
    #expect(!FileManager.default.fileExists(atPath: sentinel.path))
}

@MainActor
private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    try #require(condition())
}
