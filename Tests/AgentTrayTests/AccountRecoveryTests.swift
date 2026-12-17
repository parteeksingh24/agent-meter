import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// A provider account whose login the test controls, and whose sign-in behaves as the test asks
private final class Login: @unchecked Sendable {
    enum SignIn { case signsIn, fails, waits, finishesSignedOut }
    private let lock = NSLock()
    private var _failure: SourceFailure? = .signedOut
    private var _attempts = 0
    private var _held = false
    private var _reads = 0
    let signIn: SignIn

    init(failure: SourceFailure? = .signedOut, signIn: SignIn = .signsIn) { _failure = failure; self.signIn = signIn }

    var failure: SourceFailure? {
        get { lock.lock(); defer { lock.unlock() }; return _failure }
        set { lock.lock(); _failure = newValue; lock.unlock() }
    }
    var attempts: Int { lock.lock(); defer { lock.unlock() }; return _attempts }
    func attempt() { lock.lock(); _attempts += 1; lock.unlock() }
    /// While held, an identity read keeps the login it saw and does not return
    var held: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _held }
        set { lock.lock(); _held = newValue; lock.unlock() }
    }
    var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }

    func read() async throws -> SourceFailure? {
        let failure = counted()
        while held { try await Task.sleep(for: .milliseconds(10)) }
        return failure
    }

    private func counted() -> SourceFailure? {
        lock.lock(); defer { lock.unlock() }
        _reads += 1
        return _failure
    }
}

/// A fixture `claude` whose account is signed out. Its login runs `login`, a bash body in which `$here` is the fixture's
/// directory. The real `ClaudeUsageSource` runs it, so a test sees the actual process
private struct FixtureCLI: Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var executable: URL { directory.appendingPathComponent("claude") }
    /// Each line the login read from its stdin
    var input: URL { directory.appendingPathComponent("stdin.log") }

    init(login: String = Self.waitsAtPrompt) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        [ "$*" = "auth status --json" ] && { echo '{"loggedIn":false}'; exit 1; }
        [ "$*" = "auth login --claudeai" ] || exit 9
        here="$(dirname "$0")"
        \(login)
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    /// Waits at the code prompt without reading it, until it is stopped
    static let waitsAtPrompt = """
    printf 'Paste code here if prompted > '
    echo $$ > "$here/prompted"
    exec sleep 600
    """

    /// Prints what Claude Code 2.1.299 prints without a terminal, then reads one line into `stdin.log` and runs `then`
    static func asksForCode(then: String) -> String {
        """
        echo 'Opening browser to sign in…'
        echo "If the browser didn't open, visit: \(claudePage.absoluteString)"
        printf 'Paste code here if prompted > '
        echo $$ > "$here/prompted"
        IFS= read -r code || exit 1
        printf '%s\\n' "$code" >> "$here/stdin.log"
        \(then)
        """
    }

    /// Claude Code's real sign-in, run against this fixture
    var method: SignInMethod? { ClaudeUsageSource(executable: executable, environment: ["PATH": "/usr/bin:/bin"]).signInMethod }

    /// The login's process id once it prompts. The wait is long because a full run starts many CLIs at once
    func prompted() async throws -> pid_t {
        let file = directory.appendingPathComponent("prompted")
        for _ in 0..<1200 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(25)) }
        return try #require(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// Kills a login the code under test left behind, so a failing run leaves no process
    func remove() {
        if let pid = try? String(contentsOf: directory.appendingPathComponent("prompted"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), let pid = pid_t(pid) { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: directory)
    }
}

private func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno != ESRCH }

private let accountScope = UsageScope(id: "fixture-account", kind: .account, label: "Account")

/// An account whose collection `login` controls. It signs in as `login` says, under its provider's real command, which the
/// copy names, or with `cli`'s real Claude sign-in
private struct Account: SignInSource {
    let connection: ProviderConnection
    let sourceID: String
    let login: Login
    let cli: FixtureCLI?
    var reportsAllowances: Bool { true }

    init(_ provider: MeterProvider, login: Login, cli: FixtureCLI? = nil) {
        connection = ProviderConnection(id: "\(provider.rawValue)-account", provider: provider, title: provider.displayName, subtitle: "Account")
        sourceID = "\(provider.rawValue).account-usage.v1"
        self.login = login
        self.cli = cli
    }

    func resolveIdentity() async throws -> SourceIdentity {
        if let failure = try await login.read() { throw failure }
        return SourceIdentity(connection: connection, scopes: [accountScope])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        let key = MetricKey(provider: connection.provider, scopeID: accountScope.id, metric: "allowance.five-hour")
        let allowance = try Allowance(usedPercent: 40, windowMinutes: 300)
        return SourceCollection(updates: [.reported(MetricReading(key: key, label: "5 hours", value: .allowance(allowance), observedAt: now))])
    }

    var signInMethod: SignInMethod? {
        if let cli { return cli.method }
        let command = switch connection.provider {
        case .claude: ClaudeUsageSource.signInCommand
        case .codex: CodexUsageSource.signInCommand
        case .grok: GrokUsageSource.signInCommand
        case .antigravity: AntigravityUsageSource.signInCommand
        }
        return .browser(command) { _ in try await signIn() }
    }

    func signIn() async throws {
        login.attempt()
        switch login.signIn {
        case .signsIn: login.failure = nil
        case .fails: throw SourceFailure.unavailable
        case .waits: try await Task.sleep(for: .seconds(60))
        case .finishesSignedOut: return
        }
    }
}

/// An account allowance whose CLI offers no sign-in from Agent Meter
private struct ProviderAccount: UsageSource {
    let connection = ProviderConnection(id: "codex-account", provider: .codex, title: "Codex", subtitle: "Account")
    let sourceID = "codex.account-usage.v1"
    var reportsAllowances: Bool { true }
    func resolveIdentity() async throws -> SourceIdentity { throw SourceFailure.signedOut }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }
}

