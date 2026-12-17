import AgentTrayCore
import Foundation

/// Customize's Featured limit: Automatic, or one metric pinned to its exact provider and account or resource
enum FeaturedChoice: Hashable {
    case automatic
    case pinned(MetricKey)

    /// A pin saves its key's JSON, the format Icon tracks wrote, so an earlier choice loads as a pin. Anything else,
    /// including the `null` an earlier Automatic saved, is Automatic
    init(saved: Data?) {
        self = saved.flatMap { try? JSONDecoder().decode(MetricKey.self, from: $0) }.map(Self.pinned) ?? .automatic
    }

    var saved: Data? {
        guard case .pinned(let key) = self else { return nil }
        return try? JSONEncoder().encode(key)
    }
}

/// The one reading the menu-bar icon draws and the overview's featured block leads with. Neither surface picks its own
struct FeaturedReading {
    enum Origin: Equatable {
        case automatic
        case pinned(MetricKey)
    }

    /// What opening the featured block shows. The detail takes nothing else from the featured reading
    enum Opening: Equatable {
        /// The provider's detail on this account or resource, saved as its choice first, or on the overview's for nil.
        /// Limits opens on `metric`, or on the lead allowance for nil
        case detail(scopeID: String?, metric: MetricKey?)
        /// The pin has no reading. The detail shows its missing state under the pin's chip, dashed when its account or
        /// resource is gone, and saves no account
        case notReporting(MetricKey)
    }

    enum Freshness {
        case live
        /// The last-good reading, after a failure the source retries on its own
        case stale
        /// A pin whose metric its account no longer reports. It never stands in another metric
        case notReporting
    }

    /// The featured provider, narrowed to the account or resource it shows
    let model: ProviderModel
    /// Nil when Automatic's provider only keeps history, or when a pin is not reporting
    let lead: ProviderModel.Headline?
    let origin: Origin

    var provider: MeterProvider { model.provider }
    var row: RowID { model.row }

    /// Beside an allowance lead: the featured block's compact row and the icon's second bar
    var otherWindow: AllowanceItem? {
        guard case .allowance(let item) = lead else { return nil }
        return model.otherWindow(than: item)
    }

    /// A pin can feature another account than the overview's, so opening it selects that account in the detail. A pin
    /// with no reading opens its missing state, never another window. Before the first collection the detail shows its
    /// own loading state
    var opening: Opening {
        let window: MetricKey? = if case .allowance(let item) = lead { item.id } else { nil }
        guard case .pinned(let key) = origin else { return .detail(scopeID: nil, metric: window) }
        if lead == nil { return model.phase == .loading ? .detail(scopeID: nil, metric: key) : .notReporting(key) }
        return .detail(scopeID: model.selectableScopes.contains { $0.id == key.scopeID } ? key.scopeID : nil, metric: window)
    }

    var freshness: Freshness {
        switch lead {
        case .allowance(let item): item.isStale ? .stale : .live
        case .value(let item): item.isStale ? .stale : .live
        case nil: origin == .automatic ? .live : .notReporting
        }
    }

    /// A pin features its own provider, account, and metric, favorite or not. Each Codex account is its own row, so a
    /// pin reads the row that reports its account, and a hidden account's pin is not reporting. Automatic features the
    /// top capable shown favorite at its headline: its lead allowance, else its main value. With no capable
    /// favorite, the first row with an allowance. `model` returns a row with every account or resource it reports, and
    /// Automatic narrows each to the overview's choice in `scopeSelection`
    static func resolve(_ choice: FeaturedChoice, favorites: [RowID], rows: [RowID], scopeSelection: [String: String],
                        model: (RowID) -> ProviderModel) -> FeaturedReading? {
        switch choice {
        case .pinned(let key):
            let candidates = rows.filter { $0.provider == key.provider }.map(model)
            let owner = candidates.first { $0.scopes.contains { $0.id == key.scopeID } }
                ?? candidates.first ?? model(.provider(key.provider))
            let pinned = owner.pinned(to: key.scopeID)
            let lead = pinned.allowances.first { $0.id == key }.map(ProviderModel.Headline.allowance)
                // Customize no longer offers values; one pinned earlier keeps its reading without a number
                ?? pinned.values.first { $0.id == key }.map(ProviderModel.Headline.value)
            return FeaturedReading(model: pinned, lead: lead, origin: .pinned(key))
        case .automatic:
            func overview(_ row: RowID) -> ProviderModel { model(row).scoped(to: scopeSelection[row.provider.rawValue]) }
            if let top = favorites.filter(rows.contains).map(overview).first(where: \.isCapable) {
                return FeaturedReading(model: top, lead: top.headline, origin: .automatic)
            }
            for row in rows {
                let candidate = overview(row)
                if let item = candidate.leadAllowance { return FeaturedReading(model: candidate, lead: .allowance(item), origin: .automatic) }
            }
            return nil
        }
    }
}

extension ProviderModel {
    /// The provider narrowed to a pin's account or resource. `scoped(to:)` would stand the group's first in for one that
    /// is gone, so a gone one reads none of the remaining accounts' allowances, failure, or recovery
    func pinned(to scopeID: String) -> ProviderModel {
        guard !scopes.isEmpty, !scopes.contains(where: { $0.id == scopeID }) else { return scoped(to: scopeID) }
        return ProviderModel(provider: provider, phase: .ready, allowances: [], values: [], series: [], sources: [], scopes: [], account: account)
    }
}

// MARK: - Menu-bar icon

extension FeaturedReading {
    /// Fraction of the allowance left, or nil when the lead has no bound
    var percentLeft: Double? {
        guard case .allowance(let item) = lead else { return nil }
        return item.percentLeft
    }

