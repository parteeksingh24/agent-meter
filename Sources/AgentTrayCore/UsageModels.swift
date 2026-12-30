import Foundation
import CryptoKit

public enum MeterProvider: String, CaseIterable, Codable, Sendable, Identifiable {
    case claude, codex, grok, antigravity
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok"
        case .antigravity: "Antigravity"
        }
    }

    /// The CLI the limits come from, as you would type it
    public var executable: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .grok: "grok"
        case .antigravity: "agy"
        }
    }
}

public enum UsageError: Error, Equatable { case invalidValue, invalidPeriod, invalidOwnership, obsoleteAttempt }
public enum ScopeKind: String, Codable, Sendable { case account, organization, user, resource, machine }

public struct UsageScope: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public let kind: ScopeKind
    public let label: String
    public init(id: String, kind: ScopeKind, label: String) {
        self.id = id; self.kind = kind; self.label = label
    }
    /// Persist a one-way identity, never a credential or an email address.
    public static func identity(_ components: [String]) -> String {
        let bytes = components.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(bytes.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct UsagePeriod: Hashable, Codable, Sendable {
    public let start: Date
    public let end: Date
    public let timeZoneID: String
    public init(start: Date, end: Date, timeZoneID: String) throws {
        guard start < end, start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite,
              TimeZone(identifier: timeZoneID) != nil else { throw UsageError.invalidPeriod }
        self.start = start; self.end = end; self.timeZoneID = timeZoneID
    }

    // A day can begin at 01:00 and end at midnight when clocks change in Santiago or Cairo.
    static func day(containing date: Date, in calendar: Calendar, timeZoneID: String) throws -> UsagePeriod {
        guard let day = calendar.dateInterval(of: .day, for: date) else { throw UsageError.invalidPeriod }
        return try UsagePeriod(start: day.start, end: day.end, timeZoneID: timeZoneID)
    }
}

public struct Money: Equatable, Codable, Sendable {
    public let amount: Decimal
    public let currency: String
    public init(amount: Decimal, currency: String) throws {
        guard !amount.isNaN, currency.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw UsageError.invalidValue
        }
        self.amount = amount; self.currency = currency
    }
}

public struct Allowance: Equatable, Codable, Sendable {
    public let usedPercent: Double
    public let resetsAt: Date?
    public let windowMinutes: Int?
    public let period: UsagePeriod?
    public init(usedPercent: Double, resetsAt: Date? = nil, windowMinutes: Int? = nil, period: UsagePeriod? = nil) throws {
        guard usedPercent.isFinite, usedPercent >= 0, windowMinutes.map({ $0 > 0 }) ?? true else {
            throw UsageError.invalidValue
        }
        self.usedPercent = usedPercent; self.resetsAt = resetsAt
        self.windowMinutes = windowMinutes; self.period = period
    }

    /// Floored at zero, so a meter never runs backwards if a provider ever reports past 100
    public var percentLeft: Double { max(0, 100 - usedPercent) }

    /// A window with a length, no use, and no reset has not started. Codex and Antigravity open a window on first use
    /// and report no reset before it
    public var notStarted: Bool { resetsAt == nil && usedPercent == 0 && windowMinutes != nil }
}

/// `budgetSpend` is the spend a provider evaluated against a `budget`, kept apart from `actualSpend` because its scope
/// and timing follow the budget rather than the collected resource
public enum MoneyRole: String, Codable, Sendable { case actualSpend, estimatedSpend, includedUsage, balance, budget, budgetSpend }
public enum TokenAccounting: String, Codable, Sendable { case inputOutputIncludingCache, uncachedInputOutput, providerReported }
/// `models` counts distinct models used over a period, never tokens
public enum CountUnit: Hashable, Codable, Sendable { case tokens(TokenAccounting), inputTokens, outputTokens, requests, models }
public enum MetricValue: Equatable, Codable, Sendable {
    case allowance(Allowance)
    case money(Money, role: MoneyRole, period: UsagePeriod?)
    case credits(Decimal)
    case count(Int64, unit: CountUnit, period: UsagePeriod?)
}

public struct MetricKey: Hashable, Codable, Sendable {
    public let provider: MeterProvider
    public let scopeID: String
    public let metric: String
    public init(provider: MeterProvider, scopeID: String, metric: String) {
        self.provider = provider; self.scopeID = scopeID; self.metric = metric
    }
}

public struct MetricReading: Identifiable, Equatable, Codable, Sendable {
    public var id: MetricKey { key }
    public let key: MetricKey
    public let label: String
    public let value: MetricValue
    public let observedAt: Date
    public init(key: MetricKey, label: String, value: MetricValue, observedAt: Date) {
        self.key = key; self.label = label; self.value = value; self.observedAt = observedAt
    }
}

public enum SourceFailure: String, Error, Codable, Sendable {
    /// `outdated`: the CLI is installed but too old to have the command Agent Meter ran, `usage` or `login`
    case notInstalled, outdated, signedOut, permissionDenied, timedOut, invalidResponse, unavailable
    public var message: String {
        switch self {
        case .notInstalled: "CLI not installed"
        case .outdated: "CLI needs an update"
        case .signedOut: "Sign in with the provider’s CLI"
        case .permissionDenied: "Usage access was denied"
        case .timedOut: "Usage request timed out"
        case .invalidResponse: "The provider returned an unsupported response"
        case .unavailable: "Usage is temporarily unavailable"
        }
    }
}

public enum MetricOutcome: Equatable, Codable, Sendable { case reported, unavailable(SourceFailure), unsupported }
public enum MetricUpdate: Sendable {
    case reported(MetricReading)
    case unavailable(MetricKey, SourceFailure)
    case unsupported(MetricKey)
    public var key: MetricKey {
        switch self {
        case .reported(let reading): reading.key
        case .unavailable(let key, _), .unsupported(let key): key
        }
    }
}
public struct MetricState: Identifiable, Equatable, Codable, Sendable {
    public var id: MetricKey { key }
    public let key: MetricKey
    public let sourceID: String
    public let lastGood: MetricReading?
    public let outcome: MetricOutcome
    public let attemptedAt: Date
    public var visibleReading: MetricReading? { outcome == .unsupported ? nil : lastGood }
}

public enum SeriesMetric: Hashable, Codable, Sendable {
    case tokens(TokenAccounting), inputTokens, outputTokens, requests
    case actualCost(currency: String), estimatedCost(currency: String), includedCost(currency: String)
    public var isCount: Bool {
        switch self {
        case .tokens, .inputTokens, .outputTokens, .requests: true
        default: false
        }
    }
}

public struct SeriesKey: Hashable, Codable, Sendable {
    public let provider: MeterProvider
    public let scopeID: String
    public let metric: SeriesMetric
    public let dataset: String
    public let timeZoneID: String
    public init(provider: MeterProvider, scopeID: String, metric: SeriesMetric, dataset: String, timeZoneID: String) {
        self.provider = provider; self.scopeID = scopeID; self.metric = metric
        self.dataset = dataset; self.timeZoneID = timeZoneID
    }
}
public struct SeriesDescriptor: Identifiable, Hashable, Codable, Sendable {
    public var id: SeriesKey { key }
    public let key: SeriesKey
    public let scope: UsageScope
    public let sourceID: String
    public let title: String
    public init(key: SeriesKey, scope: UsageScope, sourceID: String, title: String) {
        self.key = key; self.scope = scope; self.sourceID = sourceID; self.title = title
    }
}
public enum DayCoverage: String, Codable, Sendable { case complete, partial }
/// How much of an estimated cost had a list price. Tokens of a model without one are counted, never priced
public struct PricingCoverage: Equatable, Codable, Sendable {
    public let pricedTokens: Decimal
    public let unpricedTokens: Decimal
    public init(pricedTokens: Decimal, unpricedTokens: Decimal) {
        self.pricedTokens = pricedTokens; self.unpricedTokens = unpricedTokens
    }
    /// Priced tokens over all tokens, or nil without tokens
    public var pricedShare: Double? {
        let total = pricedTokens + unpricedTokens
        return total > 0 ? NSDecimalNumber(decimal: pricedTokens / total).doubleValue : nil
    }
    /// True when tokens were counted but none had a listed price
    public var isUnpriced: Bool { pricedTokens == 0 && unpricedTokens > 0 }
    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(pricedTokens: lhs.pricedTokens + rhs.pricedTokens, unpricedTokens: lhs.unpricedTokens + rhs.unpricedTokens)
    }
}
public struct DailyRecord: Equatable, Codable, Sendable {
    public let period: UsagePeriod
    public let value: Decimal
    public let coverage: DayCoverage
    /// Only on an estimated-cost record. Older payloads omit it
    public let pricing: PricingCoverage?
    public init(period: UsagePeriod, value: Decimal, coverage: DayCoverage, pricing: PricingCoverage? = nil) {
        self.period = period; self.value = value; self.coverage = coverage; self.pricing = pricing
    }
}
public struct DailyBatch: Sendable {
    public let series: SeriesDescriptor
    public let records: [DailyRecord]
    /// False when a paginated fetch or local scan did not finish. Such batches cannot replace complete records.
    public let scanComplete: Bool
    public init(series: SeriesDescriptor, records: [DailyRecord], scanComplete: Bool) {
        self.series = series; self.records = records; self.scanComplete = scanComplete
    }
}
public enum DayValue: Equatable, Sendable { case recorded(Decimal, coverage: DayCoverage), missing }
public struct UsageDay: Identifiable, Equatable, Sendable {
    public var id: Date { period.start }
    public let period: UsagePeriod
    public let value: DayValue
    public let pricing: PricingCoverage?
    public init(period: UsagePeriod, value: DayValue, pricing: PricingCoverage? = nil) {
        self.period = period; self.value = value; self.pricing = pricing
    }
}
public enum HistoryRange: Int, CaseIterable, Codable, Sendable {
    case seven = 7, fourteen = 14, twentyOne = 21, thirty = 30
    /// Every other range is the end of this one
    public static let longest = allCases.max { $0.rawValue < $1.rawValue }!
}
public struct DailyQuery: Sendable {
    public let periods: [UsagePeriod]
    /// Includes the calendar day containing endDay. DST days retain their real duration.
    public init(endDay: Date, range: HistoryRange, timeZoneID: String) throws {
        try self.init(from: Self.start(of: range, endDay: endDay, timeZoneID: timeZoneID), through: endDay, timeZoneID: timeZoneID)
    }

