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
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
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

struct LocalTokenEvent: Sendable {
    let id: String
    let timestamp: Date
    let tokens: TokenBreakdown
    /// As the transcript names it; nil or unlisted is unpriced
    var model: String? = nil
    var sessionID: String? = nil
    /// A session's running total at this event. The day's share is what it adds over the previous event
    var cumulative: TokenBreakdown? = nil
    var baseline = TokenBreakdown()
    /// True when `tokens` is a single API response, so per-request context-length tiers apply
    var perRequest = true
}

struct LocalTranscriptScan: Sendable {
    var events: [String: LocalTokenEvent] = [:]
    var complete = true
    /// Files modified before this instant were not listed, so earlier days are incomplete
    var since: Date
    /// Unread bytes can hold events up to this instant, so days starting at or before it are incomplete
    var unreadThrough: Date?
    /// Files with genuinely dropped usage records or unterminated lines were modified up to this instant
    var incompleteThrough: Date?
    /// True only when the pass consumed its byte budget and stopped with remaining files to backfill
    var budgetExhausted = false

    mutating func add(_ event: LocalTokenEvent) {
        // Assistant blocks and resumed session copies can contain the same completed usage
        if let existing = events[event.id] {
            if event.cumulative != nil, existing.timestamp <= event.timestamp { return }
            if event.cumulative == nil, existing.tokens.total >= event.tokens.total { return }
        }
        events[event.id] = event
    }

    /// The token series and its estimated cost at `pricing`'s list rates for `pricingProvider`, the models.dev id.
    /// Each day's cost record counts the tokens it could and could not price
    func batches(provider: MeterProvider, scope: UsageScope, sourceID: String, timeZoneID: String, now: Date,
                 pricedAs pricingProvider: String, pricing: ModelPricing = .bundled,
                 onUnpricedRealModels: ((Set<String>) -> Void)? = nil) throws -> [DailyBatch] {
        guard let zone = TimeZone(identifier: timeZoneID) else { throw UsageError.invalidPeriod }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        struct Day { var tokens: Decimal = 0; var cost: Decimal = 0; var priced: Decimal = 0; var unpriced: Decimal = 0 }
        var days: [Date: Day] = [:]
        var unpricedRealModels = Set<String>()

        func count(_ tokens: TokenBreakdown, model: String?, perRequest: Bool, at timestamp: Date) {
            let start = calendar.startOfDay(for: timestamp)
            let total = Decimal(tokens.total)
            days[start, default: Day()].tokens += total
            if let rates = model.flatMap({ pricing.rates(provider: pricingProvider, model: $0) }) {
                days[start]!.cost += rates.cost(tokens, perRequest: perRequest)
                days[start]!.priced += total
            } else {
                days[start]!.unpriced += total
                if pricing.isAvailable, total > 0, ModelPricing.isRealModel(model), let model {
                    unpricedRealModels.insert("\(pricingProvider):\(ModelPricing.normalize(model))")
                }
            }
        }
        for event in events.values where event.cumulative == nil {
            count(event.tokens, model: event.model, perRequest: event.perRequest, at: event.timestamp)
        }
        let sessions = Dictionary(grouping: events.values.filter { $0.sessionID != nil }, by: { $0.sessionID! })
        for completions in sessions.values {
            var previous = TokenBreakdown()
            for event in completions.sorted(by: { $0.cumulative!.total < $1.cumulative!.total }) {
                let cumulative = event.cumulative!
                count(cumulative.since(previous.union(event.baseline)), model: event.model, perRequest: event.perRequest, at: event.timestamp)
                previous = cumulative
            }
        }
        if !unpricedRealModels.isEmpty { onUnpricedRealModels?(unpricedRealModels) }
        // A covered day without events is a recorded zero; the coverage filter below still withholds unread days
        let calendarDays = try DailyQuery(from: since, through: now, timeZoneID: timeZoneID).periods
        let covered = calendarDays.filter { period in
            period.start >= since && (unreadThrough.map { period.start > $0 } ?? true)
        }
        let blockedThrough = [unreadThrough, incompleteThrough].compactMap { $0 }.max()
        func series(_ metric: SeriesMetric, _ title: String) -> SeriesDescriptor {
            SeriesDescriptor(key: SeriesKey(provider: provider, scopeID: scope.id, metric: metric, dataset: "local-transcripts", timeZoneID: timeZoneID),
                             scope: scope, sourceID: sourceID, title: title)
        }
        return [
            DailyBatch(series: series(.tokens(.inputOutputIncludingCache), "Tokens · This machine"),
                       records: covered.map { DailyRecord(period: $0, value: days[$0.start]?.tokens ?? 0, coverage: .partial) }, scanComplete: complete),
            DailyBatch(series: series(.estimatedCost(currency: "USD"), "Estimated cost · This machine"),
                       records: covered.compactMap { period in
                           let day = days[period.start] ?? Day()
                           guard pricing.isAvailable else { return nil }
                           // A day strictly after every genuinely incomplete file is complete on its own.
                           // Incomplete days withhold cost writes so they cannot replace a last-good estimate with a
                           // smaller partial total or plant a sticky $0 (0, 0) row
                           let dayComplete = complete || (blockedThrough.map { period.start > $0 } ?? false)
                           guard dayComplete else { return nil }
                           return DailyRecord(period: period, value: day.cost, coverage: .partial,
                                              pricing: PricingCoverage(pricedTokens: day.priced, unpricedTokens: day.unpriced))
                       }, scanComplete: complete),
        ]
    }
}

