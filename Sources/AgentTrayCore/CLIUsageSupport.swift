import Foundation
import CoreFoundation

enum CLIFileFailure: Error { case notFound }

struct CLIRuntime: Sendable {
    var read: @Sendable (URL) throws -> Data = { try CLIUsageSupport.read($0) }
    var run: @Sendable (URL, [String], [String: String]) async throws -> ProcessResult = {
        try await ProcessRunner.run(executable: $0, arguments: $1, environment: $2, timeout: 20, outputLimitBytes: 2 * 1_024 * 1_024)
    }
    var exchange: @Sendable (URL, [String], Data, [String: String], @escaping ProcessRunner.ExchangeHandler) async throws -> ProcessResult = {
        try await ProcessRunner.exchange(executable: $0, arguments: $1, initialInput: $2, environment: $3,
                                         timeout: 30, outputLimitBytes: 4 * 1_024 * 1_024, onLine: $4)
    }
    /// A browser sign-in can take minutes. Stdin stays open, and gets only what `input` sends, such as a code you
    /// pasted, or closes at once without one. Each line of stdout and stderr goes to the handler, since either can hold
    /// the sign-in URL
    var signIn: @Sendable (URL, [String], [String: String], ProcessInput?, @escaping ProcessRunner.LineHandler) async throws -> ProcessResult = { executable, arguments, environment, input, line in
        try await ProcessRunner.exchange(executable: executable, arguments: arguments, environment: environment, timeout: 600,
                                         outputLimitBytes: 256 * 1_024, input: input, closesInput: input == nil, onErrorLine: line) { output in
            line(output)
            return ProcessExchangeStep()
        }
    }
}

