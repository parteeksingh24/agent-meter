import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// Keeps a stopped sign-in's CLI from ending until released, as a real CLI takes a moment to exit
private final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var held = true
    var isHeld: Bool { lock.withLock { held } }
    func release() { lock.withLock { held = false } }
}

/// A signed-out account whose sign-in prints `page`, when there is one, then waits for the browser until it is stopped.
/// With a `hold`, the stopped sign-in ends only once the hold is released
private struct WaitingAccount: SignInSource {
    let connection: ProviderConnection
    let sourceID: String
    let page: URL?
    let hold: Hold?

    init(_ provider: MeterProvider, page: URL?, hold: Hold? = nil) {
        connection = ProviderConnection(id: "\(provider.rawValue)-account", provider: provider, title: provider.displayName, subtitle: "Account")
        sourceID = "\(provider.rawValue).account.v1"
        self.page = page
        self.hold = hold
    }

    func resolveIdentity() async throws -> SourceIdentity { throw SourceFailure.signedOut }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }

    var signInMethod: SignInMethod? {
        let page = page, hold = hold
        let command = SignInCommand(arguments: ["login"], terminal: "\(connection.provider.rawValue) login",
                                    page: .offered(hosts: Set([page?.host].compactMap { $0 })))
        return .browser(command) { session in
            if let page { session.report(.page(page)) }
            do { try await Task.sleep(for: .seconds(600)) } catch {
                while hold?.isHeld == true {
                    await withCheckedContinuation { waited in DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { waited.resume() } }
                }
                throw error
            }
        }
    }
}

/// A signed-out Claude account whose sign-in prints the manual claude.com page, then turns down every code it reads from
/// stdin, or answers none, until it is stopped
private struct ClaudeCodeAccount: SignInSource {
    static let page = URL(string: "https://claude.com/cai/oauth/authorize?code=true&client_id=fixture&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=user%3Ainference&code_challenge=fixture&code_challenge_method=S256&state=fixture")!

    let connection = ProviderConnection(id: "claude-account", provider: .claude, title: "Claude Code", subtitle: "Account")
    let sourceID = "claude.account.v1"
    var rejects = true
    var reportsAllowances: Bool { true }

    func resolveIdentity() async throws -> SourceIdentity { throw SourceFailure.signedOut }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }

    var signInMethod: SignInMethod? {
        let rejects = rejects
        return .browser(ClaudeUsageSource.signInCommand) { session in
            session.report(.page(Self.page))
            while true {
                try await Task.sleep(for: .milliseconds(20))
                if !session.input.take().isEmpty, rejects { session.report(.codeRejected) }
            }
        }
    }
}

/// A signed-out account whose sign-in is the given method, such as a Terminal handoff
private struct SignedOutAccount: SignInSource {
    let connection: ProviderConnection
    let sourceID: String
    let signInMethod: SignInMethod?
    var reportsAllowances: Bool { true }

    init(_ provider: MeterProvider, signInMethod: SignInMethod?) {
        connection = ProviderConnection(id: "\(provider.rawValue)-account", provider: provider, title: provider.displayName, subtitle: "Account")
        sourceID = "\(provider.rawValue).account.v1"
        self.signInMethod = signInMethod
    }

    func resolveIdentity() async throws -> SourceIdentity { throw SourceFailure.signedOut }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }
}

/// Whether a sign-in has finished, and whether the read after it may answer
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var opened = false
    var holdsRead: Bool { lock.withLock { finished && !opened } }
    func finish() { lock.withLock { finished = true } }
    func open() { lock.withLock { opened = true } }
}

/// A signed-out account whose sign-in finishes at once. The read after it waits until `gate` opens, so the detail
/// reads as checking until then
private struct CheckingAccount: SignInSource {
    let connection: ProviderConnection
    let sourceID: String
    let gate: Gate

    init(_ provider: MeterProvider, gate: Gate) {
        connection = ProviderConnection(id: "\(provider.rawValue)-account", provider: provider, title: provider.displayName, subtitle: "Account")
        sourceID = "\(provider.rawValue).account.v1"
        self.gate = gate
    }