/// A signed-out account whose sign-in the app can't run
private struct OutsideAccount: SignInSource {
    let connection = ProviderConnection(id: "grok-account", provider: .grok, title: "Grok")
    let sourceID = "grok.account.v1"
    var signInMethod: SignInMethod? { nil }
    func resolveIdentity() async throws -> SourceIdentity { throw SourceFailure.signedOut }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }
}

/// The pages opened in the browser, in order. Only the main-actor store appends to it
final class BrowserLog: @unchecked Sendable {
    var pages: [URL] = []
}

/// A fixture CLI whose login prints `stderr`, then waits for the browser until it is stopped. The real Grok and Codex
/// sources run it, so a test sees the actual process and its output
private struct PrintingCLI: Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    let name: String
    var executable: URL { directory.appendingPathComponent(name) }
    var environment: [String: String] { ["PATH": directory.path + ":/usr/bin:/bin", "HOME": directory.path] }

    init(_ name: String, stderr: [String] = []) throws {
        self.name = name
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        [ "$1" = login ] || exit 1
        \(stderr.isEmpty ? "" : "printf '%s\\n' \(stderr.map { "'\($0)'" }.joined(separator: " ")) >&2")
        echo $$ > "$(dirname "$0")/started"
        exec sleep 600
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    /// The login's process id once it has printed
    func started() async throws -> pid_t {
        let file = directory.appendingPathComponent("started")
        for _ in 0..<1200 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(25)) }
        return try #require(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    func remove() {
        if let pid = try? String(contentsOf: directory.appendingPathComponent("started"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), let pid = pid_t(pid) { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A fixture `agy` at its own path, never the real CLI. `usage` answers signed out until a login lands, and `login` runs
/// `login`, a bash body in which `$here` is the fixture's directory. Every run appends its arguments and whether
/// auto-update was off to `runs.log`. The real `AntigravityUsageSource` runs it, so a test sees the actual process
private struct FixtureAgy: Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    var executable: URL { directory.appendingPathComponent("agy") }
    var source: AntigravityUsageSource { AntigravityUsageSource(executable: executable, environment: ["PATH": "/usr/bin:/bin", "HOME": directory.path]) }

    init(login: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        here="$(dirname "$0")"
        echo "$* | AGY_CLI_DISABLE_AUTO_UPDATE=${AGY_CLI_DISABLE_AUTO_UPDATE-unset}" >> "$here/runs.log"
        if [ "$*" = "usage --json" ]; then
          [ -f "$here/signed-in" ] || { echo 'Error: Please sign in to view account usage.' >&2; exit 1; }
          echo '\(Self.usage)'
          exit 0
        fi
        [ "$*" = login ] || exit 9
        \(login)
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    /// Prints the Google page, as 1.5.29 does without a terminal, then signs in
    static let signsIn = """
    echo '\(antigravityPage.absoluteString)' >&2
    touch "$here/signed-in"
    """

    /// Prints the Google page, then waits for the browser. SIGTERM makes it say so and exit 1, as 1.5.29 does
    static let waits = """
    trap 'echo "Error: login cancelled" >&2; echo cancelled >> "$here/runs.log"; exit 1' TERM
    echo '\(antigravityPage.absoluteString)' >&2
    echo $$ > "$here/started"
    while :; do sleep 0.05; done
    """

    /// Saves the login, as the browser finishing does, and is still running when Cancel stops it
    static let savesThenWaits = """
    trap 'echo "Error: login cancelled" >&2; exit 1' TERM
    echo '\(antigravityPage.absoluteString)' >&2
    touch "$here/signed-in"
    echo $$ > "$here/started"
    while :; do sleep 0.05; done
    """

    /// What 1.5.27, which has no login command, answers
    static let tooOld = #"echo 'Error: unexpected argument "login".' >&2; exit 2"#

    /// `agy usage --json` with Gemini's 5-hour window a quarter used
    static let usage = #"{"conversation_id":"","status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.75}]}]}}}"#

    func runs() throws -> [String] {
        try String(contentsOf: directory.appendingPathComponent("runs.log"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func started() async throws -> pid_t {
        let file = directory.appendingPathComponent("started")
        for _ in 0..<1200 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(25)) }
        return try #require(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    func remove() {
        if let pid = try? String(contentsOf: directory.appendingPathComponent("started"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), let pid = pid_t(pid) { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// The accounts.google.com page `agy login` prints, with its secrets and localhost port replaced
private let antigravityPage = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?client_id=fixture&redirect_uri=http%3A%2F%2Flocalhost%3A0%2Foauth-callback&response_type=code&state=fixture")!

/// The manual URL Claude Code 2.1.299 prints after "If the browser didn't open, visit:", with its secrets replaced
private let claudePage = URL(string: "https://claude.com/cai/oauth/authorize?code=true&client_id=fixture&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=user%3Ainference&code_challenge=fixture&code_challenge_method=S256&state=fixture")!

@MainActor
private func running(_ sources: [any UsageSource], browser: BrowserLog = BrowserLog()) async throws -> UsageStore {
    let store = UsageStore(database: try UsageDatabase(), sources: sources, openURL: { browser.pages.append($0) })
    store.startOffline()
    try await until { store.snapshots.flatMap(\.sources).count == sources.count && !store.refreshing }
    return store
}

@MainActor
private func until(_ condition: () -> Bool) async throws {
    // On a busy machine a fixture CLI's first line has taken 6.5 seconds to arrive
    for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    #expect(condition())
}

/// The signed-out copy for `provider` with its real sign-in method
private func copy(_ provider: MeterProvider, _ signIn: UsageStore.SignIn?, history: Bool = false, namesCommand: Bool = true,
                  cancelling: Bool = false) -> AccountRecovery.Copy {
    let method = switch provider {
    case .claude: ClaudeUsageSource().signInMethod
    case .codex: CodexUsageSource().signInMethod
    case .grok: GrokUsageSource().signInMethod
    case .antigravity: AntigravityUsageSource().signInMethod
    }
    return AccountRecovery.copy(provider: provider, failure: .signedOut, signIn: signIn, method: method, hasLocalHistory: history,
                                namesCommand: namesCommand, cancelling: cancelling)
}

private let waiting = AccountRecovery.Copy(title: "Waiting for sign-in…", detail: "Finish in your browser.", isError: false, action: .cancel)
private let retry = AccountRecovery.Copy.Action.signIn(title: "Try again", caption: "Opens your browser")

@Suite("Account recovery")
@MainActor
struct AccountRecoveryTests {
    @Test("A signed-out Claude account keeps Limits as a sign-in step while this Mac's tokens report")
    func signedOutWithLocalHistory() async throws {
        let store = try await running([Account(.claude, login: Login()), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        let model = ProviderModel.build(.claude, store: store)
        #expect(model.allowances.isEmpty)
        #expect(model.limitsRecovery == .signedOut)
        #expect(DetailView.shape(model) == .init(tabs: [.limits, .tokens], opens: .limits))
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: nil, method: store.signInMethod(.provider(.claude)), hasLocalHistory: true)
                == .init(title: "Signed out", detail: "Token history on this Mac keeps updating.",
                         isError: true, action: .signIn(title: "Sign in to Claude", caption: "Opens your browser")))
        let footer = PanelFooter.detailStatus(model, refreshing: false, now: Date())
        #expect(footer.failure == "Signed out")
        #expect(footer.text == "This machine updated just now")
    }

    @Test("Sign-in runs once however often it is pressed, and Limits returns only after the account collects")
    func signInRecovers() async throws {
        let login = Login()
        let store = try await running([Account(.claude, login: login), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        store.signIn(.provider(.claude))
        store.signIn(.provider(.claude))
        #expect(store.signIns[.provider(.claude)] == .waiting(page: nil))
        try await until { store.signIns[.provider(.claude)] == nil }
        #expect(login.attempts == 1)
        try await until { !ProviderModel.build(.claude, store: store).allowances.isEmpty }
        let model = ProviderModel.build(.claude, store: store)
        #expect(model.limitsRecovery == nil)
        #expect(model.allowances.map(\.percentLeft) == [60])
        #expect(DetailView.shape(model) == .init(tabs: [.limits, .tokens], opens: .limits))
        let footer = PanelFooter.detailStatus(model, refreshing: false, now: Date())
        #expect(footer.failure == nil)
        #expect(footer.text == "Updated just now")
    }

    @Test("A sign-in that finishes during an older collection waits it out, then confirms the account with a new one")
    func signInWaitsOutOlderCollection() async throws {
        let login = Login()
        let store = try await running([Account(.claude, login: login), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        let reads = login.reads
        login.held = true
        store.refresh()
        try await until { login.reads > reads }
        store.signIn(.provider(.claude))
        try await until { store.signIns[.provider(.claude)] == .checking }
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.signIns[.provider(.claude)] == .checking)
        login.held = false
        try await until { store.signIns[.provider(.claude)] == nil }
        let model = ProviderModel.build(.claude, store: store)
        #expect(model.allowances.map(\.percentLeft) == [60])
        #expect(model.limitsRecovery == nil)
    }

    @Test("A login from elsewhere ends a waiting sign-in and reaps its CLI, and Limits shows the account, not a cancellation")
    func loginElsewhereEndsSignIn() async throws {
        let cli = try FixtureCLI()
        defer { cli.remove() }
        let login = Login()
        let store = try await running([Account(.claude, login: login, cli: cli), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        store.signIn(.provider(.claude))
        let pid = try await cli.prompted()
        #expect(store.signIns[.provider(.claude)] == .waiting(page: nil))
        login.failure = nil
        store.refresh()
        try await until { !ProviderModel.build(.claude, store: store).allowances.isEmpty }
        try await until { !isRunning(pid) }
        try await Task.sleep(for: .milliseconds(200))
        let model = ProviderModel.build(.claude, store: store)
        #expect(store.signIns[.provider(.claude)] == nil)
        #expect(model.limitsRecovery == nil)
        #expect(model.allowances.map(\.percentLeft) == [60])
        #expect(DetailView.shape(model) == .init(tabs: [.limits, .tokens], opens: .limits))
    }

    @Test("Stopping sign-ins for quit returns only once the waiting CLI is reaped")
    func quitReapsSignIn() async throws {
        let cli = try FixtureCLI()
        defer { cli.remove() }
        let store = try await running([Account(.claude, login: Login(), cli: cli), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        store.signIn(.provider(.claude))
        let pid = try await cli.prompted()
        #expect(isRunning(pid))
        await store.stopSignIns()
        #expect(!isRunning(pid))
    }

    @Test("Claude's code page is kept but never opened, one pasted code reaches the CLI's stdin, trimmed, and a CLI that exits on it says the code didn't work")
    func claudeCodeReachesCLI() async throws {
        let cli = try FixtureCLI(login: FixtureCLI.asksForCode(then: "exit 1"))
        defer { cli.remove() }
        let browser = BrowserLog()
        let store = try await running([Account(.claude, login: Login(), cli: cli), Local(.claude)], browser: browser)
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.claude)
        store.signIn(row)
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: store.signIns[row], method: store.signInMethod(row), hasLocalHistory: true)
                == waiting)
        try await until { store.signIns[row] == .waiting(page: claudePage, code: .notSent) }
        #expect(browser.pages == [])
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: store.signIns[row], method: store.signInMethod(row), hasLocalHistory: true)
                == .init(title: "Waiting for sign-in…", detail: "Finish in your browser.", isError: false,
                         action: .code(page: claudePage, status: .notSent)))
        #expect(store.submitSignInCode(row, "  fixture-code#fixture-state \n"))
        #expect(store.signIns[row] == .waiting(page: claudePage, code: .sent))
        #expect(!store.submitSignInCode(row, "second-code#fixture-state"))
        // The fixture exits 1 after reading the code, as Claude Code does for a well-formed code that is wrong
        try await until { store.signIns[row] == .failed(.codeDidNotWork) }
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: store.signIns[row], method: store.signInMethod(row), hasLocalHistory: true)
                == .init(title: "Signed out", detail: "That code didn’t work. Each sign-in gives a new code.", isError: true, action: retry))
        #expect(try String(contentsOf: cli.input, encoding: .utf8) == "fixture-code#fixture-state\n")
        #expect(browser.pages == [])
    }

    @Test("A code Claude turns down says so while the sign-in still waits, and Cancel then reaps the CLI")
    func claudeRejectsCode() async throws {
        let cli = try FixtureCLI(login: FixtureCLI.asksForCode(then: """
        echo 'Invalid code. Please make sure the full code was copied.' >&2
        exec sleep 600
        """))
        defer { cli.remove() }
        let store = try await running([Account(.claude, login: Login(), cli: cli), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.claude)
        store.signIn(row)
        try await until { store.signIns[row] == .waiting(page: claudePage, code: .notSent) }
        let pid = try await cli.prompted()
        #expect(store.submitSignInCode(row, "fixture-code#fixture-state"))
        try await until { store.signIns[row] == .waiting(page: claudePage, code: .rejected) }
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: store.signIns[row], method: store.signInMethod(row), hasLocalHistory: true).action
                == .code(page: claudePage, status: .rejected))
        store.cancelSignIn(row)
        try await until { store.signIns[row] == .cancelled }
        #expect(!isRunning(pid))
    }

    @Test("A malformed code is refused and never reaches the CLI, so the next well-formed one is the first it reads")
    func claudeRefusesMalformedCode() async throws {
        let cli = try FixtureCLI(login: FixtureCLI.asksForCode(then: "exit 1"))
        defer { cli.remove() }
        let store = try await running([Account(.claude, login: Login(), cli: cli), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.claude)
        store.signIn(row)
        try await until { store.signIns[row] == .waiting(page: claudePage, code: .notSent) }
        _ = try await cli.prompted()
        for malformed in ["no-hash", "a#b#c", "a#b\nc", "#b", ""] {
            #expect(!store.submitSignInCode(row, malformed), "\(malformed.debugDescription)")
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.signIns[row] == .waiting(page: claudePage, code: .notSent))
        #expect(!FileManager.default.fileExists(atPath: cli.input.path))
        #expect(store.submitSignInCode(row, "fixture-code#fixture-state"))
        try await until { store.signIns[row] == .failed(.codeDidNotWork) }
        #expect(try String(contentsOf: cli.input, encoding: .utf8) == "fixture-code#fixture-state\n")
    }

    @Test("The note under the code field follows the code's answer, and a partial code says so before anything is sent")
    func codeNote() {
        #expect(SignInCodeNote(status: .notSent, incomplete: false) == .idle)
        #expect(SignInCodeNote(status: .sent, incomplete: false) == .checking)
        #expect(SignInCodeNote(status: .rejected, incomplete: false) == .rejected)
        #expect(SignInCodeNote(status: .rejected, incomplete: true) == .incomplete)
        #expect([SignInCodeNote.idle, .incomplete, .checking, .rejected].map(\.isError) == [false, true, false, true])
    }

    @Test("Another account's recovery names no command to run yourself, since one run bare in a shell signs in to the default login")
    func additionalAccountNamesNoCommand() {
        #expect(copy(.claude, .failed(.failed), namesCommand: false).detail?.plain == "Claude Code couldn’t finish signing in.")
        #expect(copy(.claude, .failed(.stillSignedOut), namesCommand: false).detail?.plain == "Claude Code finished, but still reports no sign-in.")
        #expect(copy(.grok, .failed(.timedOut), namesCommand: false).detail?.plain == "Sign-in timed out before the browser finished.")
        #expect(copy(.codex, .cancelled, namesCommand: false).detail?.plain == "Sign-in was cancelled.")
        #expect(copy(.grok, .failed(.failed)).detail
                == "Grok couldn’t finish signing in. To sign in from Terminal, run \(code: "grok login --oauth"), then refresh.")
    }

    @Test("A Grok login that can't read limits says it stays, offers no sign-in that would clear it, and names the command only for the default login")
    func otherLoginKept() {
        let kept = "Grok is signed in here with a login that can’t read limits, such as a company sign-in. Agent Meter keeps it instead of signing you out."
        #expect(copy(.grok, .failed(.otherLogin), namesCommand: false).detail == "\(kept)")
        #expect(copy(.grok, .failed(.otherLogin)).detail == "\(kept) To use your own Grok account, run \(code: "grok login --oauth") in Terminal, then refresh.")
        #expect(copy(.grok, .failed(.otherLogin)).isError)
        #expect(copy(.grok, .failed(.otherLogin)).action == nil)
    }

    @Test("A held-back sign-in names its own tool")
    func heldBackNamesTool() {
        #expect(AccountRecovery.heldBack(.grok) == "Another Grok sign-in is waiting. Finish or cancel it first.")
        #expect(AccountAdd.Block.signInWaiting.reason(for: .codex) == "Another Codex sign-in is waiting. Finish or cancel it first.")
    }

    @Test("A failed, cancelled, or unconfirmed sign-in each say so, and offer the step again")
    func signInOutcomes() async throws {
        let failing = try await running([Account(.claude, login: Login(signIn: .fails)), Local(.claude)])
        failing.signIn(.provider(.claude))
        try await until { failing.signIns[.provider(.claude)] == .failed(.failed) }
        await failing.sampler.stop()
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: .failed(.failed), method: failing.signInMethod(.provider(.claude)),
                                     hasLocalHistory: true)
                == .init(title: "Signed out", detail: "Claude Code couldn’t finish signing in. To sign in from Terminal, run \(code: "claude auth login"), then refresh.",
                         isError: true, action: retry))

        let waiting = try await running([Account(.claude, login: Login(signIn: .waits)), Local(.claude)])
        waiting.signIn(.provider(.claude))
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: waiting.signIns[.provider(.claude)],
                                     method: waiting.signInMethod(.provider(.claude)), hasLocalHistory: true)
                == .init(title: "Waiting for sign-in…", detail: "Finish in your browser.", isError: false, action: .cancel))
        waiting.cancelSignIn(.provider(.claude))
        try await until { waiting.signIns[.provider(.claude)] == .cancelled }
        await waiting.sampler.stop()
        #expect(ProviderModel.build(.claude, store: waiting).limitsRecovery == .signedOut)
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: .cancelled, method: waiting.signInMethod(.provider(.claude)),
                                     hasLocalHistory: true).detail
                == "Sign-in was cancelled. To sign in from Terminal, run \(code: "claude auth login"), then refresh.")

        let unconfirmed = try await running([Account(.claude, login: Login(signIn: .finishesSignedOut)), Local(.claude)])
        unconfirmed.signIn(.provider(.claude))
        try await until { unconfirmed.signIns[.provider(.claude)] == .failed(.stillSignedOut) }
        await unconfirmed.sampler.stop()
        #expect(ProviderModel.build(.claude, store: unconfirmed).allowances.isEmpty)
    }

    @Test("A transient failure keeps the last-good allowance in place of a recovery state")
    func transientKeepsAllowance() async throws {
        let login = Login(failure: nil)
        let store = try await running([Account(.claude, login: login), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        login.failure = .unavailable
        store.refresh()
        try await until { store.snapshots.flatMap(\.sources).contains { $0.failure == .unavailable } }
        let model = ProviderModel.build(.claude, store: store)
        #expect(model.allowances.map(\.percentLeft) == [60])
        #expect(model.limitsRecovery == nil)
        #expect(DetailView.shape(model)?.tabs == [.limits, .tokens])
        // The footer names the account readings that are old, never the local scan that keeps succeeding
        #expect(PanelFooter.detailStatus(model, refreshing: false, now: Date()).text == "Limits updated just now · retrying")
        #expect(PanelFooter.detailStatus(model, refreshing: false, now: Date().addingTimeInterval(360)).text == "Limits updated 6 min ago · retrying")
    }

    @Test("A retrying account that never read says its limits are not updated yet, beside a working local scan")
    func transientBeforeFirstRead() async throws {
        let store = try await running([Account(.claude, login: Login(failure: .unavailable)), Local(.claude)])
        defer { Task { await store.sampler.stop() } }
        let model = ProviderModel.build(.claude, store: store)
        #expect(PanelFooter.detailStatus(model, refreshing: false, now: Date()).text == "Limits not updated yet · retrying")
    }

    @Test("A missing CLI, a provider without sign-in, and a provider with only local history each keep their own state")
    func otherProviders() async throws {
        let grokScan = Login(failure: nil)
        let store = try await running([Account(.claude, login: Login(failure: .notInstalled)), Local(.claude), ProviderAccount(), Local(.codex),
                                       Local(.grok, failing: { grokScan.failure })])
        defer { Task { await store.sampler.stop() } }
        let claude = ProviderModel.build(.claude, store: store)
        #expect(claude.limitsRecovery == .notInstalled)
        #expect(DetailView.shape(claude) == .init(tabs: [.limits, .tokens], opens: .limits))
        #expect(AccountRecovery.copy(provider: .claude, failure: .notInstalled, signIn: nil, method: ClaudeUsageSource().signInMethod,
                                     hasLocalHistory: true)
                == .init(title: "CLI not installed",
                         detail: "Limits come from \(code: "claude"), the Claude Code CLI. Agent Meter didn’t find it on your "
                            + "shell’s PATH or in the usual install folders. Token history on this Mac keeps updating.",
                         isError: false, action: .installGuide(URL(string: "https://code.claude.com/docs/en/quickstart")!)))
        // Tokens doesn't show the block, so with tabs the footer keeps naming the failure
        #expect(PanelFooter.detailStatus(claude, refreshing: false, now: Date()).text == "CLI not installed · This machine updated just now")

        let codex = ProviderModel.build(.codex, store: store)
        #expect(!store.canSignIn(.provider(.codex)))
        #expect(codex.limitsRecovery == .signedOut)
        #expect(DetailView.shape(codex) == .init(tabs: [.limits, .tokens], opens: .limits))
        #expect(AccountRecovery.copy(provider: .codex, failure: .signedOut, signIn: nil, method: store.signInMethod(.provider(.codex)), hasLocalHistory: true).action == nil)

        grokScan.failure = .unavailable
        store.refresh()
        try await until { store.snapshots(for: .grok).flatMap(\.sources).contains { $0.failure == .unavailable } }
        let grok = ProviderModel.build(.grok, store: store)
        #expect(grok.failure == .unavailable)
        #expect(grok.limitsRecovery == nil)
        #expect(DetailView.shape(grok)?.tabs == [.tokens])
    }

    @Test("Each provider's signed-out block names its own sign-in, and a provider without one offers none")
    func perProviderCopy() {
        #expect(copy(.codex, nil) == .init(title: "Signed out", detail: "Codex signs in with your ChatGPT account.", isError: true,
                                           action: .signIn(title: "Sign in to Codex", caption: "Opens your browser")))
        #expect(AccountRecovery.copy(provider: .grok, failure: .signedOut, signIn: nil, method: nil, hasLocalHistory: false).action == nil)
        #expect(copy(.codex, .waiting(page: nil), history: true) == waiting)
        #expect(copy(.codex, .checking) == .init(title: "Checking your Codex account…", detail: "Sign-in finished. Limits appear once the account answers.",
                         isError: false, action: nil))
    }

    @Test("A signed-out sentence is only a fact the heading and the button don't give, such as a ChatGPT or Google account, then this Mac's history")
    func idleSentence() {
        #expect(copy(.codex, nil).detail == "Codex signs in with your ChatGPT account.")
        #expect(copy(.codex, nil, history: true).detail
                == "Codex signs in with your ChatGPT account. Token history on this Mac keeps updating.")
        #expect(copy(.antigravity, nil) == .init(
            title: "Signed out", detail: "Antigravity signs in with your Google account.", isError: true,
            action: .signIn(title: "Sign in to Antigravity", caption: "Opens your browser")))
        #expect(copy(.claude, nil, history: true).detail == "Token history on this Mac keeps updating.")
        #expect(copy(.grok, nil, history: true).detail == "Token history on this Mac keeps updating.")
        // With neither fact, the heading and the button are the whole block
        #expect(copy(.claude, nil) == .init(title: "Signed out", detail: nil, isError: true,
                                            action: .signIn(title: "Sign in to Claude", caption: "Opens your browser")))
        #expect(copy(.grok, nil) == .init(title: "Signed out", detail: nil, isError: true,
                                          action: .signIn(title: "Sign in to Grok", caption: "Opens your browser")))
    }

    @Test("Each sign-in outcome says what happened and leaves the step to its button, and a printed page waits like any other")
    func outcomeSentences() {
        #expect(copy(.codex, .failed(.timedOut)) == .init(
            title: "Signed out", detail: "Sign-in timed out before the browser finished. To sign in from Terminal, run \(code: "codex login"), then refresh.",
            isError: true, action: retry))
        #expect(copy(.claude, .failed(.stillSignedOut)).detail
                == "Claude Code finished, but still reports no sign-in. To check from Terminal, run \(code: "claude auth status").")
        #expect(copy(.codex, .failed(.notInstalled)) == .init(title: "Signed out", detail: "Codex wasn’t found. Install it first.",
                                                              isError: true, action: retry))
        let page = URL(string: "https://auth.openai.com/oauth/authorize?state=fixture")!
        #expect(copy(.codex, .waiting(page: page))
                == .init(title: "Waiting for sign-in…", detail: "Finish in your browser.", isError: false, action: .openPage(page)))
    }

    @Test("Antigravity's sign-in reads as every other provider's, with agy login as its Terminal command")
    func antigravityStates() {
        let start = AccountRecovery.Copy.Action.signIn(title: "Sign in to Antigravity", caption: "Opens your browser")
        let page = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?client_id=fixture&state=fixture")!
        #expect(copy(.antigravity, .waiting(page: nil)) == waiting)
        #expect(copy(.antigravity, .waiting(page: page)) == .init(title: "Waiting for sign-in…", detail: "Finish in your browser.", isError: false,
                                                                  action: .openPage(page)))
        #expect(copy(.antigravity, .waiting(page: page), cancelling: true)
                == .init(title: "Cancelling…", detail: "You can close the sign-in tab.", isError: false, action: .cancel))
        #expect(copy(.antigravity, .checking) == .init(title: "Checking your Antigravity account…",
                                                       detail: "Sign-in finished. Limits appear once the account answers.", isError: false, action: nil))
        #expect(copy(.antigravity, .cancelled)
                == .init(title: "Signed out", detail: "Sign-in was cancelled. To sign in from Terminal, run \(code: "agy login"), then refresh.",
                         isError: true, action: start))
        #expect(copy(.antigravity, .failed(.failed)) == .init(
            title: "Signed out", detail: "Antigravity couldn’t finish signing in. To sign in from Terminal, run \(code: "agy login"), then refresh.",
            isError: true, action: retry))
        #expect(copy(.antigravity, .failed(.timedOut)).detail
                == "Sign-in timed out before the browser finished. To sign in from Terminal, run \(code: "agy login"), then refresh.")
        #expect(copy(.antigravity, .failed(.stillSignedOut)).detail
                == "Antigravity finished, but still reports no sign-in. To sign in from Terminal, run \(code: "agy login"), then refresh.")
    }

    @Test("An agy too old to sign in names the version that can and the update to run, in the terminal you use", arguments: [
        (TerminalApp.terminal, "Terminal"), (.warp, "Warp"), (.ghostty, "Ghostty"),
    ])
    func antigravityNeedsUpdate(terminal: TerminalApp, name: String) {
        let copy = AccountRecovery.copy(provider: .antigravity, failure: .signedOut, signIn: .failed(.needsUpdate),
                                        method: AntigravityUsageSource().signInMethod, hasLocalHistory: false, terminal: terminal, retrying: false)
        #expect(copy == .init(title: "Signed out",
                              detail: "Signing in here needs Antigravity CLI \(code: "1.5.28") or later. Run \(code: "agy update") in \(name) first.",
                              isError: true, action: retry))
        #expect(copy.announcement == "Signed out. Signing in here needs Antigravity CLI 1.5.28 or later.")
    }

    @Test("Only a CLI too old for its login reads as needing an update, so no other provider's failed sign-in changes")
    func needsUpdateOnlyWhenOutdated() {
        #expect(UsageStore.SignInFailure(SourceFailure.outdated, codeSent: false) == .needsUpdate)
        #expect(UsageStore.SignInFailure(SourceFailure.unavailable, codeSent: false) == .failed)
        #expect(UsageStore.SignInFailure(SourceFailure.unavailable, codeSent: true) == .codeDidNotWork)
        #expect(UsageStore.SignInFailure(SourceFailure.timedOut, codeSent: false) == .timedOut)
    }

    @Test("VoiceOver hears why a block turned to an error, not only its heading, and the sign-in hint doesn't repeat the button")
    func announcement() {
        #expect(copy(.codex, .failed(.failed)).announcement == "Signed out. Codex couldn’t finish signing in.")
        #expect(copy(.codex, .cancelled).announcement == "Signed out. Sign-in was cancelled.")
        #expect(copy(.codex, .waiting(page: nil)).announcement == "Waiting for sign-in…")
        #expect(copy(.codex, .checking).announcement == "Checking your Codex account…")
        #expect(copy(.grok, nil).announcement == "Signed out")
        #expect(AccountRecovery.hint == "Opens your browser")
    }

    @Test("A transient failure's heading names only the failure, and its sentence says who tries again")
    func transientHeading() {
        #expect(AccountRecovery.copy(provider: .claude, failure: .timedOut, signIn: nil, method: ClaudeUsageSource().signInMethod, hasLocalHistory: true)
                == .init(title: "Timed out", detail: "Agent Meter retries on its own. Token history on this Mac keeps updating.", isError: false, action: nil))
        #expect(SourceFailure.invalidResponse.advice(for: .codex) == "The provider changed its answer. Agent Meter retries on its own.")
        #expect(SourceFailure.invalidResponse.advice(for: .antigravity, retrying: false) == "The provider changed its answer. Refresh to try again.")
    }

    @Test("A detail with no tabs leaves the failure to its heading, so the footer gives only the age", arguments: [
        SourceFailure.signedOut, .notInstalled, .outdated, .timedOut, .invalidResponse, .unavailable,
    ])
    func noTabsFooter(failure: SourceFailure) {
        let now = Date()
        let account = SourceItem(connectionID: "codex", status: SourceStatus(sourceID: "codex.account-usage.v1", attemptedAt: now,
                                                                             lastSuccess: nil, failure: failure), reportsAllowances: true)
        let scan = SourceItem(connectionID: "codex-local", status: SourceStatus(sourceID: "codex.local.v1", attemptedAt: now,
                                                                                lastSuccess: now, failure: nil), isMachine: true)
        func footer(_ sources: [SourceItem], refreshing: Bool = false) -> PanelFooter.Status {
            let model = ProviderModel(provider: .codex, phase: .failed(failure), allowances: [], values: [], series: [], sources: sources, scopes: [])
            #expect(DetailView.shape(model) == nil)
            return PanelFooter.detailStatus(model, refreshing: refreshing, now: now)
        }
        #expect(footer([account]) == .init(text: "Not updated yet"))
        #expect(footer([account], refreshing: true) == .init(text: "Updating…"))
        #expect(footer([account, scan]) == .init(text: "This machine updated just now"))
    }

    @Test("Cancelling says the sign-in tab can be closed, hides the page and the code, and leaves Cancel")
    func cancellingSaysTabCanClose() {
        let page = URL(string: "https://auth.x.ai/authorize?response_type=code&client_id=fixture")!
        #expect(copy(.grok, .waiting(page: nil), cancelling: true)
                == .init(title: "Cancelling…", detail: "You can close the sign-in tab.", isError: false, action: .cancel))
        #expect(copy(.grok, .waiting(page: page), cancelling: true)
                == .init(title: "Cancelling…", detail: "You can close the sign-in tab.", isError: false, action: .cancel))
        let codePage = URL(string: "https://claude.ai/code?fixture")!
        let claude = SignInMethod.browser(ClaudeUsageSource.signInCommand) { _ in }
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: .waiting(page: codePage, code: .notSent), method: claude,
                                     hasLocalHistory: false, cancelling: true)
                == .init(title: "Cancelling…", detail: "You can close the sign-in tab.", isError: false, action: .cancel))
        #expect(AccountRecovery.copy(provider: .claude, failure: .signedOut, signIn: .waiting(page: codePage, code: .notSent), method: claude,
                                     hasLocalHistory: false).action == .code(page: codePage, status: .notSent))
    }

    @Test("Codex signs in through the same lifecycle: cancel stops it, and only a collection that reads the account ends it")
    func codexLifecycle() async throws {
        let waiting = try await running([Account(.codex, login: Login(signIn: .waits)), Local(.codex)])
        waiting.signIn(.provider(.codex))
        #expect(waiting.signIns[.provider(.codex)] == .waiting(page: nil))
        waiting.cancelSignIn(.provider(.codex))
        #expect(waiting.cancellingSignIns == [.provider(.codex)])
        waiting.cancelSignIn(.provider(.codex))
        #expect(waiting.cancellingSignIns == [.provider(.codex)])
        try await until { waiting.signIns[.provider(.codex)] == .cancelled }
        #expect(waiting.cancellingSignIns.isEmpty)
        await waiting.sampler.stop()
        #expect(AccountRecovery.copy(provider: .codex, failure: .signedOut, signIn: .cancelled, method: waiting.signInMethod(.provider(.codex)), hasLocalHistory: true)
                == .init(title: "Signed out", detail: "Sign-in was cancelled. To sign in from Terminal, run \(code: "codex login"), then refresh.", isError: true,
                         action: .signIn(title: "Sign in to Codex", caption: "Opens your browser")))

        let unconfirmed = try await running([Account(.codex, login: Login(signIn: .finishesSignedOut)), Local(.codex)])
        unconfirmed.signIn(.provider(.codex))
        try await until { unconfirmed.signIns[.provider(.codex)] == .failed(.stillSignedOut) }
        await unconfirmed.sampler.stop()
        #expect(ProviderModel.build(.codex, store: unconfirmed).limitsRecovery == .signedOut)
        #expect(AccountRecovery.copy(provider: .codex, failure: .signedOut, signIn: .failed(.stillSignedOut), method: unconfirmed.signInMethod(.provider(.codex)),
                                     hasLocalHistory: true).detail
                == "Codex finished, but still reports no sign-in. To sign in from Terminal, run \(code: "codex login"), then refresh.")

        let login = Login()
        let recovering = try await running([Account(.codex, login: login), Local(.codex)])
        defer { Task { await recovering.sampler.stop() } }
        recovering.signIn(.provider(.codex))
        try await until { recovering.signIns[.provider(.codex)] == nil }
        #expect(login.attempts == 1)
        #expect(ProviderModel.build(.codex, store: recovering).allowances.map(\.percentLeft) == [60])
    }

    @Test("Codex opens its own browser, so the page it prints is offered but never opened for you")
    func codexOffersPrintedPage() async throws {
        let page = URL(string: "https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback")!
        let cli = try PrintingCLI("codex", stderr: ["Starting local login server on http://localhost:1455.",
                                                    "If your browser did not open, navigate to this URL to authenticate:", "", page.absoluteString])
        defer { cli.remove() }
        let browser = BrowserLog()
        let store = try await running([CodexUsageSource(executable: cli.executable, environment: cli.environment)], browser: browser)
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.codex)
        store.signIn(row)
        try await until { store.signIns[row] == .waiting(page: page) }
        #expect(browser.pages == [])
        store.openSignInPage(row)
        #expect(browser.pages == [page])
        store.cancelSignIn(row)
        try await until { store.signIns[row] == .cancelled }
    }

    @Test("A page on another host is never shown or opened, and the wait keeps today's words")
    func foreignPageIgnored() async throws {
        let cli = try PrintingCLI("codex", stderr: ["Navigate to this URL to authenticate:", "  https://auth.openai.com.example.com/oauth/authorize?state=fixture"])
        defer { cli.remove() }
        let browser = BrowserLog()
        let store = try await running([CodexUsageSource(executable: cli.executable, environment: cli.environment)], browser: browser)
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.codex)
        store.signIn(row)
        _ = try await cli.started()
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.signIns[row] == .waiting(page: nil))
        #expect(browser.pages == [])
        store.openSignInPage(row)
        #expect(browser.pages == [])
        #expect(AccountRecovery.copy(provider: .codex, failure: .signedOut, signIn: store.signIns[row], method: store.signInMethod(row), hasLocalHistory: false)
                == waiting)
        store.cancelSignIn(row)
        try await until { store.signIns[row] == .cancelled }
    }

    @Test("A row whose sign-in the app can't run offers none and starts nothing, and with no tabs the block, not the footer, says signed out")
    func noSignIn() async throws {
        let store = try await running([OutsideAccount()])
        defer { Task { await store.sampler.stop() } }
        let model = ProviderModel.build(.grok, store: store)
        #expect(model.phase == .failed(.signedOut))
        #expect(DetailView.shape(model) == nil)
        #expect(PanelFooter.detailStatus(model, refreshing: false, now: Date()) == .init(text: "Not updated yet"))
        #expect(!store.canSignIn(.provider(.grok)))
        #expect(store.signIn(.provider(.grok)) == nil)
        #expect(store.signIns[.provider(.grok)] == nil)
    }

    @Test("Antigravity is read on demand, yet a finished sign-in reads it once at once, and its Google page is offered, never opened")
    func antigravityReadsAfterSignIn() async throws {
        let agy = try FixtureAgy(login: FixtureAgy.signsIn)
        defer { agy.remove() }
        let browser = BrowserLog()
        let store = try await running([agy.source], browser: browser)
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.antigravity)
        #expect(!store.readsOnItsOwn(.antigravity, sourceID: agy.source.sourceID))
        #expect(ProviderModel.build(.antigravity, store: store).phase == .failed(.signedOut))
        store.signIn(row)
        try await until { store.signIns[row] == nil && !ProviderModel.build(.antigravity, store: store).allowances.isEmpty }
        #expect(ProviderModel.build(.antigravity, store: store).allowances.map(\.percentLeft) == [75])
        #expect(browser.pages == [])
        #expect(try agy.runs() == [
            "usage --json | AGY_CLI_DISABLE_AUTO_UPDATE=true",
            "login | AGY_CLI_DISABLE_AUTO_UPDATE=true",
            "usage --json | AGY_CLI_DISABLE_AUTO_UPDATE=true",
        ])
    }

    @Test("Cancel stops agy login with SIGTERM, and its \"login cancelled\" exit reads as cancelled, not failed")
    func antigravityCancel() async throws {
        let agy = try FixtureAgy(login: FixtureAgy.waits)
        defer { agy.remove() }
        let store = try await running([agy.source])
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.antigravity)
        let signIn = store.signIn(row)
        let pid = try await agy.started()
        try await until { store.signIns[row] == .waiting(page: antigravityPage) }
        store.cancelSignIn(row)
        #expect(await signIn?.value == .cancelled)
        #expect(store.signIns[row] == .cancelled)
        #expect(!isRunning(pid))
        #expect(try agy.runs() == [
            "usage --json | AGY_CLI_DISABLE_AUTO_UPDATE=true",
            "login | AGY_CLI_DISABLE_AUTO_UPDATE=true",
            "cancelled",
            "usage --json | AGY_CLI_DISABLE_AUTO_UPDATE=true",
        ])
        #expect(ProviderModel.build(.antigravity, store: store).phase == .failed(.signedOut))
    }

    @Test("A Cancel that lands after agy saved its login reads Antigravity once, so its limits replace the cancelled sign-in")
    func antigravityCancelAfterLogin() async throws {
        let agy = try FixtureAgy(login: FixtureAgy.savesThenWaits)
        defer { agy.remove() }
        let store = try await running([agy.source])
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.antigravity)
        let signIn = store.signIn(row)
        _ = try await agy.started()
        try await until { store.signIns[row] == .waiting(page: antigravityPage) }
        store.cancelSignIn(row)
        #expect(await signIn?.value == .cancelled)
        try await until { store.signIns[row] == nil && !ProviderModel.build(.antigravity, store: store).allowances.isEmpty }
        #expect(ProviderModel.build(.antigravity, store: store).allowances.map(\.percentLeft) == [75])
    }

    @Test("An agy too old to sign in ends the sign-in as needing an update")
    func antigravityTooOld() async throws {
        let agy = try FixtureAgy(login: FixtureAgy.tooOld)
        defer { agy.remove() }
        let store = try await running([agy.source])
        defer { Task { await store.sampler.stop() } }
        let row = RowID.provider(.antigravity)
        store.signIn(row)
        try await until { store.signIns[row] == .failed(.needsUpdate) }
        #expect(AccountRecovery.copy(ProviderModel.build(.antigravity, store: store), failure: .signedOut, store: store).detail?.plain
                == "Signing in here needs Antigravity CLI 1.5.28 or later. Run agy update in \(store.terminal.displayName) first.")
    }

    @Test("Refresh never starts a sign-in")
    func refreshNeverSignsIn() async throws {
        let login = Login()
        let store = try await running([Account(.codex, login: login), OutsideAccount()])
        defer { Task { await store.sampler.stop() } }
        let reads = login.reads
        store.refresh()
        try await until { login.reads > reads && !store.refreshing }
        #expect(login.attempts == 0)
        #expect(store.signIns.isEmpty)
    }
}
