import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// Oct 7, 19:46 UTC. Every reset is within a day, so captions read "resets in 14h" in any locale
private let now = Date(timeIntervalSince1970: 1_791_400_000)
private let account = UsageScope(id: "account", kind: .account, label: "Account")
private let reset = now.addingTimeInterval(14 * 3_600)
private let pool = "allowance.group.claude-gpt"
/// The row's shorter back time for `reset`: the clock time, or the day when 14 hours ahead passes midnight where the test runs
private let shortBack = Calendar.current.isDate(reset, inSameDayAs: now) ? Format.clock(reset) : reset.formatted(.dateTime.weekday(.abbreviated))

private func allowance(_ provider: MeterProvider, _ metric: String, _ label: String, used: Double, minutes: Int,
                       stale: Bool = false) throws -> AllowanceItem {
    let key = MetricKey(provider: provider, scopeID: account.id, metric: metric)
    let allowance = try Allowance(usedPercent: used, resetsAt: reset, windowMinutes: minutes)
    let reading = MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: now)
    return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                         reading: reading, allowance: allowance, isStale: stale)
}

private func credits(_ metric: String, _ label: String, _ amount: Decimal, stale: Bool = false) -> ValueItem {
    value(.codex, metric, label, .credits(amount), stale: stale)
}

private func value(_ provider: MeterProvider, _ metric: String, _ label: String, _ value: MetricValue, stale: Bool = false) -> ValueItem {
    let key = MetricKey(provider: provider, scopeID: account.id, metric: metric)
    let reading = MetricReading(key: key, label: label, value: value, observedAt: now)
    return ValueItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                     reading: reading, isStale: stale)
}

private func codex(weekly used: Double, balance: Decimal? = nil, resets: Decimal? = nil, staleBalance: Bool = false) throws -> ProviderModel {
    let values = [balance.map { credits("credits.balance", "Credits", $0, stale: staleBalance) },
                  resets.map { credits("credits.resets", "Resets available", $0) }].compactMap { $0 }
    return ProviderModel(provider: .codex, phase: .ready,
                         allowances: [try allowance(.codex, "allowance.weekly", "Weekly", used: used, minutes: 10_080)],
                         values: values, series: [], sources: [], scopes: [account])
}

private func antigravity(gemini: (fiveHour: Double, weekly: Double), pool used: (fiveHour: Double, weekly: Double),
                         staleGemini: Bool = false, stalePool: Bool = false) throws -> ProviderModel {
    ProviderModel(provider: .antigravity, phase: .ready, allowances: [
        try allowance(.antigravity, "allowance.five-hour", "5 hours", used: gemini.fiveHour, minutes: 300, stale: staleGemini),
        try allowance(.antigravity, "\(pool).five-hour", "Claude and GPT · 5 hours", used: used.fiveHour, minutes: 300, stale: stalePool),
        try allowance(.antigravity, "allowance.weekly", "Weekly", used: gemini.weekly, minutes: 10_080, stale: staleGemini),
        try allowance(.antigravity, "\(pool).weekly", "Claude and GPT · Weekly", used: used.weekly, minutes: 10_080, stale: stalePool),
    ], values: [], series: [], sources: [], scopes: [account])
}

private func featured(_ model: ProviderModel) throws -> FeaturedReading {
    try #require(FeaturedReading.resolve(.automatic, favorites: [model.row], rows: [model.row], scopeSelection: [:]) { _ in model })
}

@Suite("A used-up row says what still works")
struct StillWorksTests {
    @Test("Codex past its weekly limit with credits runs on them; the row says when the limit is back, then that")
    func codexCredits() throws {
        let model = try codex(weekly: 100, balance: 2_000, resets: 1)
        #expect(model.stillWorks == .credits)
        #expect(ProviderRow.statusOptions(model, now: now) == ["Back in 14h · credits available", "Back \(shortBack) · credits available", "Credits available"])
        let reading = try featured(model)
        #expect(reading.captions == ["Weekly limit · credits available", "Credits available"])
        #expect(reading.spoken == "Codex Weekly limit, 0% left, weekly limit reached, credits available")
    }

