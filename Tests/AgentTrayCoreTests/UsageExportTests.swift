import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

/// A Claude or Codex account source that reports the allowances it is given, or fails as it is told
private actor AccountSource: UsageSource {
    nonisolated let connection: ProviderConnection
    nonisolated let sourceID: String
    private var windows: [(metric: String, label: String, minutes: Int, used: Double)] = []
    private var failure: SourceFailure?
    private var account = "scope"
    private var readPlan: Plan?
    private var readLogin: String?

    init(_ provider: MeterProvider, connectionID: String, plan: Plan? = nil, sourceID: String? = nil) {
        connection = ProviderConnection(id: connectionID, provider: provider, title: provider.displayName, plan: plan)
        self.sourceID = sourceID ?? "\(provider.rawValue).account-usage.v1"
    }

    func report(_ windows: [(metric: String, label: String, minutes: Int, used: Double)]) { self.windows = windows; failure = nil }
    func fail(_ failure: SourceFailure) { self.failure = failure }
    /// Another account signs in to the same home
    func signIn(_ account: String) { self.account = account }
    /// The plan the read names, as Claude Code's does
    func readsPlan(_ plan: Plan?) { readPlan = plan }
    /// The login the read names, as Grok's does
    func readsLogin(_ login: String?) { readLogin = login }

    func resolveIdentity() async throws -> SourceIdentity {
        // Each connection is its own account; connections sharing a scope are aliases of one account and share readings
        SourceIdentity(connection: connection, scopes: [UsageScope(id: "\(connection.id)-\(account)", kind: .account, label: "Account")])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        if let failure { throw failure }
        let scope = identity.scopes[0].id
        return SourceCollection(updates: try windows.map { window in
            let key = MetricKey(provider: connection.provider, scopeID: scope, metric: window.metric)
            let allowance = try Allowance(usedPercent: window.used, resetsAt: now.addingTimeInterval(3_600), windowMinutes: window.minutes)
            return .reported(MetricReading(key: key, label: window.label, value: .allowance(allowance), observedAt: now))
        }, plan: readPlan, login: readLogin)
    }
}

@Suite("usage.json export")
struct UsageExportTests {
    private let start = Date(timeIntervalSince1970: 1_795_000_000)

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func written(_ url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func provider(_ file: [String: Any], _ name: String) throws -> [String: Any] {
        try #require((file["providers"] as? [String: Any])?[name] as? [String: Any])
    }

    @Test("A failed read keeps the last good windows with their original read time and reports the failure")
    func failedReadKeepsReadTime() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(".agent-usage/usage.json")
        let claude = AccountSource(.claude, connectionID: "claude-account")
        await claude.report([("allowance.weekly", "Weekly", 10_080, 51), ("allowance.model.fable", "Fable", 10_080, 52)])
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [claude],
                                   export: UsageExportFile(url: url, accounts: [.claude: "claude-account"]))

        await sampler.refresh(now: start)
        await sampler.waitForIdle()
        let first = try provider(try written(url), "claude")
        #expect(first["status"] as? String == "ok")
        #expect(first["read_at"] as? String == "2026-11-18T11:06:40+00:00")
        let windows = try #require(first["windows"] as? [[String: Any]])
        #expect(windows.map { $0["id"] as? String } == ["seven_day", "weekly_fable"])
        #expect(windows.map { $0["used_percent"] as? Double } == [51, 52])
        // No five-hour window was reported, so none is written, never as 0%
        #expect(!windows.contains { $0["id"] as? String == "five_hour" })

        await claude.fail(.timedOut)
        await sampler.refresh(.user, now: start.addingTimeInterval(300))
        await sampler.waitForIdle()
        let failed = try provider(try written(url), "claude")
        #expect(failed["status"] as? String == "error")
        #expect(failed["error"] as? String == SourceFailure.timedOut.message)
        #expect(failed["read_at"] as? String == "2026-11-18T11:06:40+00:00")
        #expect((failed["windows"] as? [[String: Any]])?.map { $0["used_percent"] as? Double } == [51, 52])

