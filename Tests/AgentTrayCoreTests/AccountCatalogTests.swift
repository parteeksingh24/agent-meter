import Foundation
import Testing
@testable import AgentTrayCore

/// A scratch `HOME` with a catalog file beside it. Nothing here reads a real login or runs a real CLI
private struct CatalogRoot {
    let root: URL
    var preferencesURL: URL { root.appendingPathComponent("accounts.json") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func folder(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A `claude` that records the folder each `auth status` and `auth login` ran with, and reports no login
    func claude() throws -> URL {
        let bin = try folder("bin"), executable = bin.appendingPathComponent("claude")
        try Data("""
        #!/bin/sh
        if [ "$*" = "auth status --json" ]; then
          echo "CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR-unset}" >> "\(bin.path)/status.log"
          echo '{"loggedIn":false,"authMethod":"none"}'; exit 1
        fi
        if [ "$*" = "auth login --claudeai" ]; then
          echo "CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR-unset}" >> "\(bin.path)/login.log"; exit 0
        fi
        exit 9
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    func statusLog() throws -> [String] {
        try String(contentsOf: root.appendingPathComponent("bin/status.log"), encoding: .utf8).split(separator: "\n").map(String.init).sorted()
    }

    func loginLog() throws -> [String] {
        try String(contentsOf: root.appendingPathComponent("bin/login.log"), encoding: .utf8).split(separator: "\n").map(String.init).sorted()
    }

    /// Runs `method`'s sign-in as the app does, if there is one
    func signIn(_ method: SignInMethod?) async throws {
        if case .browser(_, let run)? = method { try await run(SignInSession { _ in }) }
    }

    /// A `grok` whose `login` records the file xAI's CLI would save the login to: a nonempty `GROK_AUTH_PATH`, else
    /// `auth.json` in `GROK_HOME` (grok-build `xai-grok-login/src/storage.rs`). Any other run records its variables
    func grok() throws -> URL {
        let bin = try folder("bin"), executable = bin.appendingPathComponent("grok")
        try Data("""
        #!/bin/sh
        if [ "$1" = login ]; then
          echo "login writes ${GROK_AUTH_PATH:-$GROK_HOME/auth.json}" >> "\(bin.path)/grok.log"; exit 0
        fi
        echo "$* GROK_HOME=${GROK_HOME-unset} GROK_AUTH_PATH=${GROK_AUTH_PATH-unset}" >> "\(bin.path)/grok.log"
        exit 1
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    func grokLog() throws -> [String] {
        try String(contentsOf: root.appendingPathComponent("bin/grok.log"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// A CLI for `provider` that records where its login lives, worked out from its environment the way the vendor's
    /// CLI does it, on every run. Claude Code 2.1.337 files the keychain item by `CLAUDE_SECURESTORAGE_CONFIG_DIR` when
    /// it is set, else by a set `CLAUDE_CONFIG_DIR`, adds `-custom-oauth` for `CLAUDE_CODE_CUSTOM_OAUTH_URL`, and takes
    /// the item's account from `USER`. Codex uses a nonempty `CODEX_HOME`, else `~/.codex`. Grok uses a nonempty
    /// `GROK_AUTH_PATH`, else `auth.json` in a nonempty `GROK_HOME`, else in `~/.grok`
    func locator(_ provider: MeterProvider) throws -> URL {
        let bin = try folder("bin"), executable = bin.appendingPathComponent(provider.rawValue), log = "\(bin.path)/locations.log"
        let location = switch provider {
        case .claude: """
            if [ "${CLAUDE_SECURESTORAGE_CONFIG_DIR+set}" = set ]; then item="${CLAUDE_SECURESTORAGE_CONFIG_DIR:+-$CLAUDE_SECURESTORAGE_CONFIG_DIR}"
            else item="${CLAUDE_CONFIG_DIR:+-$CLAUDE_CONFIG_DIR}"; fi
            echo "keychain=Claude Code${CLAUDE_CODE_CUSTOM_OAUTH_URL:+-custom-oauth}-credentials$item account=$USER config=${CLAUDE_CONFIG_DIR:-$HOME/.claude}" >> "\(log)"
            """
        case .codex: #"echo "home=${CODEX_HOME:-$HOME/.codex}" >> ""# + log + #"""#
        default: #"echo "auth=${GROK_AUTH_PATH:-${GROK_HOME:-$HOME/.grok}/auth.json}" >> ""# + log + #"""#
        }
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
        return executable
    }

    /// The locations recorded since the last call, sorted, then forgotten
    func takeLocations() throws -> [String] {
        let url = root.appendingPathComponent("bin/locations.log")
        let lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).sorted()
        try? FileManager.default.removeItem(at: url)
        return lines
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// What Agent Meter's own environment says about a tool's home when it starts
enum AppStart: CaseIterable, Sendable {
    /// The variable is unset
    case unset
    /// The variable names the default folder, `~/.claude` for Claude Code
    case namesDefaultFolder
    /// The variable names a folder of its own
    case namesOtherFolder
}

@Suite("Account catalog across tools")
struct AccountCatalogTests {
    private let now = Date(timeIntervalSince1970: 1_791_360_000)

    @Test("A Claude folder reached through a link signs in and collects with the link's path, and the default leaves the variable unset")
    func claudeFolders() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        _ = try fixture.folder(".claude")
        let target = try fixture.folder("elsewhere/claude-2"), link = fixture.root.appendingPathComponent(".claude-2")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let executable = try fixture.claude(), environment = ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin"]
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: link), for: .claude)
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()

        let accounts = await catalog.state(in: try await db.snapshots())[.claude] ?? []
        #expect(accounts.map(\.home.url.path) == [fixture.root.appendingPathComponent(".claude").path, target.path])
        #expect(accounts.map(\.kind) == [.quota(.signedOut), .quota(.signedOut)])
        #expect(try fixture.statusLog() == ["CLAUDE_CONFIG_DIR=\(link.path)", "CLAUDE_CONFIG_DIR=unset"])
        let added = try #require(accounts.last)
        try await fixture.signIn(await catalog.signInMethod(for: added.id))

        // The saved folder keeps the path you chose across a relaunch
        let reopened = try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []), preferencesURL: fixture.preferencesURL,
                                          environment: environment, executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await reopened.start()
        try await fixture.signIn(await reopened.signInMethod(for: added.id))
        #expect(try fixture.loginLog() == ["CLAUDE_CONFIG_DIR=\(link.path)", "CLAUDE_CONFIG_DIR=\(link.path)"])
    }

    @Test("The home the app started with keeps the variable's exact text, whether its folder existed then or appeared later",
          arguments: [true, false], [true, false])
    func launchHomeAppearsLater(namesDefaultFolder: Bool, existsAtLaunch: Bool) async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let executable = try fixture.claude()
        let named = fixture.root.appendingPathComponent(namesDefaultFolder ? ".claude" : "profiles/work")
        if existsAtLaunch { try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true) }
        let environment = ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": named.path]
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await catalog.start()
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true)
        try await catalog.refreshDiscovery()
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()

        #expect(try fixture.statusLog() == ["CLAUDE_CONFIG_DIR=\(named.path)"])
    }

    @Test("With CLAUDE_CONFIG_DIR set where the app started, each Claude account's sign-in picks the profile its collector reads")
    func claudeLoginMatchesCollector() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        _ = try fixture.folder(".claude")
        let executable = try fixture.claude()
        let environment = ["HOME": fixture.root.path, "PATH": "\(executable.deletingLastPathComponent().path):/usr/bin:/bin",
                           "CLAUDE_CONFIG_DIR": try fixture.folder("profiles/work").path]
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await catalog.start()
        let accounts = await catalog.state(in: [])[.claude] ?? []
        for account in accounts { try await catalog.setEnabled(true, for: account.id) }
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()

        let collected = try fixture.statusLog()
        for account in accounts { try await fixture.signIn(await catalog.signInMethod(for: account.id)) }
        let logins = try fixture.loginLog()
        #expect(collected.count == 2)
        #expect(logins == collected)
    }