    @Test("When \"back in 4h 59m\" won't fit beside what still works, the clock time does, or the day once it passes midnight")
    func backTimeShortensBeforeItDrops() throws {
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: now))
        let sameDay = noon.addingTimeInterval(17_940)
        #expect(ProviderRow.allowanceCaptions(title: "5-hour limit", resetsAt: sameDay, state: .usedUp(stillWorks: .credits), now: noon)
                == ["Back in 4h 59m · credits available", "Back \(Format.clock(sameDay)) · credits available", "Credits available"])
        let late = try #require(Calendar.current.date(bySettingHour: 22, minute: 0, second: 0, of: now))
        let pastMidnight = late.addingTimeInterval(17_940), day = pastMidnight.formatted(.dateTime.weekday(.abbreviated))
        #expect(ProviderRow.allowanceCaptions(title: "5-hour limit", resetsAt: pastMidnight, state: .usedUp(stillWorks: .resets(1)), now: late)
                == ["Back in 4h 59m · 1 reset available", "Back \(day) · 1 reset available", "1 reset available"])
        // Days out, "Back Thu" is already the short form
        #expect(ProviderRow.allowanceCaptions(title: "Weekly limit", resetsAt: noon.addingTimeInterval(3 * 86_400),
                                              state: .usedUp(stillWorks: .credits), now: noon).count == 2)
    }

    @Test("Any provider with a fresh positive balance runs on credits, whether it reports credits or money",
          arguments: [MeterProvider.grok, .claude])
    func creditsAnyProvider(provider: MeterProvider) throws {
        let money = try Money(amount: 12.5, currency: "USD")
        for balance in [MetricValue.money(money, role: .balance, period: nil), .credits(40)] {
            let model = ProviderModel(provider: provider, phase: .ready,
                                      allowances: [try allowance(provider, "allowance.weekly", "Weekly", used: 100, minutes: 10_080)],
                                      values: [value(provider, "credits.balance", "Prepaid balance", balance)], series: [], sources: [],
                                      scopes: [account])
            #expect(model.stillWorks == .credits)
            #expect(ProviderRow.statusOptions(model, now: now).first == "Back in 14h · credits available")
        }
        let empty = ProviderModel(provider: provider, phase: .ready,
                                  allowances: [try allowance(provider, "allowance.weekly", "Weekly", used: 100, minutes: 10_080)],
                                  values: [value(provider, "credits.balance", "Prepaid balance",
                                                 .money(try Money(amount: 0, currency: "USD"), role: .balance, period: nil))],
                                  series: [], sources: [], scopes: [account])
        #expect(empty.stillWorks == nil)
    }

    @Test("Claude past its weekly limit claims only fresh positive extra usage room, by Anthropic's name for it")
    func claudeExtraUsage() throws {
        let weekly = try allowance(.claude, "allowance.weekly", "Weekly", used: 100, minutes: 10_080)
        let spend = value(.claude, "spend.monthly", "Extra spent", .money(try Money(amount: 5, currency: "USD"), role: .actualSpend, period: nil))
        for (amount, stale, caption) in [(12, false, "Back in 14h · extra usage available"),
                                         (12, true, "Weekly limit · back in 14h"),
                                         (0, false, "Weekly limit · back in 14h")] {
            let room = value(.claude, "credits.extra-usage", "Extra left",
                             .money(try Money(amount: Decimal(amount), currency: "USD"), role: .budget, period: nil), stale: stale)
            let claude = ProviderModel(provider: .claude, phase: .ready, allowances: [weekly], values: [spend, room],
                                       series: [], sources: [], scopes: [account])
            #expect(ProviderRow.statusOptions(claude, now: now).first == caption)
            #expect(claude.stillWorks == (amount > 0 && !stale ? .extraUsage : nil))
            #expect(claude.values.map(\.fact.title) == ["Extra spent", "Extra left"])
        }
    }

    @Test("Grok past its weekly limit with prepaid credits says so, from the billing answer through the row")
    func grokPrepaidCredits() throws {
        let body = #"{"config":{"creditUsagePercent":100,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-10-01T00:00:00Z","end":"2026-10-08T09:06:40Z"},"isUnifiedBillingUser":true,"prepaidBalance":{"val":1250}},"on_demand_enabled":true}"#
        let readings = try GrokUsageSource.decode(Data(body.utf8), scope: account, now: now).updates.compactMap { update -> MetricReading? in
            if case .reported(let reading) = update { reading } else { nil }
        }
        let state = { (reading: MetricReading) in
            MetricState(key: reading.key, sourceID: "grok.agent-billing.v1", lastGood: reading, outcome: .reported, attemptedAt: now)
        }
        let allowances = readings.compactMap { reading -> AllowanceItem? in
            guard case .allowance(let allowance) = reading.value else { return nil }
            return AllowanceItem(state: state(reading), reading: reading, allowance: allowance, isStale: false)
        }
        let values = readings.filter { if case .money = $0.value { true } else { false } }
            .map { ValueItem(state: state($0), reading: $0, isStale: false) }
        let grok = ProviderModel(provider: .grok, phase: .ready, allowances: allowances, values: values, series: [], sources: [],
                                 scopes: [account])
        #expect(grok.stillWorks == .credits)
        #expect(ProviderRow.statusOptions(grok, now: now) == ["Back in 14h · credits available", "Back \(shortBack) · credits available", "Credits available"])
        #expect(values.map(\.fact.title) == ["Prepaid balance"])
    }

    @Test("Without credits, a banked reset is what still works, counted")
    func codexResets() throws {
        let one = try codex(weekly: 100, balance: 0, resets: 1)
        #expect(one.stillWorks == .resets(1))
        #expect(ProviderRow.statusOptions(one, now: now) == ["Back in 14h · 1 reset available", "Back \(shortBack) · 1 reset available", "1 reset available"])
        #expect(try codex(weekly: 100, resets: 2).stillWorks?.phrase == "2 resets available")
    }

    @Test("Stale credits never count, and unlimited credits, which report no balance, fall through to resets")
    func codexStaleOrUnsupported() throws {
        #expect(try codex(weekly: 100, balance: 50, staleBalance: true).stillWorks == nil)
        #expect(try codex(weekly: 100, balance: 50, resets: 1, staleBalance: true).stillWorks == .resets(1))
        #expect(try codex(weekly: 100, resets: 1).stillWorks == .resets(1))
    }

    @Test("With nothing to fall back on, a used-up row says when the limit is back; a lead with room is unchanged")
    func unchanged() throws {
        let used = try codex(weekly: 100, balance: 0, resets: 0)
        #expect(used.stillWorks == nil)
        #expect(ProviderRow.statusOptions(used, now: now) == ["Weekly limit · back in 14h", "Back in 14h"])
        #expect(try codex(weekly: 60, balance: 2_000, resets: 1).stillWorks == nil)
        #expect(try featured(codex(weekly: 100)).captions == ["Weekly limit"])
    }

    @Test("Antigravity with Gemini used up says other models still work")
    func antigravityPoolOpen() throws {
        let model = try antigravity(gemini: (100, 40), pool: (10, 20))
        #expect(model.leadAllowance?.id.metric == "allowance.five-hour")
        #expect(model.stillWorks == .otherModels)
        #expect(ProviderRow.statusOptions(model, now: now) == ["Back in 14h · other models available", "Back \(shortBack) · other models available", "Other models available"])
        let reading = try featured(model)
        #expect(reading.captions == ["5-hour limit · other models available", "Other models available"])
        #expect(reading.spoken == "Antigravity 5-hour limit, 0% left, 5-hour limit reached, other models available")
    }

    @Test("Antigravity's Claude and GPT pool used up reads as other models at 0% beside Gemini")
    func antigravityPoolReached() throws {
        let model = try antigravity(gemini: (20, 30), pool: (100, 100))
        #expect(model.stillWorks == nil)
        #expect(model.reached?.phrase == "other models at 0%")
        #expect(ProviderRow.statusOptions(model, now: now).prefix(4) == ["Weekly limit · other models at 0% · back in 14h",
                                                                         "Weekly limit · other models at 0%",
                                                                         "Weekly · other models at 0%", "Other models at 0% · back in 14h"])
        #expect(try featured(model).captions == ["Weekly limit · other models at 0%", "Other models at 0%"])
    }

    @Test("Only fresh readings say what still works: a stale lead may have reset, and a stale pool may be gone")
    func staleNeverCounts() throws {
        #expect(try antigravity(gemini: (100, 40), pool: (10, 20), stalePool: true).stillWorks == nil)
        #expect(try antigravity(gemini: (100, 40), pool: (10, 20), staleGemini: true).stillWorks == nil)
        let codex = ProviderModel(provider: .codex, phase: .ready,
                                  allowances: [try allowance(.codex, "allowance.weekly", "Weekly", used: 100, minutes: 10_080, stale: true)],
                                  values: [credits("credits.balance", "Credits", 50)], series: [], sources: [], scopes: [account])
        #expect(codex.stillWorks == nil)
    }

    @Test("A used-up pool is not open, and a Claude Code model limit never stands in for a used-up account window")
    func nothingStillWorks() throws {
        #expect(try antigravity(gemini: (100, 100), pool: (10, 100)).stillWorks == nil)
        let claude = ProviderModel(provider: .claude, phase: .ready, allowances: [
            try allowance(.claude, "allowance.weekly", "Weekly", used: 100, minutes: 10_080),
            try allowance(.claude, "allowance.model.fable", "Fable", used: 10, minutes: 10_080),
        ], values: [], series: [], sources: [], scopes: [account])
        #expect(claude.stillWorks == nil)
    }
}

