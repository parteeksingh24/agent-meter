import AppKit
import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private let now = Date(timeIntervalSince1970: 1_791_400_000)
private let account = UsageScope(id: "account", kind: .account, label: "Account")

private func window(_ provider: MeterProvider, _ metric: String, used: Double, minutes: Int?, label: String? = nil,
                    scope: UsageScope = account) throws -> AllowanceItem {
    let key = MetricKey(provider: provider, scopeID: scope.id, metric: metric)
    let allowance = try Allowance(usedPercent: used, windowMinutes: minutes)
    let reading = MetricReading(key: key, label: label ?? metric, value: .allowance(allowance), observedAt: now)
    return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                         reading: reading, allowance: allowance, isStale: false)
}

private func spend(_ provider: MeterProvider, dollars: Decimal) throws -> ValueItem {
    let key = MetricKey(provider: provider, scopeID: account.id, metric: "spend")
    let period = try UsagePeriod(start: now.addingTimeInterval(-20 * 86_400), end: now, timeZoneID: "UTC")
    let reading = MetricReading(key: key, label: "On-demand spend",
                                value: .money(try Money(amount: dollars, currency: "USD"), role: .actualSpend, period: period), observedAt: now)
    return ValueItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                     reading: reading, isStale: false)
}

private let allRows = MeterProvider.allCases.map(RowID.provider)

/// A source whose last attempt failed, as a collected snapshot reports it
private func failing(_ failure: SourceFailure, scope: UsageScope) -> SourceItem {
    SourceItem(connectionID: "fixture", status: SourceStatus(sourceID: "fixture", attemptedAt: now, lastSuccess: nil, failure: failure),
               scopeIDs: [scope.id], reportsAllowances: true)
}

private func model(_ provider: MeterProvider, phase: ProviderModel.Phase = .ready, allowances: [AllowanceItem] = [],
                   values: [ValueItem] = []) -> ProviderModel {
    ProviderModel(provider: provider, phase: phase, allowances: allowances, values: values, series: [],
                  sources: [], scopes: [account])
}

/// Claude Code reports a 5-hour and a weekly window, Grok only dollars, and nothing else reports
private func fixture(claude: Bool = true, codex: Bool = false,
                     grokPhase: ProviderModel.Phase = .ready) throws -> (RowID) -> ProviderModel {
    var models: [MeterProvider: ProviderModel] = [:]
    if claude {
        models[.claude] = model(.claude, allowances: [try window(.claude, "allowance.session", used: 72, minutes: 300),
                                                      try window(.claude, "allowance.weekly", used: 40, minutes: 10_080)])
    }
    if codex {
        models[.codex] = model(.codex, allowances: [try window(.codex, "allowance.weekly", used: 55, minutes: 10_080)])
    }
    models[.grok] = model(.grok, phase: grokPhase, values: [try spend(.grok, dollars: 12)])
    return { models[$0.provider] ?? model($0.provider, phase: .noSource) }
}

@Suite("Automatic featured reading")
struct AutomaticFeaturedTests {
    @Test("A value-only top favorite is featured without a number, ahead of a favorite with a percent")
    func valueOnlyTopFavorite() throws {
        let reading = try #require(FeaturedReading.resolve(.automatic, favorites: [.provider(.grok), .provider(.claude)], rows: allRows, scopeSelection: [:], model: try fixture()))
        #expect(reading.provider == .grok)
        #expect(reading.number == nil)
        #expect(reading.percentLeft == nil)
        #expect(reading.title == "Grok")
        #expect(reading.spoken == "Grok On-demand spend, $12.00 this cycle")
    }

    @Test("A top favorite with allowances is featured at its tightest percent")
    func percentTopFavorite() throws {
        let reading = try #require(FeaturedReading.resolve(.automatic, favorites: [.provider(.claude), .provider(.grok)], rows: allRows, scopeSelection: [:], model: try fixture()))
        #expect(reading.provider == .claude)
        #expect(reading.number == "28%")
        #expect(reading.secondaryPercentLeft == 60)
        #expect(reading.title == "Claude Code 5-hour")
    }

    @Test("Customize notes that an on-demand featured limit skips background updates, and stays quiet otherwise")
    func onDemandFeaturedNote() throws {
        var lazy = try window(.antigravity, "allowance.five-hour", used: 40, minutes: 300)
        lazy.readsOnItsOwn = false
        let others = try fixture()
        let build: (RowID) -> ProviderModel = { $0.provider == .antigravity ? model(.antigravity, allowances: [lazy]) : others($0) }
        func note(_ choice: FeaturedChoice, favorites: [MeterProvider]) -> String? {
            FeaturedReading.resolve(choice, favorites: favorites.map(RowID.provider), rows: allRows, scopeSelection: [:], model: build)?
                .onDemandNote
        }
        let expected = "Antigravity doesn't update in the background."
        #expect(note(.automatic, favorites: [.antigravity, .claude]) == expected)
        #expect(note(.pinned(lazy.id), favorites: [.claude]) == expected)
        #expect(note(.automatic, favorites: [.claude, .antigravity]) == nil, "Automatic resolves to a scheduled provider")
        #expect(note(.pinned(MetricKey(provider: .claude, scopeID: account.id, metric: "allowance.weekly")), favorites: [.antigravity]) == nil)
    }

    @Test("With no favorites, a provider with a percent is featured")
    func noFavorites() throws {
        let reading = try #require(FeaturedReading.resolve(.automatic, favorites: [], rows: allRows, scopeSelection: [:], model: try fixture(claude: false, codex: true)))
        #expect(reading.provider == .codex)
        #expect(reading.number == "45%")
    }

    @Test("A favorite with nothing to show yields to the next")
    func incapableTopFavorite() throws {
        let reading = try #require(FeaturedReading.resolve(.automatic, favorites: [.provider(.grok), .provider(.claude)], rows: allRows, scopeSelection: [:], model: try fixture(grokPhase: .loading)))
        #expect(reading.provider == .claude)
    }