enum CLIUsageSupport {
    static func utilityScan<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceFailure.invalidResponse
        }
        return value
    }

    static func line(_ value: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data()
        data.append(10)
        return data
    }

    static func read(_ url: URL, limit: Int = 1_024 * 1_024) throws -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw SourceFailure.invalidResponse }
            return data
        } catch let failure as SourceFailure { throw failure }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw CLIFileFailure.notFound
        }
        catch { throw SourceFailure.unavailable }
    }

    static func executable(_ name: String, explicit: URL?, environment: [String: String]) throws -> URL {
        if let explicit {
            guard FileManager.default.isExecutableFile(atPath: explicit.path) else { throw SourceFailure.notInstalled }
            return explicit
        }
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? FileManager.default.homeDirectoryForCurrentUser
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        if let found = search(name, in: path + installFolders(home: home)) ?? nodeVersions(name, home: home) { return found }
        // A GUI app starts with launchd's PATH, not the one the user's shell builds, so the login shell is asked once
        if let shellPath = LoginShellPath.shared.path(environment: environment),
           let found = search(name, in: shellPath.split(separator: ":").map(String.init)) {
            return found
        }
        throw SourceFailure.notInstalled
    }

    /// Where the official installers and the common Node version managers put a CLI. Claude Code's native installer uses
    /// ~/.local/bin, older installs ~/.claude/local, and the Grok installer ~/.grok/bin
    static func installFolders(home: URL) -> [String] {
        [".local/bin", ".grok/bin", ".claude/local", ".claude/bin", ".volta/bin", ".bun/bin", "Library/pnpm", ".npm-global/bin",
         ".local/share/mise/shims", ".asdf/shims"].map { home.appendingPathComponent($0).path }
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    }

    private static func search(_ name: String, in directories: [String]) -> URL? {
        for directory in directories where directory.hasPrefix("/") {
            let path = URL(fileURLWithPath: directory).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path.path) { return name == "codex" ? nativeCodex(path) ?? path : path }
        }
        return nil
    }

    /// An npm install under nvm, newest Node first
    private static func nodeVersions(_ name: String, home: URL) -> URL? {
        let versions = home.appendingPathComponent(".nvm/versions/node")
        let entries = (try? FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? []
        guard entries.count <= 256 else { return nil }
        let ordered = entries.filter { $0.lastPathComponent.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
        return search(name, in: ordered.map { $0.appendingPathComponent("bin").path })
    }

    private static func nativeCodex(_ wrapper: URL) -> URL? {
        let script = wrapper.resolvingSymlinksInPath()
        guard script.lastPathComponent == "codex.js", script.deletingLastPathComponent().lastPathComponent == "bin" else { return nil }
        let package = script.deletingLastPathComponent().deletingLastPathComponent()
        guard package.lastPathComponent == "codex", package.deletingLastPathComponent().lastPathComponent == "@openai" else { return nil }
        #if arch(arm64)
        let platform = "codex-darwin-arm64", triple = "aarch64-apple-darwin"
        #else
        let platform = "codex-darwin-x64", triple = "x86_64-apple-darwin"
        #endif
        let candidates = [package.appendingPathComponent("node_modules/@openai/\(platform)/vendor"),
                          package.deletingLastPathComponent().appendingPathComponent("\(platform)/vendor"),
                          package.appendingPathComponent("vendor")]
        return candidates.map { $0.appendingPathComponent("\(triple)/bin/codex") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// What a spawned CLI may take from the app's own environment: where to find programs, files, and temporary space,
    /// its locale, and the proxy and certificate settings it needs to reach its service. API keys, tokens, and anything
    /// else that picks a login stay out. `ALL_PROXY` and `CODEX_CA_CERTIFICATE` are Codex's own
    static let baseChildKeys: Set<String> = ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES",
                                             "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY",
                                             "https_proxy", "http_proxy", "no_proxy", "all_proxy",
                                             "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE", "NODE_EXTRA_CA_CERTS", "CODEX_CA_CERTIFICATE"]

    /// The operational part of `environment`, then `selection`, which alone picks the login. `USER` names the login
    /// user rather than passing the inherited value through. Claude Code selects its keychain item by `$USER` and
    /// reads as signed out without it
    static func childEnvironment(_ environment: [String: String], selection: LoginSelection = LoginSelection(variables: [])) -> [String: String] {
        var child = selection.applied(to: environment.filter { baseChildKeys.contains($0.key) })
        child["USER"] = NSUserName()
        return child
    }

    static func codexEnvironment(executable: URL, environment: [String: String], selection: LoginSelection) -> [String: String] {
        var child = childEnvironment(environment, selection: selection)
        let script = executable.resolvingSymlinksInPath()
        guard script.lastPathComponent == "codex.js" else { return child }
        let directory = executable.deletingLastPathComponent()
        guard FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("node").path) else { return child }
        child["PATH"] = directory.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        return child
    }

    /// The `HOME` the CLI reads, else this user's
    static func userHome(_ environment: [String: String]) -> URL {
        environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// The CLI's home folder: `key`'s value when it is set, else `folder` under HOME. A CLI with no override passes nil
    static func home(_ environment: [String: String], key: String?, folder: String) -> URL {
        let base = userHome(environment)
        let path = key.flatMap { environment[$0] }.flatMap { $0.isEmpty ? nil : $0 }
        return (path.map { URL(fileURLWithPath: $0, relativeTo: base) } ?? base.appendingPathComponent(folder))
            .standardizedFileURL.resolvingSymlinksInPath()
    }

    static func supportedHome(_ environment: [String: String], key: String?) -> Bool {
        (key.flatMap { environment[$0] }.map { $0.hasPrefix("/") } ?? true) &&
        (environment["HOME"].map { $0.hasPrefix("/") } ?? true)
    }

    static func connection(provider: MeterProvider, home: URL, local: Bool) -> ProviderConnection {
        ProviderConnection(id: UsageScope.identity([provider.rawValue, home.path, local ? "local" : "account"]),
                           provider: provider, title: provider.displayName, subtitle: local ? "This machine" : "Account")
    }

    static func sanitized<T>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch is CancellationError { throw CancellationError() }
        catch let failure as SourceFailure { throw failure }
        catch let failure as ProcessRunnerError {
            switch failure {
            case .timedOut: throw SourceFailure.timedOut
            case .outputLimitExceeded, .inputLimitExceeded: throw SourceFailure.invalidResponse
            default: throw SourceFailure.unavailable
            }
        }
        catch { throw SourceFailure.unavailable }
    }

    /// Runs a CLI's browser sign-in until the CLI exits, reporting to `session` the first sign-in page its output names
    /// on the command's page hosts, and each line holding `codeRejection`. Exit 0 only means it finished; the next
    /// collection decides whether the account is readable. A failed exit after a line holding `tooOld` means the CLI
    /// predates its login command, so it is `.outdated`. `closesInput` gives the CLI no stdin, so it never waits on one
    static func signIn(_ command: SignInCommand, executable: URL, environment: [String: String], runtime: CLIRuntime,
                       session: SignInSession, codeRejection: String? = nil, tooOld: String? = nil, closesInput: Bool = false) async throws {
        try await sanitized {
            let output = SignInOutput(command.page, codeRejection: codeRejection, tooOld: tooOld, report: session.report)
            let result = try await runtime.signIn(executable, command.arguments, environment, closesInput ? nil : session.input) { output.read($0) }
            guard !result.timedOut else { throw SourceFailure.timedOut }
            guard result.exitCode == 0 else { throw output.sawTooOld ? SourceFailure.outdated : SourceFailure.unavailable }
        }
    }

    /// Reads a sign-in CLI's output for the first sign-in page, once, for each line turning down a code, and for a line
    /// saying the CLI is too old. Lines from both streams arrive on the runner's worker
    private final class SignInOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var pageFound = false
        private var tooOldFound = false
        private let page: SignInPage
        private let codeRejection: String?
        private let tooOld: String?
        private let report: @Sendable (SignInEvent) -> Void

        init(_ page: SignInPage, codeRejection: String?, tooOld: String?, report: @escaping @Sendable (SignInEvent) -> Void) {
            self.page = page; self.codeRejection = codeRejection; self.tooOld = tooOld; self.report = report
        }

        var sawTooOld: Bool { lock.withLock { tooOldFound } }

        func read(_ line: Data) {
            let text = String(decoding: line, as: UTF8.self)
            lock.lock()
            defer { lock.unlock() }
            if let tooOld, text.contains(tooOld) { tooOldFound = true }
            if let codeRejection, text.contains(codeRejection) {
                report(.codeRejected)
            } else if !pageFound, let url = page.url(in: text) {
                pageFound = true
                report(.page(url))
            }
        }
    }

    static func successful(_ result: ProcessResult) throws -> Data {
        guard !result.timedOut else { throw SourceFailure.timedOut }
        guard result.exitCode == 0 else { throw SourceFailure.unavailable }
        return result.standardOutput
    }

    static func jwtClaims(_ raw: String) throws -> [String: Any] {
        let components = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3 else { throw SourceFailure.invalidResponse }
        var encoded = String(components[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded) else { throw SourceFailure.invalidResponse }
        return try object(data)
    }

    static func string(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
        return number.doubleValue
    }

    static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        if let exact = Int64(number.stringValue), exact >= 0 { return exact }
        let floating = number.doubleValue
        guard floating.isFinite, floating >= 0, floating.rounded(.towardZero) == floating, floating < 9_007_199_254_740_992 else { return nil }
        return Int64(floating)
    }

    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        if let parsed = parseISO8601(text) { return parsed }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// Thread-safe, zero-allocation fast path for Gregorian RFC 3339 timestamps (`YYYY-MM-DDTHH:MM:SS[.fff...](Z|±HH:MM)`),
    /// matching Foundation's millisecond truncation. Returns nil on any unusual format so callers fall back to `ISO8601DateFormatter`
    static func parseISO8601(_ text: String) -> Date? {
        let bytes = text.utf8
        return bytes.withContiguousStorageIfAvailable { buf -> Date? in
            let count = buf.count
            guard count >= 20 else { return nil }
            @inline(__always) func digit(_ index: Int) -> Int? {
                let b = buf[index]
                guard b >= 48 && b <= 57 else { return nil }
                return Int(b - 48)
            }
            @inline(__always) func two(_ index: Int) -> Int? {
                guard let a = digit(index), let b = digit(index + 1) else { return nil }
                return a * 10 + b
            }
            guard let y0 = two(0), let y1 = two(2), buf[4] == 45,
                  let month = two(5), buf[7] == 45,
                  let day = two(8), buf[10] == 84, // 'T'
                  let hour = two(11), buf[13] == 58,
                  let minute = two(14), buf[16] == 58,
                  let second = two(17) else { return nil }
            let year = y0 * 100 + y1
            guard year >= 1600, month >= 1 && month <= 12, hour <= 23, minute <= 59, second <= 59 else { return nil }
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            let maxDay: Int
            switch month {
            case 2: maxDay = isLeap ? 29 : 28
            case 4, 6, 9, 11: maxDay = 30
            default: maxDay = 31
            }
            guard day >= 1 && day <= maxDay else { return nil }
            var i = 19
            var fraction: Double = 0
            if i < count, buf[i] == 46 { // '.'
                i += 1
                var fracDigits = 0
                var scale: Double = 1
                var accum: Int64 = 0
                while i < count, let d = digit(i) {
                    if fracDigits < 3 {
                        accum = accum * 10 + Int64(d)
                        scale *= 10
                    }
                    fracDigits += 1
                    i += 1
                }
                guard fracDigits > 0 else { return nil }
                fraction = Double(accum) / scale
            }
            guard i < count else { return nil }
            let tzOffset: Int
            let tzMarker = buf[i]
            if tzMarker == 90 { // 'Z'
                guard i + 1 == count else { return nil }
                tzOffset = 0
            } else if tzMarker == 43 || tzMarker == 45 { // '+' or '-'
                guard i + 6 == count, buf[i + 3] == 58,
                      let tzHour = two(i + 1), let tzMin = two(i + 4),
                      tzHour <= 23, tzMin <= 59 else { return nil }
                let sign = tzMarker == 43 ? 1 : -1
                tzOffset = sign * (tzHour * 3_600 + tzMin * 60)
            } else {
                return nil
            }
            // Howard Hinnant's Gregorian civil-to-days-since-epoch formula
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let m = month > 2 ? month - 3 : month + 9
            let doy = (153 * m + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = Int64(era * 146_097 + doe - 719_468)
            let wholeSeconds = days * 86_400 + Int64(hour * 3_600 + minute * 60 + second - tzOffset)
            return Date(timeIntervalSince1970: Double(wholeSeconds) + fraction)
        } ?? nil
    }

    static func key(_ provider: MeterProvider, _ scope: UsageScope, _ name: String) -> MetricKey {
        MetricKey(provider: provider, scopeID: scope.id, metric: name)
    }

    static func allowance(provider: MeterProvider, scope: UsageScope, metric: String, label: String,
                          percent: Any?, reset: Date?, minutes: Int?, now: Date) -> MetricUpdate {
        let key = key(provider, scope, metric)
        guard let percent = number(percent), let allowance = try? Allowance(usedPercent: percent, resetsAt: reset, windowMinutes: minutes) else {
            return .unavailable(key, .invalidResponse)
        }
        return .reported(MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: now))
    }

    static func providerDay(_ text: String) throws -> UsagePeriod {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard text.count == 10, let start = formatter.date(from: text), formatter.string(from: start) == text else {
            throw SourceFailure.invalidResponse
        }
        return try UsagePeriod(start: start, end: start.addingTimeInterval(86_400), timeZoneID: "UTC")
    }
}

