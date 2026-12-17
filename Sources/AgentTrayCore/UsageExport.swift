import Foundation

/// `~/.agent-usage/usage.json`: the plan-limit windows Agent Meter last read, for bots that must not open the app's
/// SQLite or call a provider. The sampler writes it from the same snapshots it publishes after each pass, so the file
/// and the app agree. It is a one-way projection: the app never reads it back.
///
/// It carries quota windows only, never an email, account ID, token, cost, or prompt.
public final class UsageExportFile: @unchecked Sendable {
    public static let schemaVersion = 1
    public let url: URL
    /// The account connection each provider exports, so another Codex home never stands in for the default login
    public let accounts: [MeterProvider: String]
    private let lock = NSLock()
    /// The last entry that had windows, per provider. A sign-out detaches the account in SQLite, so its windows leave
    /// the snapshot; the file keeps them, with their own read time, beside the failure
    private var lastWithWindows: [MeterProvider: Entry] = [:]

    public init(url: URL, accounts: [MeterProvider: String]) {
        self.url = url
        self.accounts = accounts
    }

    /// The default Claude Code, Codex, and Grok logins into `~/.agent-usage/usage.json`
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> UsageExportFile {
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? FileManager.default.homeDirectoryForCurrentUser
        func account(_ provider: MeterProvider, key: String, folder: String) -> String {
            CLIUsageSupport.connection(provider: provider, home: CLIUsageSupport.home(environment, key: key, folder: folder), local: false).id
        }
        return UsageExportFile(url: home.appendingPathComponent(".agent-usage/usage.json"),
                               accounts: [.claude: account(.claude, key: "CLAUDE_CONFIG_DIR", folder: ".claude"),
                                          .codex: account(.codex, key: "CODEX_HOME", folder: ".codex"),
                                          .grok: account(.grok, key: "GROK_HOME", folder: ".grok")])
    }

    /// Replaces the file whole: a temporary file in the same folder, mode 0600, renamed over the old one. The folder is
    /// held at 0700
    public func write(_ snapshots: [ProviderSnapshot], at now: Date) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(export(snapshots, at: now))
        data.append(10)
        let folder = url.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let temporary = folder.appendingPathComponent(".usage-\(UUID().uuidString).json")
        guard files.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    func export(_ snapshots: [ProviderSnapshot], at now: Date) -> Export {
        lock.withLock {
            Export(writtenAt: now, providers: Dictionary(uniqueKeysWithValues: Exported.allCases.map { exported in
                let provider = exported.provider
                var entry = entry(exported, snapshots: snapshots)
                if entry.windows.isEmpty, entry.status != .ok, let last = lastWithWindows[provider] {
                    entry.windows = last.windows
                    entry.readAt = last.readAt
                }
                if !entry.windows.isEmpty { lastWithWindows[provider] = entry }
                return (provider.rawValue, entry)
            }))
        }
    }

    private func entry(_ exported: Exported, snapshots: [ProviderSnapshot]) -> Entry {
        let provider = exported.provider, source = exported.source, sourceID = exported.sourceID
        guard let snapshot = snapshots.first(where: { $0.connection.id == accounts[provider] }),
              let status = snapshot.sources.first(where: { $0.sourceID == sourceID }) else {
            return Entry(source: source, readAt: nil, status: .unavailable, plan: nil, windows: [],
                         error: "Agent Meter hasn't read this account yet")
        }
        let states = snapshot.metrics.filter { $0.sourceID == sourceID && $0.key.metric.hasPrefix("allowance.") }
        // The database keeps a window the provider stopped reporting, so only the last successful read's windows count
        let readings: [(MetricReading, Allowance)] = states.compactMap { state in
            guard let reading = state.visibleReading, case .allowance(let allowance) = reading.value,
                  status.lastSuccess.map({ reading.observedAt >= $0 }) ?? true else { return nil }
            return (reading, allowance)
        }
        // A read that reached the CLI but got no window back fails the windows, not the source
        let windowFailure = states.contains { $0.outcome == .reported } ? nil : states.lazy.compactMap { state -> SourceFailure? in
            if case .unavailable(let failure) = state.outcome { failure } else { nil }
        }.first
        let failure = status.failure ?? windowFailure
        let windows = readings
            .sorted { (Self.order($0.1, $0.0), $0.0.label) < (Self.order($1.1, $1.0), $1.0.label) }
            .map { Window(id: exported.id($0.0, $0.1), label: Self.label(provider, $0.0, $0.1), windowMinutes: $0.1.windowMinutes,
                          usedPercent: ($0.1.usedPercent.clamped * 10).rounded() / 10, resetsAt: $0.1.resetsAt) }
        // The oldest reading, so no number is ever paired with a newer time than its own
        return Entry(source: source, readAt: readings.map(\.0.observedAt).min(), status: failure.map(Status.init) ?? .ok,
                     plan: snapshot.connection.plan, windows: windows, error: failure?.message)
    }