    @Test("Meter, Arc, and Logo take the same 18 × 16 slot, with and without a percent")
    @MainActor
    func glyphSlot() throws {
        let percent = FeaturedReading.resolve(.automatic, favorites: [.provider(.claude)], rows: allRows, scopeSelection: [:], model: try fixture())
        let valueOnly = FeaturedReading.resolve(.automatic, favorites: [.provider(.grok)], rows: allRows, scopeSelection: [:], model: try fixture())
        for reading in [percent, valueOnly, nil] {
            let sizes = Preferences.Glyph.allCases.map { MenuBarGlyph.image($0, reading: reading).size }
            #expect(sizes == [NSSize(width: 18, height: 16), NSSize(width: 18, height: 16), NSSize(width: 18, height: 16)])
        }
    }

    @Test("The icon and its Customize previews show the percent beside the glyph only while Number beside icon is on")
    @MainActor
    func iconNumber() throws {
        let suite = "AgentTrayTests.iconNumber.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        let percent = FeaturedReading.resolve(.automatic, favorites: [.provider(.claude)], rows: allRows, scopeSelection: [:], model: try fixture())
        let valueOnly = FeaturedReading.resolve(.automatic, favorites: [.provider(.grok)], rows: allRows, scopeSelection: [:], model: try fixture())

        preferences.showsNumber = true
        #expect(preferences.iconNumber(percent) == "28%")
        #expect(preferences.iconNumber(valueOnly) == nil)
        preferences.showsNumber = false
        #expect(preferences.iconNumber(percent) == nil)
    }
}

private func key(_ provider: MeterProvider, _ metric: String, scope: UsageScope = account) -> MetricKey {
    MetricKey(provider: provider, scopeID: scope.id, metric: metric)
}

private func id(_ lead: ProviderModel.Headline?) -> MetricKey? {
    switch lead {
    case .allowance(let item): item.id
    case .value(let item): item.id
    case nil: nil
    }
}

/// The overview's saved account for Codex is Work
private let savedWork = ["codex": "work"]

/// Claude Code is the top favorite, with a Fable limit. Codex reports two accounts, Grok only allowances without a window
private func overview() throws -> (RowID) -> ProviderModel {
    let work = UsageScope(id: "work", kind: .account, label: "Work")
    let personal = UsageScope(id: "personal", kind: .account, label: "Personal")
    let claude = model(.claude, allowances: [try window(.claude, "allowance.five-hour", used: 72, minutes: 300),
                                             try window(.claude, "allowance.weekly", used: 40, minutes: 10_080),
                                             try window(.claude, "allowance.model.fable", used: 50, minutes: 10_080, label: "Fable")])
    let codex = ProviderModel(provider: .codex, phase: .ready, allowances: [
        try window(.codex, "allowance.five-hour", used: 10, minutes: 300, scope: work),
        try window(.codex, "allowance.weekly", used: 30, minutes: 10_080, scope: work),
        try window(.codex, "allowance.five-hour", used: 65, minutes: 300, scope: personal),
        try window(.codex, "allowance.weekly", used: 20, minutes: 10_080, scope: personal),
    ], values: [], series: [], sources: [], scopes: [work, personal])
    let grok = model(.grok, allowances: [try window(.grok, "allowance.total", used: 30, minutes: nil),
                                         try window(.grok, "allowance.credits", used: 80, minutes: nil)])
    let models: [MeterProvider: ProviderModel] = [.claude: claude, .codex: codex, .grok: grok]
    return { models[$0.provider] ?? model($0.provider, phase: .noSource) }
}

/// The featured block's content, by metric
private enum Drawn: Equatable {
    case allowance(MetricKey, chart: Bool, compact: MetricKey?)
    case value(MetricKey)
    case history
    case notReporting(PinNotReporting.Shown)

    init(_ reading: FeaturedReading) {
        switch FeaturedView.content(reading) {
        case .allowance(let item, let chart, let other): self = .allowance(item.id, chart: chart, compact: other?.id)
        case .value(let item, _): self = .value(item.id)
        case .history: self = .history
        case .notReporting: self = .notReporting(PinNotReporting.shown(reading.model))
        }
    }
}

/// What opening the featured block shows: Limits on a window, after saving an account choice, or the pin's missing state
private enum Opened: Equatable {
    case limits(MetricKey?, saving: String?)
    case notReporting(PinNotReporting.Shown, chips: [Chip])
}

/// What the menu-bar icon, the overview, and the detail it opens show for one choice. A nil pin is Automatic
private struct Surfaces {
    let iconPercent: Double?
    let iconSecondary: Double?
    let featured: MeterProvider?
    let block: Drawn?
    let opened: Opened?
    let listed: Set<MeterProvider>
}