    static func start(of range: HistoryRange, endDay: Date, timeZoneID: String) throws -> Date {
        let calendar = try Self.calendar(timeZoneID)
        guard let day = calendar.date(byAdding: .day, value: 1 - range.rawValue, to: calendar.startOfDay(for: endDay)) else {
            throw UsageError.invalidPeriod
        }
        return calendar.startOfDay(for: day)
    }

    /// Every calendar day from the one containing `start` through the one containing `endDay`. A month so far needs
    /// this, because a month can run a day past the longest range
    public init(from start: Date, through endDay: Date, timeZoneID: String) throws {
        let calendar = try Self.calendar(timeZoneID)
        var cursor = calendar.startOfDay(for: start)
        var periods: [UsagePeriod] = []
        while cursor <= endDay {
            let day = try UsagePeriod.day(containing: cursor, in: calendar, timeZoneID: timeZoneID)
            periods.append(day)
            cursor = day.end
        }
        self.periods = periods
    }

    private static func calendar(_ timeZoneID: String) throws -> Calendar {
        guard let zone = TimeZone(identifier: timeZoneID) else { throw UsageError.invalidPeriod }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        return calendar
    }
}
public struct RecordedTotal: Equatable, Sendable {
    public let amount: Decimal
    public let completeDays: Int
    public let partialDays: Int
    public let requestedDays: Int
    /// Summed over every day in the range that carries it, including explicitly unpriced days
    public let pricing: PricingCoverage?
}
public struct DailySeries: Equatable, Sendable {
    public let descriptor: SeriesDescriptor
    public let days: [UsageDay]
    public init(descriptor: SeriesDescriptor, days: [UsageDay]) { self.descriptor = descriptor; self.days = days }
    public var recordedTotal: RecordedTotal? {
        var sum: Decimal = 0; var complete = 0; var partial = 0
        var pricing: PricingCoverage?
        for day in days {
            if let priced = day.pricing { pricing = pricing.map { $0 + priced } ?? priced }
            if case let .recorded(amount, coverage) = day.value {
                sum += amount
                if coverage == .complete { complete += 1 } else { partial += 1 }
            }
        }
        guard complete + partial > 0 else { return nil }
        return RecordedTotal(amount: sum, completeDays: complete, partialDays: partial, requestedDays: days.count, pricing: pricing)
    }
}

