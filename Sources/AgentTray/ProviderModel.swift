import AgentTrayCore
import Foundation

/// One provider as the UI sees it, derived from the store's deduplicated metrics and series.
/// Unsupported metrics never appear; unavailable ones keep their last-good reading and read as stale
struct ProviderModel: Identifiable {
    enum Phase: Equatable {
        /// Nothing published yet, or the first attempt is still running
        case loading
        /// The runtime has no collector for this provider
        case noSource
        /// Attempted, but there is nothing to show
        case failed(SourceFailure)
        /// The source ran and found nothing it can read here yet, such as a local store that does not exist
        case unsupported
        case ready
    }

    enum Headline {
        case allowance(AllowanceItem)
        case value(ValueItem)
    }

    let provider: MeterProvider
    let phase: Phase
    let allowances: [AllowanceItem]
    let values: [ValueItem]
    let series: [SeriesDescriptor]
    let sources: [SourceItem]
    let scopes: [UsageScope]
    /// Metrics whose last attempt failed, so a reading can report its own failure while its source succeeds
    var metricFailures: [MetricKey: SourceFailure] = [:]
    /// Distinct models used over each history range, read only by the facts that name them
    var modelCounts: [ValueItem] = []
    /// The account this model reads, when its tool has a row per account
    var account: ProviderAccount?
    /// The plan the account's source reported
    var plan: Plan?
    /// The plan the detail nav names under the account's name. A signed-out account's last plan may no longer be its
    /// plan, so it shows none, and an empty name is none
    var planName: String? {
        guard !sources.contains(where: { $0.status.failure == .signedOut }), let name = plan?.name, !name.isEmpty else { return nil }
        return name
    }
    /// Same-kind scopes the user chooses between, such as two accounts
    var selectableScopes: [UsageScope] = []
    var selectedScope: UsageScope?

    var row: RowID { account.map { .account($0.instance.provider, $0.id) } ?? .provider(provider) }
    var id: RowID { row }
    var name: String { provider.displayName }
    /// "Codex Personal": the provider and the user's name for the account, as the overview and the menu-bar name it
    var fullName: String { account?.name.map { "\(name) \($0)" } ?? name }

    /// The most relevant current failure among this model's own sources and metrics, even when last-good values remain
    var failure: SourceFailure? {
        (sources.compactMap(\.status.failure) + metricFailures.values).min { $0.rank < $1.rank }
    }

    /// Why the account's limits are missing, when the source that reports them failed and nothing last-good remains.
    /// Local history can still be current beside it
    var limitsRecovery: SourceFailure? {
        guard allowances.isEmpty else { return nil }
        return sources.filter(\.reportsAllowances).compactMap(\.status.failure).min { $0.rank < $1.rank }
    }
    var hasData: Bool { !allowances.isEmpty || !values.isEmpty || !series.isEmpty }
    /// Featured eligibility: a reading or a history to show
    var isCapable: Bool { phase == .ready && hasData }
    /// The headline is old for a reason other than a reset the sampler is about to re-read: no successful read for longer
    /// than its source allows, or a reset that passed while an on-demand source waits for the user
    var isStaleBeyondReset: Bool {
        guard case .allowance(let item) = headline else { return isStale }
        return item.isStale && !item.updatingAfterReset
    }
    /// Whether every source here is read without the user, so a failure is retried on its own. An on-demand source waits
    /// for the panel to open or Refresh, so its copy never says it is retrying
    var readsOnItsOwn: Bool { sources.allSatisfy(\.readsOnItsOwn) }
    /// A pool the account shares with other products, named once in the detail rather than in every limit's title
    var sharedPool: (name: String, note: String)? {
        guard provider == .grok, let pool = plan?.sharedPool else { return nil }
        return (pool, "Shared with the Grok apps, Grok on X, and Grok Build")
    }
    /// You use this provider here: it has readings, or a source that failed for a reason other than a missing CLI
    var isInUse: Bool {
        switch phase {
        case .ready: true
        case .failed(let failure): failure != .notInstalled
        case .loading, .noSource, .unsupported: false
        }
    }

    /// The allowance the provider leads with: the tightest gating one, since a used-up partial limit leaves the rest of
    /// the account working. A provider that reports only partial allowances leads with the tightest of those
    var leadAllowance: AllowanceItem? {
        let gating = allowances.filter { $0.reach == .gating }
        return (gating.isEmpty ? allowances : gating).min { $0.percentLeft < $1.percentLeft }
    }