@Suite("Antigravity meters Gemini and a pool apart")
struct LimitPoolTests {
    @Test("Gemini's tightest window leads even when Claude and GPT is tighter")
    func lead() throws {
        let model = try antigravity(gemini: (30, 60), pool: (95, 20))
        #expect(model.leadAllowance?.id.metric == "allowance.weekly")
        #expect(model.allowances.filter { $0.reach == .partial }.map(\.id.metric) == ["\(pool).five-hour", "\(pool).weekly"])
    }

    @Test("Gemini's windows take the picker with their pool's name in each segment; Claude and GPT lists below as its own section")
    func antigravityDetail() throws {
        let model = try antigravity(gemini: (30, 60), pool: (10, 20))
        #expect(LimitsView.windows(model, chosen: nil, opensOn: nil).choices.map(\.id.metric) == ["allowance.five-hour", "allowance.weekly"])
        #expect(LimitsView.segments(model.limits.picker).map(\.title) == ["Gemini 5-hour", "Gemini Weekly"])
        #expect(model.limits.pools.map(\.title) == ["Claude and GPT models"])
        #expect(model.limits.pools.first?.rows.map(\.shortTitle) == ["5-hour", "Weekly"])
        #expect(model.limits.weekly.isEmpty)
        #expect(model.limits.included.isEmpty)
    }

