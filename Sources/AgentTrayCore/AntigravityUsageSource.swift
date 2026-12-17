import Foundation

/// Antigravity's plan limits, from the Antigravity CLI's own `agy usage --json` (1.5.22 and later), which reads the account
/// quota without starting a conversation. The CLI uses its own login; Agent Meter never opens `~/.gemini` or calls
/// Google itself. Google's Dec 1, 2026 terms permit the unmodified CLI's supported interfaces
///
/// The answer has two pools, each with a 5-hour and a weekly window. Gemini's windows lead, as an account's windows do.
/// Every other pool, today Claude and GPT, is a partial limit named after its group
public struct AntigravityUsageSource: SignInSource {
    public let connection: ProviderConnection
    public let sourceID = "antigravity.agy-usage.v1"
    /// The first CLI with `agy usage`. An older one fails as `.outdated`, and the detail names this version
    public static let minimumVersion = "1.5.22"
    /// The first CLI with `agy login`. An older one's sign-in fails as `.outdated`, and the detail names this version
    public static let signInMinimumVersion = "1.5.28"
    /// The CLI's own update, which the detail offers to copy beside `minimumVersion`
    public static let updateCommand = "agy update"
    public var reportsAllowances: Bool { true }
    /// Each `agy usage` run makes Google refresh the quota live, and Google asked tools not to poll it unattended:
    /// https://github.com/google-antigravity/antigravity-cli/issues/2053
    public var refreshPolicy: RefreshPolicy { .onDemand }
    private let home: URL
    private let environment: [String: String]
    private let executableURL: URL?
    private let runtime: CLIRuntime

    public init(executable: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        var runtime = CLIRuntime()
        // The read can take a few seconds while the CLI starts, so it gets T3 Code's 30 seconds, not the usual 20
        runtime.run = {
            try await ProcessRunner.run(executable: $0, arguments: $1, environment: $2, timeout: 30, outputLimitBytes: 2 * 1_024 * 1_024)
        }
        self.init(executable: executable, environment: environment, runtime: runtime)
    }

    init(executable: URL?, environment: [String: String], runtime: CLIRuntime) {
        self.environment = environment; self.executableURL = executable; self.runtime = runtime
        home = CLIUsageSupport.home(environment, key: nil, folder: ".gemini")
        connection = CLIUsageSupport.connection(provider: .antigravity, home: home, local: false)
    }

    /// The command names no account, and the login stays closed, so the account is this Antigravity home's login
    public func resolveIdentity() async throws -> SourceIdentity {
        try await CLIUsageSupport.sanitized {
            guard CLIUsageSupport.supportedHome(environment, key: nil) else { throw SourceFailure.unavailable }
            _ = try CLIUsageSupport.executable("agy", explicit: executableURL, environment: environment)
            return SourceIdentity(connection: connection, scopes: [scope])
        }
    }