    /// Partial allowances used up while the lead is not, such as a Claude Code model limit beside Weekly
    var reached: ReachedPartials? {
        guard let lead = leadAllowance, !lead.isExhausted else { return nil }
        let used = allowances.filter { $0.reach == .partial && $0.isExhausted }
        guard !used.isEmpty else { return nil }
        // A provider that meters pools apart names them "other models", beside a lead that meters its own models. Any
        // other pool reads by its name once, whichever of its windows ran out
        let pooled = Set(limits.pools.flatMap(\.rows).map(\.id))
        let names = used.map { provider.metersPoolsApart ? "other models" : pooled.contains($0.id) ? $0.poolName : $0.trackedName }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", ")
        return ReachedPartials(phrase: "\(names) at 0%", resetsAt: used.compactMap(\.allowance.resetsAt).min(),
                               shortened: ReachedPartials.middleCut(names).map { "\($0) at 0%" },
                               readsOnItsOwn: used.allSatisfy(\.readsOnItsOwn))
    }

    /// "Claude Code Weekly", or a label that already starts with the provider's name alone
    func named(_ label: String) -> String {
        label.hasPrefix(name) ? label : "\(fullName) \(label)"
    }

    /// Account-wide windowed allowances, shortest window first. Limits' picker lists windowed model limits after them
    var windows: [AllowanceItem] {
        allowances.filter { $0.allowance.windowMinutes != nil && $0.reach == .gating }
    }

    /// The lead allowance, else the user's own cycle spend, else the first reading that moves. An estimate never takes
    /// the value slot: it is not a bill, so it rides in the caption beside the tokens it prices
    var headline: Headline? {
        if let leadAllowance { return .allowance(leadAllowance) }
        return (values.first(where: \.isCycleSpend) ?? values.first(where: { $0.role != .estimatedSpend })).map(Headline.value)
    }

    /// The window shown beside an allowance, in its own scope: the first account window that is not the allowance
    func otherWindow(than item: AllowanceItem) -> AllowanceItem? {
        windows.first { $0.id != item.id && $0.id.scopeID == item.id.scopeID }
    }

    /// Today's estimate at API rates, when the source makes one
    var estimate: ValueItem? { values.first { $0.role == .estimatedSpend } }

    /// Distinct models with tokens over the range ending today, when the source counts them
    func modelsUsed(over range: HistoryRange) -> Int64? {
        modelCounts.lazy.compactMap { item -> Int64? in
            guard item.id.metric == "modelsUsed.\(range.rawValue)", case .count(let count, _, _) = item.reading.value else { return nil }
            return count
        }.first
    }

    var lastSuccess: Date? {
        sources.compactMap(\.status.lastSuccess).max()
    }

    /// The series that matches the headline's unit, so a cost headline gets cost bars; otherwise account
    /// series before this-machine ones, then by title
    var primarySeries: SeriesDescriptor? {
        if case .value(let item) = headline, case .money = item.reading.value,
           let cost = series.first(where: { !$0.key.metric.isCount }) {
            return cost
        }
        return series.first
    }

    /// Where Limits lists each allowance, decided in one place. Partial limits that share a pool and report more than one
    /// window, such as Antigravity's Claude and GPT models with a 5-hour and a weekly window, list in their pool's own
    /// section, never in the picker or the weekly section. A lone model limit, such as Claude Code's Fable, is not a pool
    var limits: LimitLayout {
        let partial = allowances.filter { $0.reach == .partial && $0.allowance.windowMinutes != nil }
        let pools = Dictionary(grouping: partial, by: \.poolName)
            .filter { $0.value.count > 1 }
            .map { LimitPool(name: $0.key, title: poolTitle($0.key), rows: $0.value) }
            .sorted { $0.name < $1.name }
        let pooled = Set(pools.flatMap(\.rows).map(\.id))
        // Shown only when the provider reports a model or other weekly limit; a lone weekly window is already the chart's
        // readout
        let weekly = allowances.filter { $0.allowance.windowMinutes == 10_080 && !pooled.contains($0.id) }
        let weeklyRows = weekly.contains { $0.reach == .partial }
            ? weekly.sorted { ($0.reach == .gating ? 0 : 1, $0.reading.label) < ($1.reach == .gating ? 0 : 1, $1.reading.label) }
            : []
        let shown = pooled.union(windows.map(\.id)).union(weeklyRows.map(\.id))
        return LimitLayout(picker: windows + partial.filter { !pooled.contains($0.id) }, weekly: weeklyRows, pools: pools,
                           included: allowances.filter { !shown.contains($0.id) })
    }

    /// "Claude and GPT models": Antigravity names its pools after model families, and its lead windows meter Gemini's
    func poolTitle(_ pool: String) -> String {
        provider == .antigravity ? "\(pool) models" : pool
    }

    /// What still works while the lead allowance is used up, in one place for the row, the featured block, and
    /// VoiceOver. Credits win over a banked reset because the provider spends them on its own, while a reset needs you.
    /// Only fresh readings count: a stale lead may have reset already, and a stale balance or pool may be gone
    var stillWorks: StillWorks? {
        guard let lead = leadAllowance, lead.isExhausted, !lead.isStale else { return nil }
        func fresh(_ metric: String) -> Decimal? {
            values.lazy.compactMap { item -> Decimal? in
                guard item.id.metric == metric, !item.isStale else { return nil }
                return switch item.reading.value {
                case .credits(let amount): amount
                case .money(let money, _, _): money.amount
                case .allowance, .count: nil
                }
            }.first
        }
        if (fresh("credits.balance") ?? 0) > 0 { return .credits }
        if (fresh("credits.extra-usage") ?? 0) > 0 { return .extraUsage }
        if let count = fresh("credits.resets"), count > 0 { return .resets(NSDecimalNumber(decimal: count).intValue) }
        guard provider.metersPoolsApart else { return nil }
        let partial = allowances.filter { $0.reach == .partial && !$0.isStale }
        let open = Dictionary(grouping: partial, by: \.poolName).values.contains { !$0.contains(where: \.isExhausted) }
        return open ? .otherModels : nil
    }

    /// The provider's own usage page, each checked signed in on October 8, 2026. Antigravity has none
    var usagePage: URL? {
        switch provider {
        case .claude: URL(string: "https://claude.ai/settings/usage")!
        case .codex: URL(string: "https://chatgpt.com/settings/usage?tab=overview")!
        case .grok: URL(string: "https://grok.com/?_s=usage")!
        case .antigravity: nil
        }
    }

    /// Freshness for this provider's footer: the newest success, and whether a source is retrying
    var freshness: (lastSuccess: Date?, failing: SourceFailure?) {
        (lastSuccess, sources.compactMap(\.status.failure).min { $0.rank < $1.rank })
    }

    /// The newest success among sources that are not failing, and whether they all read only this machine. A failed
    /// account must not borrow the age of a local scan that succeeded beside it
    var healthyFreshness: (lastSuccess: Date, machineOnly: Bool)? {
        let healthy = sources.filter { $0.status.failure == nil }
        guard let latest = healthy.compactMap(\.status.lastSuccess).max() else { return nil }
        return (latest, healthy.allSatisfy(\.isMachine))
    }

    var isStale: Bool {
        switch headline {
        case .allowance(let item): item.isStale
        case .value(let item): item.isStale
        case nil: false
        }
    }

    /// When the number on screen was read. It lives with the reading under its account's scope, so it outlasts signing
    /// out and back in, which clears the source's own `lastSuccess`, and never dates another account's number
    var headlineReadAt: Date? {
        switch headline {
        case .allowance(let item): item.reading.observedAt
        case .value(let item): item.reading.observedAt
        case nil: nil
        }
    }
}

