import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private let now = Date(timeIntervalSince1970: 1_791_400_000)

/// An additional Grok home's account source, signed in to SuperGrok with a weekly window
private struct AddedGrokHome: UsageSource {
    let connection: ProviderConnection
    let sourceID = "grok.agent-billing.v1"
    var reportsAllowances: Bool { true }
    var scope: UsageScope { UsageScope(id: UsageScope.identity(["grok", connection.id, "account"]), kind: .account, label: "Account") }

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        let key = MetricKey(provider: .grok, scopeID: scope.id, metric: "allowance.weekly")
        let reading = MetricReading(key: key, label: "Weekly", value: .allowance(try Allowance(usedPercent: 30, windowMinutes: 10_080)), observedAt: now)
        return SourceCollection(updates: [.reported(reading)], plan: Plan(code: "SuperGrok", name: "SuperGrok"))
    }
}

@Suite("Catalog recovery")
@MainActor
struct CatalogRecoveryTests {
    @Test("With accounts.json unreadable or from a later version, the Grok row shows nothing an additional home read",
          arguments: ["not json", #"{"version":2,"providers":{}}"#])
    func unreadableCatalogKeepsOtherHomesOut(preferences: String) async throws {
        let fixture = try ToolHomeFixture(.grok)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let db = try UsageDatabase()
        let added = AddedGrokHome(connection: CLIUsageSupport.connection(provider: .grok, home: try fixture.folder(2).url, local: false))
        let earlier = UsageSampler(database: db, sources: [added])
        await earlier.refresh(.user, now: now); await earlier.waitForIdle(); await earlier.stop()
        #expect(try await db.snapshots().contains { $0.id == added.connection.id && $0.connection.plan != nil })

        try Data(preferences.utf8).write(to: fixture.preferences)
        let store = UsageStore(database: db, sources: ProviderSources.home(.grok, executable: fixture.executable, environment: fixture.environment),
                               accountPreferences: fixture.preferences, accountEnvironment: fixture.environment,
                               accountExecutable: fixture.executable, accountProviders: [.grok])
        #expect(store.accountCatalog == nil)
        store.startOffline()
        for _ in 0..<750 where !store.snapshots.contains(where: { $0.sources.contains { $0.failure == .signedOut } }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await store.sampler.stop()

        #expect(store.rows.filter { $0.provider == .grok } == [.provider(.grok)])
        #expect(!store.snapshots(for: .provider(.grok)).contains { $0.id == added.connection.id })
        let row = ProviderModel.build(.provider(.grok), store: store, now: now)
        #expect(row.plan == nil)
        #expect(row.allowances.isEmpty)
        #expect(row.failure == .signedOut)
    }

    @Test("With accounts.json unreadable, the Grok row leaves out another home's readings that kept no source status, and Antigravity stays provider-wide")
    func unreadableCatalogKeepsStatuslessHomesOut() async throws {
        let fixture = try ToolHomeFixture(.grok)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let db = try UsageDatabase()
        let added = AddedGrokHome(connection: CLIUsageSupport.connection(provider: .grok, home: try fixture.folder(2).url, local: false))
        let antigravity = StatuslessAntigravity()
        let earlier = UsageSampler(database: db, sources: [added, antigravity])
        await earlier.refresh(.user, now: now); await earlier.waitForIdle(); await earlier.stop()
        // A binding whose scopes change drops its source status and keeps its readings
        try await db.setActiveBinding(connection: added.connection, scopes: [added.scope, UsageScope(id: "other", kind: .account, label: "Account")])
        let stored = try #require(try await db.snapshots().first { $0.id == added.connection.id })
        #expect(stored.sources.isEmpty)
        #expect(!stored.metrics.isEmpty)

        try Data("not json".utf8).write(to: fixture.preferences)
        let store = UsageStore(database: db, sources: ProviderSources.home(.grok, executable: fixture.executable, environment: fixture.environment),
                               accountPreferences: fixture.preferences, accountEnvironment: fixture.environment,
                               accountExecutable: fixture.executable, accountProviders: [.grok])
        #expect(store.accountCatalog == nil)
        store.startOffline()
        for _ in 0..<750 where !store.snapshots.contains(where: { $0.sources.contains { $0.failure == .signedOut } }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await store.sampler.stop()

        #expect(!store.snapshots(for: .provider(.grok)).contains { $0.id == added.connection.id })
        let row = ProviderModel.build(.provider(.grok), store: store, now: now)
        #expect(row.plan == nil)
        #expect(row.allowances.isEmpty)
        #expect(store.snapshots(for: .provider(.antigravity)).contains { $0.id == antigravity.connection.id })
    }
}

/// A scratch `HOME` whose CLIs record where each run's login lives, worked out from the environment the way the
/// vendor's CLI does it: Claude Code 2.1.337's keychain item and config folder, Codex's `CODEX_HOME`, and Grok's
/// `GROK_AUTH_PATH`, else `auth.json` in `GROK_HOME`. A login exits at once, Claude Code's status and Grok's agent
/// report no one signed in, and every other run fails
private struct LoginLocator {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    var bin: URL { root.appendingPathComponent("bin") }
    var log: URL { root.appendingPathComponent("locations.log") }

    init(_ provider: MeterProvider) throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let location = switch provider {
        case .claude: """
            if [ "${CLAUDE_SECURESTORAGE_CONFIG_DIR+set}" = set ]; then item="${CLAUDE_SECURESTORAGE_CONFIG_DIR:+-$CLAUDE_SECURESTORAGE_CONFIG_DIR}"
            else item="${CLAUDE_CONFIG_DIR:+-$CLAUDE_CONFIG_DIR}"; fi
            echo "keychain=Claude Code${CLAUDE_CODE_CUSTOM_OAUTH_URL:+-custom-oauth}-credentials$item account=$USER config=${CLAUDE_CONFIG_DIR:-$HOME/.claude}" >> "\(log.path)"
            """
        case .codex: #"echo "home=${CODEX_HOME:-$HOME/.codex}" >> ""# + log.path + #"""#
        default: #"echo "auth=${GROK_AUTH_PATH:-${GROK_HOME:-$HOME/.grok}/auth.json}" >> ""# + log.path + #"""#
        }
        let executable = bin.appendingPathComponent(provider.rawValue)
        try Data("""
        #!/bin/sh
        \(location)
        if [ "$1 $2" = "auth status" ]; then echo '{"loggedIn":false,"authMethod":"none"}'; exit 1; fi
        if [ "$1" = agent ]; then
          while read -r line; do
            case "$line" in
              *initialize*) echo '{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}' ;;
              *auth*info*) echo '{"jsonrpc":"2.0","id":"auth","result":{}}' ;;
              *billing*) echo '{"jsonrpc":"2.0","id":"billing","error":{"code":-32000,"message":"Authentication required","data":"Authentication required to fetch billing data"}}' ;;
            esac
          done
          exit 0
        fi
        case "$1" in login|auth) exit 0 ;; esac
        exit 1
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    /// The locations recorded since the last call, deduplicated, then forgotten
    func take() -> Set<String> {
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        try? FileManager.default.removeItem(at: log)
        return Set(lines)
    }
}

@Suite("Fallback sign-in")
@MainActor
struct FallbackSignInTests {
    @Test("Without the catalog, a provider row's sign-in picks the login its collector reads, or the row offers none",
          arguments: [MeterProvider.claude, .codex, .grok])
    func fallbackSignInMatchesCollector(provider: MeterProvider) async throws {
        let fixture = try LoginLocator(provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let variable = try #require(["claude": "CLAUDE_CONFIG_DIR", "codex": "CODEX_HOME", "grok": "GROK_HOME"][provider.rawValue])
        let work = fixture.root.appendingPathComponent("profiles/work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let environment = ["HOME": fixture.root.path, "PATH": "\(fixture.bin.path):/usr/bin:/bin", variable: work.path]
        let sources = ProviderSources.home(provider, environment: environment)
        let account = try #require(sources.first { $0 is any SignInSource })
        if let identity = try? await account.resolveIdentity() { _ = try? await account.collect(identity: identity, now: now) }
        let collected = fixture.take()
        #expect(collected.count == 1)

        let store = UsageStore(database: try UsageDatabase(), sources: sources, openURL: { _ in })
        let row = RowID.provider(provider)
        if case .browser(_, let run)? = store.signInMethod(row) { try await run(SignInSession { _ in }) }
        let signedIn = fixture.take()
        #expect(signedIn.isSubset(of: collected))
        #expect(!signedIn.isEmpty || !store.canSignIn(row))
    }
}

/// An Antigravity reading on a connection no default source runs, as an older build may have left
private struct StatuslessAntigravity: UsageSource {
    let connection = ProviderConnection(id: "antigravity-older", provider: .antigravity, title: "Antigravity", subtitle: "Account")
    let sourceID = "antigravity.older.v1"
    var scope: UsageScope { UsageScope(id: "antigravity-older-scope", kind: .account, label: "Account") }

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        let key = MetricKey(provider: .antigravity, scopeID: scope.id, metric: "allowance.weekly")
        let reading = MetricReading(key: key, label: "Weekly", value: .allowance(try Allowance(usedPercent: 10, windowMinutes: 10_080)), observedAt: now)
        return SourceCollection(updates: [.reported(reading)])
    }
}
