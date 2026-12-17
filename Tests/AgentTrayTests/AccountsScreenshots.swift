import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// One home's account as a scripted reading: a weekly window under its own account scope, with the login a Grok read
/// names for `principal`, or a failure. It offers Grok's browser sign-in
private struct FixtureAccount: SignInSource {
    let connection: ProviderConnection
    let sourceID: String
    let scope: String
    let failure: SourceFailure?
    let principal: String?
    var reportsAllowances: Bool { true }

    init(_ provider: MeterProvider, home: URL, plan: Plan?, failure: SourceFailure? = nil, principal: String? = nil) {
        let base = CLIUsageSupport.connection(provider: provider, home: home, local: false)
        connection = ProviderConnection(id: base.id, provider: provider, title: base.title, subtitle: base.subtitle, plan: plan)
        sourceID = AccountProvider.all[provider]!.accountSourceID
        scope = "fixture-" + home.lastPathComponent
        self.failure = failure; self.principal = principal
    }

    var signInMethod: SignInMethod? { GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/false"), environment: [:]).signInMethod }

    func resolveIdentity() async throws -> SourceIdentity {
        if let failure { throw failure }
        return SourceIdentity(connection: connection, scopes: [UsageScope(id: scope, kind: .account, label: "Account")])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        if let failure { throw failure }
        let key = MetricKey(provider: connection.provider, scopeID: scope, metric: "allowance.weekly")
        let allowance = try Allowance(usedPercent: 30, resetsAt: now.addingTimeInterval(3 * 86_400), windowMinutes: 10_080)
        return SourceCollection(updates: [.reported(MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: now))],
                                login: principal.map { GrokUsageSource.login(principal: $0, team: nil) })
    }
}

/// A folder in the fixture `HOME`: its tool, folder name, saved name, plan, and how it reads
private struct FixtureHome {
    let provider: MeterProvider
    let folder: String
    var name: String? = nil
    var plan: Plan? = nil
    var failure: SourceFailure? = nil
    var shown = true
    /// The account the fake Grok agent names for this home, from a stand-in login in its folder
    var principal: String? = nil
}