struct AllowanceItem: Identifiable {
    let state: MetricState
    let reading: MetricReading
    let allowance: Allowance
    /// Too old to trust, or read before a reset that has since passed. Either way it draws dimmed
    let isStale: Bool
    /// The window reset after this reading and the sampler re-reads it just after, so the number is last window's until
    /// that read lands. An on-demand source has no such read, so its passed reset leaves this false and reads as stale
    var updatingAfterReset = false
    /// The sampler reads this limit's source without the user, so a passed reset reads "updating" rather than its age
    var readsOnItsOwn = true

    var id: MetricKey { state.key }
    var percentLeft: Double { allowance.percentLeft }
    /// The readout beside a meter: "62%" "left". Every provider reports usage from 0 to 100, so it never reads "over"
    var headroom: (value: String, caption: String) {
        (Format.left(percentLeft), "left")
    }
    /// A real 0% left, as distinct from no data
    var isExhausted: Bool { allowance.usedPercent >= 100 }
    var isLow: Bool { percentLeft <= 10 }

    /// A used-up window is "back" at its reset. One with room "resets"
    var resetVerb: String { isExhausted ? "back" : "resets" }

    /// A row's reset caption, lowercase as it joins a line: "back in 2h 29m", "resets Thu 02:53", or "not started" for a
    /// window that opens on first use. Nil when a running window reports no reset
    func resetPhrase(now: Date) -> String? {
        if let reset = allowance.resetsAt { return Format.resetPhrase(reset, now: now, verb: resetVerb, readsOnItsOwn: readsOnItsOwn) }
        return allowance.notStarted ? "not started" : nil
    }