/// Each surface asks Preferences for the reading, as the menu-bar label, the overview, and the detail do in the app.
/// `saved` is the overview's account choice; the overview lists every other provider
@MainActor
private func surfaces(pin: MetricKey?, favorites: [RowID], saved: [String: String] = savedWork,
                      models: @escaping (RowID) -> ProviderModel) throws -> Surfaces {
    let suite = "AgentTrayTests.surfaces.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = Preferences(defaults: defaults)
    preferences.featured = pin.map(FeaturedChoice.pinned) ?? .automatic
    favorites.forEach(preferences.toggleFavorite)
    for (provider, scopeID) in saved { preferences.selectScope(scopeID, for: try #require(MeterProvider(rawValue: provider))) }

    let icon = preferences.featuredReading(preferences.featured, rows: allRows, model: models)
    let reading = preferences.featuredReading(preferences.featured, rows: allRows, model: models)
    let rows = OverviewView.rows(allRows.map { models($0).scoped(to: saved[$0.provider.rawValue]) }, favorites: favorites,
                                 featured: reading?.row)
    let opened = reading.map { reading -> Opened in
        // Opening the block saves the pin's account first, as `FeaturedView` does
        var saving: String?
        if case .detail(let scopeID?, _) = reading.opening {
            saving = scopeID
            preferences.selectScope(scopeID, for: reading.provider)
        }
        let focus = DetailFocus(models(reading.row), saved: preferences.scopeSelection[reading.provider.rawValue], opening: reading.opening)
        if focus.notReporting { return .notReporting(PinNotReporting.shown(focus.model), chips: chips(focus.chips)) }
        return .limits(LimitsView.windows(focus.model, chosen: nil, opensOn: focus.opensOn).selected?.id, saving: saving)
    }
    return Surfaces(iconPercent: icon?.percentLeft, iconSecondary: icon?.secondaryPercentLeft, featured: reading?.provider,
                    block: reading.map(Drawn.init), opened: opened,
                    listed: Set((rows.favorites + rows.providers).map(\.provider)))
}

/// One chip in the nav bar's menu order
private struct Chip: Equatable {
    let id: String
    var selected = false
    var missing = false
}

private func chips(_ shown: DetailFocus.ScopeChoices?) -> [Chip] {
    guard let shown else { return [] }
    return shown.choices.map { Chip(id: $0.id, selected: $0.id == shown.selected.id, missing: $0.id == shown.missing) }
}

@Suite("One featured reading drives the icon, the overview, and the detail it opens")
@MainActor
struct FeaturedAgreementTests {
    @Test("Automatic features the top favorite's tightest allowance on every surface")
    func automaticTopFavorite() throws {
        let shown = try surfaces(pin: nil, favorites: [.provider(.claude)], models: try overview())
        #expect(shown.iconPercent == 28)
        #expect(shown.iconSecondary == 60)
        #expect(shown.featured == .claude)
        #expect(shown.block == .allowance(key(.claude, "allowance.five-hour"), chart: true, compact: key(.claude, "allowance.weekly")))
        #expect(shown.opened == .limits(key(.claude, "allowance.five-hour"), saving: nil))
    }

    @Test("A pinned Claude Code weekly limit leads every surface")
    func pinnedWeekly() throws {
        let shown = try surfaces(pin: key(.claude, "allowance.weekly"), favorites: [.provider(.claude)], models: try overview())
        #expect(shown.iconPercent == 60)
        #expect(shown.iconSecondary == 28)
        #expect(shown.featured == .claude)
        #expect(shown.block == .allowance(key(.claude, "allowance.weekly"), chart: true, compact: key(.claude, "allowance.five-hour")))
        #expect(shown.opened == .limits(key(.claude, "allowance.weekly"), saving: nil))
    }

    @Test("A pinned Codex 5-hour limit is featured over the top favorite, which moves to the list")
    func pinnedOtherProvider() throws {
        let work = UsageScope(id: "work", kind: .account, label: "Work")
        let pin = key(.codex, "allowance.five-hour", scope: work)
        let shown = try surfaces(pin: pin, favorites: [.provider(.claude)], models: try overview())
        #expect(shown.iconPercent == 90)
        #expect(shown.iconSecondary == 70)
        #expect(shown.featured == .codex)
        #expect(shown.block == .allowance(pin, chart: true, compact: key(.codex, "allowance.weekly", scope: work)))
        #expect(shown.opened == .limits(pin, saving: "work"))
        #expect(shown.listed.contains(.claude))
        #expect(!shown.listed.contains(.codex))
    }

    @Test("A pinned model limit leads every surface, and Limits opens on it")
    func pinnedModelLimit() throws {
        let fable = key(.claude, "allowance.model.fable")
        let shown = try surfaces(pin: fable, favorites: [.provider(.claude)], models: try overview())
        #expect(shown.iconPercent == 50)
        #expect(shown.iconSecondary == 28)
        #expect(shown.block == .allowance(fable, chart: true, compact: key(.claude, "allowance.five-hour")))
        #expect(shown.opened == .limits(fable, saving: nil))
    }

    @Test("A pinned allowance without a window is featured with the same lead on both surfaces, and no chart")
    func pinnedGroup() throws {
        let shown = try surfaces(pin: key(.grok, "allowance.total"), favorites: [.provider(.claude)], models: try overview())
        #expect(shown.iconPercent == 70)
        #expect(shown.iconSecondary == nil)
        #expect(shown.featured == .grok)
        #expect(shown.block == .allowance(key(.grok, "allowance.total"), chart: false, compact: nil))
    }

    @Test("Automatic with no favorites features the first provider with an allowance on every surface")
    func automaticWithoutFavorites() throws {
        let shown = try surfaces(pin: nil, favorites: [], models: try overview())
        #expect(shown.iconPercent == 28)
        #expect(shown.featured == .claude)
        #expect(shown.block == .allowance(key(.claude, "allowance.five-hour"), chart: true, compact: key(.claude, "allowance.weekly")))
        #expect(shown.opened == .limits(key(.claude, "allowance.five-hour"), saving: nil))
    }

    @Test("A pinned account is featured and opened as itself while the overview's saved account is another")
    func pinnedOtherAccount() throws {
        let personal = UsageScope(id: "personal", kind: .account, label: "Personal")
        let pin = key(.codex, "allowance.weekly", scope: personal)
        let shown = try surfaces(pin: pin, favorites: [.provider(.codex)], models: try overview())
        #expect(shown.iconPercent == 80)
        #expect(shown.iconSecondary == 35)
        #expect(shown.featured == .codex)
        #expect(shown.block == .allowance(pin, chart: true, compact: key(.codex, "allowance.five-hour", scope: personal)))
        #expect(shown.opened == .limits(pin, saving: "personal"))
    }

    @Test("A pinned metric that stops reporting stays pinned and opens its missing state, never another metric")
    func pinnedStopsReporting() throws {
        let shown = try surfaces(pin: key(.claude, "allowance.retired"), favorites: [.provider(.claude)], models: try overview())
        #expect(shown.iconPercent == nil)
        #expect(shown.iconSecondary == nil)
        #expect(shown.featured == .claude)
        #expect(shown.block == .notReporting(.notReporting))
        #expect(shown.opened == .notReporting(.notReporting, chips: []))
    }

    @Test("A Personal pin whose metric stops reporting opens its missing state on Personal, and saves nothing")
    func pinnedStopsReportingOnOtherAccount() throws {
        let personal = UsageScope(id: "personal", kind: .account, label: "Personal")
        let shown = try surfaces(pin: key(.codex, "allowance.retired", scope: personal), favorites: [.provider(.codex)], models: try overview())
        #expect(shown.block == .notReporting(.notReporting))
        #expect(shown.opened == .notReporting(.notReporting, chips: [Chip(id: "personal", selected: true), Chip(id: "work")]))
    }

    @Test("Opening a pin whose account is gone saves no other account and shows the pin's missing state")
    func pinnedRemovedAccountOpens() throws {
        let gone = UsageScope(id: "gone", kind: .account, label: "Gone")
        let shown = try surfaces(pin: key(.codex, "allowance.weekly", scope: gone), favorites: [.provider(.codex)], models: try overview())
        #expect(shown.iconPercent == nil)
        #expect(shown.featured == .codex)
        #expect(shown.block == .notReporting(.notReporting))
        #expect(shown.opened == .notReporting(.notReporting, chips: [Chip(id: "gone", selected: true, missing: true), Chip(id: "personal"),
                                                                     Chip(id: "work")]))
    }
}

