import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// Oct 7, 19:46 UTC. Every reset is within a day, so captions read "resets in 14h" in any locale
private let now = Date(timeIntervalSince1970: 1_791_400_000)
private let account = UsageScope(id: "account", kind: .account, label: "Account")
private let reset = now.addingTimeInterval(14 * 3_600)

private func allowance(_ provider: MeterProvider, _ metric: String, _ label: String, used: Double, minutes: Int? = nil) throws -> AllowanceItem {
    let key = MetricKey(provider: provider, scopeID: account.id, metric: metric)
    let allowance = try Allowance(usedPercent: used, resetsAt: reset, windowMinutes: minutes)
    let reading = MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: now)
    return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                         reading: reading, allowance: allowance, isStale: false)
}

private func model(_ provider: MeterProvider, _ allowances: [AllowanceItem]) -> ProviderModel {
    ProviderModel(provider: provider, phase: .ready, allowances: allowances, values: [], series: [], sources: [], scopes: [account])
}

private func featured(_ choice: FeaturedChoice, _ model: ProviderModel) throws -> FeaturedReading {
    try #require(FeaturedReading.resolve(choice, favorites: [model.row], rows: [model.row], scopeSelection: [:]) { _ in model })
}

@Suite("A partial limit never takes the headline")
struct LeadAllowanceTests {
    @Test("A used-up Claude Code model limit leaves Weekly leading, named in its caption")
    func claudeModelLimitReached() throws {
        let claude = model(.claude, [try allowance(.claude, "allowance.weekly", "Weekly", used: 60, minutes: 10_080),
                                     try allowance(.claude, "allowance.model.fable", "Fable", used: 100, minutes: 10_080)])
        #expect(claude.leadAllowance?.id.metric == "allowance.weekly")
        #expect(ProviderRow.statusOptions(claude, now: now)
                == ["Weekly limit · Fable at 0% · back in 14h", "Weekly limit · Fable at 0%", "Weekly · Fable at 0%", "Fable at 0% · back in 14h",
                    "Fable at 0%"])
        #expect(DetailFocus(claude, saved: nil, opening: nil).opensOn?.metric == "allowance.weekly")
        let reading = try featured(.automatic, claude)
        #expect(reading.captions == ["Weekly limit · Fable at 0%", "Fable at 0%"])
        #expect(reading.spoken == "Claude Code Weekly limit, 40% left, Fable at 0%")
    }

    @Test("Several used-up model limits share one phrase in the meters' order")
    func severalReached() throws {
        let claude = model(.claude, [try allowance(.claude, "allowance.weekly", "Weekly", used: 60, minutes: 10_080),
                                     try allowance(.claude, "allowance.model.fable", "Fable", used: 100, minutes: 10_080),
                                     try allowance(.claude, "allowance.model.opus", "Opus", used: 100, minutes: 10_080)])
        #expect(claude.reached?.phrase == "Fable, Opus at 0%")
        #expect(ProviderRow.statusOptions(claude, now: now).prefix(4)
                == ["Weekly limit · Fable, Opus at 0% · back in 14h", "Weekly limit · Fable, Opus at 0%", "Weekly · Fable, Opus at 0%",
                    "Fable, Opus at 0% · back in 14h"])
    }

    @Test("A Codex additional limit is partial, so the account window leads")
    func codexAdditionalLimit() throws {
        let codex = model(.codex, [try allowance(.codex, "allowance.five-hour", "5 hours", used: 30, minutes: 300),
                                   try allowance(.codex, "allowance.limit.spark.five-hour", "Spark · 5 hours", used: 95, minutes: 300)])
        #expect(codex.leadAllowance?.id.metric == "allowance.five-hour")
        #expect(ProviderRow.statusOptions(codex, now: now) == ["5-hour limit · resets in 14h", "Resets in 14h"])
    }

    @Test("A provider that reports only partial allowances leads with the tightest of them")
    func onlyPartials() throws {
        let claude = model(.claude, [try allowance(.claude, "allowance.model.fable", "Fable", used: 20, minutes: 10_080),
                                     try allowance(.claude, "allowance.model.opus", "Opus", used: 70, minutes: 10_080)])
        #expect(claude.leadAllowance?.id.metric == "allowance.model.opus")
        #expect(ProviderRow.statusOptions(claude, now: now) == ["Weekly limit · resets in 14h", "Resets in 14h"])
    }

    @Test("A pin features exactly its metric and never reports another limit")
    func pinCarriesNoNews() throws {
        let claude = model(.claude, [try allowance(.claude, "allowance.weekly", "Weekly", used: 20, minutes: 10_080),
                                     try allowance(.claude, "allowance.model.fable", "Fable", used: 100, minutes: 10_080)])
        let reading = try featured(.pinned(MetricKey(provider: .claude, scopeID: account.id, metric: "allowance.weekly")), claude)
        #expect(reading.number == "80%")
        #expect(reading.captions == ["Weekly limit"])
        #expect(reading.spoken == "Claude Code Weekly limit, 80% left")
    }

    @Test("The first-run star goes to the provider whose lead has the least left, not to a used-up pool")
    @MainActor
    func seedFollowsLead() async throws {
        let suite = "AgentTrayTests.seedFollowsLead.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        let claude = model(.claude, [try allowance(.claude, "allowance.weekly", "Weekly", used: 20, minutes: 10_080),
                                     try allowance(.claude, "allowance.model.fable", "Fable", used: 100, minutes: 10_080)])
        let codex = model(.codex, [try allowance(.codex, "allowance.five-hour", "5 hours", used: 70, minutes: 300)])
        preferences.seedFavorite(from: [claude, codex])
        #expect(preferences.favorites == [.provider(.codex)])
    }

    @Test("The featured header says limit, the same word as the row, and a model limit keeps its name")
    func headerSaysLimit() throws {
        #expect(try allowance(.claude, "allowance.session", "5 hours", used: 10, minutes: 300).headerTitle == "5-hour limit")
        #expect(try allowance(.claude, "allowance.weekly", "Weekly", used: 10, minutes: 10_080).headerTitle == "Weekly limit")
        #expect(try allowance(.grok, "allowance.daily", "Daily", used: 10, minutes: 1_440).headerTitle == "Daily limit")
        #expect(try allowance(.claude, "allowance.model.fable", "Fable", used: 10, minutes: 10_080).headerTitle == "Fable")
    }

    @Test("An untouched limit says it has not started, and a used-up limit with no reset reads its name")
    func notStartedAndUsedUpWithoutReset() throws {
        func row(_ metric: String, used: Double) throws -> ProviderModel {
            let key = MetricKey(provider: .codex, scopeID: account.id, metric: metric)
            let allowance = try Allowance(usedPercent: used, resetsAt: nil, windowMinutes: 10_080)
            let reading = MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: now)
            let item = AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                                     reading: reading, allowance: allowance, isStale: false)
            return model(.codex, [item])
        }
        #expect(ProviderRow.statusOptions(try row("allowance.weekly", used: 0), now: now) == ["Weekly limit · not started", "Not started"])
        #expect(ProviderRow.statusOptions(try row("allowance.weekly", used: 40), now: now) == ["Weekly limit"])
        #expect(ProviderRow.statusOptions(try row("allowance.weekly", used: 100), now: now) == ["Weekly limit"])
    }
}