        // A sign-out detaches the account in SQLite; the file still pairs the last numbers with their own time
        await claude.fail(.signedOut)
        await sampler.refresh(.user, now: start.addingTimeInterval(600))
        await sampler.waitForIdle()
        let signedOut = try provider(try written(url), "claude")
        #expect(signedOut["status"] as? String == "signed_out")
        #expect(signedOut["read_at"] as? String == "2026-11-18T11:06:40+00:00")
        #expect((signedOut["windows"] as? [[String: Any]])?.count == 2)
    }

    @Test("A failed read under a new plan never pairs that plan's code with the last read's name")
    func planCodeAndNameShareARead() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(".agent-usage/usage.json")
        let export = UsageExportFile(url: url, accounts: [.codex: "codex-account"])
        let first = AccountSource(.codex, connectionID: "codex-account", plan: Plan(code: "fixture_old", name: "Fixture Old"))
        await first.report([("allowance.weekly", "Weekly", 10_080, 34)])
        let before = UsageSampler(database: try UsageDatabase(), sources: [first], export: export)
        await before.refresh(now: start); await before.waitForIdle()
        #expect(try provider(try written(url), "codex")["plan_name"] as? String == "Fixture Old")

        // Another account, with a plan code that has no name, whose first read fails
        let second = AccountSource(.codex, connectionID: "codex-account", plan: Plan(code: "fixture_new", name: nil))
        await second.fail(.timedOut)
        let after = UsageSampler(database: try UsageDatabase(), sources: [second], export: export)
        await after.refresh(now: start.addingTimeInterval(300)); await after.waitForIdle()
        let entry = try provider(try written(url), "codex")
        #expect(entry["plan"] as? String == "fixture_new")
        #expect(entry["plan_name"] == nil)
    }

    @Test("Another account in the same home whose first read fails exports no plan, never the last account's")
    func switchedAccountExportsNoPlan() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(".agent-usage/usage.json")
        let db = try UsageDatabase()
        let claude = AccountSource(.claude, connectionID: "claude-account")
        await claude.report([("allowance.weekly", "Weekly", 10_080, 51)])
        await claude.readsPlan(Plan(code: "fixture_tier", name: "Fixture Tier"))
        let sampler = UsageSampler(database: db, sources: [claude], export: UsageExportFile(url: url, accounts: [.claude: "claude-account"]))
        await sampler.refresh(now: start); await sampler.waitForIdle()
        #expect(try provider(try written(url), "claude")["plan_name"] as? String == "Fixture Tier")

        await claude.signIn("other")
        await claude.fail(.timedOut)
        await sampler.refresh(.user, now: start.addingTimeInterval(300)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan == nil)
        let entry = try provider(try written(url), "claude")
        #expect(entry["status"] as? String == "error")
        #expect(entry["plan"] is NSNull)
        #expect(entry["plan_name"] == nil)
    }

    @Test("A window the provider stops reporting leaves the file, so it never holds the read time back")
    func droppedWindowLeaves() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(".agent-usage/usage.json")
        let claude = AccountSource(.claude, connectionID: "claude-account")
        await claude.report([("allowance.weekly", "Weekly", 10_080, 51), ("allowance.window.retired", "iguana necktie", 10_080, 0)])
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [claude],
                                   export: UsageExportFile(url: url, accounts: [.claude: "claude-account"]))
        await sampler.refresh(now: start)
        await sampler.waitForIdle()
        await claude.report([("allowance.weekly", "Weekly", 10_080, 55)])
        await sampler.refresh(.user, now: start.addingTimeInterval(86_400))
        await sampler.waitForIdle()
        let entry = try provider(try written(url), "claude")
        #expect((entry["windows"] as? [[String: Any]])?.map { $0["id"] as? String } == ["seven_day"])
        #expect(entry["read_at"] as? String == "2026-11-19T11:06:40+00:00")
    }

    @Test("The file holds Claude, Codex, and Grok and nothing else, and a provider not read yet has no windows")
    func onlyThreeProviders() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("usage.sqlite")
        let url = root.appendingPathComponent(".agent-usage/usage.json")
        // A Cursor binding an older build left behind
        do {
            _ = try UsageDatabase(url: databaseURL)
            try await DatabaseQueue(path: databaseURL.path).write { db in
                let binding = #"{"connection":{"id":"cursor-account","provider":"cursor","title":"Cursor"},"generation":"\#(UUID().uuidString)","scopes":[]}"#
                try db.execute(sql: "INSERT INTO binding VALUES (?, ?)", arguments: ["cursor-account", Data(binding.utf8)])
            }
        }
        let codex = AccountSource(.codex, connectionID: "codex-account", plan: Plan(code: "pro", name: "ChatGPT Pro 200"))
        await codex.report([("allowance.weekly", "Weekly", 10_080, 34)])
        let other = AccountSource(.codex, connectionID: "codex-other-home")
        await other.report([("allowance.weekly", "Weekly", 10_080, 90)])
        let sampler = UsageSampler(database: try UsageDatabase(url: databaseURL), sources: [codex, other],
                                   export: UsageExportFile(url: url, accounts: [.claude: "claude-account", .codex: "codex-account"]))
        await sampler.refresh(now: start)
        await sampler.waitForIdle()

        let file = try written(url)
        #expect(file["schema_version"] as? Int == 1)
        #expect(file["writer"] as? String == "agent-tray")
        #expect(Set((file["providers"] as? [String: Any])?.keys ?? [:].keys) == ["claude", "codex", "grok"])

        let codexEntry = try provider(file, "codex")
        #expect(codexEntry["plan"] as? String == "pro")
        #expect(codexEntry["plan_name"] as? String == "ChatGPT Pro 200")
        #expect((codexEntry["windows"] as? [[String: Any]])?.map { $0["id"] as? String } == ["codex.10080"])
        #expect((codexEntry["windows"] as? [[String: Any]])?.first?["used_percent"] as? Double == 34)

        let claudeEntry = try provider(file, "claude")
        #expect(claudeEntry["status"] as? String == "unavailable")
        #expect(claudeEntry["read_at"] is NSNull)
        #expect((claudeEntry["windows"] as? [Any])?.isEmpty == true)

        let grok = try provider(file, "grok")
        #expect(grok["status"] as? String == "unavailable")
        #expect((grok["windows"] as? [Any])?.isEmpty == true)
        #expect(grok["note"] == nil)
    }

    @Test("The login a Grok read names is stored with its binding and never written to the file")
    func loginStaysOut() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(".agent-usage/usage.json")
        let grok = AccountSource(.grok, connectionID: "grok-account", sourceID: "grok.agent-billing.v1")
        await grok.report([("allowance.weekly", "Weekly", 10_080, 20)])
        await grok.readsLogin("fixture-login-hash")
        let database = try UsageDatabase()
        let sampler = UsageSampler(database: database, sources: [grok], export: UsageExportFile(url: url, accounts: [.grok: "grok-account"]))
        await sampler.refresh(now: start)
        await sampler.waitForIdle()
        #expect(try await database.snapshots().first?.connection.login == "fixture-login-hash")
        #expect(try provider(try written(url), "grok")["status"] as? String == "ok")
        #expect(try !String(decoding: Data(contentsOf: url), as: UTF8.self).contains("fixture-login-hash"))
    }

    @Test("The file is private: mode 0600 in a 0700 folder, replaced whole on every write")
    func privateAtomicFile() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(".agent-usage")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let url = directory.appendingPathComponent("usage.json")
        try UsageExportFile(url: url, accounts: [:]).write([], at: start)
        func mode(_ path: String) throws -> Int { try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) }
        #expect(try mode(url.path) == 0o600)
        #expect(try mode(directory.path) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["usage.json"])
    }
}