private let accountA = UsageScope(id: "a", kind: .account, label: "A")
private let accountC = UsageScope(id: "c", kind: .account, label: "C")

/// Codex reports accounts A and C; a pin's account B is gone
private func remaining() throws -> (RowID) -> ProviderModel {
    let codex = ProviderModel(provider: .codex, phase: .ready, allowances: [
        try window(.codex, "allowance.weekly", used: 30, minutes: 10_080, scope: accountA),
        try window(.codex, "allowance.weekly", used: 20, minutes: 10_080, scope: accountC),
    ], values: [], series: [], sources: [], scopes: [accountA, accountC])
    return { $0.provider == .codex ? codex : model($0.provider, phase: .noSource) }
}

/// Codex reports only account A, signed out or timed out with its last-good weekly limit
private func remainingFailing(_ failure: SourceFailure) throws -> (RowID) -> ProviderModel {
    let lastGood = try window(.codex, "allowance.weekly", used: 30, minutes: 10_080, scope: accountA)
    let codex = failure == .signedOut
        ? ProviderModel(provider: .codex, phase: .failed(.signedOut), allowances: [], values: [], series: [],
                        sources: [failing(.signedOut, scope: accountA)], scopes: [accountA])
        : ProviderModel(provider: .codex, phase: .ready,
                        allowances: [AllowanceItem(state: lastGood.state, reading: lastGood.reading, allowance: lastGood.allowance, isStale: true)],
                        values: [], series: [], sources: [failing(failure, scope: accountA)], scopes: [accountA])
    return { $0.provider == .codex ? codex : model($0.provider, phase: .noSource) }
}

@Suite("A pin on a gone account reads none of the remaining account's state")
@MainActor
struct GonePinTests {
    private let pin = key(.codex, "allowance.weekly", scope: UsageScope(id: "b", kind: .account, label: "B"))

    @Test("Beside a signed-out or timed-out account A, the featured block and the detail read Not reporting, not A's recovery")
    func remainingAccountFailing() throws {
        for failure in [SourceFailure.signedOut, .timedOut] {
            let shown = try surfaces(pin: pin, favorites: [.provider(.codex)], saved: [:], models: try remainingFailing(failure))
            #expect(shown.iconPercent == nil)
            #expect(shown.block == .notReporting(.notReporting))
            #expect(shown.opened == .notReporting(.notReporting, chips: [Chip(id: "b", selected: true, missing: true), Chip(id: "a")]))
        }
    }

    @Test("The menu-bar label's own lookup reads the pin, and a gone account's pin as not reporting beside a signed-out account")
    func menuBarLabelLookup() async throws {
        let db = try UsageDatabase()
        let claude = try await db.setActiveBinding(connection: ProviderConnection(id: "claude", provider: .claude, title: "Claude Code"),
                                                   scopes: [account])
        let response = try JSONSerialization.data(withJSONObject: ["rate_limits_available": true, "rate_limits": ["limits": [
            ["kind": "session", "percent": 72], ["kind": "weekly_all", "percent": 40],
        ]]])
        let attempt = try await db.beginAttempt(binding: claude, sourceID: "claude.usage.v1", now: now)
        try await db.apply(attempt, updates: try ClaudeUsageSource.decode(response, scope: account, now: now).updates, receivedAt: now)
        let codex = try await db.setActiveBinding(connection: ProviderConnection(id: "codex-a", provider: .codex, title: "Codex"), scopes: [accountA])
        try await db.recordFailure(binding: codex, sourceID: "codex.account.v1", reason: .signedOut, at: now)
        let store = UsageStore(database: db, sources: [SeededSource("claude", .claude, sourceID: "claude.usage.v1"),
                                                       SeededSource("codex-a", .codex, sourceID: "codex.account.v1")])
        store.startOffline()
        for _ in 0..<100 where store.snapshots.count < 2 { try await Task.sleep(for: .milliseconds(20)) }

        let suite = "AgentTrayTests.menuBar.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.featured = .pinned(MetricKey(provider: .claude, scopeID: account.id, metric: "allowance.weekly"))
        let weekly = try #require(preferences.featuredReading(store: store, now: now))
        preferences.featured = .pinned(pin)
        let gone = try #require(preferences.featuredReading(store: store, now: now))
        let detail = DetailFocus(ProviderModel.build(.codex, store: store, now: now), saved: nil, opening: gone.opening)
        await store.sampler.stop()

        #expect(weekly.percentLeft == 60)
        #expect(weekly.secondaryPercentLeft == 28)
        #expect(gone.percentLeft == nil)
        #expect(gone.spoken == "Codex featured limit, not reporting")
        #expect(Drawn(gone) == .notReporting(.notReporting))
        #expect(detail.notReporting)
        #expect(PinNotReporting.shown(detail.model) == .notReporting)
    }
}