/// The subscription an account's source reported. Each source builds its own at the boundary, so nothing downstream
/// maps a provider's codes to names
public struct Plan: Equatable, Codable, Sendable {
    /// The provider's own value, such as `pro` or `max_20x`
    public let code: String
    /// The name to show, such as "ChatGPT Pro 200": the provider's own when it sends one, else its published name for
    /// the code. `nil` for a code with no known name, which shows nothing rather than a guess
    public let name: String?
    /// The pool the plan's limits draw from when other products share it, such as X Subscription
    public let sharedPool: String?

    public init(code: String, name: String?, sharedPool: String? = nil) {
        self.code = code; self.name = name; self.sharedPool = sharedPool
    }

    private enum Key: CodingKey { case code, name, sharedPool }

    /// A binding stored before plans had names holds the bare code
    public init(from decoder: Decoder) throws {
        if let code = try? decoder.singleValueContainer().decode(String.self) {
            self.init(code: code, name: nil)
            return
        }
        let container = try decoder.container(keyedBy: Key.self)
        self.init(code: try container.decode(String.self, forKey: .code),
                  name: try container.decodeIfPresent(String.self, forKey: .name),
                  sharedPool: try container.decodeIfPresent(String.self, forKey: .sharedPool))
    }

    /// A provider's name for a plan, when it is short printable text: letters, digits, spaces, and the few marks plan
    /// names use
    static func displayName(_ value: Any?) -> String? {
        guard let name = (value as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty, name.count <= 64,
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || " +-.()".unicodeScalars.contains($0) })
        else { return nil }
        return name
    }

    /// A provider's code for a plan: lowercase ASCII letters, digits, and underscores
    static func wireCode(_ value: Any?) -> String? {
        guard let code = value as? String, !code.isEmpty, code.utf8.count <= 64,
              code.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else { return nil }
        return code
    }
}