    @Test("Started with a variable that moves Claude Code's login, the default account reads as unavailable with no sign-in, and another folder still reads its own",
          arguments: [("CLAUDE_SECURESTORAGE_CONFIG_DIR", ""), ("CLAUDE_SECURESTORAGE_CONFIG_DIR", "/tmp/elsewhere"),
                      ("CLAUDE_CODE_CUSTOM_OAUTH_URL", "https://login.invalid")])
    func claudeMovedLoginUnavailable(variable: String, value: String) async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        _ = try fixture.folder(".claude")
        let second = try fixture.folder(".claude-2")
        let executable = try fixture.claude()
        let environment = ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin", variable: value]
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: ProviderSources.home(.claude, executable: executable, environment: environment, timeZoneID: "UTC"))
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: second), for: .claude)
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()

        let accounts = await catalog.state(in: try await db.snapshots())[.claude] ?? []
        let standard = try #require(accounts.first { $0.isDefault })
        #expect(standard.kind == .unresolved(.configuration(.unavailable)))
        #expect(await catalog.signInMethod(for: standard.id) == nil)
        #expect(try fixture.statusLog() == ["CLAUDE_CONFIG_DIR=\(second.path)"])
    }

    @Test("A folder Add made keeps its own Anthropic profile folder when the app starts with CLAUDE_CONFIG_DIR naming it")
    func addedLaunchHomeKeepsProfile() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let bin = try fixture.folder("bin"), executable = bin.appendingPathComponent("claude")
        try Data("""
        #!/bin/sh
        echo "$1 $2 ANTHROPIC_CONFIG_DIR=${ANTHROPIC_CONFIG_DIR-unset}" >> "\(bin.path)/profile.log"
        if [ "$1 $2" = "auth status" ]; then echo '{"loggedIn":false,"authMethod":"none"}'; exit 1; fi
        exit 0
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let added = try fixture.folder(".claude-2")
        // An earlier launch's Add made and listed it
        let earlier = try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []), preferencesURL: fixture.preferencesURL,
                                         environment: ["HOME": fixture.root.path], executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await earlier.start()
        try await earlier.register(home: AccountHome(url: added), for: .claude, added: true)

        let environment = ["HOME": fixture.root.path, "PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": added.path]
        let sampler = UsageSampler(database: try UsageDatabase(),
                                   sources: ProviderSources.home(.claude, executable: executable, environment: environment, timeZoneID: "UTC"))
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: executable, timeZoneID: "UTC", providers: [.claude])
        try await catalog.start()
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        try await fixture.signIn(await catalog.signInMethod(for: AccountID(provider: .claude, home: try AccountHome(url: added))))

        let runs = try String(contentsOf: bin.appendingPathComponent("profile.log"), encoding: .utf8).split(separator: "\n").map(String.init)
        let profile = "ANTHROPIC_CONFIG_DIR=\(added.path)/anthropic"
        #expect(Set(runs) == ["auth status \(profile)", "auth login \(profile)"])
    }

    @Test("Every account's sign-in, its collector, and its cleanup check pick one login, whatever the app started with",
          arguments: [MeterProvider.claude, .codex, .grok], AppStart.allCases)
    func commandMatchesCollector(provider: MeterProvider, start: AppStart) async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let (variable, folder) = try #require(["claude": ("CLAUDE_CONFIG_DIR", ".claude"), "codex": ("CODEX_HOME", ".codex"),
                                               "grok": ("GROK_HOME", ".grok")][provider.rawValue])
        let executable = try fixture.locator(provider)
        var environment = ["HOME": fixture.root.path, "PATH": "\(executable.deletingLastPathComponent().path):/usr/bin:/bin"]
        let conventional = try fixture.folder(folder)
        switch start {
        case .unset: break
        case .namesDefaultFolder: environment[variable] = conventional.path
        case .namesOtherFolder: environment[variable] = try fixture.folder("profiles/work").path
        }
        // The app's default sources run first, and the catalog adopts the one for the home they read
        let sampler = UsageSampler(database: try UsageDatabase(),
                                   sources: ProviderSources.home(provider, executable: executable, environment: environment, timeZoneID: "UTC"))
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: executable, timeZoneID: "UTC", providers: [provider])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: try fixture.folder("\(folder)-2")), for: provider)
        let accounts = await catalog.state(in: [])[provider] ?? []
        for account in accounts { try await catalog.setEnabled(true, for: account.id) }
        _ = try fixture.takeLocations()
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let collected = try fixture.takeLocations()
        #expect(collected.count == accounts.count)
        #expect(Set(collected).count == accounts.count)

        for account in accounts { try await fixture.signIn(await catalog.signInMethod(for: account.id)) }
        let signedIn = Set(try fixture.takeLocations())
        // Each tool's sign-in touches only the logins its collectors read
        #expect(signedIn == Set(collected))
        if provider == .claude {
            for account in accounts { _ = await catalog.holdsLogin(account.home, for: provider) }
            let checked = try fixture.takeLocations()
            #expect(checked == collected)
        }
    }

    @Test("No account's sign-in hands its CLI a credential the shell that launched the app exports",
          arguments: [MeterProvider.claude, .codex, .grok])
    func signInCarriesNoShellCredentials(provider: MeterProvider) async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let bin = try fixture.folder("bin"), executable = bin.appendingPathComponent(provider.rawValue)
        let credentials = ["GROK_AUTH", "XAI_API_KEY", "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "CLAUDE_CODE_OAUTH_SCOPES", "OPENAI_API_KEY", "CODEX_API_KEY"]
        try Data("""
        #!/bin/sh
        echo "$1 \(credentials.map { "\($0)=${\($0)+set}" }.joined(separator: " "))" >> "\(bin.path)/credentials.log"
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
        // The app inherits whatever the shell that launched it exports
        let environment = ["HOME": fixture.root.path, "PATH": "\(bin.path):/usr/bin:/bin"]
            .merging(Dictionary(uniqueKeysWithValues: credentials.map { ($0, "from-the-shell") })) { _, shell in shell }
        let folder = try #require(["claude": ".claude", "codex": ".codex", "grok": ".grok"][provider.rawValue])
        let catalog = try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []), preferencesURL: fixture.preferencesURL,
                                         environment: environment, executable: executable, timeZoneID: "UTC", providers: [provider])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: try fixture.folder("\(folder)-2")), for: provider)

        for account in await catalog.state(in: [])[provider] ?? [] {
            try await fixture.signIn(await catalog.signInMethod(for: account.id))
        }
        let runs = ((try? String(contentsOf: bin.appendingPathComponent("credentials.log"), encoding: .utf8)) ?? "").split(separator: "\n")
        #expect(!runs.contains { $0.contains("=set") }, "\(runs)")
    }

    @Test("Each Grok folder gets its own activity connection, and the default keeps grok-local")
    func grokFolders() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        _ = try fixture.folder(".grok")
        let second = try fixture.folder(".grok-2"), third = try fixture.folder(".grok-3")
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: ["HOME": fixture.root.path],
                                         executable: URL(fileURLWithPath: "/usr/bin/false"), timeZoneID: "UTC", providers: [.grok])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: second), for: .grok)
        try await catalog.register(home: AccountHome(url: third), for: .grok)

        let accounts = await catalog.state(in: [])[.grok] ?? []
        #expect(accounts.map(\.localConnectionID) == ["grok-local",
            CLIUsageSupport.connection(provider: .grok, home: second, local: true).id,
            CLIUsageSupport.connection(provider: .grok, home: third, local: true).id])
        #expect(Set(accounts.map(\.accountConnectionID)).count == 3)
        let installed = await sampler.accountSources().map(\.connection.id)
        #expect(Set(installed) == Set(accounts.flatMap { [$0.accountConnectionID, $0.localConnectionID] }))
        #expect(installed.count == 6)
        #expect(await catalog.signInMethod(for: accounts[1].id)?.command.arguments == ["login", "--oauth"])
    }

    @Test("A Grok folder's collection never passes on the GROK_AUTH_PATH the app started with")
    func grokAuthPathOverride() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let first = try fixture.folder(".grok"), second = try fixture.folder(".grok-2")
        let grok = try fixture.grok()
        let environment = ["HOME": fixture.root.path, "PATH": "\(grok.deletingLastPathComponent().path):/usr/bin:/bin",
                           "GROK_AUTH_PATH": first.appendingPathComponent("auth.json").path]
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [])
        let catalog = try AccountCatalog(sampler: sampler, preferencesURL: fixture.preferencesURL, environment: environment,
                                         executable: grok, timeZoneID: "UTC", providers: [.grok])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: second), for: .grok)
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        #expect(try fixture.grokLog().contains("agent --no-leader stdio GROK_HOME=\(second.path) GROK_AUTH_PATH=unset"))
        #expect(try fixture.grokLog().allSatisfy { $0.hasSuffix("GROK_AUTH_PATH=unset") })
    }

    @Test("Picking a tool's default folder as an existing folder lists nothing new, since that account is already listed")
    func defaultFolderIsNotRegistered() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let home = try fixture.folder(".grok")
        let catalog = try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []), preferencesURL: fixture.preferencesURL,
                                         environment: ["HOME": fixture.root.path], executable: URL(fileURLWithPath: "/usr/bin/false"),
                                         timeZoneID: "UTC", providers: [.grok])
        try await catalog.start()
        try await catalog.register(home: AccountHome(url: home), for: .grok)

        #expect((await catalog.state(in: [])[.grok] ?? []).map(\.origins) == [[.defaultHome]])
    }

    @Test("Each tool's default account keeps the connection usage.json exports, with or without its variable set",
          arguments: [false, true])
    func defaultConnectionsMatchExport(variablesSet: Bool) async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        var environment = ["HOME": fixture.root.path]
        if variablesSet {
            environment["CLAUDE_CONFIG_DIR"] = try fixture.folder("env-claude").path
            environment["CODEX_HOME"] = try fixture.folder("env-codex").path
            environment["GROK_HOME"] = try fixture.folder("env-grok").path
        }
        let catalog = try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []),
            preferencesURL: fixture.preferencesURL, environment: environment, executable: URL(fileURLWithPath: "/usr/bin/false"), timeZoneID: "UTC")
        try await catalog.start()
        let state = await catalog.state(in: [])
        let exported = UsageExportFile.standard(environment: environment).accounts
        for provider in [MeterProvider.claude, .codex, .grok] {
            #expect(state[provider]?.first?.accountConnectionID == exported[provider])
            let standard = ProviderSources.home(provider, environment: environment).map(\.connection.id)
            #expect(state[provider].map { [$0[0].accountConnectionID, $0[0].localConnectionID] } == standard)
        }
        #expect(state[.grok]?.first?.localConnectionID == "grok-local")
        #expect(state[.antigravity] == nil)
    }

    @Test("Starting the catalog keeps each tool's default history and retires a binding no home installs")
    func defaultConnectionsSurviveRetirement() async throws {
        let fixture = try CatalogRoot(); defer { fixture.remove() }
        let environment = ["HOME": fixture.root.path]
        let db = try UsageDatabase()
        let defaults = [MeterProvider.claude, .codex, .grok].flatMap { ProviderSources.home($0, environment: environment) }
        let stale = ClaudeUsageSource(environment: ["HOME": fixture.root.path, "CLAUDE_CONFIG_DIR": fixture.root.appendingPathComponent(".claude-old").path])
        for source in defaults + [stale] {
            let scope = UsageScope(id: UsageScope.identity([source.connection.id]), kind: .account, label: "Account")
            let binding = try await db.setActiveBinding(connection: source.connection, scopes: [scope], sourceID: source.sourceID, replacing: nil)
            let attempt = try await db.beginAttempt(binding: binding, sourceID: source.sourceID, now: now)
            try await db.apply(attempt, updates: [], receivedAt: now)
        }
        let catalog = try AccountCatalog(sampler: UsageSampler(database: db, sources: defaults), preferencesURL: fixture.preferencesURL,
                                         environment: environment, executable: URL(fileURLWithPath: "/usr/bin/false"), timeZoneID: "UTC")
        try await catalog.start()
        let remaining = Set(try await db.snapshots().map(\.connection.id))
        #expect(remaining == Set(defaults.map(\.connection.id)))
        #expect(remaining.contains("grok-local"))
        #expect(!remaining.contains(stale.connection.id))
    }
}