@Suite("A missing pin keeps its provider's other accounts in reach")
struct MissingPinChipsTests {
    private let pin = key(.codex, "allowance.weekly", scope: UsageScope(id: "b", kind: .account, label: "B"))

    @Test("Opening a pin on gone account B lists B selected and not reporting, then A and C")
    func chipsKeepOtherAccounts() throws {
        let models = try remaining()
        let reading = try #require(FeaturedReading.resolve(.pinned(pin), favorites: [.provider(.codex)], rows: allRows, scopeSelection: [:], model: models))
        #expect(reading.opening == .notReporting(pin))
        #expect(chips(DetailFocus(models(.provider(.codex)), saved: nil, opening: reading.opening).chips)
                == [Chip(id: "b", selected: true, missing: true), Chip(id: "a"), Chip(id: "c")])
    }

    @Test("With one account left, the missing pin's chips still reach it")
    func chipsKeepLoneAccount() throws {
        let machine = UsageScope(id: "machine", kind: .machine, label: "This machine")
        let codex = ProviderModel(provider: .codex, phase: .ready, allowances: [try window(.codex, "allowance.weekly", used: 30, minutes: 10_080, scope: accountA)],
                                  values: [], series: [], sources: [], scopes: [accountA, machine])
        #expect(DetailFocus(codex, saved: nil, opening: nil).chips == nil)
        #expect(chips(DetailFocus(codex, saved: nil, opening: .notReporting(pin)).chips) == [Chip(id: "b", selected: true, missing: true), Chip(id: "a")])
    }

    @Test("Choosing account A shows A and saves it for the overview, and the pin stays on B")
    @MainActor
    func choosingAnotherAccount() throws {
        let suite = "AgentTrayTests.missingPin.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.featured = .pinned(pin)
        let codex = try remaining()(.provider(.codex))
        let opening = DetailFocus(codex, saved: nil, opening: .notReporting(pin)).choose("a", preferences: preferences)
        #expect(opening == nil)
        #expect(preferences.scopeSelection["codex"] == "a")
        #expect(preferences.featured == .pinned(pin))
        #expect(chips(DetailFocus(codex, saved: preferences.scopeSelection["codex"], opening: opening).chips)
                == [Chip(id: "a", selected: true), Chip(id: "c")])
    }

    @Test("Choosing the missing pin's own chip keeps its state and saves no account")
    @MainActor
    func choosingMissingChip() throws {
        let suite = "AgentTrayTests.missingPin.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        let codex = try remaining()(.provider(.codex))
        #expect(DetailFocus(codex, saved: nil, opening: .notReporting(pin)).choose("b", preferences: preferences) == .notReporting(pin))
        #expect(preferences.scopeSelection["codex"] == nil)
    }
}

@Suite("Limits windows")
struct LimitsWindowsTests {
    @Test("Claude Code's picker lists its Fable limit after the account windows, under Automatic and under a Fable pin")
    func modelLimitAlwaysListed() throws {
        let models = try overview()
        let fable = key(.claude, "allowance.model.fable")
        for choice in [FeaturedChoice.automatic, .pinned(fable)] {
            let reading = try #require(FeaturedReading.resolve(choice, favorites: [.provider(.claude)], rows: allRows, scopeSelection: [:], model: models))
            let focus = DetailFocus(models(.provider(.claude)), saved: nil, opening: reading.opening)
            let windows = LimitsView.windows(focus.model, chosen: nil, opensOn: focus.opensOn)
            #expect(windows.choices.map(\.id) == [key(.claude, "allowance.five-hour"), key(.claude, "allowance.weekly"), fable])
        }
    }

    @Test("Limits opens on a featured model limit, the picker's choice still wins, and a choice the picker lost reopens")
    func opensOnModelLimit() throws {
        let claude = try overview()(.provider(.claude))
        let fable = key(.claude, "allowance.model.fable")
        #expect(LimitsView.windows(claude, chosen: nil, opensOn: fable).selected?.id == fable)
        #expect(LimitsView.windows(claude, chosen: key(.claude, "allowance.weekly"), opensOn: fable).selected?.id == key(.claude, "allowance.weekly"))
        #expect(LimitsView.windows(claude, chosen: nil, opensOn: key(.claude, "allowance.five-hour")).selected?.id == key(.claude, "allowance.five-hour"))
        let otherAccount = MetricKey(provider: .claude, scopeID: "other-account", metric: "allowance.weekly")
        #expect(LimitsView.windows(claude, chosen: otherAccount, opensOn: fable).selected?.id == fable)
    }

    @Test("Claude Code's collected limits read 5-hour, Weekly, then each model by name, in the order of the meters below")
    @MainActor
    func collectedModelLimits() async throws {
        let response = try JSONSerialization.data(withJSONObject: ["rate_limits_available": true, "rate_limits": ["limits": [
            ["kind": "session", "percent": 72], ["kind": "weekly_all", "percent": 40],
            ["kind": "weekly_scoped", "percent": 10, "scope": ["model": ["display_name": "Opus"]]],
            ["kind": "weekly_scoped", "percent": 50, "scope": ["model": ["display_name": "Fable"]]],
        ]]])
        let db = try UsageDatabase()
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "claude", provider: .claude, title: "Claude Code"),
                                                    scopes: [account])
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "claude.usage.v1", now: now)
        try await db.apply(attempt, updates: try ClaudeUsageSource.decode(response, scope: account, now: now).updates, receivedAt: now)
        let store = UsageStore(database: db, sources: [SeededSource("claude", .claude, sourceID: "claude.usage.v1")])
        store.startOffline()
        for _ in 0..<100 where store.snapshots.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let claude = ProviderModel.build(.claude, store: store, now: now)
        await store.sampler.stop()
        let windows = LimitsView.windows(claude, chosen: nil, opensOn: claude.leadAllowance?.id)
        #expect(windows.choices.map(\.trackedName) == ["5-hour", "Weekly", "Fable", "Opus"])
        #expect(claude.limits.weekly.map(\.reading.label) == ["Weekly", "Fable", "Opus"])
    }
}

