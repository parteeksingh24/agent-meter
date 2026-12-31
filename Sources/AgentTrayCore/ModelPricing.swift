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

    /// Total prompt input tokens (uncached input plus cache reads and writes) used to evaluate context-length tiers
    var promptTotal: Int64 { Self.sum([input, cacheRead, cacheWrite, cacheWriteHour]) ?? .max }

    /// What `self` adds over `earlier`, per category and never negative. Both are running totals of one session
    func since(_ earlier: TokenBreakdown) -> TokenBreakdown {
        TokenBreakdown(zip(counts, earlier.counts).map { max(0, $0 - $1) })
    }

    /// The larger count in each category
    func union(_ other: TokenBreakdown) -> TokenBreakdown {
        TokenBreakdown(zip(counts, other.counts).map { max($0, $1) })
    }

    /// Saturating per-category sum
    func adding(_ other: TokenBreakdown) -> TokenBreakdown {
        TokenBreakdown(zip(counts, other.counts).map { lhs, rhs in
            let next = lhs.addingReportingOverflow(rhs)
            return next.overflow ? .max : next.partialValue
        })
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

/// Per-million-token USD list rates for one pricing tier (base or long-context)
struct RateCard: Equatable, Sendable {
    let input: Decimal
    let output: Decimal
    let cacheRead: Decimal
    let cacheWrite: Decimal

    /// Anthropic bills 1-hour cache writes at 2× the tier's base input rate
    /// (https://platform.claude.com/docs/en/about-claude/pricing, checked December 30, 2026). models.dev lists only
    /// the 5-minute write rate
    var cacheWriteHour: Decimal { input * 2 }

    func cost(_ tokens: TokenBreakdown) -> Decimal {
        (Decimal(tokens.input) * input + Decimal(tokens.output) * output
            + Decimal(tokens.cacheRead) * cacheRead + Decimal(tokens.cacheWrite) * cacheWrite
            + Decimal(tokens.cacheWriteHour) * cacheWriteHour) / 1_000_000
    }
}

/// Context-length pricing tier in USD per million tokens, applied to a single request whose total input exceeds `threshold`
struct ContextTier: Equatable, Sendable {
    let threshold: Int64
    let rates: RateCard

    var input: Decimal { rates.input }
    var output: Decimal { rates.output }
    var cacheRead: Decimal { rates.cacheRead }
    var cacheWrite: Decimal { rates.cacheWrite }

    init(threshold: Int64, input: Decimal, output: Decimal, cacheRead: Decimal, cacheWrite: Decimal) {
        self.threshold = threshold
        self.rates = RateCard(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }
}

/// List rates for one model in USD per million tokens. A cache rate the source omits is the input rate, so cached
/// input is never priced as free
struct ModelRates: Equatable, Sendable {
    let base: RateCard
    /// Context tiers sorted ascending by threshold, such as OpenAI's >272k or Haiku 5.5's >100k tier
    let contextTiers: [ContextTier]

    var input: Decimal { base.input }
    var output: Decimal { base.output }
    var cacheRead: Decimal { base.cacheRead }
    var cacheWrite: Decimal { base.cacheWrite }
    var cacheWriteHour: Decimal { base.cacheWriteHour }

    init(input: Decimal, output: Decimal, cacheRead: Decimal, cacheWrite: Decimal, contextTiers: [ContextTier] = []) {
        self.base = RateCard(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
        self.contextTiers = contextTiers.sorted { $0.threshold < $1.threshold }
    }

    /// Prices `tokens` in USD. Single-request events (`perRequest: true`) use the highest exceeded context tier when
    /// the model defines one; multi-response aggregates (`perRequest: false`) stay on base rates
    func cost(_ tokens: TokenBreakdown, perRequest: Bool) -> Decimal {
        card(for: tokens, perRequest: perRequest).cost(tokens)
    }

    private func card(for tokens: TokenBreakdown, perRequest: Bool) -> RateCard {
        guard perRequest, !contextTiers.isEmpty else { return base }
        let promptTokens = tokens.promptTotal
        return contextTiers.last(where: { promptTokens > $0.threshold })?.rates ?? base
    }
}

/// API list prices from models.dev (bundled snapshot or validated live cache), for an estimated API-equivalent cost.
/// That is not a bill: subscriptions, discounts, and fast/priority modes are not modeled. Single-request events apply
/// context-length tiers when the source defines them. A model the snapshot does not list is unpriced, never guessed
struct ModelPricing: Equatable, Sendable {
    static let trackedProviders = ["anthropic", "openai"]

    /// models.dev provider id, then normalized model id
    let rates: [String: [String: ModelRates]]
    /// False when the snapshot could not be loaded, distinct from a valid snapshot without matching rates
    let isAvailable: Bool
    /// ISO date string (`yyyy-MM-dd`) recorded in the snapshot, when present
    let fetched: String?
    /// Upstream models.dev commit recorded in the bundled snapshot, when present
    let commit: String?

    /// Ids that transcripts write but models.dev no longer lists, mapped to a listed model with the same rates.
    /// Each entry cites the provider's own price for the transcript's id
    static let aliases: [String: [String: String]] = [
        "openai": [
            // https://developers.openai.com/api/docs/models/gpt-5: $1.25 input, $0.125 cached, $10 output, as gpt-5.1
            "gpt-5": "gpt-5.1",
            // https://developers.openai.com/api/docs/models/gpt-5-codex: $1.25 input, $0.125 cached, $10 output, as gpt-5.1
            "gpt-5-codex": "gpt-5.1",
            // https://developers.openai.com/api/docs/models/gpt-5.1-codex: $1.25, $0.125, $10, as gpt-5.1
            "gpt-5.1-codex": "gpt-5.1",
            // https://developers.openai.com/api/docs/models/gpt-5.1-codex-mini: $0.25, $0.025, $2, as gpt-5-mini
            "gpt-5.1-codex-mini": "gpt-5-mini",
            // https://developers.openai.com/api/docs/models/gpt-5.1-codex-max: $1.25, $0.125, $10, as gpt-5.1
            "gpt-5.1-codex-max": "gpt-5.1",
            // https://developers.openai.com/api/docs/models/gpt-5.2-codex: $1.75, $0.175, $14, as gpt-5.2
            "gpt-5.2-codex": "gpt-5.2",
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
        fetched = nil
        commit = nil
    }

    init(rates: [String: [String: ModelRates]], fetched: String? = nil, commit: String? = nil) {
        self.rates = rates
        self.isAvailable = true
        self.fetched = fetched
        self.commit = commit
    }

    /// Reads the pruned snapshot's `providers` object: provider, then model id, then `input`, `output`, optional
    /// `cache_read`, `cache_write`, and `tiers`. A model without both an input and an output rate is left unpriced
    init(snapshot: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: snapshot) as? [String: Any],
              let providers = root["providers"] as? [String: [String: Any]] else { throw SourceFailure.invalidResponse }
        var rates: [String: [String: ModelRates]] = [:]
        for (provider, models) in providers {
            for case let (model, cost as [String: Any]) in models {
                guard let parsed = Self.parseModelRates(cost) else { continue }
                rates[provider, default: [:]][Self.normalize(model)] = parsed
            }
        }
        self.init(rates: rates, fetched: root["fetched"] as? String, commit: root["commit"] as? String)
    }

    /// Reads the full `https://models.dev/api.json` payload, keeping only `trackedProviders` (`anthropic`, `openai`)
    init(modelsDev data: Data, fetched: String?) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceFailure.invalidResponse
        }
        var rates: [String: [String: ModelRates]] = [:]
        for provider in Self.trackedProviders {
            guard let section = root[provider] as? [String: Any],
                  let models = section["models"] as? [String: Any] else { continue }
            for case let (model, entry as [String: Any]) in models {
                guard let cost = entry["cost"] as? [String: Any],
                      let parsed = Self.parseModelRates(cost) else { continue }
                rates[provider, default: [:]][Self.normalize(model)] = parsed
            }
        }
        self.init(rates: rates, fetched: fetched, commit: nil)
    }

    /// A remote refresh must supply a plausible set of models for every tracked provider before replacing cached rates:
    /// non-empty, and when compared against a populated bundled baseline, at least half as many models up to a floor
    /// of 5 (small enough to survive legitimate catalog consolidation, large enough to reject single-model stubs)
    func isPlausibleRemote(against baseline: ModelPricing? = nil) -> Bool {
        guard isAvailable else { return false }
        return Self.trackedProviders.allSatisfy { provider in
            let count = rates[provider]?.count ?? 0
            guard count > 0 else { return false }
            let baselineCount = baseline?.rates[provider]?.count ?? 0
            let minimum = baselineCount >= 2 ? min(5, max(1, baselineCount / 2)) : 1
            return count >= minimum
        }
    }

    /// Overlays `newer` rates on top of `self`, preserving historical bundled models that an upstream feed later pruned
    func merging(_ newer: ModelPricing) -> ModelPricing {
        var combined = rates
        for (provider, models) in newer.rates {
            var merged = combined[provider] ?? [:]
            for (id, modelRates) in models { merged[id] = modelRates }
            combined[provider] = merged
        }
        return ModelPricing(rates: combined, fetched: newer.fetched ?? fetched, commit: commit)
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

    /// True when a transcript model name identifies a real model rather than an empty or synthetic placeholder (`<synthetic>`)
    static func isRealModel(_ model: String?) -> Bool {
        guard let model else { return false }
        let normalized = normalize(model)
        guard !normalized.isEmpty else { return false }
        return !(normalized.hasPrefix("<") && normalized.hasSuffix(">"))
    }

    /// Serializes a pruned cache snapshot containing only the parsed provider rates
    func prunedSnapshotObject(fetched: String?, etag: String?, bundledCommit: String?, checkedAt: Date?) -> [String: Any] {
        var providersJSON: [String: [String: Any]] = [:]
        for (provider, models) in rates {
            var modelsJSON: [String: Any] = [:]
            for (id, modelRates) in models {
                var cost: [String: Any] = [
                    "input": NSDecimalNumber(decimal: modelRates.input),
                    "output": NSDecimalNumber(decimal: modelRates.output),
                    "cache_read": NSDecimalNumber(decimal: modelRates.cacheRead),
                    "cache_write": NSDecimalNumber(decimal: modelRates.cacheWrite),
                ]
                if !modelRates.contextTiers.isEmpty {
                    cost["tiers"] = modelRates.contextTiers.map { tier -> [String: Any] in
                        [
                            "threshold": tier.threshold,
                            "input": NSDecimalNumber(decimal: tier.input),
                            "output": NSDecimalNumber(decimal: tier.output),
                            "cache_read": NSDecimalNumber(decimal: tier.cacheRead),
                            "cache_write": NSDecimalNumber(decimal: tier.cacheWrite),
                        ]
                    }
                }
                modelsJSON[id] = cost
            }
            providersJSON[provider] = modelsJSON
        }
        var root: [String: Any] = ["providers": providersJSON]
        if let fetched { root["fetched"] = fetched }
        if let etag { root["etag"] = etag }
        if let bundledCommit { root["bundledCommit"] = bundledCommit }
        if let checkedAt { root["checkedAt"] = checkedAt.timeIntervalSince1970 }
        return root
    }

    private static func parseModelRates(_ cost: [String: Any]) -> ModelRates? {
        guard let input = rate(cost["input"]), let output = rate(cost["output"]) else { return nil }
        let tiers = parseContextTiers(cost["tiers"])
        return ModelRates(
            input: input, output: output,
            cacheRead: rate(cost["cache_read"]) ?? input,
            cacheWrite: rate(cost["cache_write"]) ?? input,
            contextTiers: tiers
        )
    }

    private static func parseContextTiers(_ raw: Any?) -> [ContextTier] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            let threshold: Int64?
            if let direct = CLIUsageSupport.integer(entry["threshold"]), direct > 0 {
                threshold = direct
            } else if let tier = entry["tier"] as? [String: Any], tier["type"] as? String == "context",
                      let size = CLIUsageSupport.integer(tier["size"]), size > 0 {
                threshold = size
            } else {
                threshold = nil
            }
            guard let threshold, let input = rate(entry["input"]), let output = rate(entry["output"]) else { return nil }
            return ContextTier(
                threshold: threshold, input: input, output: output,
                cacheRead: rate(entry["cache_read"]) ?? input,
                cacheWrite: rate(entry["cache_write"]) ?? input
            )
        }
    }

    /// Through the shortest decimal text, so 0.1 stays 0.1 rather than its binary approximation
    private static func rate(_ value: Any?) -> Decimal? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0 else { return nil }
        return Decimal(string: String(double), locale: Locale(identifier: "en_US_POSIX"))
    }
}