    public func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        try await CLIUsageSupport.sanitized {
            guard identity.matches(SourceIdentity(connection: connection, scopes: [scope])) else { throw UsageError.invalidOwnership }
            let executable = try CLIUsageSupport.executable("agy", explicit: executableURL, environment: environment)
            let result = try await runtime.run(executable, Self.arguments, childEnvironment)
            guard !result.timedOut else { throw SourceFailure.timedOut }
            guard result.exitCode == 0 else { throw Self.failure(stderr: String(decoding: result.standardError, as: UTF8.self)) }
            return SourceCollection(updates: try Self.decode(result.standardOutput, scope: scope, now: now))
        }
    }

    static let arguments = ["usage", "--json"]

    /// Without a terminal, `agy login` 1.5.29 opens your browser itself and prints the accounts.google.com page it opened,
    /// so Agent Meter only offers it
    static let signInCommand = SignInCommand(arguments: ["login"], terminal: "agy login",
                                             page: .offered(hosts: ["accounts.google.com"]))

    /// Antigravity's browser sign-in, with the executable and environment collection uses. Stdin is closed, so the CLI
    /// never waits on a prompt. 1.5.27 has no `login` and says `unexpected argument "login"`
    public var signInMethod: SignInMethod? {
        .browser(Self.signInCommand) { session in
            try await CLIUsageSupport.sanitized {
                let executable = try CLIUsageSupport.executable("agy", explicit: executableURL, environment: environment)
                try await CLIUsageSupport.signIn(Self.signInCommand, executable: executable, environment: childEnvironment,
                                                 runtime: runtime, session: session, tooOld: #"unexpected argument "login""#,
                                                 closesInput: true)
            }
        }
    }

    /// The usual child environment, without the CLI's auto-update, which a read or a sign-in must never start
    private var childEnvironment: [String: String] {
        var child = CLIUsageSupport.childEnvironment(environment)
        child["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return child
    }

    /// Signed out, 1.5.24 says "Please sign in to view account usage." A CLI older than 1.5.22 has no `usage` command
    static func failure(stderr: String) -> SourceFailure {
        if stderr.range(of: "please sign in", options: .caseInsensitive) != nil { return .signedOut }
        if stderr.contains(#"unexpected argument "usage""#) { return .outdated }
        return .unavailable
    }

    private var scope: UsageScope {
        UsageScope(id: UsageScope.identity(["antigravity", home.path, "account"]), kind: .account, label: "Account")
    }

    private static let windows: [String: (minutes: Int, suffix: String, label: String)] = [
        "5h": (300, "five-hour", "5 hours"),
        "weekly": (10_080, "weekly", "Weekly"),
    ]

    /// A reset at or before this means the window has not started: through 1.5.24 an untouched bucket reported the
    /// Unix epoch. Source: T3 Code `apps/server/src/provider/antigravityUsageLimits.ts` at `4b9f2a6`
    private static let notStarted = Date(timeIntervalSince1970: 86_400)

    static func decode(_ data: Data, scope: UsageScope, now: Date) throws -> [MetricUpdate] {
        let response = try answer(data)
        // A read that started a conversation is never accepted as a quota read
        guard CLIUsageSupport.integer(response["num_turns"]) == 0,
              CLIUsageSupport.string(response["conversation_id"]) == nil,
              response["status"] as? String == "SUCCESS", let command = response["command"] as? [String: Any],
              command["name"] as? String == "usage",
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]] else {
            throw SourceFailure.invalidResponse
        }
        var updates: [MetricUpdate] = []
        var mainWindows = Set<String>()
        for group in groups {
            let buckets = group["buckets"] as? [[String: Any]] ?? []
            let isGemini = buckets.contains { ($0["id"] as? String)?.hasPrefix("gemini-") == true }
            // A pool without a name has nothing to key or label it by
            guard isGemini || CLIUsageSupport.string(group["name"]) != nil else { continue }
            let name = CLIUsageSupport.string(group["name"]) ?? ""
            for bucket in buckets {
                guard let window = windows[bucket["window"] as? String ?? ""] else { continue }
                let metric = isGemini ? "allowance.\(window.suffix)" : "allowance.group.\(UsageScope.identity([name])).\(window.suffix)"
                let key = CLIUsageSupport.key(.antigravity, scope, metric)
                if isGemini { mainWindows.insert(window.suffix) }
                // A disabled bucket is unmetered; drawing it as unused would invent headroom, and its last reading
                // would linger. Source: Orca `antigravity-usage-response.ts` at `468a6ad`
                if bucket["disabled"] as? Bool == true { updates.append(.unsupported(key)); continue }
                // The CLI writes zero values, such as `num_turns: 0`, so a missing fraction is a changed answer, not
                // proto3 leaving out a used-up 0
                guard let fraction = CLIUsageSupport.number(bucket["remaining_fraction"]), fraction <= 1 else {
                    throw SourceFailure.invalidResponse
                }
                // 1.5.29 leaves `reset_time` out of a window that has not started. Only a reset that is there and is
                // not a time is a changed answer
                let stamp = bucket["reset_time"]
                let reset = CLIUsageSupport.date(stamp)
                guard reset != nil || stamp == nil || stamp is NSNull else { throw SourceFailure.invalidResponse }
                let label = isGemini ? window.label : "\(poolName(name)) · \(window.label)"
                let allowance = try Allowance(usedPercent: min(100, max(0, (1 - fraction) * 100)),
                                              resetsAt: reset.flatMap { $0 <= notStarted ? nil : $0 },
                                              windowMinutes: window.minutes)
                updates.append(.reported(MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: now)))
            }
        }
        for suffix in ["five-hour", "weekly"] where !mainWindows.contains(suffix) {
            updates.append(.unsupported(CLIUsageSupport.key(.antigravity, scope, "allowance.\(suffix)")))
        }
        // Two buckets for one window is a changed answer, not two readings to pick between
        guard Set(updates.map(\.key)).count == updates.count else { throw SourceFailure.invalidResponse }
        return updates
    }

    /// The whole output as one JSON object, else its last line that is one with a `command`, so a warning printed
    /// before the JSON is passed over
    private static func answer(_ data: Data) throws -> [String: Any] {
        if let object = try? CLIUsageSupport.object(data) { return object }
        for line in data.split(separator: 10).reversed() {
            if let object = try? CLIUsageSupport.object(Data(line)), object["command"] != nil { return object }
        }
        throw SourceFailure.invalidResponse
    }

    /// "Claude and GPT models" reads "Claude and GPT", so a limit's label reads "Claude and GPT · 5 hours"
    static func poolName(_ group: String) -> String {
        guard group.count > 7, group.lowercased().hasSuffix(" models") else { return group }
        return String(group.dropLast(7))
    }
}
