import Foundation

/// Tokens split the way an API bills them. `input` is uncached input; `output` already includes reasoning.
/// `cacheWrite` is a default (5-minute) cache write and `cacheWriteHour` an Anthropic 1-hour cache write
struct TokenBreakdown: Equatable, Sendable {
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0
    var cacheWriteHour: Int64 = 0

    /// Nil when a count is negative or the counts overflow together
    init?(input: Int64, output: Int64, cacheRead: Int64 = 0, cacheWrite: Int64 = 0, cacheWriteHour: Int64 = 0) {
        let counts = [input, output, cacheRead, cacheWrite, cacheWriteHour]
        guard counts.allSatisfy({ $0 >= 0 }), Self.sum(counts) != nil else { return nil }
        self.init(counts)
    }

    init() {}

    private init(_ counts: [Int64]) {
        (input, output, cacheRead, cacheWrite, cacheWriteHour) = (counts[0], counts[1], counts[2], counts[3], counts[4])
    }

    private var counts: [Int64] { [input, output, cacheRead, cacheWrite, cacheWriteHour] }

    /// Saturates rather than traps: `since` and `union` build breakdowns without the initializer's check
    var total: Int64 { Self.sum(counts) ?? .max }

    /// What `self` adds over `earlier`, per category and never negative. Both are running totals of one session
    func since(_ earlier: TokenBreakdown) -> TokenBreakdown {
        TokenBreakdown(zip(counts, earlier.counts).map { max(0, $0 - $1) })
    }

    /// The larger count in each category
    func union(_ other: TokenBreakdown) -> TokenBreakdown {
        TokenBreakdown(zip(counts, other.counts).map { max($0, $1) })
    }

    private static func sum(_ counts: [Int64]) -> Int64? {
        var total: Int64 = 0
        for count in counts {
            let next = total.addingReportingOverflow(count)
            guard !next.overflow else { return nil }
            total = next.partialValue
        }
        return total
    }
}

/// List rates for one model in USD per million tokens. A cache rate the source omits is the input rate, so cached
/// input is never priced as free
struct ModelRates: Equatable, Sendable {
    let input: Decimal
    let output: Decimal
    let cacheRead: Decimal
    let cacheWrite: Decimal

    /// "1-hour cache write tokens are 2 times the base input tokens price", in Anthropic's prompt caching guide
    /// (https://platform.claude.com/docs/en/build-with-claude/prompt-caching, checked October 8, 2026). models.dev
    /// lists only the 5-minute write rate
    var cacheWriteHour: Decimal { input * 2 }

    func cost(_ tokens: TokenBreakdown) -> Decimal {
        (Decimal(tokens.input) * input + Decimal(tokens.output) * output + Decimal(tokens.cacheRead) * cacheRead
            + Decimal(tokens.cacheWrite) * cacheWrite + Decimal(tokens.cacheWriteHour) * cacheWriteHour) / 1_000_000
    }
}

/// API list prices from a pruned models.dev snapshot, for an estimated API-equivalent cost. That is not a bill:
/// subscriptions, discounts, long-context tiers, and fast modes are not modeled, and every request is priced at the
/// model's base rates. A model the snapshot does not list is unpriced, never guessed
struct ModelPricing: Sendable {
    /// models.dev provider id, then normalized model id
    private let rates: [String: [String: ModelRates]]
    /// False when the snapshot could not be loaded, distinct from a valid snapshot without matching rates
    let isAvailable: Bool

    /// Ids that transcripts write but models.dev no longer lists, mapped to a listed model with the same rates.
    /// Each entry cites the provider's own price for the transcript's id
    static let aliases: [String: [String: String]] = [
        "openai": [
            // https://developers.openai.com/api/docs/models/gpt-5-codex: $1.25 input, $0.125 cached, $10 output, as gpt-5
            "gpt-5-codex": "gpt-5",
            // https://developers.openai.com/api/docs/models/gpt-5.1-codex-max: $1.25, $0.125, $10, as gpt-5.1
            "gpt-5.1-codex-max": "gpt-5.1",
        ],
    ]

    /// The snapshot in `Resources/model-pricing.json`, from the resource bundle in the app's Contents/Resources or
    /// beside the executable. Not `Bundle.module`: its accessor stops the process when the bundle is missing and never
    /// searches Contents/Resources. A failed load withholds cost updates
    static let bundled = load(bundle: Bundle.main.url(forResource: "AgentTray_AgentTrayCore", withExtension: "bundle"))

    static func load(bundle url: URL?) -> ModelPricing {
        guard let resource = url.flatMap(Bundle.init(url:))?.url(forResource: "model-pricing", withExtension: "json"),
              let data = try? Data(contentsOf: resource), let pricing = try? ModelPricing(snapshot: data) else {
            return ModelPricing()
        }
        return pricing
    }

    private init() {
        rates = [:]
        isAvailable = false
    }

    init(rates: [String: [String: ModelRates]]) {
        self.rates = rates
        isAvailable = true
    }

    /// Reads the snapshot's `providers` object: provider, then model id, then `input`, `output`, and optional
    /// `cache_read` and `cache_write`. A model without both an input and an output rate is left unpriced
    init(snapshot: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: snapshot) as? [String: Any],
              let providers = root["providers"] as? [String: [String: Any]] else { throw SourceFailure.invalidResponse }
        var rates: [String: [String: ModelRates]] = [:]
        for (provider, models) in providers {
            for case let (model, cost as [String: Any]) in models {
                guard let input = Self.rate(cost["input"]), let output = Self.rate(cost["output"]) else { continue }
                rates[provider, default: [:]][Self.normalize(model)] = ModelRates(
                    input: input, output: output,
                    cacheRead: Self.rate(cost["cache_read"]) ?? input, cacheWrite: Self.rate(cost["cache_write"]) ?? input)
            }
        }
        self.init(rates: rates)
    }

    /// Exact id first, then an explicit alias. Dates and other suffixes are never stripped generically: a dated id
    /// can carry a different price than its family's newest model
    func rates(provider: String, model: String) -> ModelRates? {
        let id = Self.normalize(model)
        guard let listed = rates[provider] else { return nil }
        if let exact = listed[id] { return exact }
        return Self.aliases[provider]?[id].flatMap { listed[$0] }
    }

    /// Lowercased and trimmed, without a bracketed variant such as Claude Code's `claude-fable-5-1[1m]`
    static func normalize(_ model: String) -> String {
        let lowered = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.firstIndex(of: "[").map { String(lowered[..<$0]) } ?? lowered
    }

    /// Through the shortest decimal text, so 0.1 stays 0.1 rather than its binary approximation
    private static func rate(_ value: Any?) -> Decimal? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0 else { return nil }
        return Decimal(string: String(double), locale: Locale(identifier: "en_US_POSIX"))
    }
}