// The worker and collector share only a lock-protected reference; wire data never leaves this boundary
final class CLIProtocolExchange: @unchecked Sendable {
    /// Claude Code's stream-json control requests, Codex's app-server JSON-RPC, and the Agent Client Protocol JSON-RPC
    /// that `grok agent stdio` speaks
    enum ProtocolKind { case claude, codex, acp }
    struct Request { let id: String; let method: String; let parameters: [String: Any] }
    private let lock = NSLock()
    private let kind: ProtocolKind
    private var requests: [Request]
    private let nextRequests: (@Sendable (String, Data?) throws -> [Request]?)?
    private let keepAlive: Bool
    private var index = -1
    private var responses: [String: Data] = [:]
    private var failures: [String: SourceFailure] = [:]
    private var errorData: [String: String] = [:]
    private var protocolFailure: SourceFailure?

    init(kind: ProtocolKind, requests: [Request], keepAlive: Bool = false,
         nextRequests: (@Sendable (String, Data?) throws -> [Request]?)? = nil) {
        self.kind = kind; self.requests = requests; self.keepAlive = keepAlive
        self.nextRequests = nextRequests
    }

    var initialInput: Data {
        switch kind {
        case .claude:
            return CLIUsageSupport.line(["type": "control_request", "request_id": "init", "request": ["subtype": "initialize"]])
        case .codex:
            return CLIUsageSupport.line(["id": "init", "method": "initialize", "params": [
                "clientInfo": ["name": "agent_meter", "version": "0.1"], "capabilities": ["experimentalApi": true]
            ]])
        case .acp:
            return CLIUsageSupport.line(["jsonrpc": "2.0", "id": "init", "method": "initialize",
                                         "params": ["protocolVersion": 1, "clientCapabilities": [String: Any]()]])
        }
    }