/// Renders the real panel on Additional accounts in the states the "Final" Paper artboards draw, over a temporary
/// `HOME` with fake folders, scripted accounts, and one fake CLI for every tool, into PNGs in `AGENT_TRAY_SCREENSHOTS`.
/// No real CLI runs, and nothing reaches a browser
@Suite("Accounts screenshots", .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] != nil), .serialized)
@MainActor
struct AccountsScreenshots {
    private let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] ?? "/tmp")

    private static let claudeUltra = Plan(code: "max_20x", name: "Claude Ultra")
    private static let claudePro = Plan(code: "pro", name: "Claude Pro")
    private static let superGrok = Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool)

    private static let defaults = [
        FixtureHome(provider: .claude, folder: ".claude", plan: claudeUltra),
        FixtureHome(provider: .codex, folder: ".codex", plan: CodexUsageSource.plan("pro")),
        FixtureHome(provider: .grok, folder: ".grok", plan: superGrok)
    ]
    private static let personal = FixtureHome(provider: .claude, folder: ".claude-2", name: "Personal", plan: claudePro)
    private static let work = FixtureHome(provider: .codex, folder: ".codex-work", name: "Work", plan: CodexUsageSource.plan("plus"))
    private static let grokSignedOut = FixtureHome(provider: .grok, folder: ".grok-2", name: "Account 2", failure: .signedOut)
    /// The default Grok home, signed in to the account `fixture-principal` that a new folder signs in to again
    private static let grokDefault = FixtureHome(provider: .grok, folder: ".grok", plan: superGrok, principal: "fixture-principal")

    /// Claude's code page, as Claude Code prints it while it waits for the browser
    private static let printsCodePage = "echo 'Browser didn’t open? Use the url below to sign in: https://claude.com/cai/oauth/authorize?code=true&client_id=fixture'; exec sleep 600"

    @Test("a, b, i: groups at rest, and Grok not installed")
    func atRest() async throws {
        try await scene("a-all-empty", Self.defaults)
        try await scene("b-some-exist", Self.defaults + [Self.personal, Self.work], light: true)
        var missingGrok = Self.defaults
        missingGrok[2].failure = .notInstalled
        try await scene("i-cli-not-installed", missingGrok + [Self.personal, Self.work])
    }

    @Test("c, d: Claude Code's new account waits for the browser, then opens its code entry")
    func pending() async throws {
        try await scene(nil, Self.defaults + [Self.work], claudeLogin: Self.printsCodePage) { fixture, store, window in
            let row = fixture.added(.claude, ".claude-2")
            store.addAccount(.claude)
            try await wait { if case .waiting(_?, _) = store.signIns[row] { true } else { false } }
            try await capture(window, "c-claude-pending")
            try await capture(accounts(store, codeEntry: row), "d-pending-code-entry")
            store.cancelSignIn(row)
            try await wait { store.adds[.claude] == .discarded(.cancelled) }
        }
    }

    @Test("e: a failed Claude Code add leaves its message last in the group")
    func failed() async throws {
        try await scene("e-sign-in-failed", Self.defaults + [Self.work], claudeLogin: "exit 1") { _, store, _ in
            store.addAccount(.claude)
            try await wait { store.adds[.claude] == .discarded(.failed(.failed)) }
        }
    }

    @Test("Grok 1, 2: a new Grok account waits in the browser, then checks who signed in")
    func grokWaitsThenChecks() async throws {
        try await scene(nil, Self.defaults + [Self.personal, Self.work], grokLogin: Fixture.signsIn("fixture-new")) { fixture, store, window in
            let row = fixture.added(.grok, ".grok-2")
            // The agent answers who signed in only once the hold goes, and the login waits for its own go-ahead
            try fixture.hold("hold-agent")
            try fixture.hold("hold-login")
            store.addAccount(.grok)
            try await wait { if case .waiting(_?, _) = store.signIns[row] { true } else { false } }
            try await capture(window, "grok-1-waiting")
            fixture.release("hold-login")
            try await wait { store.signIns[row] == .checking }
            try await capture(window, "grok-2-checking")
            fixture.release("hold-agent")
            try await wait { store.adds[.grok] == nil }
        }
    }

    @Test("Grok 5: a cancelled Grok add reads Cancelling until its folder's login check answers")
    func grokCancelling() async throws {
        try await scene(nil, Self.defaults + [Self.personal, Self.work]) { fixture, store, window in
            let row = fixture.added(.grok, ".grok-2")
            store.addAccount(.grok)
            try await wait { if case .waiting(_?, _) = store.signIns[row] { true } else { false } }
            try fixture.hold("hold-billing")
            store.cancelSignIn(row)
            try await wait { store.cancellingSignIns.contains(row) }
            try await capture(window, "grok-5-cancelling")
            fixture.release("hold-billing")
            try await wait { store.adds[.grok] == .discarded(.cancelled) }
        }
    }

    @Test("Grok 3: a new Grok sign-in to the account Default shows stays listed, hidden as the same account")
    func grokSameAccount() async throws {
        let homes = [Self.defaults[0], Self.defaults[1], Self.grokDefault, Self.personal, Self.work]
        try await scene("grok-3-same-account", homes, grokLogin: Fixture.signsIn("fixture-principal")) { fixture, store, _ in
            let row = fixture.added(.grok, ".grok-2")
            store.addAccount(.grok)
            try await wait {
                guard case .account(_, let id) = row else { return false }
                return store.adds[.grok] == nil && store.accounts[.grok]?.account(id: id)?.sameAccountAs == "Default"
            }
        }
    }

    @Test("Grok 4: Add is off while GROK_AUTH_PATH points every Grok folder at one login")
    func grokSharedLogin() async throws {
        try await scene("grok-4-add-off", Self.defaults + [Self.personal, Self.work], launch: ["GROK_AUTH_PATH": "/var/empty/auth.json"])
    }

    @Test("k: long names and folders, a pending add, a failed add, and a signed-out Grok row at once")
    func worstCase() async throws {
        let homes = Self.defaults + [
            FixtureHome(provider: .claude, folder: ".claude-northwind-holdings-shared", name: "Aleksandra Wiśniewska-Kowalczyk · Northwind Holdings",
                        plan: Self.claudePro),
            FixtureHome(provider: .codex, folder: ".codex-northwind-industries-emea-team", name: "Client work – Northwind Industries Holdings EMEA",
                        plan: CodexUsageSource.plan("enterprise")),
            FixtureHome(provider: .grok, folder: ".grok-client-work-shared-team-account", name: "Bartholomew Fitzgerald · shared team account",
                        failure: .signedOut)
        ]
        try await scene(nil, homes, claudeLogin: Self.printsCodePage) { fixture, store, _ in
            // A folder already at `.claude-2` sends the new account to `.claude-3`
            try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(".claude-2"), withIntermediateDirectories: true)
            store.addAccount(.claude)
            store.addAccount(.codex)
            try await wait {
                guard case .waiting(_?, _) = store.signIns[fixture.added(.claude, ".claude-3")] else { return false }
                return store.adds[.codex] == .discarded(.failed(.failed))
            }
            try await capture(accounts(store), "k-worst-case")
            store.cancelSignIn(fixture.added(.claude, ".claude-3"))
            try await wait { store.adds[.claude] == .discarded(.cancelled) }
        }
    }

    @Test("m: the Accounts row on each tool's detail")
    func detailRows() async throws {
        let hidden = FixtureHome(provider: .codex, folder: ".codex-old", name: "Old", plan: CodexUsageSource.plan("plus"), shown: false)
        try await scene(nil, Self.defaults + [Self.work, hidden, Self.grokSignedOut]) { fixture, store, _ in
            for provider in [MeterProvider.claude, .codex, .grok] {
                let id = try #require(store.accounts[provider]?.defaultAccount?.id)
                let window = host(store, route: .detail(.account(provider, id)))
                try await capture(window, "m-detail-\(provider.rawValue)")
            }
        }
    }

    /// Lists `homes` with the default three first, starts a store over them, and captures the accounts screen as `name`
    /// in dark appearance, and in light too when asked, after `act`
    private func scene(_ name: String?, _ homes: [FixtureHome], claudeLogin: String = "exec sleep 600",
                       grokLogin: String = "exec sleep 600", launch: [String: String] = [:], light: Bool = false,
                       act: (Fixture, UsageStore, NSWindow) async throws -> Void = { _, _, _ in }) async throws {
        Self.registerFonts()
        let fixture = try Fixture(homes, claudeLogin: claudeLogin, grokLogin: grokLogin, launch: launch)
        defer { fixture.remove() }
        let store = try fixture.store()
        store.start()
        try await wait {
            !store.refreshing && homes.allSatisfy { home in
                guard home.shown else { return true }
                return store.accounts[home.provider]?.account(id: fixture.id(home))?.instance.kind.isSettled == true
            }
        }
        let window = host(store, route: .accounts(from: .customize))
        window.appearance = NSAppearance(named: .darkAqua)
        do {
            try await act(fixture, store, window)
        } catch {
            await store.stopSignIns()
            await store.sampler.stop()
            throw error
        }
        if let name {
            try await capture(window, name)
            if light {
                window.appearance = NSAppearance(named: .aqua)
                try await capture(window, name + "-light")
            }
        }
        await store.stopSignIns()
        await store.sampler.stop()
    }

    /// The accounts screen alone, in the panel's width and ground, with a row's code entry open as a click on its link
    /// would leave it
    private func accounts(_ store: UsageStore, codeEntry: RowID? = nil) -> NSWindow {
        func id(_ row: RowID?) -> AccountID? { if case .account(_, let id) = row { id } else { nil } }
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let root = AccountsView(store: store, preferences: preferences, back: {}, codeEntry: id(codeEntry))
            .frame(width: Theme.Layout.popoverWidth)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.Colors.neutral1)
            .environment(\.accentChoice, .neon)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.appearance = NSAppearance(named: .darkAqua)
        return window
    }

    private func host(_ store: UsageStore, route: PanelView.Route) -> NSWindow {
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let root = PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: route)
            .environment(\.accentChoice, .neon)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .windowBackgroundColor
        return window
    }

    private func capture(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(600))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    private static func registerFonts() {
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/AgentTray/Resources/Fonts")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: fonts.path)) ?? [] where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(name) as CFURL, .process, nil)
        }
    }
}

