import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

@Suite("Codex catalog history and commands")
struct CodexCatalogHistoryTests {
    private let now = Date(timeIntervalSince1970: 1_791_360_000)

    @Test("Attaching a catalog to a reopened database preserves old literal default history keys and timestamps")
    func oldDefaultHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("usage.sqlite")
        let account = ProviderConnection(id: "b1e9882e9a3d5f56bb53a532fc498cf5ef76074c30debcc7d4e758f2b6bfa555", provider: .codex,
                                         title: "Codex", subtitle: "Account")
        let local = ProviderConnection(id: "85d7cd5074bce554da3f7a0ba36c10bdeaa90469282585d7c7377eb9d3536640", provider: .codex,
                                       title: "Codex", subtitle: "This machine")
        let accountScope = UsageScope(id: "d614e15d6384a8c743e70857397664bdb179b6286a664c4299cbadc909a74e7e", kind: .account, label: "Account")
        let machineScope = UsageScope(id: "2e22ceb3d8f47673074ad403270ab47dbf4fa3d9d1406f97cfdf152e533c4ee3", kind: .machine, label: "This machine")
        let metric = MetricKey(provider: .codex, scopeID: accountScope.id, metric: "allowance.weekly")
        let providerSeries = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: accountScope.id, metric: .tokens(.providerReported),
            dataset: "provider-calendar-dates", timeZoneID: "UTC"), scope: accountScope, sourceID: "codex.account-usage.v1", title: "Tokens · provider dates")
        let localSeries = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: machineScope.id, metric: .tokens(.inputOutputIncludingCache),
            dataset: "local-transcripts", timeZoneID: "UTC"), scope: machineScope, sourceID: "codex.local-transcripts.v1", title: "Tokens · This machine")
        let period = try CLIUsageSupport.providerDay("2026-10-01")
        do {
            let database = try UsageDatabase(url: databaseURL)
            let accountBinding = try await database.setActiveBinding(connection: account, scopes: [accountScope])
            let accountAttempt = try await database.beginAttempt(binding: accountBinding, sourceID: "codex.account-usage.v1", now: now)
            let reading = MetricReading(key: metric, label: "Weekly", value: .allowance(try Allowance(usedPercent: 21)), observedAt: now)
            try await database.apply(accountAttempt, updates: [.reported(reading)], daily: [DailyBatch(series: providerSeries,
                records: [DailyRecord(period: period, value: 33, coverage: .partial)], scanComplete: true)], receivedAt: now)
            let localBinding = try await database.setActiveBinding(connection: local, scopes: [machineScope])
            let localAttempt = try await database.beginAttempt(binding: localBinding, sourceID: "codex.local-transcripts.v1", now: now)
            try await database.apply(localAttempt, updates: [], daily: [DailyBatch(series: localSeries,
                records: [DailyRecord(period: period, value: 120, coverage: .partial)], scanComplete: true)], receivedAt: now)
        }
        try await DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: "DROP TABLE binding_source")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'binding-sources-v1'")
        }
        let reopened = try UsageDatabase(url: databaseURL)
        let environment = ["HOME": "/synthetic/agent-tray-old"]
        let sampler = UsageSampler(database: reopened, sources: ProviderSources.codex(environment: environment, timeZoneID: "UTC"))
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: directory.appendingPathComponent("instances.json"),
            environment: environment, timeZoneID: "UTC", providers: [.codex], inventory: { _ in .present })
        try await catalog.start()
        let reopenedSnapshots = try await reopened.snapshots()
        let rows = await catalog.codex(in: reopenedSnapshots)
        let row = try #require(rows.first)
        #expect(row.accountConnectionID == "b1e9882e9a3d5f56bb53a532fc498cf5ef76074c30debcc7d4e758f2b6bfa555")
        #expect(row.localConnectionID == "85d7cd5074bce554da3f7a0ba36c10bdeaa90469282585d7c7377eb9d3536640")
        guard case .quota(.readings(let snapshot)) = row.kind else { Issue.record("Old quota was detached"); return }
        #expect(snapshot.metrics.first?.key == metric)
        #expect(snapshot.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 21)))
        #expect(snapshot.metrics.first?.lastGood?.observedAt == now)
        #expect(snapshot.sources.first?.lastSuccess == now)
        #expect(snapshot.series.map(\.key) == [providerSeries.key])
        #expect(row.localSnapshot?.series.map(\.key) == [localSeries.key])
        #expect(row.localSnapshot?.sources.first?.lastSuccess == now)
        let query = try DailyQuery(from: period.start, through: period.start, timeZoneID: "UTC")
        #expect(try await reopened.dailySeries(providerSeries, query: query).days.map(\.value) == [.recorded(33, coverage: .partial)])
        #expect(try await reopened.dailySeries(localSeries, query: query).days.map(\.value) == [.recorded(120, coverage: .partial)])
        #expect(try await reopened.quotaHistory(metric, from: now, through: now, staleAfter: 900).map(\.reading?.observedAt) == [now])
    }

    @Test("Catalog sign-in and recollection address the selected home connection")
    func exactHomeCommands() async throws {
        let first = try CodexAccountFixture(); defer { first.remove() }
        let second = try CodexAccountFixture(); defer { second.remove() }
        let preferences = second.home.appendingPathComponent("instances.json")
        let environment = ["HOME": first.home.path, "CODEX_HOME": first.home.path]
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [first.source(), second.source()])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: preferences, environment: environment, providers: [.codex])
        try await catalog.register(home: AccountHome(url: second.home), for: .codex)
        try await catalog.start()
        let state = await catalog.codex(in: [])
        let row = try #require(state.first { $0.home.url.path == second.home.path })
        let method = try #require(await catalog.signInMethod(for: row.id))
        // The home's own sign-in hands over the page its CLI prints, as the provider row's does
        let pages = LockedPages()
        if case .browser(_, let run) = method { try await run(SignInSession { if case .page(let url) = $0 { pages.append(url) } }) } else { Issue.record("Expected browser login") }
        #expect(pages.urls == [codexLoginPage])
        #expect(second.signedInEnvironment?["CODEX_HOME"] == second.home.path)
        #expect(first.signedInEnvironment == nil)
        try await catalog.recollect(row.id)
        let snapshots = try await db.snapshots()
        let collected = try #require(snapshots.first { $0.id == row.accountConnectionID })
        #expect(collected.metrics.first { $0.key.metric == "allowance.weekly" }?.lastGood?.value == .allowance(try Allowance(usedPercent: 25, windowMinutes: 10_080)))
        #expect(collected.series.first?.key.dataset == "provider-calendar-dates")
        #expect(first.methods == [])
        try await catalog.setEnabled(false, for: row.id)
        #expect(await catalog.signInMethod(for: row.id) == nil)
        await #expect(throws: AccountCatalogError.unavailableSelection) { try await catalog.recollect(row.id) }
        #expect(await catalog.codex(in: []).first { $0.id == row.id }?.kind == .unresolved(.disabled))
    }

    @Test("Display name and order changes preserve collection deadlines and instance identity")
    func metadataDoesNotResetSampling() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [fixture.source()])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.home.appendingPathComponent("instances.json"),
                                      environment: ["HOME": fixture.home.path, "CODEX_HOME": fixture.home.path], providers: [.codex])
        try await catalog.start()
        let id = try #require(await catalog.codex(in: []).first?.id)
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        try await catalog.setDisplayName("Renamed", for: id)
        try await catalog.setOrder([id], for: .codex)
        await sampler.refresh(now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        let row = try #require(await catalog.codex(in: snapshots).first)
        #expect(row.id == id)
        #expect(row.displayName == "Renamed")
        guard case .quota(.readings(let account)) = row.kind else { Issue.record("Expected retained readings"); return }
        #expect(account.sources.first?.lastSuccess == now)
        let key = MetricKey(provider: .codex, scopeID: "d614e15d6384a8c743e70857397664bdb179b6286a664c4299cbadc909a74e7e", metric: "allowance.weekly")
        #expect(try await db.quotaHistory(key, from: now, through: now.addingTimeInterval(2), staleAfter: 900).count == 1)
    }

    @Test("Discovery before start adopts the sampler's collected API source")
    func discoveryBeforeStart() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        fixture.config["model_provider"] = "azure"
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [fixture.source()])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.home.appendingPathComponent("instances.json"),
            environment: ["HOME": fixture.home.path, "CODEX_HOME": fixture.home.path], executable: URL(fileURLWithPath: "/usr/bin/true"), providers: [.codex])
        try await catalog.refreshDiscovery()
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        let row = try #require(await catalog.codex(in: snapshots).first { $0.enabled })
        #expect(row.kind == .api(provider: "azure"))
        #expect(fixture.methods == ["initialize", "config/read", "config/read"])
    }

    @Test("The implicit default home can sign in for the first time without an existing directory")
    func firstDefaultLogin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try CodexAccountFixture(directory: root.appendingPathComponent(".codex"))
        try FileManager.default.removeItem(at: fixture.home)
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [fixture.defaultSource(userHome: root)])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: root.appendingPathComponent("instances.json"),
            environment: ["HOME": root.path], executable: URL(fileURLWithPath: "/usr/bin/true"), providers: [.codex])
        try await catalog.start()
        let row = try #require(await catalog.codex(in: []).first)
        #expect(row.availability == .missing)
        #expect(await sampler.accountSources().count == 2)
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let signedOut = await catalog.codex(in: try await db.snapshots())
        #expect(signedOut.first?.kind == .quota(.signedOut))
        let method = try #require(await catalog.signInMethod(for: row.id))
        if case .browser(_, let run) = method { try await run(SignInSession { _ in }) } else { Issue.record("Expected browser sign-in") }
        #expect(fixture.signedInEnvironment?["CODEX_HOME"] == nil)
        #expect(fixture.signedInEnvironment?["HOME"] == root.path)
        try await catalog.refreshDiscovery()
        try await catalog.recollect(row.id)
        let signedIn = await catalog.codex(in: try await db.snapshots())
        #expect(signedIn.first?.id == row.id)
        #expect(signedIn.first?.availability == .present)
        guard case .quota(.readings(let account)) = signedIn.first?.kind else {
            Issue.record("Expected recovered account readings"); return
        }
        #expect(account.metrics.first { $0.key.metric == "allowance.weekly" }?.lastGood?.value
            == .allowance(try Allowance(usedPercent: 25, windowMinutes: 10_080)))
    }

    @Test("Two homes signed into one account share quota history and keep separate local datasets")
    func sharedAccountHomes() async throws {
        let first = try CodexAccountFixture(); defer { first.remove() }
        let second = try CodexAccountFixture(); defer { second.remove() }
        let environment = ["HOME": first.home.path, "CODEX_HOME": first.home.path]
        for home in [first.home, second.home] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        }
        let firstLocal = CodexLocalUsageSource(environment: ["CODEX_HOME": first.home.path], timeZoneID: "UTC")
        let secondLocal = CodexLocalUsageSource(environment: ["CODEX_HOME": second.home.path], timeZoneID: "UTC")
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [first.source(), second.source(), firstLocal, secondLocal])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: first.home.appendingPathComponent("instances.json"),
                                      environment: environment, timeZoneID: "UTC", providers: [.codex])
        try await catalog.register(home: AccountHome(url: second.home), for: .codex); try await catalog.start()
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        let state = await catalog.codex(in: snapshots).filter { $0.enabled }
        #expect(state.count == 2)
        let accountScopes = snapshots.filter { $0.scopes.first?.kind == .account }.flatMap(\.scopes)
        #expect(accountScopes.count == 2)
        #expect(Set(accountScopes.map(\.id)) == ["d614e15d6384a8c743e70857397664bdb179b6286a664c4299cbadc909a74e7e"])
        let key = MetricKey(provider: .codex, scopeID: "d614e15d6384a8c743e70857397664bdb179b6286a664c4299cbadc909a74e7e", metric: "allowance.weekly")
        #expect(try await db.quotaHistory(key, from: now, through: now, staleAfter: 900).count == 1)
        let localScopes = state.compactMap(\.localSnapshot).flatMap(\.scopes)
        #expect(localScopes.count == 2)
        #expect(Set(localScopes.map(\.id)).count == 2)
        for row in state {
            let series = try #require(row.localSnapshot?.series.first { $0.key.metric == .tokens(.inputOutputIncludingCache) })
            #expect(series.key.dataset == "local-transcripts")
            #expect(try await db.dailySeries(series, query: DailyQuery(from: now, through: now, timeZoneID: "UTC")).recordedTotal?.amount == 0)
        }
        second.config["model_provider"] = "azure"
        try await catalog.recollect(try #require(state.first { $0.home.url.path == second.home.path }?.id))
        let switchedSnapshots = try await db.snapshots()
        let switched = await catalog.codex(in: switchedSnapshots)
        #expect(switched.first { $0.home.url.path == second.home.path }?.kind == .api(provider: "azure"))
    }

    @Test("Unregistering a departed home releases its old account state before registration again")
    func departedHome() async throws {
        let first = try CodexAccountFixture(); defer { first.remove() }
        let second = try CodexAccountFixture(); defer { second.remove() }
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [first.source(), second.source()])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: first.home.appendingPathComponent("instances.json"),
            environment: ["HOME": first.home.path, "CODEX_HOME": first.home.path], executable: URL(fileURLWithPath: "/usr/bin/true"), providers: [.codex])
        let home = try AccountHome(url: second.home)
        try await catalog.register(home: home, for: .codex); try await catalog.start()
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let snapshots = try await db.snapshots()
        let row = try #require(await catalog.codex(in: snapshots).first { $0.home == home })
        guard case .quota(.readings) = row.kind else { Issue.record("Expected initial account readings"); return }
        try await catalog.unregister(home: home, for: .codex)
        #expect(await catalog.codex(in: []).allSatisfy { $0.home != home })
        try await catalog.register(home: home, for: .codex)
        let fresh = try #require(await catalog.codex(in: []).first { $0.home == home })
        #expect(fresh.id == row.id)
        #expect(fresh.kind == .unresolved(.notCollected))
    }
}

/// The pages a sign-in handed over, from the runner's worker
private final class LockedPages: @unchecked Sendable {
    private let lock = NSLock()
    private var handed: [URL] = []
    func append(_ url: URL) { lock.lock(); handed.append(url); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return handed }
}