/// Grok's history on this Mac, with or without the weekly window its CLI reports
private func grok(weeklyUsed: Double?) throws -> (RowID) -> ProviderModel {
    let machine = UsageScope(id: "machine", kind: .machine, label: "This machine")
    let tokens = SeriesDescriptor(key: SeriesKey(provider: .grok, scopeID: machine.id, metric: .tokens(.inputOutputIncludingCache),
                                                 dataset: "local-transcripts", timeZoneID: "UTC"),
                                  scope: machine, sourceID: "grok.local.v1", title: "Tokens · This machine")
    let allowances = try weeklyUsed.map { [try window(.grok, "allowance.weekly", used: $0, minutes: 10_080, label: "Weekly")] } ?? []
    let grok = ProviderModel(provider: .grok, phase: .ready, allowances: allowances, values: [], series: [tokens], sources: [],
                             scopes: [account, machine])
    return { $0.provider == .grok ? grok : model($0.provider, phase: .noSource) }
}

@Suite("Grok")
struct GrokFeaturedTests {
    @Test("Grok's weekly window leads with its percent and quota chart, as the other providers' do")
    func weeklyLeads() throws {
        let reading = try #require(FeaturedReading.resolve(.automatic, favorites: [.provider(.grok)], rows: allRows, scopeSelection: [:], model: try grok(weeklyUsed: 75)))
        #expect(reading.percentLeft == 25)
        #expect(Drawn(reading) == .allowance(key(.grok, "allowance.weekly"), chart: true, compact: nil))
        #expect(DetailView.shape(try grok(weeklyUsed: 75)(.provider(.grok)))?.tabs == [.limits, .tokens])
    }

    @Test("Grok's weekly window reads \"Weekly limit\" like every provider's, and X Subscription names its pool once")
    func rowNamesWindowPoolNamesPlan() throws {
        var row = try grok(weeklyUsed: 79)(.provider(.grok))
        row.plan = Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool)
        #expect(ProviderRow.statusOptions(row, now: now) == ["Weekly limit"])
        #expect(try #require(FeaturedReading.resolve(.automatic, favorites: [.provider(.grok)], rows: allRows, scopeSelection: [:],
                                                    model: { _ in row })).captions == ["Weekly limit"])
        #expect(row.sharedPool?.name == "X Subscription")
        #expect(row.sharedPool?.note == "Shared with the Grok apps, Grok on X, and Grok Build")
        row.plan = Plan(code: "SuperGrok", name: "SuperGrok")
        #expect(row.sharedPool == nil)
    }

    @Test("Without a weekly window Grok shows this Mac's history, never a percent or an empty meter")
    func historyWithoutLimits() throws {
        let reading = try #require(FeaturedReading.resolve(.automatic, favorites: [.provider(.grok)], rows: allRows, scopeSelection: [:], model: try grok(weeklyUsed: nil)))
        #expect(reading.percentLeft == nil)
        #expect(Drawn(reading) == .history)
        #expect(DetailView.shape(try grok(weeklyUsed: nil)(.provider(.grok)))?.tabs == [.tokens])
    }
}

@Suite("Pinned featured reading")
struct PinnedFeaturedTests {
    @Test("A pinned weekly limit leads with its own caption, readout, and chart, beside the 5-hour window")
    func pinnedWeekly() throws {
        let weekly = key(.claude, "allowance.weekly")
        let reading = try #require(FeaturedReading.resolve(.pinned(weekly), favorites: [.provider(.claude)], rows: allRows, scopeSelection: [:], model: try fixture()))
        guard case .allowance(let item) = reading.lead else { Issue.record("no allowance lead"); return }
        #expect(item.headerTitle == "Weekly limit")
        #expect(item.headroom.value == "60%")
        #expect(Drawn(reading) == .allowance(weekly, chart: true, compact: key(.claude, "allowance.session")))
        #expect(reading.secondaryPercentLeft == 28)
        #expect(reading.origin == .pinned(weekly))
        #expect(reading.freshness == .live)
    }

    @Test("A pinned allowance without a window leads the readout with no chart and no other window")
    func pinnedGroup() throws {
        let reading = try #require(FeaturedReading.resolve(.pinned(key(.grok, "allowance.total")), favorites: [], rows: allRows, scopeSelection: savedWork, model: try overview()))
        #expect(Drawn(reading) == .allowance(key(.grok, "allowance.total"), chart: false, compact: nil))
        #expect(reading.secondaryPercentLeft == nil)
    }