/// Parse progress per transcript. Transcripts are append-only, so an unchanged file is reused and a grown file resumes
final class LocalTranscriptCache<State>: @unchecked Sendable {
    struct Entry {
        let identifier: UInt64?
        var size = -1
        var modified = Date.distantPast
        var offset: UInt64 = 0
        /// Hash of the first `headLength` bytes when reading began, to tell a rewritten file from a grown one
        var headLength = 0
        var headHash: Int?
        var droppingLine = false
        var dropped = false
        var state: State
        var events: [LocalTokenEvent] = []
    }

    private let lock = NSLock()
    private var stored: [String: Entry] = [:]

    var entries: [String: Entry] {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

enum LocalTranscriptReader {
    static let passBudget = 1_024 * 1_024 * 1_024
    private static let readChunkSize = 512 * 1_024
    private static let fileLimit = 10_000
    private static let lineLimit = 1_024 * 1_024
    private static let oversizedPrefixLimit = 4_096

    private struct TranscriptFile { let url: URL; let identifier: UInt64?; let size: Int; let modified: Date }

    /// Start of the longest chart range, so every charted day can be fully covered
    static func window(now: Date, timeZoneID: String) throws -> Date {
        try DailyQuery.start(of: .longest, endDay: now, timeZoneID: timeZoneID)
    }

    /// Reads at most `budget` new bytes per pass, newest files first; later passes continue from the cache.
    /// `couldCarryUsage` classifies the prefix of an oversized (>1 MiB) line so huge non-usage lines (such as base64
    /// blobs or tool outputs) are skipped without marking the scan incomplete
    static func scan<State>(roots: [URL], since: Date, budget: Int = passBudget, cache: LocalTranscriptCache<State>, initial: State,
                            couldCarryUsage: (Data) -> Bool = { _ in true },
                            consume: (Data, inout State) -> LocalTokenEvent?) throws -> LocalTranscriptScan {
        var scan = LocalTranscriptScan(since: since)
        var files = try list(roots: roots, since: since, scan: &scan).sorted { $0.modified > $1.modified }
        if files.count > fileLimit {
            scan.complete = false
            scan.unreadThrough = files[fileLimit].modified
            files.removeLast(files.count - fileLimit)
        }
        let previous = cache.entries
        var current: [String: LocalTranscriptCache<State>.Entry] = [:]
        var remaining = budget
        for file in files {
            try Task.checkCancellation()
            var entry = previous[file.url.path].flatMap { $0.identifier == file.identifier && $0.offset <= UInt64(file.size) ? $0 : nil }
                ?? .init(identifier: file.identifier, state: initial)
            if entry.size != file.size || entry.modified != file.modified {
                // An append grows the file and keeps its first bytes. A new date at the same size, or changed first
                // bytes, is a rewrite in place, so the cached offset and events no longer describe the file
                if entry.offset > 0, entry.size == file.size || head(file.url, length: entry.headLength) != entry.headHash {
                    entry = .init(identifier: file.identifier, state: initial)
                }
                if entry.offset == 0 {
                    entry.headLength = min(file.size, 4_096)
                    entry.headHash = head(file.url, length: entry.headLength)
                }
                if try read(file, into: &entry, remaining: &remaining, couldCarryUsage: couldCarryUsage, consume: consume) {
                    entry.size = file.size; entry.modified = file.modified
                } else {
                    scan.complete = false
                    scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, file.modified)
                    if remaining == 0 && remaining < budget { scan.budgetExhausted = true }
                }
            }
            // A dropped relevant record or an unterminated trailing line leaves this file partially read
            if entry.dropped || entry.droppingLine || entry.offset < UInt64(file.size) {
                scan.complete = false
                scan.incompleteThrough = max(scan.incompleteThrough ?? .distantPast, file.modified)
            }
            for event in entry.events { scan.add(event) }
            current[file.url.path] = entry
        }
        cache.entries = current
        return scan
    }

    private static func list(roots: [URL], since: Date, scan: inout LocalTranscriptScan) throws -> [TranscriptFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]
        var files: [TranscriptFile] = []
        var failed = false
        for root in roots {
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            guard let enumeration = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles],
                                                                   errorHandler: { _, _ in failed = true; return false }) else {
                failed = true; continue
            }
            for case let url as URL in enumeration where url.pathExtension == "jsonl" {
                try Task.checkCancellation()
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, let modified = values.contentModificationDate else { failed = true; continue }
                if modified >= since { files.append(TranscriptFile(url: url, identifier: values.fileIdentifier, size: size, modified: modified)) }
            }
        }
        if failed {
            // An unreadable entry can hide events for any day, and a short total would replace the stored one.
            // Withhold every day this pass; the next listing that succeeds reports them again
            scan.complete = false
            scan.unreadThrough = .distantFuture
        }
        return files
    }

    private static func head(_ url: URL, length: Int) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: length) ?? Data(), bytes.count == length else { return nil }
        var hasher = Hasher()
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    /// Returns true once the bytes present at listing time are consumed; only newline-terminated records are parsed
    private static func read<State>(_ file: TranscriptFile, into entry: inout LocalTranscriptCache<State>.Entry, remaining: inout Int,
                                    couldCarryUsage: (Data) -> Bool,
                                    consume: (Data, inout State) -> LocalTokenEvent?) throws -> Bool {
        guard remaining > 0, let handle = try? FileHandle(forReadingFrom: file.url) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: entry.offset)) != nil else { return false }
        var position = entry.offset
        var buffer = Data()
        while remaining > 0 {
            try Task.checkCancellation()
            let next: Data?
            do { next = try handle.read(upToCount: min(readChunkSize, remaining)) } catch { return false }
            guard let chunk = next, !chunk.isEmpty else { break }
            remaining -= chunk.count
            var lineStart = chunk.startIndex
            while lineStart < chunk.endIndex {
                let newline = chunk[lineStart...].firstIndex(of: 10)
                let end = newline ?? chunk.endIndex
                if buffer.isEmpty && !entry.droppingLine, let newline {
                    let line = chunk[lineStart..<end]
                    if couldCarryUsage(line.prefix(oversizedPrefixLimit)), let event = consume(line, &entry.state) {
                        entry.events.append(event)
                    }
                    lineStart = newline + 1
                    entry.offset = position + UInt64(lineStart - chunk.startIndex)
                    continue
                }
                if !entry.droppingLine {
                    if buffer.count + end - lineStart > lineLimit {
                        var prefix = Data(buffer.prefix(oversizedPrefixLimit))
                        if prefix.count < oversizedPrefixLimit {
                            let needed = min(oversizedPrefixLimit - prefix.count, end - lineStart)
                            prefix.append(contentsOf: chunk[lineStart..<(lineStart + needed)])
                        }
                        buffer.removeAll(keepingCapacity: true)
                        entry.droppingLine = true
                        if couldCarryUsage(prefix) { entry.dropped = true }
                    } else { buffer.append(contentsOf: chunk[lineStart..<end]) }
                }
                guard let newline else { break }
                if !entry.droppingLine, couldCarryUsage(buffer.prefix(oversizedPrefixLimit)),
                   let event = consume(buffer, &entry.state) { entry.events.append(event) }
                buffer.removeAll(keepingCapacity: true); entry.droppingLine = false
                lineStart = newline + 1
                entry.offset = position + UInt64(lineStart - chunk.startIndex)
            }
            position += UInt64(chunk.count)
            // Skipped bytes of an oversized record need not be read again; a buffered line restarts at its first byte
            if entry.droppingLine { entry.offset = position }
        }
        return position >= UInt64(file.size)
    }

    /// Reads the top-level `"type"` and nested `"payload"."type"` string values from a JSON line prefix without
    /// decoding the whole line. Ignores deeper `"type"` keys and returns nil for any field not found, so callers fail safe
    static func jsonLineTypes(in prefix: Data) -> (topLevel: String?, payload: String?) {
        prefix.withUnsafeBytes { bytes in
            var i = 0
            var depth = 0
            var inPayload = false
            var topLevel: String?
            var payloadType: String?
            let count = bytes.count
            func skipWhitespace() {
                while i < count, bytes[i] == 32 || bytes[i] == 9 || bytes[i] == 10 || bytes[i] == 13 { i += 1 }
            }
            func readString() -> String? {
                guard i < count, bytes[i] == 34 else { return nil }
                i += 1
                let start = i
                var escaped = false
                while i < count {
                    let b = bytes[i]
                    if escaped { escaped = false; i += 1; continue }
                    if b == 92 { escaped = true; i += 1; continue }
                    if b == 34 {
                        let result = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[start..<i]), as: UTF8.self)
                        i += 1
                        return result
                    }
                    i += 1
                }
                return nil
            }
            while i < count {
                let b = bytes[i]
                if b == 123 || b == 91 { // '{' or '['
                    depth += 1; i += 1
                } else if b == 125 || b == 93 { // '}' or ']'
                    if b == 125 && depth == 2 && inPayload { inPayload = false }
                    depth = max(0, depth - 1); i += 1
                } else if b == 34 { // '"'
                    guard let key = readString() else { break }
                    if depth == 1 || (depth == 2 && inPayload) {
                        skipWhitespace()
                        if i < count, bytes[i] == 58 { // ':'
                            i += 1
                            skipWhitespace()
                            if depth == 1, key == "type", topLevel == nil, i < count, bytes[i] == 34 {
                                topLevel = readString()
                            } else if depth == 1, key == "payload", i < count, bytes[i] == 123 {
                                depth += 1; inPayload = true; i += 1
                            } else if depth == 2, inPayload, key == "type", payloadType == nil, i < count, bytes[i] == 34 {
                                payloadType = readString()
                            }
                        }
                    }
                } else {
                    i += 1
                }
                if topLevel != nil && payloadType != nil { break }
            }
            return (topLevel, payloadType)
        }
    }

    static func identity(connection: ProviderConnection, home: URL) -> SourceIdentity {
        SourceIdentity(connection: connection, scopes: [UsageScope(
            id: UsageScope.identity([connection.provider.rawValue, "machine", home.path]), kind: .machine, label: "This machine")])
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
