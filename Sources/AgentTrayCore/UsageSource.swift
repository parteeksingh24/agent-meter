import Foundation

public struct SourceIdentity: Equatable, Sendable {
    public let connection: ProviderConnection
    public let scopes: [UsageScope]
    public init(connection: ProviderConnection, scopes: [UsageScope]) { self.connection = connection; self.scopes = scopes }
    public func matches(_ other: SourceIdentity) -> Bool {
        connection.id == other.connection.id && connection.provider == other.connection.provider &&
        Set(scopes.map(\.id)) == Set(other.scopes.map(\.id))
    }
}
public struct SourceCollection: Sendable {
    public let updates: [MetricUpdate]
    public let daily: [DailyBatch]
    /// Metric prefixes this read lists in full, such as `allowance.model.`. A metric under one that the read leaves out
    /// is gone, not merely unattempted
    public let complete: [String]
    /// The account's plan, for a source whose read names it rather than its identity
    public let plan: Plan?
    /// Who the read found signed in, for a source whose scope can't tell two homes on one account apart
    public let login: String?
    /// True when a bounded local scan made forward progress and hit its per-pass byte budget, so the sampler should
    /// schedule another continuation pass after publishing instead of waiting for the full poll interval
    public let hasMoreBackfill: Bool
    public init(updates: [MetricUpdate] = [], daily: [DailyBatch] = [], complete: [String] = [], plan: Plan? = nil,
                login: String? = nil, hasMoreBackfill: Bool = false) {
        self.updates = updates; self.daily = daily; self.complete = complete; self.plan = plan; self.login = login
        self.hasMoreBackfill = hasMoreBackfill
    }
}

/// When the sampler may read a source without the user asking
public enum RefreshPolicy: Sendable, Equatable {
    /// Read every `every` seconds, just after a reported reset, again soon after a failure, and on wake
    case scheduled(every: TimeInterval)
    /// Read only when the user asks: at launch, when the panel opens, on Refresh, and after a sign-in. For a provider
    /// that asks tools not to poll it unattended
    case onDemand
}

/// Resolve existing credentials only. Collection must never create a conversation or send a prompt.
public protocol UsageSource: Sendable {
    var connection: ProviderConnection { get }
    var sourceID: String { get }
    var refreshPolicy: RefreshPolicy { get }
    var staleAfter: TimeInterval { get }
    /// The account's limits come from this source, so its failure explains their absence. Readings say whether limits
    /// exist now; this says where they would come from
    var reportsAllowances: Bool { get }
    /// The identity read names the account's plan, so an identity with none means the account has none
    var identityNamesPlan: Bool { get }
    /// True when the source prices local transcripts from `ModelPricingCatalog` and should re-price on rate updates
    var usesModelPricingCatalog: Bool { get }
    func resolveIdentity() async throws -> SourceIdentity
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection
}
public extension UsageSource {
    var refreshPolicy: RefreshPolicy { .scheduled(every: 300) }
    /// Three missed reads. An on-demand reading dims at the same 15 minutes, so its age shows until the next read
    var staleAfter: TimeInterval {
        switch refreshPolicy {
        case .scheduled(let interval): interval * 3
        case .onDemand: 900
        }
    }
    var reportsAllowances: Bool { false }
    var identityNamesPlan: Bool { false }
    var usesModelPricingCatalog: Bool { false }
}

/// A provider CLI's own login command. The CLI owns the login and stores it; Agent Meter reads its output only for the
/// sign-in page it prints
public struct SignInCommand: Sendable, Equatable {
    public let arguments: [String]
    /// The command's name in recovery copy, such as `claude auth login`. Never run, and it names no account
    public let terminal: String
    public let page: SignInPage

    public init(arguments: [String], terminal: String, page: SignInPage = .notOffered) {
        self.arguments = arguments; self.terminal = terminal; self.page = page
    }
}

/// The browser page a CLI's sign-in prints, and who opens it. CLI output is untrusted, so only a page on one of the
/// provider's own sign-in hosts is ever shown or opened
public enum SignInPage: Sendable, Equatable {
    /// Agent Meter offers no page the CLI prints
    case notOffered
    /// The CLI opens your browser itself, so Agent Meter only offers the page in case it didn't
    case offered(hosts: Set<String>)
    /// The CLI opens your browser itself. The page it prints is the fallback, which ends at a code you paste back, so
    /// Agent Meter offers it only when you ask to use a code, and never opens it unasked
    case code(hosts: Set<String>)

    /// The first `https` URL in one line of the CLI's output that is on one of the page's hosts. A URL on any other
    /// host, or one that names a user or a port, is never returned
    func url(in line: String) -> URL? {
        let hosts: Set<String>
        switch self {
        case .notOffered: return nil
        case .offered(let allowed), .code(let allowed): hosts = allowed
        }
        var rest = Substring(line)
        while let start = rest.range(of: "https://", options: .caseInsensitive) {
            // A URL ends at whitespace, a quote or bracket, or any byte outside printable ASCII, such as an escape code
            let candidate = rest[start.lowerBound...].prefix { character in
                character.asciiValue.map { $0 > 0x20 && $0 < 0x7F && !Self.delimiters.contains($0) } ?? false
            }
            // A rejected URL is skipped whole, so an allowed URL nested in its query never counts
            rest = rest[candidate.endIndex...]
            if let url = URL(string: String(candidate)), url.scheme?.lowercased() == "https",
               let host = url.host?.lowercased(), hosts.contains(host),
               url.user == nil, url.password == nil, url.port == nil {
                return url
            }
        }
        return nil
    }

    private static let delimiters = Set("\"'<>`".utf8)

    /// The `code#state` a `.code` page shows, from what you pasted: trimmed of whitespace and newlines, then exactly one
    /// `#` with text on both sides. Anything else, including a space or a control character the CLI's line editor
    /// could act on, is nil, as is every paste for another page
    public func code(in pasted: String) -> String? {
        guard case .code = self else { return nil }
        let code = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        let halves = code.split(separator: "#", omittingEmptySubsequences: false)
        guard halves.count == 2, halves.allSatisfy({ !$0.isEmpty }),
              code.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else { return nil }
        return code
    }
}

/// What a running sign-in tells the app
public enum SignInEvent: Sendable, Equatable {
    /// The sign-in page the CLI printed, on the command's page hosts. At most once
    case page(URL)
    /// The CLI turned down the code you sent, and waits for another
    case codeRejected
}

/// One running sign-in, both ways: what the CLI reports, and the input you send it
public struct SignInSession: Sendable {
    public let input: ProcessInput
    public let report: @Sendable (SignInEvent) -> Void

    public init(input: ProcessInput = ProcessInput(), report: @escaping @Sendable (SignInEvent) -> Void) {
        self.input = input; self.report = report
    }
}

/// How a provider's sign-in runs when the user asks. Agent Meter starts the CLI itself, with the login its collector
/// reads, and never hands a command to a shell
public enum SignInMethod: Sendable {
    /// Agent Meter runs the CLI, which opens your browser. `run` reports to the session what the CLI prints, and writes
    /// what the session sends to the CLI's stdin. Returning means the CLI finished, not that the account is readable.
    /// Cancelling the task stops the CLI
    case browser(SignInCommand, run: @Sendable (SignInSession) async throws -> Void)

    public var command: SignInCommand {
        switch self {
        case .browser(let command, _): command
        }
    }
}

/// A source whose provider CLI can sign in when the user asks
public protocol SignInSource: UsageSource {
    /// Nil while the app can't run this CLI's sign-in itself
    var signInMethod: SignInMethod? { get }
}