    func receive(_ line: Data) -> ProcessExchangeStep {
        lock.lock(); defer { lock.unlock() }
        guard let outer = try? CLIUsageSupport.object(line) else { return ProcessExchangeStep() }
        let envelope: [String: Any]
        let id: String?
        switch kind {
        case .claude:
            guard outer["type"] as? String == "control_response", let response = outer["response"] as? [String: Any] else {
                return ProcessExchangeStep()
            }
            envelope = response; id = response["request_id"] as? String
        case .codex, .acp: envelope = outer; id = outer["id"] as? String
        }
        guard index < requests.count else { return ProcessExchangeStep() }
        let expected = index == -1 ? "init" : requests[index].id
        guard id == expected else { return ProcessExchangeStep() }
        let payload = envelope[kind == .claude ? "response" : "result"] as? [String: Any]
        if envelope["error"] != nil || envelope["subtype"] as? String == "error" || payload == nil {
            if index == -1 { protocolFailure = .invalidResponse; return ProcessExchangeStep(finished: true) }
            // ACP's `auth_required` is -32000. Grok answers it for no login, and for one billing won't take, and only
            // its `data` tells them apart
            let error = envelope["error"] as? [String: Any]
            failures[expected] = kind == .acp && error?["code"] as? Int == -32000 ? .signedOut : .unavailable
            errorData[expected] = error?["data"] as? String
        } else if let payload {
            responses[expected] = try? JSONSerialization.data(withJSONObject: payload)
        }
        do {
            if let next = try nextRequests?(expected, responses[expected]) {
                requests = next
                index = -1
            }
        } catch {
            protocolFailure = error as? SourceFailure ?? .unavailable
            return ProcessExchangeStep(finished: true)
        }
        index += 1
        guard index < requests.count else { return ProcessExchangeStep(finished: !keepAlive) }
        let request = requests[index]
        var inputs: [Data] = []
        if expected == "init", kind == .codex { inputs.append(CLIUsageSupport.line(["method": "initialized"])) }
        switch kind {
        case .claude:
            inputs.append(CLIUsageSupport.line(["type": "control_request", "request_id": request.id,
                                                "request": request.parameters.merging(["subtype": request.method]) { _, new in new }]))
        case .codex:
            inputs.append(CLIUsageSupport.line(["id": request.id, "method": request.method, "params": request.parameters]))
        case .acp:
            inputs.append(CLIUsageSupport.line(["jsonrpc": "2.0", "id": request.id, "method": request.method, "params": request.parameters]))
        }
        return ProcessExchangeStep(input: inputs)
    }