    func resolveIdentity() async throws -> SourceIdentity {
        while gate.holdsRead { try await Task.sleep(for: .milliseconds(20)) }
        throw SourceFailure.signedOut
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }

    var signInMethod: SignInMethod? {
        let gate = gate
        let command = SignInCommand(arguments: ["login"], terminal: "\(connection.provider.rawValue) login")
        return .browser(command) { _ in gate.finish() }
    }
}

/// The real Antigravity source over a scripted `agy` that starts no process. Its read answers signed out, as 1.5.24
/// does, and waits while `holdsRead`. Its login runs `login`, which by default fails
func signedOutAntigravity(holdsRead: @escaping @Sendable () -> Bool = { false },
                          login: @escaping @Sendable (ProcessRunner.LineHandler) async throws -> ProcessResult = { _ in throw SourceFailure.unavailable })
    -> AntigravityUsageSource {
    var runtime = CLIRuntime()
    runtime.run = { _, _, _ in
        while holdsRead() { try await Task.sleep(for: .milliseconds(20)) }
        return ProcessResult(standardOutput: Data(), standardError: Data("Error: Please sign in to view account usage.".utf8),
                             exitCode: 1, timedOut: false)
    }
    runtime.signIn = { _, _, _, _, line in try await login(line) }
    return AntigravityUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime)
}

/// A scripted CLI's end, with the given exit code
private func exited(_ code: Int32) -> ProcessResult {
    ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: code, timedOut: false)
}

/// Key while shown, as the menu-bar popover is, so clicks and keyboard focus reach the panel. It never orders on screen
private final class PopoverWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}