    /// The headroom readout's caption: "left", or "left before reset" once an on-demand source's window has reset since
    /// this reading, so the number never reads as what is left now
    func readoutCaption(now: Date) -> String {
        guard !readsOnItsOwn, let reset = allowance.resetsAt, reset <= now else { return headroom.caption }
        return "\(headroom.caption) before reset"
    }

    /// VoiceOver's value for a limit, shared by its readout and rows: "61% left", what the view shows beside it, and
    /// "not current" while the value dims as stale, so a listener hears what a glance sees
    func spokenValue(_ detail: String?, caption: String? = nil) -> String {
        ["\(headroom.value) \(caption ?? headroom.caption)", detail, isStale ? "not current" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    /// A section header's shared reset: "Back Thu 19:00" only when every row under it is used up, and "Reset · updating",
    /// or "Reset 3h ago" for an on-demand source, once the moment passed, as each row under it would say
    static func sharedReset(_ reset: Date, of rows: [AllowanceItem], now: Date) -> String {
        guard reset > now else {
            return Format.resetPhrase(reset, now: now, readsOnItsOwn: rows.allSatisfy(\.readsOnItsOwn)).capitalizedFirst
        }
        return "\(rows.allSatisfy(\.isExhausted) ? "Back" : "Resets") \(Format.resetMoment(reset, now: now))"
    }

    /// A gating allowance covers the account or its lead pool. A partial one covers a subset, such as a Claude Code
    /// model, a Codex additional limit, or Antigravity's separately metered third-party models.
    enum Reach { case gating, partial }

    var reach: Reach {
        let metric = state.key.metric
        return switch state.key.provider {
        case .claude: metric.hasPrefix("allowance.model.") ? .partial : .gating
        case .codex: metric.hasPrefix("allowance.limit.") ? .partial : .gating
        case .grok: .gating
        case .antigravity: metric.hasPrefix("allowance.group.") ? .partial : .gating
        }
    }

    /// The pool a partial limit meters: "Claude and GPT" from "Claude and GPT · 5 hours", or the whole label
    var poolName: String {
        reading.label.components(separatedBy: " · ")[0]
    }

    /// Only Antigravity meters separate pools. Gemini owns the lead windows, never a partial window.
    var windowPool: String? {
        guard id.provider == .antigravity else { return nil }
        return reach == .gating ? "Gemini" : poolName
    }

    /// The lone window header and VoiceOver name the pool even without the picker for context.
    var windowTitle: String {
        windowPool.map { "\($0) \(title.lowercasedFirst)" } ?? title
    }

    /// The section already says "Weekly". Only an account-wide window covers all models.
    var weeklyRowTitle: String {
        windowPool ?? (reach == .gating ? "All models" : reading.label)
    }

    /// "5-hour", "Weekly": picker labels
    var shortTitle: String {
        switch allowance.windowMinutes {
        case 300: "5-hour"
        case 10_080: "Weekly"
        case 1_440: "Daily"
        default: reading.label
        }
    }

    /// The menu-bar name: account windows read "5-hour"; model and other limits keep their own label, "Fable"
    var trackedName: String {
        reach == .gating && allowance.windowMinutes != nil ? shortTitle : reading.label
    }

    /// "Monthly", "Weekly", "Daily": how often a billing-cycle allowance renews
    var cycleName: String? {
        guard let period = allowance.period else { return nil }
        let days = period.end.timeIntervalSince(period.start) / 86_400
        switch days {
        case 0.9...1.1: return "Daily"
        case 6.5...7.5: return "Weekly"
        case 27...32: return "Monthly"
        default: return nil
        }
    }

    /// "5-hour limit", "Weekly limit": the featured header's caption, the same word as the overview row.
    /// Model and other limits keep their own label
    var headerTitle: String {
        guard reach == .gating else { return reading.label }
        return switch allowance.windowMinutes {
        case 300, 10_080, 1_440: "\(shortTitle) limit"
        default: reading.label
        }
    }

    /// "5-hour limit", "Weekly limit", or the provider's own label
    var title: String {
        switch allowance.windowMinutes {
        case 300, 10_080, 1_440: "\(shortTitle) limit"
        default: reading.label
        }
    }

    var meterTone: UsageMeter.Tone {
        if isExhausted { return .exhausted }
        return isLow ? .warning : .accent
    }

}

/// Each allowance's place in Limits. The picker and the weekly section can share the account's weekly window
struct LimitLayout {
    /// The account windows, then every model or other limit with a window that no pool lists
    let picker: [AllowanceItem]
    /// Weekly rows under the chart, the account-wide row first
    let weekly: [AllowanceItem]
    let pools: [LimitPool]
    /// Neither a window nor a weekly row: billing-cycle allowances and other limits
    let included: [AllowanceItem]
}

/// Partial limits metered as one pool, listed under `title` with a row per window
struct LimitPool {
    /// "Claude and GPT"
    let name: String
    /// "Claude and GPT models"
    let title: String
    /// Shortest window first
    let rows: [AllowanceItem]
}

/// The lead allowance's state, with the news its caption carries. A lead with room reports the partial limits used up
/// beside it, and a used-up lead reports what still works. Never both
enum LeadState: Equatable {
    case open(reached: ReachedPartials?)
    case usedUp(stillWorks: StillWorks?)
}

/// What still works while the lead allowance is used up. The row says it after the day the lead is back
enum StillWorks: Equatable {
    case credits
    /// Claude's extra usage, billed monthly up to a cap rather than prepaid, keeps Anthropic's name
    case extraUsage
    case resets(Int)
    case otherModels

    var phrase: String {
        switch self {
        case .credits: "credits available"
        case .extraUsage: "extra usage available"
        case .resets(let count): "\(count) \(count == 1 ? "reset" : "resets") available"
        case .otherModels: "other models available"
        }
    }
}

/// The partial allowances a provider used up beside its lead. The lead's caption carries them
struct ReachedPartials: Equatable {
    /// "Fable at 0%", "other models at 0%"
    let phrase: String
    /// The soonest of their resets, when some of the blocked usage returns
    let resetsAt: Date?
    /// What VoiceOver reads after the headroom: the phrase, or a fuller "Other Models used up, back November 4"
    let spoken: String
    /// The phrase with its names cut in the middle, longest first, for a row too narrow for the whole phrase. The cut
    /// keeps "at 0%", the news, which an end truncation would drop
    let shortened: [String]
    /// Their source is read without the user, so a passed reset reads "updating" rather than its age
    let readsOnItsOwn: Bool

    init(phrase: String, resetsAt: Date?, spoken: String? = nil, shortened: [String] = [], readsOnItsOwn: Bool = true) {
        self.phrase = phrase
        self.resetsAt = resetsAt
        self.spoken = spoken ?? phrase
        self.shortened = shortened
        self.readsOnItsOwn = readsOnItsOwn
    }

    /// "GPT-5.5-Codex-Max…Weekly" and shorter, three characters at a time, down to eight kept
    static func middleCut(_ names: String) -> [String] {
        let characters = Array(names)
        return stride(from: characters.count - 3, through: 8, by: -3).map { kept in
            let head = String(characters.prefix((kept + 1) / 2)).trimmingCharacters(in: .whitespaces)
            let tail = String(characters.suffix(kept / 2)).trimmingCharacters(in: .whitespaces)
            // A cut that lands on a separator keeps its space, "GPT-5.5… · Weekly", never "GPT-5.5…· Weekly"
            return head + "…" + (tail.first == "·" ? " " : "") + tail
        }
    }
}

struct ValueItem: Identifiable {
    let state: MetricState
    let reading: MetricReading
    let isStale: Bool

    var id: MetricKey { state.key }

    var role: MoneyRole? {
        if case .money(_, let role, _) = reading.value { role } else { nil }
    }

    var formatted: String {
        switch reading.value {
        case .money(let money, _, _): Format.money(money.amount, currency: money.currency)
        case .credits(let amount): Format.credits(amount)
        case .count(let count, _, _): Format.compact(Decimal(count))
        case .allowance(let allowance): Format.left(allowance.percentLeft)
        }
    }

    var compactFormatted: String {
        if case .money(let money, _, _) = reading.value {
            return Format.money(money.amount, currency: money.currency, compact: true)
        }
        return formatted
    }

    /// Short unit or role caption: "balance", "this cycle", "credits", "tokens"
    var caption: String {
        switch reading.value {
        case .money(_, let role, let period):
            if let period, period.end.timeIntervalSince(period.start) <= 86_400 { return "today" }
            if let period, role == .actualSpend || role == .estimatedSpend, period.isMonthToDate { return "this month" }
            switch role {
            case .balance: return "balance"
            case .budget: return "left"
            case .budgetSpend: return "of budget"
            case .includedUsage: return "included"
            case .estimatedSpend: return period == nil ? "estimated" : "est. this cycle"
            case .actualSpend: return period == nil ? "spent" : "this cycle"
            }
        case .credits: return reading.label.lowercased()
        case .count(_, let unit, let period):
            let today = period.map { $0.end.timeIntervalSince($0.start) <= 86_400 } ?? false
            return today ? "\(Format.countUnit(unit)) today" : Format.countUnit(unit)
        case .allowance: return "left"
        }
    }

    /// The label over the value. A caption that adds information joins the title ("Spend, this month"); one the label
    /// already says is dropped ("Credits" over "24,564.51", "Prepaid balance" over "$12.50")
    var fact: FactTiles.Fact {
        let title = reading.label.localizedCaseInsensitiveContains(caption) ? reading.label : "\(reading.label), \(caption)"
        return FactTiles.Fact(title: title, value: formatted, stale: isStale)
    }

    /// Balances and spend lead; counts follow
    fileprivate var rank: Int {
        switch reading.value {
        case .money(_, .balance, _): 0
        case .money(_, .actualSpend, _): 1
        case .money: 2
        case .credits: 3
        case .count: 4
        case .allowance: 5
        }
    }
}

struct SourceItem: Identifiable {
    let connectionID: String
    let status: SourceStatus
    /// Reads this Mac's own records rather than an account
    var isMachine = false
    /// The scopes its connection is bound to. A signed-out connection has none
    var scopeIDs: Set<String> = []
    /// The plan its connection's binding holds, so a model narrowed to one account keeps that account's plan
    var plan: Plan?
    /// The account's limits come from this source, so its failure explains their absence
    var reportsAllowances = false
    /// The sampler reads it without the user, so it retries a failure on its own
    var readsOnItsOwn = true
    /// Two connections can run the same source type
    var id: String { connectionID + ":" + status.sourceID }

}

extension SourceFailure {
    /// Row and footer copy: "Signed out", as Paper's disconnected row reads
    var status: String { status(retrying: true) }

    /// A transient failure says "retrying" only while its source retries on its own
    func status(retrying: Bool) -> String {
        switch self {
        case .signedOut: "Signed out"
        case .permissionDenied: "No usage access"
        case .notInstalled: "CLI not installed"
        case .outdated: "CLI needs an update"
        case .timedOut: retrying ? "Timed out · retrying" : "Timed out"
        case .invalidResponse: "Unsupported response"
        case .unavailable: retrying ? "Unavailable · retrying" : "Unavailable"
        }
    }

    /// A timeout, an outage, or a response Agent Meter can't read. The next read may clear it with nothing for you to do
    var isTransient: Bool {
        switch self {
        case .timedOut, .unavailable, .invalidResponse: true
        case .signedOut, .permissionDenied, .notInstalled, .outdated: false
        }
    }

    /// Signed out and denied need the user; the rest retry on their own, or at the next Refresh or panel open for an
    /// on-demand source. A CLI that isn't found is a tool you may not use at all, so it reads in gray, never in error red
    var needsUser: Bool {
        self == .signedOut || self == .permissionDenied
    }

    var rank: Int {
        switch self {
        case .signedOut: 0
        case .permissionDenied: 1
        case .notInstalled: 2
        case .outdated: 3
        case .timedOut: 4
        case .invalidResponse: 5
        case .unavailable: 6
        }
    }
}

extension ProviderModel {
    /// Every connection the provider has, as one model
    @MainActor
    static func build(_ provider: MeterProvider, store: UsageStore, now: Date = Date()) -> ProviderModel {
        build(.provider(provider), store: store, now: now)
    }

    /// One overview row, built only from the connections it owns: a Codex account never sees another home's sources
    @MainActor
    static func build(_ row: RowID, store: UsageStore, now: Date = Date()) -> ProviderModel {
        var model = build(row.provider, snapshots: store.snapshots(for: row), store: store, now: now)
        if case .account(let provider, let id) = row { model.account = store.accounts[provider]?.account(id: id) }
        return model
    }

    /// The model from exactly these connections. Sources, failure, and recovery come only from them
    @MainActor
    static func build(_ provider: MeterProvider, snapshots: [ProviderSnapshot], store: UsageStore, now: Date = Date()) -> ProviderModel {
        var seenMetrics = Set<MetricKey>()
        let states = snapshots.flatMap(\.metrics).filter { seenMetrics.insert($0.key).inserted }
        var allowances: [AllowanceItem] = []
        var values: [ValueItem] = []
        var modelCounts: [ValueItem] = []
        var metricFailures: [MetricKey: SourceFailure] = [:]
        for state in states {
            if case .unavailable(let reason) = state.outcome { metricFailures[state.key] = reason }
            guard let reading = state.visibleReading else { continue }
            let stale = store.isStale(state, now: now)
            if case .allowance(let allowance) = reading.value {
                let passed = allowance.resetsAt.map { $0 <= now } ?? false
                let readsOnItsOwn = store.readsOnItsOwn(provider, sourceID: state.sourceID)
                allowances.append(AllowanceItem(state: state, reading: reading, allowance: allowance, isStale: stale || passed,
                                                updatingAfterReset: passed && readsOnItsOwn, readsOnItsOwn: readsOnItsOwn))
            } else if case .count(_, .models, _) = reading.value {
                modelCounts.append(ValueItem(state: state, reading: reading, isStale: stale))
            } else {
                values.append(ValueItem(state: state, reading: reading, isStale: stale))
            }
        }
        allowances.sort {
            ($0.allowance.windowMinutes ?? .max, $0.reading.label) < ($1.allowance.windowMinutes ?? .max, $1.reading.label)
        }
        values.sort { ($0.rank, $0.reading.label) < ($1.rank, $1.reading.label) }

        var seenSeries = Set<SeriesKey>()
        let stored = snapshots.flatMap(\.series).filter { seenSeries.insert($0.key).inserted }
        let series = stored.sorted {
            let lhs = ($0.scope.kind == .machine ? 1 : 0, $0.key.metric.isCount ? 0 : 1, $0.title)
            let rhs = ($1.scope.kind == .machine ? 1 : 0, $1.key.metric.isCount ? 0 : 1, $1.title)
            return lhs < rhs
        }
        let sources = snapshots.flatMap { snapshot in
            snapshot.sources.map { SourceItem(connectionID: snapshot.connection.id, status: $0,
                                              isMachine: snapshot.scopes.contains { $0.kind == .machine },
                                              scopeIDs: Set(snapshot.scopes.map(\.id)), plan: snapshot.connection.plan,
                                              reportsAllowances: store.reportsAllowances(provider, sourceID: $0.sourceID),
                                              readsOnItsOwn: store.readsOnItsOwn(provider, sourceID: $0.sourceID)) }
        }.sorted { $0.id < $1.id }
        var seenScopes = Set<String>()
        let scopes = snapshots.flatMap(\.scopes).filter { seenScopes.insert($0.id).inserted }

        let failures = sources.compactMap(\.status.failure) + metricFailures.values
        let failure = failures.min { $0.rank < $1.rank }
        let phase: Phase
        if !allowances.isEmpty || !values.isEmpty || !series.isEmpty {
            phase = .ready
        } else if (store.revision == 0 && !store.storageFailed)
                    || (store.refreshing && sources.allSatisfy { $0.status.lastSuccess == nil && $0.status.failure == nil }) {
            // Only a first-ever fetch loads; a later refresh keeps the row's shape until its data changes
            phase = .loading
        } else if let failure {
            phase = .failed(failure)
        } else if !states.isEmpty, states.allSatisfy({ $0.outcome == .unsupported }) {
            phase = .unsupported
        } else if snapshots.isEmpty {
            phase = .noSource
        } else {
            phase = .ready
        }
        var model = ProviderModel(provider: provider, phase: phase, allowances: allowances, values: values, series: series,
                                  sources: sources, scopes: scopes, metricFailures: metricFailures, modelCounts: modelCounts)
        model.plan = snapshots.lazy.compactMap(\.connection.plan).first
        return model
    }
}

extension UsagePeriod {
    /// Starts on the first of a month in its own timezone and ends within that month
    var isMonthToDate: Bool {
        guard let zone = TimeZone(identifier: timeZoneID) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let month = calendar.dateInterval(of: .month, for: start) else { return false }
        return month.start == start && end <= month.end
    }
}

extension ProviderModel {
    /// Keeps one scope from every same-kind group of two or more, so indistinguishable accounts or resources never
    /// mix. The saved choice picks within its own group; other groups keep their first scope by label. The selector
    /// offers the largest group, and a stale choice falls back to that group's first scope. A connection bound only to
    /// set-aside scopes leaves with its sources, so its failure never reads as the chosen scope's
    func scoped(to scopeID: String?) -> ProviderModel {
        let groups = Dictionary(grouping: scopes, by: \.kind).values
            .filter { $0.count > 1 }
            .map { $0.sorted { ($0.label, $0.id) < ($1.label, $1.id) } }
        guard !groups.isEmpty else { return self }
        var excluded = Set<String>()
        var chosenByGroup: [(group: [UsageScope], chosen: UsageScope)] = []
        for group in groups {
            let chosen = group.first { $0.id == scopeID } ?? group[0]
            excluded.formUnion(group.map(\.id).filter { $0 != chosen.id })
            chosenByGroup.append((group, chosen))
        }
        var model = ProviderModel(
            provider: provider, phase: phase,
            allowances: allowances.filter { !excluded.contains($0.id.scopeID) },
            values: values.filter { !excluded.contains($0.id.scopeID) },
            series: series.filter { !excluded.contains($0.key.scopeID) },
            sources: sources.filter { $0.scopeIDs.isEmpty || !$0.scopeIDs.isSubset(of: excluded) },
            scopes: scopes.filter { !excluded.contains($0.id) },
            metricFailures: metricFailures.filter { !excluded.contains($0.key.scopeID) },
            modelCounts: modelCounts.filter { !excluded.contains($0.id.scopeID) },
            account: account
        )
        let offered = chosenByGroup.max { $0.group.count < $1.group.count }!
        model.selectableScopes = offered.group
        model.selectedScope = offered.chosen
        model.plan = model.sources.lazy.compactMap(\.plan).first
        return model
    }
}

extension SeriesDescriptor {
    /// The provider labels days with its own calendar dates; the timezone behind them is unknown
    var usesProviderDates: Bool { key.dataset == "provider-calendar-dates" }

    /// How the date axis is labeled, when its days are known to end at a different hour than the Mac's. A provider
    /// that dates its own days says nothing: the caption would name no hour the reader can act on
    var dayBasis: String? {
        if usesProviderDates { return nil }
        if key.timeZoneID != TimeZone.current.identifier,
           TimeZone(identifier: key.timeZoneID)?.secondsFromGMT() != TimeZone.current.secondsFromGMT() {
            return key.timeZoneID == "UTC" ? "UTC days" : key.timeZoneID
        }
        return nil
    }

    /// Picker title: "Tokens", "Actual cost", "Input tokens"
    var metricTitle: String {
        switch key.metric {
        case .tokens: "Token usage"
        case .inputTokens: "Input tokens"
        case .outputTokens: "Output tokens"
        case .requests: "Requests"
        case .actualCost: "Actual cost"
        case .estimatedCost: "Estimated cost"
        case .includedCost: "Included cost"
        }
    }

    /// "Tokens", "Requests", "Cost": the unit a chart counts
    var unitTitle: String {
        switch key.metric {
        case .tokens, .inputTokens, .outputTokens: "Tokens"
        case .requests: "Requests"
        case .actualCost, .estimatedCost, .includedCost: "Cost"
        }
    }

    /// The visible scope label: "This machine", "Account", or the provider's own
    var scopeLabel: String { scope.label }

    /// "At API rates" for an estimate priced from list rates rather than any bill
    var rateBasis: String? {
        if case .estimatedCost = key.metric, key.dataset == "local-transcripts" { return "At API rates" }
        return nil
    }
}

extension MeterProvider {
    /// Meters its partial pools apart from the lead, so a used-up lead leaves them working: Antigravity's Gemini windows
    /// lead, and its other models draw on their own pool. A used-up Claude Code or Codex account window blocks their
    /// partial limits too
    var metersPoolsApart: Bool { self == .antigravity }

    /// What gives the provider something to read, while its source finds nothing here
    var firstStep: String { "Nothing to read on this Mac yet" }
}