    /// The string a request's JSON-RPC error carried as its `data`
    func errorData(_ id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return errorData[id]
    }

    func response(_ id: String, process: ProcessResult) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if let protocolFailure { throw protocolFailure }
        if let data = responses[id] { return data }
        if let failure = failures[id] { throw failure }
        if process.timedOut { throw SourceFailure.timedOut }
        throw SourceFailure.invalidResponse
    }
}

/// The PATH the user's login shell builds, asked for once per launch. Version managers such as nvm, fnm, and mise only
/// put a CLI on PATH from shell startup files, which a GUI app never runs. The answer is bounded by `timeout`, since a
/// slow startup file must not hold up a read, and a failed or timed-out probe is not retried until the app restarts
final class LoginShellPath: @unchecked Sendable {
    static let shared = LoginShellPath()
    static let timeout: TimeInterval = 5
    private static let marker = "__AGENT_TRAY_PATH__"

    private let lock = NSLock()
    private var answered = false
    private var cached: String?

    /// Only an app with a real login shell asks; an environment without `SHELL`, as tests pass, never runs one
    func path(environment: [String: String]) -> String? {
        guard let shell = environment["SHELL"], shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else { return nil }
        return lock.withLock {
            if !answered {
                cached = Self.probe(shell: URL(fileURLWithPath: shell), environment: environment, timeout: Self.timeout)
                answered = true
            }
            return cached
        }
    }

    /// Runs `shell -ilc` once and reads PATH from between two markers, so a startup file that prints anything else is
    /// ignored. The shell gets only what a CLI gets, so its startup files never see a credential the app inherited, plus
    /// `ZDOTDIR`, where zsh finds the startup files that set PATH. Oh My Zsh's update check is switched off, and stdin
    /// is closed so nothing can wait on input
    static func probe(shell: URL, environment: [String: String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = shell
        process.arguments = ["-ilc", "printf '\(marker)%s\(marker)' \"$PATH\""]
        var shellEnvironment = CLIUsageSupport.childEnvironment(environment)
        shellEnvironment["ZDOTDIR"] = environment["ZDOTDIR"]
        shellEnvironment["DISABLE_AUTO_UPDATE"] = "true"
        process.environment = shellEnvironment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let parts = text.components(separatedBy: marker)
        guard parts.count >= 3, !parts[1].isEmpty else { return nil }
        return parts[1]
    }
}