/// Renders the real panel on a signed-out detail before its sign-in, while it waits, with and without the page the CLI
/// printed, and once it fails or checks the account, into PNGs in `AGENT_TRAY_SCREENSHOTS`. Nothing opens a browser
/// Serialized, since each test's window acts as the key window and a process has one
@Suite("Sign-in screenshots", .serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] != nil))
@MainActor
struct SignInScreenshots {
    private let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] ?? "/tmp")

    @Test("Waiting with the printed page, in both appearances, and waiting without one")
    func waiting() async throws {
        Self.registerFonts()
        let page = URL(string: "https://auth.x.ai/oauth2/authorize?response_type=code&client_id=fixture")!
        for (name, account) in [("grok", WaitingAccount(.grok, page: page)), ("grok-no-page", WaitingAccount(.grok, page: nil))] {
            let store = UsageStore(database: try UsageDatabase(), sources: [account], openURL: { _ in })
            store.startOffline()
            try await wait { !store.snapshots.isEmpty && !store.refreshing }
            let row = RowID.provider(account.connection.provider)
            let window = host(store, route: .detail(row))
            store.signIn(row)
            try await wait { store.signIns[row]?.isWaiting == true && (account.page == nil || store.signIns[row] == .waiting(page: page)) }
            try await capture(window, "\(name)-waiting")
            window.appearance = NSAppearance(named: .darkAqua)
            try await capture(window, "\(name)-waiting-dark")
            await store.stopSignIns()
            await store.sampler.stop()
        }
    }

    @Test("A cancelled sign-in reads Cancelling with Cancel off and the page buttons gone, until its CLI ends")
    func cancelling() async throws {
        Self.registerFonts()
        let page = URL(string: "https://auth.x.ai/oauth2/authorize?response_type=code&client_id=fixture")!
        let hold = Hold()
        let store = UsageStore(database: try UsageDatabase(), sources: [WaitingAccount(.grok, page: page, hold: hold)], openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let row = RowID.provider(.grok)
        let window = host(store, route: .detail(row))
        store.signIn(row)
        try await wait { store.signIns[row] == .waiting(page: page) }
        store.cancelSignIn(row)
        try await wait { store.cancellingSignIns.contains(row) }
        try await capture(window, "grok-cancelling")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "grok-cancelling-dark")
        hold.release()
        try await wait { store.cancellingSignIns.isEmpty }
        await store.stopSignIns()
        await store.sampler.stop()
    }

    @Test("Claude waits with Cancel and the code link, then shows the page and a code field, then a code it turned down, which Escape leaves")
    func claudeCode() async throws {
        Self.registerFonts()
        let account = ClaudeCodeAccount()
        let store = UsageStore(database: try UsageDatabase(), sources: [account], openURL: { _ in Issue.record("Claude's code page opened unasked") })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let row = RowID.provider(.claude)
        let window = host(store, route: .detail(row))
        store.signIn(row)
        try await wait { store.signIns[row] == .waiting(page: ClaudeCodeAccount.page) }
        let collapsed = try await capture(window, "claude-waiting")
        #expect(focusedField(window) == nil)

        click(window, at: codeLink)
        try await wait { focusedField(window) != nil }
        // Escape before a code goes folds the field back to the link and keeps the detail, and another click opens it again
        press(window, key: 53, "\u{1b}")
        try await wait { focusedField(window) == nil }
        #expect(try await render(window) == collapsed)
        click(window, at: codeLink)
        try await wait { focusedField(window) != nil }
        try await capture(window, "claude-code-empty")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "claude-code-empty-dark")
        window.appearance = NSAppearance(named: .aqua)
        // Half a code goes nowhere and says so; editing it clears that
        try await type(window, "fixture-code")
        press(window, key: 36, "\r")
        #expect(store.signIns[row] == .waiting(page: ClaudeCodeAccount.page, code: .notSent))
        try await capture(window, "claude-code-incomplete")
        try #require(focusedField(window)).selectAll(nil)
        try await type(window, "fixture-code#fixture-state")
        try await capture(window, "claude-code")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "claude-code-dark")
        window.appearance = NSAppearance(named: .aqua)

        // Return sends it; the fake CLI turns it down and keeps waiting
        press(window, key: 36, "\r")
        try await wait { store.signIns[row] == .waiting(page: ClaudeCodeAccount.page, code: .rejected) }
        try await capture(window, "claude-code-rejected")
        // Escape in the field now passes on to the panel, which goes back to the overview while the sign-in still waits
        press(window, key: 53, "\u{1b}")
        try await wait { focusedField(window) == nil }
        #expect(try await render(window) == render(host(store, route: .overview)))
        #expect(store.signIns[row] == .waiting(page: ClaudeCodeAccount.page, code: .rejected))
        await store.stopSignIns()
        await store.sampler.stop()
    }

    @Test("A code Claude hasn't answered yet holds the field and Submit")
    func claudeChecking() async throws {
        Self.registerFonts()
        let store = UsageStore(database: try UsageDatabase(), sources: [ClaudeCodeAccount(rejects: false)], openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let row = RowID.provider(.claude)
        let window = host(store, route: .detail(row))
        store.signIn(row)
        try await wait { store.signIns[row] == .waiting(page: ClaudeCodeAccount.page) }
        click(window, at: codeLink)
        try await wait { focusedField(window) != nil }
        try await type(window, "fixture-code#fixture-state")
        press(window, key: 36, "\r")
        try await wait { store.signIns[row] == .waiting(page: ClaudeCodeAccount.page, code: .sent) }
        try await capture(window, "claude-code-checking")
        await store.stopSignIns()
        await store.sampler.stop()
    }

    @Test("A signed-out Grok row offers its browser sign-in")
    func grokSignedOut() async throws {
        Self.registerFonts()
        let account = SignedOutAccount(.grok, signInMethod: GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/false"),
                                                                            environment: [:]).signInMethod)
        let store = UsageStore(database: try UsageDatabase(), sources: [account], openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let window = host(store, route: .detail(.provider(.grok)))
        try await capture(window, "grok-signed-out")
        await store.sampler.stop()
    }

    @Test("A signed-out Grok row with token history on this Mac says the history keeps updating")
    func grokSignedOutWithHistory() async throws {
        Self.registerFonts()
        let account = SignedOutAccount(.grok, signInMethod: GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/false"),
                                                                            environment: [:]).signInMethod)
        let store = UsageStore(database: try UsageDatabase(), sources: [account, Local(.grok)], openURL: { _ in })
        store.startOffline()
        try await wait { store.snapshots.flatMap(\.sources).count == 2 && !store.refreshing }
        let window = host(store, route: .detail(.provider(.grok)))
        try await capture(window, "grok-signed-out-history")
        await store.sampler.stop()
    }

    @Test("A signed-out Codex row, with no local history, offers its browser sign-in in both appearances")
    func codexSignedOut() async throws {
        Self.registerFonts()
        // Nothing presses Sign in, so the fixture's sign-in never runs
        let store = UsageStore(database: try UsageDatabase(), sources: [WaitingAccount(.codex, page: nil)], openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let window = host(store, route: .detail(.provider(.codex)))
        try await capture(window, "codex-signed-out")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "codex-signed-out-dark")
        await store.sampler.stop()
    }

    @Test("A signed-out Claude account with token history on this Mac offers its sign-in on Limits, in both appearances")
    func claudeSignedOutWithHistory() async throws {
        Self.registerFonts()
        // Nothing presses Sign in, so the fixture's sign-in never runs
        let store = UsageStore(database: try UsageDatabase(), sources: [ClaudeCodeAccount(), Local(.claude)], openURL: { _ in })
        store.startOffline()
        try await wait { store.snapshots.flatMap(\.sources).count == 2 && !store.refreshing }
        let window = host(store, route: .detail(.provider(.claude)))
        try await capture(window, "claude-signed-out-history")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "claude-signed-out-history-dark")
        await store.sampler.stop()
    }

    @Test("A sign-in whose CLI exits without signing in says so, with Try again, in both appearances")
    func codexFailed() async throws {
        Self.registerFonts()
        let domain = "sign-in-screenshots-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        // Terminal is always installed, so the sentence names the same app on every Mac
        TerminalChoice(defaults: defaults).saved = .terminal
        let account = SignedOutAccount(.codex, signInMethod: .browser(CodexUsageSource.signInCommand) { _ in throw SourceFailure.unavailable })
        let store = UsageStore(database: try UsageDatabase(), sources: [account], terminalDefaults: defaults, openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let row = RowID.provider(.codex)
        let window = host(store, route: .detail(row))
        store.signIn(row)
        try await wait { store.signIns[row] == .failed(.failed) }
        try await capture(window, "codex-sign-in-failed")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "codex-sign-in-failed-dark")
        await store.sampler.stop()
    }

    @Test("Grok signed in with a login that can't read limits gives the longest sentence, with its command kept on one line, in both appearances")
    func grokOtherLogin() async throws {
        Self.registerFonts()
        let domain = "sign-in-screenshots-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        // Terminal is always installed, so the sentence names the same app on every Mac
        TerminalChoice(defaults: defaults).saved = .terminal
        let account = SignedOutAccount(.grok, signInMethod: .browser(GrokUsageSource.signInCommand) { _ in throw GrokUsageSource.OtherLogin() })
        let store = UsageStore(database: try UsageDatabase(), sources: [account], terminalDefaults: defaults, openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let row = RowID.provider(.grok)
        let window = host(store, route: .detail(row))
        store.signIn(row)
        try await wait { store.signIns[row] == .failed(.otherLogin) }
        try await capture(window, "grok-other-login")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "grok-other-login-dark")
        await store.sampler.stop()
    }

    @Test("A finished sign-in reads as checking until the account's next read answers, in both appearances")
    func codexChecking() async throws {
        Self.registerFonts()
        let gate = Gate()
        let store = UsageStore(database: try UsageDatabase(), sources: [CheckingAccount(.codex, gate: gate)], openURL: { _ in })
        store.startOffline()
        try await wait { !store.snapshots.isEmpty && !store.refreshing }
        let row = RowID.provider(.codex)
        let window = host(store, route: .detail(row))
        store.signIn(row)
        try await wait { store.signIns[row] == .checking }
        try await capture(window, "codex-checking")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "codex-checking-dark")
        gate.open()
        try await wait { store.signIns[row] != .checking }
        await store.sampler.stop()
    }

    @Test("Antigravity waiting with its Google page, cancelled, checking, failed, and too old to sign in, in both appearances")
    func antigravity() async throws {
        Self.registerFonts()
        let page = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?client_id=fixture&redirect_uri=http%3A%2F%2Flocalhost%3A0%2Foauth-callback&state=fixture")!
        let gate = Gate()
        let scenes: [(name: String, ends: UsageStore.SignIn, login: @Sendable (ProcessRunner.LineHandler) async throws -> ProcessResult)] = [
            ("waiting", .waiting(page: page), { line in
                line(Data(page.absoluteString.utf8))
                try await Task.sleep(for: .seconds(600))
                return exited(0)
            }),
            ("checking", .checking, { _ in gate.finish(); return exited(0) }),
            ("sign-in-failed", .failed(.failed), { line in line(Data("Error: network unreachable".utf8)); return exited(1) }),
            // What 1.5.27, which has no login command, prints
            ("needs-update", .failed(.needsUpdate), { line in line(Data(#"Error: unexpected argument "login"."#.utf8)); return exited(2) }),
        ]
        for scene in scenes {
            let domain = "sign-in-screenshots-" + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: domain))
            defer { defaults.removePersistentDomain(forName: domain) }
            TerminalChoice(defaults: defaults).saved = .terminal
            let store = UsageStore(database: try UsageDatabase(), sources: [signedOutAntigravity(holdsRead: { gate.holdsRead }, login: scene.login)],
                                   terminalDefaults: defaults, openURL: { _ in Issue.record("Antigravity's page opened unasked") })
            store.startOffline()
            try await wait { !store.snapshots.isEmpty && !store.refreshing }
            let row = RowID.provider(.antigravity)
            let window = host(store, route: .detail(row))
            store.signIn(row)
            try await wait { store.signIns[row] == scene.ends }
            try await capture(window, "antigravity-\(scene.name)")
            window.appearance = NSAppearance(named: .darkAqua)
            try await capture(window, "antigravity-\(scene.name)-dark")
            if scene.ends == .waiting(page: page) {
                store.cancelSignIn(row)
                try await wait { store.signIns[row] == .cancelled }
                window.appearance = NSAppearance(named: .aqua)
                try await capture(window, "antigravity-cancelled")
                window.appearance = NSAppearance(named: .darkAqua)
                try await capture(window, "antigravity-cancelled-dark")
            }
            if scene.ends == .checking {
                gate.open()
                try await wait { store.signIns[row] != .checking }
            }
            await store.stopSignIns()
            await store.sampler.stop()
        }
    }

    /// The middle of "Sign in with a code instead", from the top left of the collapsed Claude detail. SwiftUI
    /// builds no accessibility tree without an assistive client attached, so the test clicks where the link draws
    private let codeLink = CGPoint(x: 180, y: 135)

    /// A left click at `point`, from the content's top left, handed to the view under it. The test process is never the
    /// active app, so the window's own dispatch would spend the click activating it
    private func click(_ window: NSWindow, at point: CGPoint) {
        guard let view = window.contentView else { return }
        let location = NSPoint(x: point.x, y: view.bounds.height - point.y)
        guard let target = view.hitTest(location) else { return }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            type == .leftMouseDown ? target.mouseDown(with: event) : target.mouseUp(with: event)
        }
    }

    /// A key press, down and up, delivered to the window's first responder as the keyboard's would be
    private func press(_ window: NSWindow, key: UInt16, _ characters: String) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: characters,
                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key).map(window.sendEvent)
        }
    }

    /// Text typed into the focused field, as the input system inserts it. The field's binding takes it on the next update
    private func type(_ window: NSWindow, _ text: String) async throws {
        focusedField(window)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(100))
    }

    /// The field editor of the text field holding keyboard focus
    private func focusedField(_ window: NSWindow) -> NSTextView? {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
        return editor
    }

    private func host(_ store: UsageStore, route: PanelView.Route) -> NSWindow {
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let root = PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: route)
            .environment(\.accentChoice, .neon)
        let window = PopoverWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        return window
    }

    /// The panel as it draws once settled, as PNG data
    private func render(_ window: NSWindow) async throws -> Data {
        try await Task.sleep(for: .milliseconds(600))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @discardableResult
    private func capture(_ window: NSWindow, _ name: String) async throws -> Data {
        let png = try await render(window)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appendingPathComponent("\(name).png"))
        return png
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