    @Test("A pinned model limit is captioned with its own name, over the account's 5-hour window")
    func pinnedModelLimit() throws {
        let claude = model(.claude, allowances: [try window(.claude, "allowance.session", used: 72, minutes: 300),
                                                 try window(.claude, "allowance.weekly", used: 40, minutes: 10_080),
                                                 try window(.claude, "allowance.model.fable", used: 50, minutes: 10_080, label: "Fable")])
        let reading = try #require(FeaturedReading.resolve(.pinned(key(.claude, "allowance.model.fable")), favorites: [], rows: allRows, scopeSelection: [:]) { _ in claude })
        guard case .allowance(let item) = reading.lead else { Issue.record("no allowance lead"); return }
        #expect(item.headerTitle == "Fable")
        #expect(Drawn(reading) == .allowance(key(.claude, "allowance.model.fable"), chart: true,
                                                                  compact: key(.claude, "allowance.session")))
    }

    @Test("A value pinned before Customize offered only percents stays featured, with no number")
    func pinnedValue() throws {
        let reading = try #require(FeaturedReading.resolve(.pinned(key(.grok, "spend")), favorites: [.provider(.claude)], rows: allRows, scopeSelection: [:], model: try fixture()))
        #expect(reading.provider == .grok)
        #expect(id(reading.lead) == key(.grok, "spend"))
        #expect(reading.number == nil)
        #expect(reading.spoken == "Grok On-demand spend, $12.00 this cycle")
    }

    @Test("A pinned account's other window and second bar come from that account, not the overview's")
    func pinnedOtherAccount() throws {
        let personal = UsageScope(id: "personal", kind: .account, label: "Personal")
        let reading = try #require(FeaturedReading.resolve(.pinned(key(.codex, "allowance.weekly", scope: personal)),
                                                           favorites: [.provider(.codex)], rows: allRows, scopeSelection: savedWork, model: try overview()))
        #expect(reading.model.selectedScope?.id == "personal")
        #expect(reading.otherWindow?.id == key(.codex, "allowance.five-hour", scope: personal))
        #expect(reading.number == "80%")
        #expect(reading.secondaryPercentLeft == 35)
    }

    @Test("A pin that fails for a moment keeps its last-good reading, marked stale")
    func pinnedStale() throws {
        var weekly = try window(.claude, "allowance.weekly", used: 40, minutes: 10_080)
        weekly = AllowanceItem(state: weekly.state, reading: weekly.reading, allowance: weekly.allowance, isStale: true)
        let claude = model(.claude, allowances: [try window(.claude, "allowance.session", used: 72, minutes: 300), weekly])
        let reading = try #require(FeaturedReading.resolve(.pinned(weekly.id), favorites: [.provider(.claude)], rows: allRows, scopeSelection: [:]) { _ in claude })
        #expect(id(reading.lead) == weekly.id)
        #expect(reading.freshness == .stale)
        #expect(reading.number == "60%")
        #expect(reading.spoken == "Claude Code Weekly limit, 60% left, not current")
    }

    @Test("A pin whose metric stops reporting, or whose account signs out, stays pinned and reads as not reporting")
    func pinnedNotReporting() throws {
        let signedOut = ProviderModel(provider: .claude, phase: .failed(.signedOut), allowances: [], values: [], series: [],
                                      sources: [failing(.signedOut, scope: account)], scopes: [account])
        // A signed-out account's last plan may no longer be its plan
        var named = signedOut
        named.plan = Plan(code: "max_20x", name: "Claude Ultra")
        #expect(named.planName == nil)
        var signedIn = try fixture()(.provider(.claude))
        signedIn.plan = named.plan
        #expect(signedIn.planName == "Claude Ultra")
        for claude in [try fixture()(.provider(.claude)), signedOut] {
            let reading = try #require(FeaturedReading.resolve(.pinned(key(.claude, "allowance.weekly-retired")), favorites: [.provider(.codex)], rows: allRows, scopeSelection: [:]) { _ in claude })
            #expect(reading.provider == .claude)
            #expect(reading.lead == nil)
            #expect(reading.freshness == .notReporting)
            #expect(reading.number == nil)
            #expect(reading.spoken == "Claude Code featured limit, not reporting")
        }
    }

    @Test("A pin on a removed account never features the account that remains")
    func pinnedRemovedAccount() throws {
        let gone = UsageScope(id: "gone", kind: .account, label: "Gone")
        let reading = try #require(FeaturedReading.resolve(.pinned(key(.codex, "allowance.weekly", scope: gone)),
                                                           favorites: [], rows: allRows, scopeSelection: savedWork, model: try overview()))
        #expect(reading.provider == .codex)
        #expect(reading.lead == nil)
        #expect(reading.freshness == .notReporting)
    }

    @Test("Before the first collection a pin opens its provider's detail, which shows its own loading state")
    func pinnedBeforeCollection() throws {
        let loading = ProviderModel(provider: .codex, phase: .loading, allowances: [], values: [], series: [], sources: [], scopes: [])
        let reading = try #require(FeaturedReading.resolve(.pinned(key(.codex, "allowance.weekly")), favorites: [], rows: allRows, scopeSelection: [:]) { _ in loading })
        #expect(reading.opening == .detail(scopeID: nil, metric: key(.codex, "allowance.weekly")))
        #expect(Drawn(reading) == .notReporting(.loading))
    }
}