    @Test("With the third-party 5-hour bucket disabled, its weekly window is selectable and names its own pool")
    func weeklyPool() throws {
        let other = try allowance(.antigravity, "\(pool).weekly", "Claude and GPT · Weekly", used: 100, minutes: 10_080)
        let model = ProviderModel(provider: .antigravity, phase: .ready, allowances: [
            try allowance(.antigravity, "allowance.five-hour", "5 hours", used: 30, minutes: 300),
            try allowance(.antigravity, "allowance.weekly", "Weekly", used: 60, minutes: 10_080),
            other,
        ], values: [], series: [], sources: [], scopes: [account])
        let windows = LimitsView.windows(model, chosen: other.id, opensOn: model.leadAllowance?.id)
        let segments = LimitsView.segments(windows.choices)
        #expect(segments.map(\.title) == ["Gemini 5-hour", "Gemini Weekly", "Other models"])
        #expect(segments.map(\.accessibilityLabel) == ["Gemini 5-hour", "Gemini Weekly", "Other models, Claude and GPT weekly limit"])
        #expect(segments.last?.value == other.id)
        #expect(windows.selected?.windowTitle == "Claude and GPT weekly limit")
        #expect(model.limits.weekly.map(\.weeklyRowTitle) == ["Gemini", "Claude and GPT"])
        #expect(other.spokenValue(other.resetPhrase(now: now)) == "0% left, back in 14h")
        #expect(model.limits.pools.isEmpty)
        #expect(model.reached?.phrase == "other models at 0%")
    }