public struct ProviderConnection: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let provider: MeterProvider
    public let title: String
    public let subtitle: String?
    public let plan: Plan?
    /// Who the account's last read found signed in, as a one-way hash, for a source whose account scope is its home
    /// rather than the account. Two homes with the same login are one account. Only Grok's read names one
    public let login: String?
    public init(id: String, provider: MeterProvider, title: String, subtitle: String? = nil, plan: Plan? = nil, login: String? = nil) {
        self.id = id; self.provider = provider; self.title = title; self.subtitle = subtitle; self.plan = plan; self.login = login
    }

    public func planned(_ plan: Plan?) -> ProviderConnection {
        ProviderConnection(id: id, provider: provider, title: title, subtitle: subtitle, plan: plan, login: login)
    }

    public func signedIn(_ login: String?) -> ProviderConnection {
        ProviderConnection(id: id, provider: provider, title: title, subtitle: subtitle, plan: plan, login: login)
    }
}
public struct ActiveBinding: Equatable, Codable, Sendable {
    public let connection: ProviderConnection
    public let generation: UUID
    public let scopes: [UsageScope]
}
public struct CollectionAttempt: Codable, Sendable {
    public let binding: ActiveBinding
    public let sourceID: String
    public let order: Int64
    public let startedAt: Date
    public let ownedScopeIDs: Set<String>
}
public struct SourceStatus: Equatable, Codable, Sendable {
    public let sourceID: String
    public let attemptedAt: Date
    public let lastSuccess: Date?
    public let failure: SourceFailure?
}
public struct ProviderSnapshot: Identifiable, Equatable, Sendable {
    public var id: String { connection.id }
    public let connection: ProviderConnection
    public let scopes: [UsageScope]
    public let metrics: [MetricState]
    public let series: [SeriesDescriptor]
    public let sources: [SourceStatus]
}
public struct QuotaSample: Equatable, Sendable {
    public let attemptedAt: Date
    public let reading: MetricReading?
    /// A changed segment must not connect to the preceding point.
    public let segment: Int
}