@Suite("Saved featured reading")
struct SavedFeaturedChoiceTests {
    @Test("An Icon tracks choice saved before Featured reading loads as a pin; no choice, or a saved Automatic, is Automatic")
    @MainActor
    func savedChoiceMigrates() throws {
        let suite = "AgentTrayTests.featured.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(Preferences(defaults: defaults).featured == .automatic)
        defaults.set(Data("null".utf8), forKey: "AgentTray.tracked")
        #expect(Preferences(defaults: defaults).featured == .automatic)
        defaults.set(Data(#"{"provider":"claude","scopeID":"account","metric":"allowance.weekly"}"#.utf8), forKey: "AgentTray.tracked")
        #expect(Preferences(defaults: defaults).featured == .pinned(key(.claude, "allowance.weekly")))
    }

    @Test("A new pin saves in the same format, and Automatic clears it")
    @MainActor
    func savedChoiceRoundTrips() throws {
        let suite = "AgentTrayTests.featured.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        Preferences(defaults: defaults).featured = .pinned(key(.codex, "allowance.five-hour"))
        let saved = try #require(defaults.data(forKey: "AgentTray.tracked"))
        #expect(try JSONDecoder().decode(MetricKey.self, from: saved) == key(.codex, "allowance.five-hour"))
        #expect(Preferences(defaults: defaults).featured == .pinned(key(.codex, "allowance.five-hour")))
        Preferences(defaults: defaults).featured = .automatic
        #expect(defaults.data(forKey: "AgentTray.tracked") == nil)
    }
}

@Suite("Customize favorites")
@MainActor
struct CustomizeFavoritesTests {
    @Test("Under Automatic, dragging Codex above Claude Code names Codex in Featured reading")
    func reorderRetitlesAutomatic() throws {
        let suite = "AgentTrayTests.favorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        [MeterProvider.claude, .codex, .grok].map(RowID.provider).forEach(preferences.toggleFavorite)
        let models = try fixture(codex: true)
        #expect(CustomizeView.featuredOptions(preferences, rows: allRows, model: models).first?.fullTitle == "Automatic · Claude Code 5-hour")

        preferences.moveFavorite(.provider(.codex), before: .provider(.claude))
        #expect(preferences.favorites == [.provider(.codex), .provider(.claude), .provider(.grok)])
        #expect(CustomizeView.featuredOptions(preferences, rows: allRows, model: models).first?.fullTitle == "Automatic · Codex Weekly")
    }

    @Test("The Favorites caption says the order leads under Automatic, says when a pin overrides it, and asks for a star when empty")
    func favoritesHint() {
        let pin = FeaturedChoice.pinned(key(.claude, "allowance.weekly"))
        #expect(FavoritesHint(favorites: [.provider(.claude), .provider(.codex), .provider(.grok)], featured: .automatic) == .automatic)
        #expect(FavoritesHint(favorites: [.provider(.claude), .provider(.codex), .provider(.grok)], featured: pin) == .pinned)
        #expect(FavoritesHint(favorites: [], featured: .automatic) == .empty)
        #expect(FavoritesHint(favorites: [], featured: pin) == .empty)
    }

    @Test("Use Automatic drops the pin, so the top favorite leads and the order counts again")
    func useAutomatic() throws {
        let suite = "AgentTrayTests.favorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        [MeterProvider.codex, .claude, .grok].map(RowID.provider).forEach(preferences.toggleFavorite)
        preferences.featured = .pinned(key(.claude, "allowance.weekly"))
        let models = try fixture(codex: true)
        #expect(preferences.featuredReading(preferences.featured, rows: allRows, model: models)?.title == "Claude Code Weekly")
        #expect(FavoritesHint(favorites: preferences.favorites, featured: preferences.featured) == .pinned)

        // The Use Automatic button's action
        preferences.featured = .automatic
        #expect(FavoritesHint(favorites: preferences.favorites, featured: preferences.featured) == .automatic)
        #expect(preferences.featuredReading(preferences.featured, rows: allRows, model: models)?.title == "Codex Weekly")
        #expect(Preferences(defaults: defaults).featured == .automatic)
    }

    @Test("Dragging Codex to the top while Claude Code Weekly is pinned returns to Automatic, led by Codex")
    func dragReorderUnpins() throws {
        let suite = "AgentTrayTests.favorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        [MeterProvider.claude, .codex, .grok].map(RowID.provider).forEach(preferences.toggleFavorite)
        preferences.featured = .pinned(key(.claude, "allowance.weekly"))
        let models = try fixture(codex: true)

        preferences.moveFavorite(.provider(.codex), before: .provider(.claude))
        #expect(preferences.favorites == [.provider(.codex), .provider(.claude), .provider(.grok)])
        #expect(preferences.featured == .automatic)
        #expect(preferences.featuredReading(preferences.featured, rows: allRows, model: models)?.provider == .codex)
        #expect(CustomizeView.featuredOptions(preferences, rows: allRows, model: models).first?.fullTitle == "Automatic · Codex Weekly")
        #expect(Preferences(defaults: defaults).featured == .automatic)
    }

    @Test("Move Up from the menu or VoiceOver also returns a pin to Automatic, even when the top favorite stays")
    func offsetReorderUnpins() throws {
        let suite = "AgentTrayTests.favorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        [MeterProvider.claude, .codex, .grok].map(RowID.provider).forEach(preferences.toggleFavorite)
        let models = try fixture(codex: true)

        preferences.featured = .pinned(key(.claude, "allowance.weekly"))
        preferences.moveFavorite(.provider(.grok), by: -1)
        #expect(preferences.favorites == [.provider(.claude), .provider(.grok), .provider(.codex)])
        #expect(preferences.featured == .automatic)
        #expect(CustomizeView.featuredOptions(preferences, rows: allRows, model: models).first?.fullTitle == "Automatic · Claude Code 5-hour")

        preferences.featured = .pinned(key(.claude, "allowance.weekly"))
        preferences.moveFavorite(.provider(.codex), by: -2)
        #expect(preferences.favorites == [.provider(.codex), .provider(.claude), .provider(.grok)])
        #expect(preferences.featured == .automatic)
        #expect(preferences.featuredReading(preferences.featured, rows: allRows, model: models)?.provider == .codex)
        #expect(CustomizeView.featuredOptions(preferences, rows: allRows, model: models).first?.fullTitle == "Automatic · Codex Weekly")
    }

    @Test("Starring or unstarring a provider keeps the pin")
    func starringKeepsPin() throws {
        let suite = "AgentTrayTests.favorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        [MeterProvider.claude, .codex].map(RowID.provider).forEach(preferences.toggleFavorite)
        let pin = FeaturedChoice.pinned(key(.claude, "allowance.weekly"))
        preferences.featured = pin
        let models = try fixture(codex: true)

        preferences.toggleFavorite(.provider(.grok))
        #expect(preferences.favorites == [.provider(.claude), .provider(.codex), .provider(.grok)])
        #expect(preferences.featured == pin)
        preferences.toggleFavorite(.provider(.claude))
        #expect(preferences.favorites == [.provider(.codex), .provider(.grok)])
        #expect(preferences.featured == pin)
        #expect(preferences.featuredReading(preferences.featured, rows: allRows, model: models)?.title == "Claude Code Weekly")
    }
}
