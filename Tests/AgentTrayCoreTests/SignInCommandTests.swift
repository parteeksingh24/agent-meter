import Foundation
import Testing
@testable import AgentTrayCore

/// Fixture CLIs that record how they were run and exit. No real login runs: each fixture only appends its name,
/// arguments, and the environment a login could depend on to `runs.log`
private struct FixtureBin {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var bin: URL { home.appendingPathComponent("bin") }
    var log: URL { home.appendingPathComponent("runs.log") }

    init(_ names: [String], exitCode: Int32 = 0) throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in names { try write(bin.appendingPathComponent(name), as: name, exitCode: exitCode) }
    }

    func write(_ url: URL, as name: String, exitCode: Int32 = 0) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/bin/bash
        echo "\(name) $* | NO_OPEN_BROWSER=${NO_OPEN_BROWSER-unset} USER=$USER secret=${AGENT_TRAY_FIXTURE_SECRET-none} \
        GROK_HOME=${GROK_HOME-unset} XDG_DATA_HOME=${XDG_DATA_HOME-unset} AGENT_CLI_CREDENTIAL_STORE=${AGENT_CLI_CREDENTIAL_STORE-unset}" >> "\(log.path)"
        exit \(exitCode)
        """.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// The app's environment, with the variables a sign-in must not inherit
    var environment: [String: String] {
        ["PATH": bin.path, "HOME": home.path, "NO_OPEN_BROWSER": "1", "AGENT_TRAY_FIXTURE_SECRET": "leak",
         "GROK_HOME": home.appendingPathComponent(".grok").path, "XDG_DATA_HOME": home.appendingPathComponent("data").path,
         "AGENT_CLI_CREDENTIAL_STORE": "file"]
    }

    /// A fixture CLI that runs `body`, such as a login that prints its sign-in page
    func script(_ name: String, _ body: String) throws {
        let url = bin.appendingPathComponent(name)
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    func runs() throws -> [String] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

/// Runs a browser sign-in and returns every page it handed over
@discardableResult
private func run(_ method: SignInMethod?) async throws -> [URL] {
    guard case .browser(_, let run)? = method else { Issue.record("Expected a browser sign-in"); return [] }
    let pages = Pages()
    try await run(SignInSession { if case .page(let url) = $0 { pages.append(url) } })
    return pages.urls
}

private final class Pages: @unchecked Sendable {
    private let lock = NSLock()
    private var handed: [URL] = []
    func append(_ url: URL) { lock.lock(); handed.append(url); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return handed }
}

/// The manual URL Claude Code 2.1.299 prints after "If the browser didn't open, visit:", with its secrets replaced
private let claudePage = "https://claude.com/cai/oauth/authorize?code=true&client_id=fixture&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=user%3Ainference&code_challenge=fixture&code_challenge_method=S256&state=fixture"

/// The shortened manual URL Claude Code 2.1.337 prints in the same place, with its secrets replaced
private let claudeShortPage = "https://claude.ai/oauth/authorize?Bfixture-challenge&state=fixture"

/// Codex's authorize URL as `codex login` prints it, with its secrets replaced
private let codexPage = "https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=fixture&code_challenge=fixture&code_challenge_method=S256"

/// The authorize URL `grok login --oauth` prints under "Open this URL to sign in:", with its secrets replaced
private let grokPage = "https://auth.x.ai/authorize?response_type=code&client_id=fixture&redirect_uri=http%3A%2F%2F127.0.0.1%3A56121%2Fcallback&scope=openid&code_challenge=fixture&code_challenge_method=S256&state=fixture&nonce=fixture"

/// The accounts.google.com page `agy login` 1.5.29 prints without a terminal, with its secrets and its localhost port
/// replaced
private let antigravityPage = "https://accounts.google.com/o/oauth2/v2/auth?client_id=fixture&redirect_uri=http%3A%2F%2Flocalhost%3A0%2Foauth-callback&response_type=code&scope=openid&state=fixture&code_challenge=fixture&code_challenge_method=S256"

/// How a scripted sign-in was run
private final class Ran: @unchecked Sendable {
    struct Run { let executable: URL; let arguments: [String]; let environment: [String: String]; let closesInput: Bool }
    private let lock = NSLock()
    private var run: Run?
    func record(executable: URL, arguments: [String], environment: [String: String], closesInput: Bool) {
        lock.withLock { run = Run(executable: executable, arguments: arguments, environment: environment, closesInput: closesInput) }
    }
    var value: Run? { lock.withLock { run } }
}

@Suite("Provider sign-in commands")
struct SignInCommandTests {
    @Test("Each provider names its own CLI login")
    func commands() {
        let browser: [(any SignInSource, SignInCommand)] = [
            (ClaudeUsageSource(), SignInCommand(arguments: ["auth", "login", "--claudeai"], terminal: "claude auth login",
                                                page: .code(hosts: ["claude.com", "claude.ai"]))),
            (CodexUsageSource(), SignInCommand(arguments: ["login"], terminal: "codex login",
                                               page: .offered(hosts: ["auth.openai.com"]))),
            (GrokUsageSource(), SignInCommand(arguments: ["login", "--oauth"], terminal: "grok login --oauth",
                                              page: .offered(hosts: ["auth.x.ai", "accounts.x.ai"]))),
            (AntigravityUsageSource(), SignInCommand(arguments: ["login"], terminal: "agy login",
                                                     page: .offered(hosts: ["accounts.google.com"]))),
        ]
        for (source, command) in browser {
            guard case .browser(let actual, _)? = source.signInMethod else { Issue.record("\(source.connection.provider) is not a browser sign-in"); continue }
            #expect(actual == command)
        }
    }

    @Test("Every provider signs in from its account source")
    func providersWithSignIn() {
        let providers = Set(ProviderSources.standard().compactMap { source in
            (source as? any SignInSource)?.signInMethod.map { _ in source.connection.provider }
        })
        #expect(providers == [.claude, .codex, .grok, .antigravity])
    }

    @Test("Antigravity runs agy login with stdin closed, no auto-update, and none of the app's secrets, and hands over the Google page it prints")
    func antigravitySignIn() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let ran = Ran()
        var runtime = CLIRuntime()
        runtime.run = { _, arguments, _ in Issue.record("Read with \(arguments)"); throw SourceFailure.unavailable }
        runtime.signIn = { executable, arguments, environment, input, line in
            ran.record(executable: executable, arguments: arguments, environment: environment, closesInput: input == nil)
            line(Data("Opening your browser to sign in…".utf8))
            line(Data("  \(antigravityPage)".utf8))
            return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
        }
        let source = AntigravityUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                            environment: ["HOME": home.path, "GEMINI_API_KEY": "leak", "NO_OPEN_BROWSER": "1"], runtime: runtime)
        #expect(try await run(source.signInMethod).map(\.absoluteString) == [antigravityPage])
        let login = try #require(ran.value)
        #expect(login.executable.path == "/usr/bin/true")
        #expect(login.arguments == ["login"])
        #expect(login.closesInput)
        #expect(login.environment["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true")
        #expect(login.environment["HOME"] == home.path)
        #expect(login.environment["GEMINI_API_KEY"] == nil)
        #expect(login.environment["NO_OPEN_BROWSER"] == nil)
    }

    @Test("Antigravity's page is on accounts.google.com only, never another Google host or its localhost redirect")
    func antigravityPageHosts() {
        let page = AntigravityUsageSource.signInCommand.page
        #expect(page.url(in: antigravityPage)?.absoluteString == antigravityPage)
        #expect(page.url(in: "https://accounts.google.com.example.com/o/oauth2/v2/auth") == nil)
        #expect(page.url(in: "https://antigravity.google/docs/getting-started") == nil)
        #expect(page.url(in: "https://myaccount.google.com/permissions") == nil)
        #expect(page.url(in: "http://localhost:0/oauth-callback?code=fixture") == nil)
    }

    @Test("An agy too old for login says so, from what it prints, while any other failed login is unavailable")
    func antigravityTooOld() async throws {
        func signIn(exit: Int32, _ lines: [String]) async throws {
            var runtime = CLIRuntime()
            runtime.signIn = { _, _, _, _, line in
                lines.forEach { line(Data($0.utf8)) }
                return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: exit, timedOut: false)
            }
            try await run(AntigravityUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime).signInMethod)
        }
        // 1.5.27, measured: exit 2 with this on stderr
        await #expect(throws: SourceFailure.outdated) { try await signIn(exit: 2, [#"Error: unexpected argument "login"."#]) }
        // 1.5.29 stopped by SIGTERM
        await #expect(throws: SourceFailure.unavailable) { try await signIn(exit: 1, ["Error: login cancelled"]) }
        await #expect(throws: SourceFailure.unavailable) { try await signIn(exit: 1, ["Error: network unreachable"]) }
        // Exit 0 finished, whatever it printed
        try await signIn(exit: 0, [#"unexpected argument "login""#])
    }

    @Test("Codex's failed login stays unavailable even when it prints what an old agy does")
    func codexNeverTooOld() async throws {
        let fixture = try FixtureBin([])
        defer { fixture.remove() }
        try fixture.script("codex", #"echo 'error: unexpected argument "login" found' >&2; exit 2"#)
        await #expect(throws: SourceFailure.unavailable) { try await run(CodexUsageSource(environment: fixture.environment).signInMethod) }
    }

    @Test("Grok runs grok login --oauth with stdin closed and its own home, hands over the page it prints to stderr, and nothing else it prints")
    func grokSignIn() async throws {
        let fixture = try FixtureBin([])
        defer { fixture.remove() }
        try fixture.script("grok", """
        echo "grok $* | GROK_HOME=${GROK_HOME-unset} GROK_AUTH_PATH=${GROK_AUTH_PATH-unset} secret=${AGENT_TRAY_FIXTURE_SECRET-none}" >> "\(fixture.log.path)"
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
        read -r -t 2 line; echo "stdin read $?" >> "\(fixture.log.path)"
        printf '\nSigning in with Grok...\n\nOpen this URL to sign in:\n  %s\n' '\(grokPage)' >&2
        printf 'Signed in as fixture@example.invalid\n' >&2
        """)
        var environment = fixture.environment
        environment["GROK_AUTH_PATH"] = fixture.home.appendingPathComponent("shared/auth.json").path
        let pages = try await run(GrokUsageSource(environment: environment).signInMethod)
        #expect(pages.map(\.absoluteString) == [grokPage])
        // The agent first confirms no one is signed in. `read` answers 1 at end of input. An open stdin would leave it
        // waiting out its timeout instead
        #expect(try fixture.runs() == [
            "grok agent --no-leader stdio | GROK_HOME=\(fixture.home.appendingPathComponent(".grok").path) GROK_AUTH_PATH=unset secret=none",
            "grok login --oauth | GROK_HOME=\(fixture.home.appendingPathComponent(".grok").path) GROK_AUTH_PATH=unset secret=none",
            "stdin read 1",
        ])
    }

    @Test("Grok's page is on xAI's sign-in hosts only")
    func grokPageHosts() {
        let page = GrokUsageSource().signInMethod?.command.page ?? .notOffered
        #expect(page.url(in: "  \(grokPage)")?.absoluteString == grokPage)
        #expect(page.url(in: "  https://accounts.x.ai/oauth2/authorize?client_id=fixture")?.host == "accounts.x.ai")
        #expect(page.url(in: "  http://auth.x.ai/authorize?client_id=fixture") == nil)
        #expect(page.url(in: "  https://auth.x.ai.example.com/authorize") == nil)
        #expect(page.url(in: "Listening on http://127.0.0.1:56121/callback") == nil)
    }

    @Test("Codex runs its login as the login user, without the app's browser opt-out or secrets")
    func browserSignInsRun() async throws {
        let fixture = try FixtureBin(["codex"])
        defer { fixture.remove() }
        try await run(CodexUsageSource(environment: fixture.environment).signInMethod)
        #expect(try fixture.runs() == [
            "codex login | NO_OPEN_BROWSER=unset USER=\(NSUserName()) secret=none GROK_HOME=unset XDG_DATA_HOME=unset AGENT_CLI_CREDENTIAL_STORE=unset",
        ])
    }

    @Test("Codex hands over the page it prints to stderr, once, however often it prints it")
    func stderrPage() async throws {
        let fixture = try FixtureBin([])
        defer { fixture.remove() }
        try fixture.script("codex", """
        printf 'If your browser did not open, navigate to this URL to authenticate:\\n  %s\\n' '\(codexPage)' >&2
        printf '  %s\\n' '\(codexPage)&again=1' >&2
        """)
        let pages = try await run(CodexUsageSource(environment: fixture.environment).signInMethod)
        #expect(pages.map(\.absoluteString) == [codexPage])
    }

    @Test("A page printed to stdout counts as well")
    func stdoutPage() async throws {
        let fixture = try FixtureBin([])
        defer { fixture.remove() }
        try fixture.script("codex", """
        echo 'If your browser did not open, navigate to this URL to authenticate:'
        echo 'https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture'
        """)
        let pages = try await run(CodexUsageSource(environment: fixture.environment).signInMethod)
        #expect(pages.map(\.absoluteString) == ["https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture"])
    }

    @Test("A URL off the provider's sign-in host is never handed over, even before the real page")
    func disallowedHosts() async throws {
        let fixture = try FixtureBin([])
        defer { fixture.remove() }
        try fixture.script("codex", """
        echo 'Navigate to this URL: https://auth.openai.com.example.com/oauth/authorize' >&2
        echo 'https://auth.openai.com@example.com/oauth/authorize https://example.com/?next=https://auth.openai.com/' >&2
        echo 'http://auth.openai.com/oauth/authorize https://auth.openai.com:8443/oauth/authorize https://user@auth.openai.com/' >&2
        echo '  \(codexPage)' >&2
        """)
        let pages = try await run(CodexUsageSource(environment: fixture.environment).signInMethod)
        #expect(pages.map(\.absoluteString) == [codexPage])

        try fixture.script("codex", "echo 'Navigate to this URL: https://example.com/oauth/authorize' >&2")
        #expect(try await run(CodexUsageSource(environment: fixture.environment).signInMethod) == [])
    }

    @Test("A page ends where its URL does, and a CLI with no offered page hands over none")
    func pageBounds() {
        let page = SignInPage.offered(hosts: ["auth.openai.com"])
        #expect(page.url(in: "\u{1B}[4mhttps://auth.openai.com/oauth/authorize?a=1\u{1B}[0m")?.absoluteString
                == "https://auth.openai.com/oauth/authorize?a=1")
        #expect(page.url(in: "visit <https://auth.openai.com/x?y=z> to sign in")?.absoluteString == "https://auth.openai.com/x?y=z")
        #expect(page.url(in: "HTTPS://Auth.OpenAI.com/x")?.absoluteString == "HTTPS://Auth.OpenAI.com/x")
        #expect(page.url(in: "no link here") == nil)
        #expect(SignInPage.notOffered.url(in: "https://claude.com/cai/oauth/authorize?code=true") == nil)
    }

    @Test("Claude's code page is the claude.com URL or the claude.ai short link it prints, never its callback, another Claude host, or localhost")
    func claudeCodePage() {
        let page = ClaudeUsageSource.signInCommand.page
        #expect(page.url(in: "If the browser didn't open, visit: \(claudePage)")?.absoluteString == claudePage)
        #expect(page.url(in: "\u{1B}]8;;\(claudeShortPage)\u{07}\(claudeShortPage)\u{1B}]8;;\u{07}")?.absoluteString == claudeShortPage)
        #expect(page.url(in: "https://code.claude.com/docs/en/authentication") == nil)
        #expect(page.url(in: "https://platform.claude.com/oauth/code/callback?code=fixture&state=fixture") == nil)
        #expect(page.url(in: "Listening on http://localhost:54545/callback") == nil)
    }

    @Test("A pasted code is one trimmed code#state, and only a code page takes one")
    func pastedCode() {
        let page = SignInPage.code(hosts: ["claude.com"])
        #expect(page.code(in: "  fixture-code#fixture-state\n") == "fixture-code#fixture-state")
        for malformed in ["no-hash", "a#b#c", "a#", "#b", "a#b\nc", "a b#c", "a#b\u{1B}c", "", " \n"] {
            #expect(page.code(in: malformed) == nil, "\(malformed.debugDescription)")
        }
        #expect(SignInPage.offered(hosts: ["claude.com"]).code(in: "fixture-code#fixture-state") == nil)
        #expect(SignInPage.notOffered.code(in: "fixture-code#fixture-state") == nil)
    }

    @Test("A login that exits with an error is unavailable, never a sign-in")
    func failedLogin() async throws {
        let fixture = try FixtureBin(["codex"], exitCode: 1)
        defer { fixture.remove() }
        await #expect(throws: SourceFailure.unavailable) { try await run(CodexUsageSource(environment: fixture.environment).signInMethod) }
    }
}