    /// Account windows by length, then a provider's model or additional limits
    private static func order(_ allowance: Allowance, _ reading: MetricReading) -> Int {
        let partial = ["allowance.model.", "allowance.limit.", "allowance.window."].contains { reading.key.metric.hasPrefix($0) }
        return (allowance.windowMinutes ?? Int(Int32.max)) * 2 + (partial ? 1 : 0)
    }

    private static func label(_ provider: MeterProvider, _ reading: MetricReading, _ allowance: Allowance) -> String {
        if provider == .claude, reading.key.metric.hasPrefix("allowance.model."), allowance.windowMinutes == 10_080 {
            return "Weekly \(reading.label)"
        }
        return reading.label.replacingOccurrences(of: " · ", with: " ")
    }

    private static func slug(_ text: String) -> String {
        text.lowercased().split { !($0.isLetter || $0.isNumber) }.joined(separator: "_")
    }

    /// Schema 1 lists exactly these providers, each with the command its windows come from. Antigravity stays out
    enum Exported: CaseIterable {
        case claude, codex, grok

        var provider: MeterProvider {
            switch self {
            case .claude: .claude
            case .codex: .codex
            case .grok: .grok
            }
        }

        var source: String {
            switch self {
            case .claude: "claude get_usage (stream-json control request)"
            case .codex: "codex app-server account/rateLimits/read"
            case .grok: "grok agent stdio x.ai/billing (ACP extension)"
            }
        }

        var sourceID: String {
            self == .grok ? "grok.agent-billing.v1" : "\(provider.rawValue).account-usage.v1"
        }

        /// The ids `collect_usage.py` wrote, so a bot reads either writer the same way
        func id(_ reading: MetricReading, _ allowance: Allowance) -> String {
            let metric = reading.key.metric
            let minutes = allowance.windowMinutes.map(String.init) ?? "unknown"
            switch self {
            case .claude:
                if metric == "allowance.five-hour" { return "five_hour" }
                if metric == "allowance.weekly" { return "seven_day" }
                return (allowance.windowMinutes == 10_080 ? "weekly_" : "") + UsageExportFile.slug(reading.label)
            case .codex:
                guard metric.hasPrefix("allowance.limit.") else { return "codex.\(minutes)" }
                return UsageExportFile.slug(reading.label.components(separatedBy: " · ")[0]) + ".\(minutes)"
            case .grok:
                return metric == "allowance.weekly" ? "grok.10080" : "grok.\(UsageExportFile.slug(reading.label))"
            }
        }
    }

    struct Export: Encodable {
        let writtenAt: Date
        let providers: [String: Entry]

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(UsageExportFile.schemaVersion, forKey: .schema_version)
            try container.encode("agent-tray", forKey: .writer)
            try container.encode(UsageExportFile.timestamp(writtenAt), forKey: .written_at)
            try container.encode(providers, forKey: .providers)
        }
        private enum Key: CodingKey { case schema_version, writer, written_at, providers }
    }

    enum Status: String, Encodable {
        case ok, unavailable, signedOut = "signed_out", error

        init(_ failure: SourceFailure) {
            switch failure {
            case .signedOut: self = .signedOut
            case .notInstalled, .outdated, .unavailable: self = .unavailable
            case .permissionDenied, .timedOut, .invalidResponse: self = .error
            }
        }
    }

    struct Entry: Encodable {
        let source: String
        var readAt: Date?
        let status: Status
        /// Written as `plan` and `plan_name` together, so both always come from one reading
        let plan: Plan?
        var windows: [Window]
        let error: String?

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(source, forKey: .source)
            try container.encode(readAt.map(UsageExportFile.timestamp), forKey: .read_at)
            try container.encode(status, forKey: .status)
            try container.encode(plan.map { $0.sharedPool ?? $0.code }, forKey: .plan)
            try container.encodeIfPresent(plan?.name, forKey: .plan_name)
            try container.encode(windows, forKey: .windows)
            try container.encodeIfPresent(error, forKey: .error)
        }
        private enum Key: CodingKey { case source, read_at, status, plan, plan_name, windows, error }
    }

    struct Window: Encodable {
        let id: String
        let label: String
        let windowMinutes: Int?
        let usedPercent: Double
        let resetsAt: Date?

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(id, forKey: .id)
            try container.encode(label, forKey: .label)
            try container.encode(windowMinutes, forKey: .window_minutes)
            try container.encode(usedPercent, forKey: .used_percent)
            try container.encode(resetsAt.map(UsageExportFile.timestamp), forKey: .resets_at)
        }
        private enum Key: CodingKey { case id, label, window_minutes, used_percent, resets_at }
    }

    /// ISO 8601 in UTC, as `2026-11-24T00:52:00+00:00`
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'+00:00'"
        return formatter.string(from: date)
    }
}

private extension Double {
    /// A percent used, held to 0 through 100
    var clamped: Double { Swift.min(100, Swift.max(0, self)) }
}