/// A temporary `HOME` holding the homes' folders and `accounts.json`, and one fake CLI standing in for every tool.
/// Claude's `auth status` reports no login and its `auth login` runs `claudeLogin`. Grok's `login --oauth` prints its
/// page, then runs `grokLogin`, and its agent names the principal a login left in the folder. Anything else, such as
/// Codex's login, fails at once
@MainActor
private final class Fixture {
    let root: URL
    let preferences: URL
    let executable: URL
    let homes: [FixtureHome]
    /// What the app inherited besides `HOME` and `PATH`
    let launch: [String: String]

    /// A Grok login that waits for `hold-login` to go, then saves `principal` and finishes
    static func signsIn(_ principal: String) -> String {
        "while [ -f \"$root/hold-login\" ]; do sleep 0.1; done; printf '%s' '\(principal)' > \"$dir/auth.json\"; exit 0"
    }

    init(_ homes: [FixtureHome], claudeLogin: String, grokLogin: String, launch: [String: String]) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        preferences = root.appendingPathComponent("accounts.json")
        executable = root.appendingPathComponent("cli-fixture")
        self.homes = homes
        self.launch = launch
        var document = AccountDocument()
        for home in homes {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(home.folder), withIntermediateDirectories: true)
            if let principal = home.principal {
                try Data(principal.utf8).write(to: root.appendingPathComponent(home.folder).appendingPathComponent("auth.json"))
            }
            let id = self.id(home)
            if home.folder != AccountProvider.all[home.provider]!.defaultFolder {
                document[home.provider].registrations.append(try AccountHome(url: root.appendingPathComponent(home.folder)))
            }
            document[home.provider].instances[id.rawValue] = AccountPreference(enabled: home.shown, displayName: home.name)
            document[home.provider].order.append(id)
        }
        try document.write(preferences)
        let script = """
            #!/bin/bash
            root="\(root.path)"
            dir="${GROK_HOME:-$HOME/.grok}"
            case "$1 $2" in
              "auth status") echo '{"loggedIn": false}'; exit 1 ;;
              "auth login") \(claudeLogin) ;;
              "login --oauth")
                printf '\\nOpen this URL to sign in:\\n  %s\\n' 'https://auth.x.ai/authorize?response_type=code&client_id=fixture' >&2
                \(grokLogin) ;;
            esac
            [ "$1" = agent ] || exit 1
            while read -r line; do
              case "$line" in
                *initialize*) echo '{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}' ;;
                *auth*info*)
                  while [ -f "$root/hold-agent" ]; do sleep 0.1; done
                  if [ -f "$dir/auth.json" ]; then echo '{"jsonrpc":"2.0","id":"auth","result":{"principalType":"user","principalId":"'"$(cat "$dir/auth.json")"'"}}'
                  else echo '{"jsonrpc":"2.0","id":"auth","result":{}}'; fi ;;
                *billing*)
                  while [ -f "$root/hold-billing" ]; do sleep 0.1; done
                  if [ -f "$dir/auth.json" ]; then echo '{"jsonrpc":"2.0","id":"billing","result":{"subscription_tier":"SuperGrok","config":{"creditUsagePercent":10,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-17T00:00:00Z","end":"2099-11-24T00:00:00Z"}}}}'
                  else echo '{"jsonrpc":"2.0","id":"billing","error":{"code":-32000,"message":"Authentication required","data":"Authentication required to fetch billing data"}}'; fi ;;
              esac
            done
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func id(_ home: FixtureHome) -> AccountID {
        AccountID(provider: home.provider, home: try! AccountHome(url: root.appendingPathComponent(home.folder)))
    }

    func added(_ provider: MeterProvider, _ folder: String) -> RowID {
        .account(provider, AccountID(provider: provider, home: try! AccountHome(url: root.appendingPathComponent(folder))))
    }

    /// Holds back the fixture step that waits on `name` until `release`
    func hold(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name)) }

    func release(_ name: String) { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }

    func store() throws -> UsageStore {
        let sources: [any UsageSource] = homes.map { home in
            FixtureAccount(home.provider, home: root.appendingPathComponent(home.folder), plan: home.plan, failure: home.failure,
                           principal: home.principal)
        }
        let environment = launch.merging(["HOME": root.path, "PATH": "/usr/bin:/bin"]) { $1 }
        return UsageStore(database: try UsageDatabase(), sources: sources, accountPreferences: preferences, accountEnvironment: environment,
                          accountExecutable: executable, accountProviders: [.claude, .codex, .grok],
                          serviceStatuses: WorstCaseScreenshots.statusMonitor([:]), terminalDefaults: UserDefaults(suiteName: UUID().uuidString)!,
                          openURL: { _ in })
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private extension AccountKind {
    /// The account's source has read it, or said why it can't
    var isSettled: Bool {
        switch self {
        case .quota(.readings), .quota(.signedOut), .quota(.failure): true
        case .unresolved(.configuration): true
        default: false
        }
    }
}