    @Test("A lone window names its own pool, and two alternatives keep distinct names")
    func windowNames() throws {
        let gemini = try allowance(.antigravity, "allowance.weekly", "Weekly", used: 60, minutes: 10_080)
        let other = try allowance(.antigravity, "\(pool).five-hour", "Claude and GPT · 5 hours", used: 20, minutes: 300)
        let partner = try allowance(.antigravity, "allowance.group.partner.weekly", "Partner · Weekly", used: 30, minutes: 10_080)
        #expect(gemini.windowTitle == "Gemini weekly limit")
        #expect(other.windowTitle == "Claude and GPT 5-hour limit")
        #expect(LimitsView.segments([gemini, partner]).last?.accessibilityLabel == "Other models, Partner weekly limit")
        #expect(LimitsView.segments([gemini, other, partner]).map(\.title) == ["Gemini Weekly", "Claude and GPT", "Partner"])
    }

    @Test("Claude Code's lone Fable limit is no pool: it stays in the picker and the weekly rows")
    func claudeUnchanged() throws {
        let claude = ProviderModel(provider: .claude, phase: .ready, allowances: [
            try allowance(.claude, "allowance.five-hour", "5 hours", used: 10, minutes: 300),
            try allowance(.claude, "allowance.weekly", "Weekly", used: 20, minutes: 10_080),
            try allowance(.claude, "allowance.model.fable", "Fable", used: 30, minutes: 10_080),
        ], values: [], series: [], sources: [], scopes: [account])
        #expect(claude.limits.pools.isEmpty)
        #expect(LimitsView.segments(claude.limits.picker).map(\.title) == ["5-hour", "Weekly", "Fable"])
        #expect(claude.limits.weekly.map(\.weeklyRowTitle) == ["All models", "Fable"])
        #expect(LimitsView.windows(claude, chosen: nil, opensOn: nil).choices.map(\.id.metric)
                == ["allowance.five-hour", "allowance.weekly", "allowance.model.fable"])
        #expect(claude.limits.weekly.map(\.id.metric) == ["allowance.weekly", "allowance.model.fable"])
    }

    @Test("Antigravity has no usage page to link")
    func noUsagePage() throws {
        #expect(try antigravity(gemini: (0, 0), pool: (0, 0)).usagePage == nil)
        #expect(try codex(weekly: 0).usagePage != nil)
    }

    @Test("A signed-out row that can't sign in from the app names its CLI's own fix, and an outdated Antigravity CLI the version that reads limits")
    func advice() {
        #expect(SourceFailure.signedOut.advice(for: .grok) == "Sign in with the Grok CLI, then refresh.")
        #expect(SourceFailure.outdated.advice(for: .antigravity) == "Limits need Antigravity CLI \(code: "1.5.22") or later.")
        // A backtick in interpolated data, such as a home path in a Terminal command, stays literal text
        let command = "CODEX_HOME='/Users/me/co`dex' codex login"
        let recovery: Prose = "Run \(command) in Terminal, then refresh."
        #expect(recovery.spans.map(\.isCode) == [false])
        #expect(recovery.plain == "Run CODEX_HOME='/Users/me/co`dex' codex login in Terminal, then refresh.")
    }

    @Test("A command in a sentence draws with spaces that don't break, and the words around it still wrap")
    func commandStaysWhole() {
        let sentence: Prose = "To sign in from Terminal, run \(code: "grok login --oauth"), then refresh."
        #expect(sentence.spans.map(\.drawn) == ["To sign in from Terminal, run ", "grok\u{00A0}login\u{00A0}--oauth", ", then refresh."])
        // What VoiceOver announces and what tests compare keep ordinary spaces
        #expect(sentence.plain == "To sign in from Terminal, run grok login --oauth, then refresh.")
    }
}
