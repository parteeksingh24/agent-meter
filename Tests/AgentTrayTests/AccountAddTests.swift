import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

@MainActor
private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    try #require(condition())
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// A running store over the fixture's temporary `HOME`, and the account "Add account…" makes there first
@MainActor
private struct Adding {
    let fixture: EmptyCodexHome
    let store: UsageStore
    let home: AccountHome
    var id: AccountID { AccountID(provider: .codex, home: home) }
    var row: RowID { .account(.codex, id) }

    init(login: String, browser: BrowserLog) async throws {
        fixture = try EmptyCodexHome(login: login)
        store = try fixture.store { browser.pages.append($0) }
        home = try AccountHome(url: fixture.root.appendingPathComponent(".codex-2"))
        store.startOffline()
        try await until { store.accounts[.codex] != nil }
    }

    func registered() throws -> Bool { try AccountDocument.read(fixture.preferences)[.codex].registrations.contains(home) }

    /// The name saved for the new folder's account, whether or not it is still listed
    func savedName() throws -> String? { try AccountDocument.read(fixture.preferences)[.codex].instances[id.rawValue]?.displayName }

    /// Runs the test, then stops every CLI and collector and removes the fixture, pass or fail
    static func run(login: String, browser: BrowserLog = BrowserLog(), _ test: (Adding) async throws -> Void) async throws {
        let adding = try await Adding(login: login, browser: browser)
        do { try await test(adding) } catch { await adding.stop(); throw error }
        await adding.stop()
    }

    private func stop() async {
        await store.stopSignIns()
        await store.sampler.stop()
        fixture.remove()
    }
}