    var secondaryPercentLeft: Double? { otherWindow?.percentLeft }

    /// Partial allowances used up beside the lead. A pin features exactly its metric, so only Automatic reports them
    var reached: ReachedPartials? { origin == .automatic ? model.reached : nil }

    /// What still works while the lead is used up. Like `reached`, only Automatic, whose lead is the provider's
    var stillWorks: StillWorks? { origin == .automatic ? model.stillWorks : nil }

    /// The featured block's header caption, longest first: "Weekly limit · Fable at 0%" or "Weekly limit · credits
    /// available", then the news alone
    var captions: [String] {
        guard case .allowance(let item) = lead else { return [] }
        if let reached { return ["\(item.headerTitle) · \(reached.phrase)", reached.phrase.capitalizedFirst] }
        if let stillWorks { return ["\(item.headerTitle) · \(stillWorks.phrase)", stillWorks.phrase.capitalizedFirst] }
        return [item.headerTitle]
    }

    /// Only a percent sits beside the icon
    var number: String? {
        percentLeft.map { Format.left($0) }
    }

    /// What Automatic names in Customize: "Claude Code 5-hour", "Codex Personal Weekly", or "Claude Code Fable", or the row
    /// alone when nothing has a percent
    var title: String {
        if case .allowance(let item) = lead { return model.named(item.trackedName) }
        return model.fullName
    }

    /// Customize's line under Featured limit while the featured limit's source is read only when you ask, since the
    /// menu-bar number never reads it: "Antigravity doesn't update in the background."
    var onDemandNote: String? {
        guard case .allowance(let item) = lead, !item.readsOnItsOwn else { return nil }
        return "\(model.name) doesn't update in the background."
    }

    var spoken: String {
        let name = model.fullName
        let stale = freshness == .stale ? ", not current" : ""
        return switch lead {
        case .allowance(let item):
            "\(model.named(item.title)), \(item.headroom.value) \(item.headroom.caption)\(reached.map { ", \($0.spoken)" } ?? "")"
                + "\(stillWorks.map { ", \(item.title.lowercasedFirst) reached, \($0.phrase)" } ?? "")\(stale)"
        case .value(let item): "\(model.named(item.reading.label)), \(item.formatted) \(item.caption)\(stale)"
        case nil: origin == .automatic ? name : "\(name) featured limit, not reporting"
        }
    }
}

// MARK: - Detail

/// A provider's detail as it opens, from a row or from the featured block's `Opening`. DetailView draws it and decides
/// nothing about the pin
struct DetailFocus {
    /// The nav bar's account or resource chips, in menu order
    struct ScopeChoices: Equatable {
        let selected: UsageScope
        let choices: [UsageScope]
        /// A featured pin's account or resource that is gone, drawn as not reporting
        var missing: String?
    }

    /// Nil from a row, and once a chip chooses another account or resource
    let opening: FeaturedReading.Opening?
    /// The account or resource on screen
    let model: ProviderModel
    let chips: ScopeChoices?
    /// The pin's missing state stands in for the tabs
    let notReporting: Bool
    /// The window Limits opens on until its picker changes
    let opensOn: MetricKey?

    /// `provider` has every account or resource it reports; `saved` is the overview's choice among them
    init(_ provider: ProviderModel, saved: String?, opening: FeaturedReading.Opening?) {
        self.opening = opening
        switch opening {
        case .detail(let scopeID, let metric)?:
            model = provider.scoped(to: scopeID ?? saved)
            chips = Self.chips(model, missing: nil)
            notReporting = false
            opensOn = metric ?? model.leadAllowance?.id
        case .notReporting(let pin)?:
            model = provider.pinned(to: pin.scopeID)
            chips = model.scopes.contains { $0.id == pin.scopeID }
                ? Self.chips(model, missing: nil) : Self.chips(provider.scoped(to: saved), missing: pin.scopeID)
            notReporting = true
            opensOn = nil
        case nil:
            model = provider.scoped(to: saved)
            chips = Self.chips(model, missing: nil)
            notReporting = false
            opensOn = model.leadAllowance?.id
        }
    }

    /// A chip saves its account or resource as the provider's choice, which the overview shares, and the screen shows it
    /// from then on. The selected chip, the missing pin's included, changes nothing, and the pin never changes. Returns
    /// the opening the screen keeps
    @MainActor
    func choose(_ scopeID: String, preferences: Preferences) -> FeaturedReading.Opening? {
        guard scopeID != chips?.selected.id else { return opening }
        preferences.selectScope(scopeID, for: model.provider)
        return nil
    }

    /// Resources always show as chips; accounts only when there are several to choose between. A pin whose account or
    /// resource is gone stays selected, not reporting, ahead of the ones that remain, so they stay in reach
    private static func chips(_ model: ProviderModel, missing: String?) -> ScopeChoices? {
        if let missing {
            let remaining = model.selectableScopes.isEmpty
                ? model.scopes.filter { $0.kind == .account || $0.kind == .resource } : model.selectableScopes
            guard let kind = remaining.first?.kind else { return nil }
            let pin = UsageScope(id: missing, kind: kind, label: "Pinned \(kind == .resource ? "resource" : "account") · not reporting")
            return ScopeChoices(selected: pin, choices: [pin] + remaining, missing: missing)
        }
        if let selected = model.selectedScope, model.selectableScopes.count > 1 {
            return ScopeChoices(selected: selected, choices: model.selectableScopes)
        }
        return model.scopes.first { $0.kind == .resource }.map { ScopeChoices(selected: $0, choices: model.selectableScopes) }
    }
}