@Suite("Add an account")
@MainActor
struct AccountAddTests {
    @Test("The next folder skips a folder, a file, a dangling link, and a listed path, and is made private without touching the others")
    func nextFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".codex-2"), withIntermediateDirectories: true)
        try Data("not a folder".utf8).write(to: root.appendingPathComponent(".codex-3"))

        let first = try AccountFolder.create(in: root, prefix: ".codex-", skipping: [])
        #expect(first.lastPathComponent == ".codex-4")
        let attributes = try FileManager.default.attributesOfItem(atPath: first.path)
        #expect(attributes[.type] as? FileAttributeType == .typeDirectory)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".codex-2").path) == [])
        #expect(try String(contentsOf: root.appendingPathComponent(".codex-3"), encoding: .utf8) == "not a folder")

        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(".codex-5").path, withDestinationPath: "/nonexistent")
        #expect(try AccountFolder.create(in: root, prefix: ".codex-", skipping: []).lastPathComponent == ".codex-6")

        // A folder the catalog lists stays its entry's, even after it was deleted
        let listed: Set = [try AccountHome(url: root.appendingPathComponent(".codex-7"))]
        #expect(try AccountFolder.create(in: root, prefix: ".codex-", skipping: listed).lastPathComponent == ".codex-8")
        #expect(!exists(root.appendingPathComponent(".codex-7")))
    }

    @Test("Discarding a made folder takes what Codex wrote there, does nothing the second time, and keeps a folder with a login")
    func discardFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let empty = try AccountFolder.create(in: root, prefix: ".codex-", skipping: [])
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("tmp/arg0"), withIntermediateDirectories: true)
        try AccountFolder.discard(empty, login: .file("auth.json"))
        #expect(!exists(empty))
        try AccountFolder.discard(empty, login: .file("auth.json"))
        #expect(!exists(empty))

        let signedIn = try AccountFolder.create(in: root, prefix: ".codex-", skipping: [])
        try Data("{}".utf8).write(to: signedIn.appendingPathComponent("auth.json"))
        try AccountFolder.discard(signedIn, login: .file("auth.json"))
        #expect(exists(signedIn.appendingPathComponent("auth.json")))
    }

    @Test("Only a made folder that holds nothing at all is empty enough for a sign-in that clears a login")
    func emptyFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try AccountFolder.create(in: root, prefix: ".grok-", skipping: [])
        #expect(AccountFolder.isEmpty(folder))
        try Data("{}".utf8).write(to: folder.appendingPathComponent(".hidden"))
        #expect(!AccountFolder.isEmpty(folder))
        #expect(!AccountFolder.isEmpty(root.appendingPathComponent(".grok-9")))
    }

    @Test("A folder whose login file can't be looked for counts as holding one, so discarding keeps it")
    func discardKeepsUncheckable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let signedIn = try AccountFolder.create(in: root, prefix: ".grok-", skipping: [])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: signedIn.path)
            try? FileManager.default.removeItem(at: root)
        }
        try Data("{}".utf8).write(to: signedIn.appendingPathComponent("auth.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: signedIn.path)
        #expect(LoginCheck.file("auth.json").onDisk(in: signedIn))
        try? AccountFolder.discard(signedIn, login: .file("auth.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: signedIn.path)
        #expect(exists(signedIn.appendingPathComponent("auth.json")))
    }

    @Test("The new account's row arrives already waiting for the browser, named Account 2 rather than its folder")
    func arrivesWaiting() async throws {
        try await Adding.run(login: EmptyCodexHome.waits) { adding in
            let store = adding.store
            #expect(store.addBlock(.codex) == nil)
            store.addAccount(.codex)
            #expect(store.addBlock(.codex) == .adding)
            try await until { store.accounts[.codex]?.account(id: adding.id) != nil }
            #expect(store.signIns[adding.row]?.isWaiting == true)
            #expect(store.adds[.codex] == .signingIn(adding.id))
            #expect(store.accounts[.codex]?.account(id: adding.id)?.displayName == "Account 2")
            store.addAccount(.codex)
            #expect(!exists(adding.fixture.root.appendingPathComponent(".codex-3")))
            store.cancelSignIn(adding.row)
            try await until { store.adds[.codex] == .discarded(.cancelled) }
        }
    }

    @Test("The new account's sign-in offers the page Codex printed without opening it, and cancelling still discards the account")
    func offersPage() async throws {
        let browser = BrowserLog()
        try await Adding.run(login: EmptyCodexHome.printsPageThenWaits, browser: browser) { adding in
            let store = adding.store
            let page = try #require(URL(string: "https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture"))
            store.addAccount(.codex)
            try await until { store.signIns[adding.row] != .waiting(page: nil) && store.signIns[adding.row] != nil }
            #expect(store.signIns[adding.row] == .waiting(page: page))
            #expect(browser.pages == [])
            store.openSignInPage(adding.row)
            #expect(browser.pages == [page])
            store.cancelSignIn(adding.row)
            try await until { store.adds[.codex] == .discarded(.cancelled) }
            #expect(!exists(adding.home.url))
            #expect(try !adding.registered())
        }
    }

    @Test("Cancelling the new account's sign-in unlists it, forgets its name, and deletes its folder, with the log Codex wrote")
    func cancelDiscards() async throws {
        try await Adding.run(login: EmptyCodexHome.waits) { adding in
            let store = adding.store
            store.addAccount(.codex)
            try await until { exists(adding.home.url.appendingPathComponent("log/codex-login.log")) }
            #expect(try adding.registered())
            store.cancelSignIn(adding.row)
            try await until { store.adds[.codex] == .discarded(.cancelled) }
            #expect(!exists(adding.home.url))
            #expect(try !adding.registered())
            #expect(try adding.savedName() == nil)
            #expect(store.accounts[.codex]?.account(id: adding.id) == nil)
            #expect(!store.accountChangeFailed)
            #expect(store.addBlock(.codex) == nil)
        }
    }

    @Test("A cancelled sign-in that already saved a login keeps the account and its folder")
    func cancelAfterLoginKeeps() async throws {
        try await Adding.run(login: EmptyCodexHome.signsInThenWaits) { adding in
            let store = adding.store
            store.addAccount(.codex)
            try await until { exists(adding.home.url.appendingPathComponent("auth.json")) }
            store.cancelSignIn(adding.row)
            try await until { store.adds[.codex] == nil }
            #expect(exists(adding.home.url.appendingPathComponent("auth.json")))
            #expect(try adding.registered())
            #expect(store.accounts[.codex]?.account(id: adding.id)?.displayName == "Account 2")
        }
    }

    @Test("A finished sign-in keeps the account and its folder, and the account reads its plan")
    func successKeeps() async throws {
        try await Adding.run(login: EmptyCodexHome.signsIn) { adding in
            let store = adding.store
            store.addAccount(.codex)
            try await until { store.adds[.codex] == nil && store.accounts[.codex]?.account(id: adding.id)?.plan != nil }
            #expect(store.signIns[adding.row] == nil)
            #expect(exists(adding.home.url.appendingPathComponent("auth.json")))
            #expect(try adding.registered())
            let account = try #require(store.accounts[.codex]?.account(id: adding.id))
            #expect(account.displayName == "Account 2")
            #expect(account.caption.status == "ChatGPT Plus")
            #expect(store.rows.contains(adding.row))
        }
    }

    @Test("A failed sign-in removes the new account and keeps why")
    func failureDiscards() async throws {
        try await Adding.run(login: EmptyCodexHome.fails) { adding in
            let store = adding.store
            store.addAccount(.codex)
            try await until { store.adds[.codex] == .discarded(.failed(.failed)) }
            #expect(!exists(adding.home.url))
            #expect(try !adding.registered())
        }
    }

    @Test("Removing the new account while it waits stops its sign-in and cleans up, and cleaning up again changes nothing")
    func removeWhileWaiting() async throws {
        try await Adding.run(login: EmptyCodexHome.waits) { adding in
            let store = adding.store
            store.addAccount(.codex)
            try await until { store.signIns[adding.row]?.isWaiting == true }
            store.removeHome(adding.home, for: .codex)
            try await until { store.adds[.codex] == .discarded(.cancelled) }
            #expect(!exists(adding.home.url))
            #expect(try !adding.registered())
            #expect(!store.accountChangeFailed)

            #expect(await store.discardHome(adding.home, for: .codex))
            #expect(!exists(adding.home.url))
            #expect(try !adding.registered())
            #expect(!store.accountChangeFailed)
        }
    }

    @Test("A Codex sign-in waits alone: another row's starts only once the first ends, and other tools are never held back")
    func oneSignInWaits() async throws {
        try await Adding.run(login: EmptyCodexHome.waits) { adding in
            let store = adding.store
            let second = adding.fixture.root.appendingPathComponent("second")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            let first = RowID.account(.codex, AccountID(provider: .codex, home: try AccountHome(url: adding.fixture.home)))
            let other = RowID.account(.codex, AccountID(provider: .codex, home: try AccountHome(url: second)))
            store.addHome(adding.fixture.home, for: .codex)
            store.addHome(second, for: .codex)
            // An outcome lasts only while its row reads signed out, so both must have read before any outcome lands
            try await until {
                [first, other].allSatisfy { row in
                    store.canSignIn(row) && store.snapshots(for: row).contains { $0.sources.contains { $0.failure == .signedOut } }
                }
            }

            store.signIn(first)
            try await until { store.signIns[first] == .waiting(page: nil) }
            #expect(store.signIn(other) == nil)
            #expect(store.signIns == [first: .waiting(page: nil)])
            #expect(store.signInHeldBack(other))
            #expect(!store.signInHeldBack(first))
            #expect(store.signInHeldBack(.provider(.codex)))
            #expect(!store.signInHeldBack(.provider(.claude)))
            #expect(store.addBlock(.codex) == .signInWaiting)

            store.cancelSignIn(first)
            try await until { store.signIns[first] == .cancelled }
            #expect(!store.signInHeldBack(other))
            store.signIn(other)
            #expect(store.signIns == [first: .cancelled, other: .waiting(page: nil)])
            #expect(store.signInHeldBack(first))
        }
    }

    @Test("A second sign-in to an account already listed reads as its duplicate, and the first keeps its overview row")
    func duplicateStaysHidden() async throws {
        try await Adding.run(login: EmptyCodexHome.signsIn) { adding in
            let store = adding.store
            let work = adding.fixture.root.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let workID = AccountID(provider: .codex, home: try AccountHome(url: work))
            let workRow = RowID.account(.codex, workID)
            store.addHome(work, for: .codex)
            try await until { store.canSignIn(workRow) }
            store.signIn(workRow)
            try await until { store.signIns[workRow] == nil && store.accounts[.codex]?.account(id: workID)?.plan != nil }

            store.addAccount(.codex)
            try await until { store.adds[.codex] == nil && store.accounts[.codex]?.account(id: adding.id)?.sameAccountAs != nil }
            let account = try #require(store.accounts[.codex]?.account(id: adding.id))
            #expect(account.displayName == "Account 3")
            #expect(account.caption.text == "Same account as work · \(account.path)")
            #expect(store.accounts[.codex]?.overviewRows == [workRow])
            #expect(exists(adding.home.url.appendingPathComponent("auth.json")))
        }
    }
}

/// A temporary `HOME` for one tool, with a fixture CLI that logs each run and its home variable. Claude's keeps a login
/// as a `logged-in` file in its folder, as the real CLI keeps one in the keychain. Grok's keeps a stand-in `auth.json`
/// holding only a principal name, which its agent names when asked who signed in. Its sign-in clears that file to a
/// blank before the browser opens, as Grok 1.0.106 leaves a 2-byte `auth.json` in a folder that was empty. Without a
/// login, or with the blank, its agent answers billing with `auth_required` for no login. Beside an `expired` file, with `auth_required` for a login billing won't take.
/// Beside an `empty` file, billing answers with no limits in it. Beside a `noinfo` file, `auth/info` answers an error.
/// Beside a `down` file, its agent exits without answering. Nothing here runs a real CLI or reads a real login
@MainActor
struct ToolHomeFixture {
    enum ClaudeLogin: String { case waits, savesThenWaits, fails }
    /// What `grok login --oauth` does after printing its page. A principal it saves is the account the agent names
    enum GrokLogin: Equatable {
        case waits, fails
        case signsIn(String)
        case savesThenWaits(String)

        var script: String {
            switch self {
            case .waits: "while :; do sleep 0.2; done"
            case .fails: "exit 1"
            case .signsIn(let principal): "printf '%s' '\(principal)' > \"$dir/auth.json\"; echo 'Signed in as fixture@example.invalid' >&2; exit 0"
            case .savesThenWaits(let principal): "printf '%s' '\(principal)' > \"$dir/auth.json\"; while :; do sleep 0.2; done"
            }
        }
    }

    let provider: MeterProvider
    let root: URL
    let executable: URL
    let preferences: URL
    /// What the app inherited besides `HOME` and `PATH`
    let launch: [String: String]
    var environment: [String: String] { launch.merging(["HOME": root.path, "PATH": "/usr/bin:/bin"]) { $1 } }
    /// The variables the Claude Code fixture records on every run, in `environment.log`
    static let recorded = ["ANTHROPIC_CONFIG_DIR", "LC_ALL", "ALL_PROXY", "XDG_CONFIG_HOME", "BROWSER"]

    /// How long the stand-in agent waits before it answers. A cancel's login check is that agent, and the check is
    /// otherwise over before a test can see it
    let agentDelay: TimeInterval

    /// `signedIn` is the principal the default Grok home is already signed in to
    init(_ provider: MeterProvider, claudeLogin: ClaudeLogin = .waits, grokLogin: GrokLogin = .waits, signedIn: String? = nil,
         installed: Bool = true, launch: [String: String] = [:], agentDelay: TimeInterval = 0) throws {
        self.agentDelay = agentDelay
        self.provider = provider; self.launch = launch
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        preferences = root.appendingPathComponent("accounts.json")
        executable = root.appendingPathComponent(installed ? "bin/\(provider.rawValue)" : "missing/\(provider.rawValue)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try AccountDocument().write(preferences)
        if let signedIn { try Self.signIn(root.appendingPathComponent(".grok"), as: signedIn) }
        let log = root.appendingPathComponent("cli.log").path
        let script = switch provider {
        case .claude: """
            #!/bin/bash
            dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
            echo "$* CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR-unset}" >> "\(log)"
            echo "$1 $2 ${CLAUDE_CONFIG_DIR-unset} \(Self.recorded.map { "\($0)=${\($0)-unset}" }.joined(separator: " "))" >> "\(root.path)/environment.log"
            if [ "$*" = "auth status --json" ]; then
              [ -f "$dir/logged-in" ] && { echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","email":"fixture@example.invalid","orgId":"o1","configDirectory":"'"$dir"'"}'; exit 0; }
              echo '{"loggedIn":false,"authMethod":"none"}'; exit 1
            fi
            [ "$*" = "auth login --claudeai" ] || exit 9
            [ "\(claudeLogin.rawValue)" = fails ] && exit 1
            [ "\(claudeLogin.rawValue)" = savesThenWaits ] && touch "$dir/logged-in"
            echo "Opening browser to sign in…"
            while :; do sleep 0.2; done
            """
        default: """
            #!/bin/bash
            dir="${GROK_HOME:-$HOME/.grok}"
            echo "$* GROK_HOME=${GROK_HOME-unset}" >> "\(log)"
            if [ "$*" = "login --oauth" ]; then
              printf '{}' > "$dir/auth.json"
              printf '\nSigning in with Grok...\n\nOpen this URL to sign in:\n  %s\n' '\(Self.grokPage)' >&2
              \(grokLogin.script)
            fi
            [ "$1" = agent ] || exit 9
            \(self.agentDelay > 0 ? "sleep \(self.agentDelay)\n" : "")[ -f "$dir/down" ] && exit 1
            signed() { [ -f "$dir/auth.json" ] && [ "$(cat "$dir/auth.json")" != '{}' ]; }
            while read -r line; do
              case "$line" in
                *initialize*) echo '{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}' ;;
                *auth*info*)
                  if [ -f "$dir/noinfo" ]; then echo '{"jsonrpc":"2.0","id":"auth","error":{"code":-32601,"message":"Method not found"}}'
                  elif signed; then echo '{"jsonrpc":"2.0","id":"auth","result":{"principalType":"user","principalId":"'"$(cat "$dir/auth.json")"'"}}'
                  else echo '{"jsonrpc":"2.0","id":"auth","result":{}}'; fi ;;
                *billing*)
                  if [ -f "$dir/empty" ]; then echo '{"jsonrpc":"2.0","id":"billing","result":{}}'
                  elif signed && [ ! -f "$dir/expired" ]; then echo '{"jsonrpc":"2.0","id":"billing","result":{"subscription_tier":"SuperGrok","config":{"creditUsagePercent":10,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-17T00:00:00Z","end":"2099-11-24T00:00:00Z"}}}}'
                  elif signed; then echo '{"jsonrpc":"2.0","id":"billing","error":{"code":-32000,"message":"Authentication required","data":"Billing data requires auth with grok.com. Run `grok login` to authenticate."}}'
                  else echo '{"jsonrpc":"2.0","id":"billing","error":{"code":-32000,"message":"Authentication required","data":"Authentication required to fetch billing data"}}'; fi ;;
              esac
            done
            """
        }
        if installed {
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
    }

    /// Leaves the Grok fixture's stand-in login in `folder`, as `grok login` would
    static func signIn(_ folder: URL, as principal: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(principal.utf8).write(to: folder.appendingPathComponent("auth.json"))
    }

    /// The page the Grok fixture prints, on xAI's sign-in host
    static let grokPage = "https://auth.x.ai/authorize?response_type=code&client_id=fixture&state=fixture"

    func store(database: URL? = nil) throws -> UsageStore {
        UsageStore(database: try UsageDatabase(url: database), sources: ProviderSources.home(provider, executable: executable, environment: environment),
                   accountPreferences: preferences, accountEnvironment: environment, accountExecutable: executable,
                   accountProviders: [provider], openURL: { _ in })
    }

    func folder(_ number: Int) throws -> AccountHome {
        try AccountHome(url: root.appendingPathComponent(".\(provider.rawValue)-\(number)"))
    }

    func row(_ home: AccountHome) -> RowID { .account(provider, AccountID(provider: provider, home: home)) }

    func log() -> [String] {
        ((try? String(contentsOf: root.appendingPathComponent("cli.log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func registered(_ home: AccountHome) throws -> Bool { try AccountDocument.read(preferences)[provider].registrations.contains(home) }

    /// Each Claude Code run's subcommand, `CLAUDE_CONFIG_DIR`, and recorded variables, without repeats
    func environmentLog() -> Set<String> {
        Set(((try? String(contentsOf: root.appendingPathComponent("environment.log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
    }

    /// Runs the test with a started store, then stops every CLI and collector and removes the fixture, pass or fail
    func run(_ test: (UsageStore) async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try await launch(test)
    }

    /// One launch of the app: a started store with its history in `database`, so a later launch reopens it, stopped
    /// after the test. The fixture stays
    func launch(database: URL? = nil, _ test: (UsageStore) async throws -> Void) async throws {
        let store = try store(database: database)
        store.startOffline()
        do {
            try await until { store.accounts[provider] != nil }
            try await test(store)
        } catch {
            await stop(store); throw error
        }
        await stop(store)
    }

    private func stop(_ store: UsageStore) async {
        await store.stopSignIns()
        await store.sampler.stop()
    }
}

@Suite("Add a Claude Code or Grok account")
@MainActor
struct ToolAccountAddTests {
    @Test("A Claude Code add waits for the browser in its own folder, and a cancel with no login deletes the folder")
    func claudeCancelDiscards() async throws {
        let fixture = try ToolHomeFixture(.claude)
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            store.addAccount(.claude)
            #expect(store.addBlock(.claude) == .adding)
            try await until { store.signIns[row]?.isWaiting == true }
            #expect(store.adds[.claude] == .signingIn(AccountID(provider: .claude, home: home)))
            #expect(store.accounts[.claude]?.account(id: AccountID(provider: .claude, home: home))?.displayName == "Account 2")
            // Claude Code's sign-ins don't end each other, so no row waits on another
            #expect(!store.signInHeldBack(try #require(store.accounts[.claude]?.defaultRow)))
            try await until { fixture.log().contains("auth login --claudeai CLAUDE_CONFIG_DIR=\(home.url.path)") }
            store.cancelSignIn(row)
            try await until { store.adds[.claude] == .discarded(.cancelled) }
            #expect(!exists(home.url))
            #expect(try !fixture.registered(home))
            #expect(store.addBlock(.claude) == nil)
        }
    }

    @Test("Add skips a folder the catalog still lists after it was deleted, so the new account signs in as one Add made")
    func addSkipsListedMissingFolder() async throws {
        let fixture = try ToolHomeFixture(.claude)
        try await fixture.run { store in
            let gone = try fixture.folder(2), home = try fixture.folder(3), row = fixture.row(home)
            try FileManager.default.createDirectory(at: gone.url, withIntermediateDirectories: true)
            store.addHome(gone.url, for: .claude)
            try await until { store.accounts[.claude]?.account(id: AccountID(provider: .claude, home: gone)) != nil }
            try FileManager.default.removeItem(at: gone.url)
            store.addAccount(.claude)
            try await until { store.signIns[row]?.isWaiting == true || exists(gone.url) }
            #expect(!exists(gone.url))
            try await until { fixture.environmentLog().contains { $0.hasPrefix("auth login \(home.url.path) ") } }
            #expect(fixture.environmentLog().contains { $0.hasPrefix("auth login \(home.url.path) ANTHROPIC_CONFIG_DIR=\(home.url.path)/anthropic ") })
            store.cancelSignIn(row)
            try await until { store.adds[.claude] == .discarded(.cancelled) }
            #expect(try fixture.registered(gone))
        }
    }

    @Test("A Claude Code sign-in that saved a login keeps its folder and account, even when cancelled")
    func claudeLoginKeeps() async throws {
        let fixture = try ToolHomeFixture(.claude, claudeLogin: .savesThenWaits)
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            store.addAccount(.claude)
            try await until { exists(home.url.appendingPathComponent("logged-in")) && store.signIns[row]?.isWaiting == true }
            store.cancelSignIn(row)
            try await until { store.adds[.claude] == nil }
            #expect(exists(home.url))
            #expect(try fixture.registered(home))
        }
    }

    @Test("A Claude Code home Add made signs in and reads with its own Anthropic profile folder, the app's locale and proxy, and nothing else the app inherited, also after a restart")
    func claudeAddedHomeEnvironment() async throws {
        let launch = ["LC_ALL": "en_GB.UTF-8", "ALL_PROXY": "http://proxy.invalid:3128", "XDG_CONFIG_HOME": "/tmp/elsewhere", "BROWSER": "/tmp/elsewhere/open"]
        let fixture = try ToolHomeFixture(.claude, claudeLogin: .savesThenWaits, launch: launch)
        let passed = "LC_ALL=en_GB.UTF-8 ALL_PROXY=http://proxy.invalid:3128 XDG_CONFIG_HOME=unset BROWSER=unset"
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            let own = "\(home.url.path) ANTHROPIC_CONFIG_DIR=\(home.url.path)/anthropic \(passed)"
            store.addAccount(.claude)
            try await until { exists(home.url.appendingPathComponent("logged-in")) && store.signIns[row]?.isWaiting == true }
            store.cancelSignIn(row)
            try await until { store.adds[.claude] == nil }
            await store.sampler.refresh(.user); await store.sampler.waitForIdle()
            #expect(fixture.environmentLog() == ["auth login \(own)", "auth status \(own)", "auth status unset ANTHROPIC_CONFIG_DIR=unset \(passed)"])

            // Whether Add made the folder is saved with it, so the next launch reads it the same way
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("environment.log"))
            let again = try fixture.store()
            again.startOffline()
            try await until { again.accounts[.claude]?.account(id: AccountID(provider: .claude, home: home)) != nil }
            await again.sampler.refresh(.user); await again.sampler.waitForIdle()
            await again.stopSignIns(); await again.sampler.stop()
            #expect(fixture.environmentLog().contains("auth status \(own)"))
        }
    }

    @Test("Started with a Claude credential override, the default account offers no sign-in, and Add still signs in its own folder, which the override never reaches")
    func claudeAddUnderCredentialOverride() async throws {
        let fixture = try ToolHomeFixture(.claude, claudeLogin: .savesThenWaits, launch: ["ANTHROPIC_API_KEY": "synthetic"])
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            let defaultRow = try #require(store.accounts[.claude]?.defaultRow)
            #expect(!store.canSignIn(defaultRow))
            store.addAccount(.claude)
            try await until { store.signIns[row]?.isWaiting == true || store.adds[.claude]?.isRunning == false }
            #expect(store.adds[.claude] == .signingIn(AccountID(provider: .claude, home: home)))
            try await until { exists(home.url.appendingPathComponent("logged-in")) }
            store.cancelSignIn(row)
            try await until { store.adds[.claude] == nil }
            #expect(try fixture.registered(home))
            #expect(!store.canSignIn(defaultRow))
        }
    }

    @Test("A Claude Code sign-in that saved a login keeps its folder and account when the CLI is gone by the cancel")
    func claudeLoginKeepsWithoutCLI() async throws {
        let fixture = try ToolHomeFixture(.claude, claudeLogin: .savesThenWaits)
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            store.addAccount(.claude)
            try await until { exists(home.url.appendingPathComponent("logged-in")) && store.signIns[row]?.isWaiting == true }
            try FileManager.default.removeItem(at: fixture.executable)
            store.cancelSignIn(row)
            try await until { store.adds[.claude] != .signingIn(AccountID(provider: .claude, home: home)) }
            #expect(store.adds[.claude] == nil)
            #expect(exists(home.url))
            #expect(try fixture.registered(home))
        }
    }

    @Test("A failed Claude Code sign-in removes the new account and names Claude Code")
    func claudeFailureDiscards() async throws {
        let fixture = try ToolHomeFixture(.claude, claudeLogin: .fails)
        try await fixture.run { store in
            store.addAccount(.claude)
            try await until { store.adds[.claude] == .discarded(.failed(.failed)) }
            #expect(!exists(try fixture.folder(2).url))
            #expect(store.adds[.claude]?.notice(for: .claude) == "Claude Code couldn’t finish signing in, so no account was added. Try again.")
        }
    }

    @Test("Without the CLI, Add account is off and says to install it")
    func notInstalledBlocksAdd() async throws {
        let fixture = try ToolHomeFixture(.claude, installed: false)
        try await fixture.run { store in
            try await until { store.addBlock(.claude) == .notInstalled }
            #expect(AccountAdd.Block.notInstalled.reason(for: .claude) == "Install Claude Code to add an account.")
            #expect(AccountAdd.Block.notInstalled.guidance(for: .claude) == "Claude Code wasn’t found. Install it, then try again.")
            // A running add shows its own waiting row, so the group adds no guidance
            #expect(AccountAdd.Block.adding.guidance(for: .claude) == nil)
            #expect(AccountAdd.Block.signInWaiting.guidance(for: .claude) == nil)
            store.addAccount(.claude)
            #expect(!exists(try fixture.folder(2).url))
        }
    }

    @Test("Add is off, and makes no folder, when the app started with a variable that points every home at one login",
          arguments: [(MeterProvider.grok, "GROK_AUTH_PATH", "/tmp/shared/auth.json"),
                      (.claude, "CLAUDE_SECURESTORAGE_CONFIG_DIR", ""),
                      (.claude, "CLAUDE_CODE_CUSTOM_OAUTH_URL", "https://login.invalid")])
    func sharedLoginBlocksAdd(provider: MeterProvider, variable: String, value: String) async throws {
        let fixture = try ToolHomeFixture(provider, launch: [variable: value])
        try await fixture.run { store in
            #expect(store.addBlock(provider) == .sharedLogin(variable))
            store.addAccount(provider)
            try await Task.sleep(for: .milliseconds(200))
            #expect(!exists(try fixture.folder(2).url))
        }
    }

    @Test("While a launch variable holds Add back, the group, the tooltip, and the hint say which and how to clear it")
    func sharedLoginReason() {
        let reason = "GROK_AUTH_PATH is set, so a new folder would use the same login. Quit Agent Meter and open it without that variable."
        #expect(AccountAdd.Block.sharedLogin("GROK_AUTH_PATH").reason(for: .grok) == reason)
        #expect(AccountAdd.Block.sharedLogin("GROK_AUTH_PATH").guidance(for: .grok) == reason)
        // Codex has no such variable, so nothing it starts with holds its Add back
        #expect(AccountProvider.codex.sharedLogin(in: ["GROK_AUTH_PATH": "/tmp/a", "CLAUDE_SECURESTORAGE_CONFIG_DIR": ""]) == nil)
    }

    @Test("An empty override that picks nothing leaves Add on")
    func emptyOverrideKeepsAdd() async throws {
        let fixture = try ToolHomeFixture(.claude, launch: ["CLAUDE_CODE_CUSTOM_OAUTH_URL": ""])
        try await fixture.run { store in #expect(store.addBlock(.claude) == nil) }
    }

    @Test("A Grok add waits for the browser in its own folder with grok login --oauth, offers its page, and a cancel with no login deletes the folder")
    func grokAddWaits() async throws {
        let fixture = try ToolHomeFixture(.grok)
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            store.addAccount(.grok)
            #expect(store.addBlock(.grok) == .adding)
            try await until { store.signIns[row] == .waiting(page: URL(string: ToolHomeFixture.grokPage)) }
            #expect(store.adds[.grok] == .signingIn(AccountID(provider: .grok, home: home)))
            #expect(fixture.log().contains("login --oauth GROK_HOME=\(home.url.path)"))
            store.cancelSignIn(row)
            try await until { store.adds[.grok] == .discarded(.cancelled) }
            #expect(!exists(home.url))
            #expect(try !fixture.registered(home))
        }
    }

    @Test("One Grok sign-in waits at a time: while one does, another Grok row's sign-in and Add are held back")
    func grokSignInsWaitAlone() async throws {
        let fixture = try ToolHomeFixture(.grok)
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home)
            let first = try #require(store.accounts[.grok]?.defaultRow)
            store.addAccount(.grok)
            try await until { store.signIns[row]?.isWaiting == true }
            #expect(store.signInHeldBack(first))
            #expect(store.signIn(first) == nil)
            store.cancelSignIn(row)
            try await until { store.adds[.grok] == .discarded(.cancelled) }
            #expect(store.addBlock(.grok) == nil)
            #expect(!store.signInHeldBack(first))
            #expect(AccountAdd.Block.signInWaiting.reason(for: .grok) == "Another Grok sign-in is waiting. Finish or cancel it first.")
        }
    }

    @Test("A Grok add that signs in to a new account checks who signed in, then keeps it with its plan")
    func grokNewAccountKeeps() async throws {
        let fixture = try ToolHomeFixture(.grok, grokLogin: .signsIn("principal-b"), signedIn: "principal-a")
        try await fixture.run { store in
            let home = try fixture.folder(2), id = AccountID(provider: .grok, home: home)
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addAccount(.grok)
            try await until { store.adds[.grok] == nil && store.accounts[.grok]?.account(id: id)?.plan != nil }
            let account = try #require(store.accounts[.grok]?.account(id: id))
            #expect(account.sameAccountAs == nil)
            #expect(account.caption.status == "SuperGrok")
            #expect(store.rows.contains(fixture.row(home)))
            #expect(exists(home.url.appendingPathComponent("auth.json")))
        }
    }

    @Test("A Grok add that signs in to the account Default shows stays listed, hidden as the same account as Default, with its name and folder")
    func grokSameAccountHides() async throws {
        let fixture = try ToolHomeFixture(.grok, grokLogin: .signsIn("principal-a"), signedIn: "principal-a")
        try await fixture.run { store in
            let home = try fixture.folder(2), id = AccountID(provider: .grok, home: home)
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addAccount(.grok)
            try await until { store.adds[.grok] == nil && store.accounts[.grok]?.account(id: id)?.sameAccountAs != nil }
            let account = try #require(store.accounts[.grok]?.account(id: id))
            #expect(account.displayName == "Account 2")
            #expect(account.caption.text == "Same account as Default · \(account.path)")
            #expect(store.accounts[.grok]?.overviewRows.contains(fixture.row(home)) == false)
            #expect(store.accounts[.grok]?.customizeCount == "1 account")
            #expect(exists(home.url.appendingPathComponent("auth.json")))
            #expect(try fixture.registered(home))
            #expect(store.addBlock(.grok) == nil)
        }
    }

    @Test("A Grok folder you register that holds the account Default shows is hidden as the same account, as Claude Code's and Codex's are")
    func grokExistingFolderHides() async throws {
        let fixture = try ToolHomeFixture(.grok, signedIn: "principal-a")
        try await fixture.run { store in
            let work = fixture.root.appendingPathComponent(".grok-work")
            try ToolHomeFixture.signIn(work, as: "principal-a")
            let id = AccountID(provider: .grok, home: try AccountHome(url: work))
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addHome(work, for: .grok)
            try await until { store.accounts[.grok]?.account(id: id)?.sameAccountAs == "Default" }
            #expect(store.accounts[.grok]?.overviewRows.contains(.account(.grok, id)) == false)
            #expect(exists(work.appendingPathComponent("auth.json")))
        }
    }

    @Test("A hidden Grok folder shows again once it signs in to another account")
    func grokDuplicateShowsAfterSwitch() async throws {
        let fixture = try ToolHomeFixture(.grok, signedIn: "principal-a")
        try await fixture.run { store in
            let work = fixture.root.appendingPathComponent(".grok-work")
            try ToolHomeFixture.signIn(work, as: "principal-a")
            let id = AccountID(provider: .grok, home: try AccountHome(url: work))
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addHome(work, for: .grok)
            try await until { store.accounts[.grok]?.account(id: id)?.sameAccountAs == "Default" }
            try ToolHomeFixture.signIn(work, as: "principal-b")
            store.refresh()
            try await until { store.accounts[.grok]?.overviewRows.contains(.account(.grok, id)) == true }
            #expect(store.accounts[.grok]?.account(id: id)?.sameAccountAs == nil)
        }
    }

    @Test("A hidden Grok folder shows once the home it matched reads signed out, though its agent still names the account")
    func grokDuplicateShowsAfterOwnerExpires() async throws {
        let fixture = try ToolHomeFixture(.grok, signedIn: "principal-a")
        try await fixture.run { store in
            let work = fixture.root.appendingPathComponent(".grok-work")
            try ToolHomeFixture.signIn(work, as: "principal-a")
            let id = AccountID(provider: .grok, home: try AccountHome(url: work))
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addHome(work, for: .grok)
            try await until { store.accounts[.grok]?.account(id: id)?.sameAccountAs == "Default" }
            try Data().write(to: fixture.root.appendingPathComponent(".grok/expired"))
            store.refresh()
            try await until { store.accounts[.grok]?.overviewRows.contains(.account(.grok, id)) == true }
            #expect(store.accounts[.grok]?.defaultAccount?.instance.kind == .quota(.signedOut))
        }
    }

    @Test("A relaunch keeps a Grok duplicate hidden, though its folder's reads now fail")
    func grokDuplicateSurvivesRelaunch() async throws {
        let fixture = try ToolHomeFixture(.grok, signedIn: "principal-a")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let database = fixture.root.appendingPathComponent("usage.sqlite")
        let work = fixture.root.appendingPathComponent(".grok-work")
        try ToolHomeFixture.signIn(work, as: "principal-a")
        let id = AccountID(provider: .grok, home: try AccountHome(url: work))
        try await fixture.launch(database: database) { store in
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addHome(work, for: .grok)
            try await until { store.accounts[.grok]?.account(id: id)?.sameAccountAs == "Default" }
        }
        try Data().write(to: work.appendingPathComponent("down"))
        try await fixture.launch(database: database) { store in
            try await until { store.accounts[.grok]?.account(id: id)?.instance.kind.failure != nil }
            #expect(store.accounts[.grok]?.account(id: id)?.sameAccountAs == "Default")
        }
    }

    @Test("A Grok read with no limits in it, a failed read, or an agent whose auth/info fails never makes a duplicate",
          arguments: ["empty", "down", "noinfo"])
    func grokUnprovenReadShows(flag: String) async throws {
        let fixture = try ToolHomeFixture(.grok, signedIn: "principal-a")
        try Data().write(to: fixture.root.appendingPathComponent(".grok/\(flag)"))
        try await fixture.run { store in
            let work = fixture.root.appendingPathComponent(".grok-work")
            try ToolHomeFixture.signIn(work, as: "principal-a")
            let id = AccountID(provider: .grok, home: try AccountHome(url: work))
            try await until {
                switch store.accounts[.grok]?.defaultAccount?.instance.kind {
                case .quota(.readings)?, .quota(.failure)?, .unresolved(.configuration)?: true
                default: false
                }
            }
            store.addHome(work, for: .grok)
            try await until { store.accounts[.grok]?.account(id: id)?.plan != nil }
            #expect(store.accounts[.grok]?.account(id: id)?.sameAccountAs == nil)
            #expect(store.accounts[.grok]?.overviewRows.contains(.account(.grok, id)) == true)
            // An agent that can't say who signed in still reads the limits
            if flag == "noinfo" { #expect(store.accounts[.grok]?.defaultAccount?.plan != nil) }
        }
    }

    @Test("A Grok login that lands as Cancel is pressed counts as finished: the account stays, hidden when Default holds it")
    func grokLandedLoginFinishes() async throws {
        for (principal, isNew) in [("principal-b", true), ("principal-a", false)] {
            let fixture = try ToolHomeFixture(.grok, grokLogin: .savesThenWaits(principal), signedIn: "principal-a")
            try await fixture.run { store in
                let home = try fixture.folder(2), row = fixture.row(home), id = AccountID(provider: .grok, home: home)
                try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
                store.addAccount(.grok)
                try await until { exists(home.url.appendingPathComponent("auth.json")) && store.signIns[row]?.isWaiting == true }
                store.cancelSignIn(row)
                try await until { store.adds[.grok]?.isRunning == false || store.adds[.grok] == nil }
                #expect(store.signIns[row] != .cancelled)
                try await until { store.accounts[.grok]?.account(id: id)?.plan != nil }
                #expect(store.adds[.grok] == nil)
                #expect(exists(home.url.appendingPathComponent("auth.json")))
                #expect(store.accounts[.grok]?.account(id: id)?.sameAccountAs == (isNew ? nil : "Default"))
            }
        }
    }

    @Test("A signed-out Grok row whose login came back outside the app reads it on Sign in, and never clears it")
    func grokRecoveryKeepsOutsideLogin() async throws {
        let fixture = try ToolHomeFixture(.grok)
        let folder = fixture.root.appendingPathComponent(".grok")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await fixture.run { store in
            try await until { store.accounts[.grok]?.defaultAccount?.instance.kind == .quota(.signedOut) }
            let row = try #require(store.accounts[.grok]?.defaultRow)
            try ToolHomeFixture.signIn(folder, as: "principal-a")
            store.signIn(row)
            let cleared = { fixture.log().contains { $0.hasPrefix("login --oauth") } }
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil || cleared() }
            #expect(!cleared())
            try await until { store.signIns[row] == nil }
            #expect(exists(folder.appendingPathComponent("auth.json")))
        }
    }

    @Test("A Grok row whose login billing won't take, such as a company sign-in, starts no grok login on Sign in and keeps the login")
    func grokRecoveryKeepsOtherLogin() async throws {
        let fixture = try ToolHomeFixture(.grok, signedIn: "principal-a")
        let folder = fixture.root.appendingPathComponent(".grok")
        try Data().write(to: folder.appendingPathComponent("expired"))
        try await fixture.run { store in
            try await until { store.accounts[.grok]?.defaultAccount?.instance.kind == .quota(.signedOut) }
            let row = try #require(store.accounts[.grok]?.defaultRow)
            store.signIn(row)
            try await until { store.signIns[row]?.isWaiting != true }
            #expect(store.signIns[row] == .failed(.otherLogin))
            #expect(!fixture.log().contains { $0.hasPrefix("login --oauth") })
            #expect(exists(folder.appendingPathComponent("auth.json")))
        }
    }

    @Test("Quitting while Add makes its folder starts no Grok sign-in, and the folder goes")
    func quitDuringAddStartsNoSignIn() async throws {
        let fixture = try ToolHomeFixture(.grok)
        try await fixture.run { store in
            let home = try fixture.folder(2)
            store.addAccount(.grok)
            let quitting = Task { await store.stopSignIns() }
            let started = { fixture.log().contains { $0.hasPrefix("login --oauth") } }
            try await until { store.adds[.grok]?.isRunning == false || started() }
            #expect(!started())
            // A started sign-in waits ten minutes for the browser, so only a quit that started none is waited out
            if !started() { await quitting.value }
            #expect(!exists(home.url))
            #expect(try !fixture.registered(home))
        }
    }

    @Test("Only the default home's recovery names a command to run in a shell")
    func defaultLoginNamesCommand() async throws {
        let fixture = try ToolHomeFixture(.grok)
        try await fixture.run { store in
            let home = try fixture.folder(2)
            store.addAccount(.grok)
            try await until { store.signIns[fixture.row(home)]?.isWaiting == true }
            #expect(store.readsDefaultLogin(try #require(store.accounts[.grok]?.defaultRow)))
            #expect(store.readsDefaultLogin(.provider(.grok)))
            #expect(!store.readsDefaultLogin(fixture.row(home)))
            store.cancelSignIn(fixture.row(home))
            try await until { store.adds[.grok] == .discarded(.cancelled) }
        }
    }

    @Test("Started with a variable that picks the tool's login, no row's recovery names a bare command, which would read another login",
          arguments: [(MeterProvider.grok, "GROK_HOME"), (.grok, "GROK_AUTH_PATH"), (.claude, "CLAUDE_CONFIG_DIR")])
    func launchSelectionNamesNoCommand(provider: MeterProvider, variable: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let fixture = try ToolHomeFixture(provider, launch: [variable: folder.path])
        try await fixture.run { store in
            try await until { store.accounts[provider]?.defaultRow != nil }
            #expect(!store.readsDefaultLogin(try #require(store.accounts[provider]?.defaultRow)))
            #expect(!store.readsDefaultLogin(.provider(provider)))
        }
    }

    @Test("A cancelled Grok add is cancelling at once, stays cancelling through the login check, and stops once the add is discarded")
    func grokCancelStaysCancellingUntilDiscarded() async throws {
        let fixture = try ToolHomeFixture(.grok, agentDelay: 0.4)
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home), id = AccountID(provider: .grok, home: home)
            store.addAccount(.grok)
            try await until { store.signIns[row]?.isWaiting == true }
            store.cancelSignIn(row)
            #expect(store.cancellingSignIns == [row])
            // A second press does nothing: the row stays cancelling, and the sign-in is still the one already stopped
            store.cancelSignIn(row)
            #expect(store.cancellingSignIns == [row])
            #expect(store.signIns[row]?.isWaiting == true)
            let account = try #require(store.accounts[.grok]?.account(id: id))
            // Cancelling wins over the checking caption, which is what the row would read once the wait is over
            #expect(account.rowCaption(cancelling: true, waiting: false, checking: true).text == "Cancelling… · \(account.path)")
            #expect(account.rowCaption(cancelling: false, waiting: false, checking: true).status == "Checking account…")
            try await until { store.signIns[row]?.isWaiting != true && store.adds[.grok] == .signingIn(id) }
            #expect(store.cancellingSignIns.contains(row))
            #expect(account.rowCaption(cancelling: true, waiting: false, checking: true).status == "Cancelling…")
            #expect(!account.rowCaption(cancelling: true, waiting: false, checking: true).text.contains("Checking account"))
            try await until { store.adds[.grok] == .discarded(.cancelled) }
            #expect(store.cancellingSignIns.isEmpty)
        }
    }

    @Test("A Grok login that lands as Cancel is pressed ends not cancelling and keeps the account")
    func grokCancelThatLandsStopsCancelling() async throws {
        let fixture = try ToolHomeFixture(.grok, grokLogin: .savesThenWaits("principal-new"))
        try await fixture.run { store in
            let home = try fixture.folder(2), row = fixture.row(home), id = AccountID(provider: .grok, home: home)
            store.addAccount(.grok)
            try await until { exists(home.url.appendingPathComponent("auth.json")) && store.signIns[row]?.isWaiting == true }
            store.cancelSignIn(row)
            #expect(store.cancellingSignIns.contains(row))
            try await until { store.adds[.grok] == nil && store.accounts[.grok]?.account(id: id)?.plan != nil }
            #expect(!store.cancellingSignIns.contains(row))
            #expect(store.signIns[row] != .cancelled)
            #expect(exists(home.url))
        }
    }

    @Test("An account the agent can't name is never taken for another: the add keeps it")
    func grokUnnamedKeeps() async throws {
        let fixture = try ToolHomeFixture(.grok, grokLogin: .signsIn(""), signedIn: "")
        try await fixture.run { store in
            let home = try fixture.folder(2), id = AccountID(provider: .grok, home: home)
            try await until { store.accounts[.grok]?.defaultAccount?.plan != nil }
            store.addAccount(.grok)
            try await until { store.adds[.grok] == nil && store.accounts[.grok]?.account(id: id)?.plan != nil }
            #expect(store.accounts[.grok]?.account(id: id)?.sameAccountAs == nil)
            #expect(exists(home.url))
        }
    }
}
