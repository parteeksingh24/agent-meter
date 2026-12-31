import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// Oct 7, 19:46 UTC: before the real clock, which stamps a recorded failure's receipt
private let now = Date(timeIntervalSince1970: 1_791_400_000)
private let machine = UsageScope(id: "machine", kind: .machine, label: "This machine")

private func today() throws -> UsagePeriod {
    try UsagePeriod(start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(82_800), timeZoneID: "UTC")
}

private func value(_ metric: String, _ reading: MetricValue) -> ValueItem {
    let key = MetricKey(provider: .grok, scopeID: machine.id, metric: metric)
    let reading = MetricReading(key: key, label: metric, value: reading, observedAt: now)
    return ValueItem(state: MetricState(key: key, sourceID: "grok.local.v1", lastGood: reading, outcome: .reported, attemptedAt: now),
                     reading: reading, isStale: false)
}

@Suite("Headline in the UI model")
struct ProviderModelTests {
    @Test("Without an allowance or a bill, tokens lead and today's estimate never takes the value slot")
    func tokensLead() throws {
        let priced = ProviderModel(provider: .grok, phase: .ready, allowances: [],
                                   values: [value("estimatedCost.today", .money(try Money(amount: Decimal(string: "4.1")!, currency: "USD"),
                                                                                 role: .estimatedSpend, period: try today())),
                                            value("tokens.today", .count(1_200_000, unit: .tokens(.inputOutputIncludingCache), period: try today()))],
                                   series: [], sources: [], scopes: [machine])
        guard case .value(let headline) = priced.headline else { Issue.record("no headline"); return }
        #expect(headline.compactFormatted == "1.2M")
        #expect(headline.caption == "tokens today")
    }
}

@Suite("Detail tabs")
@MainActor
struct DetailShapeTests {
    private let account = UsageScope(id: "account", kind: .account, label: "Account")
    private let org = UsageScope(id: "org", kind: .organization, label: "Teams org")

    private func series(_ provider: MeterProvider, _ metric: SeriesMetric, scope: UsageScope, dataset: String) -> SeriesDescriptor {
        let key = SeriesKey(provider: provider, scopeID: scope.id, metric: metric, dataset: dataset, timeZoneID: "UTC")
        return SeriesDescriptor(key: key, scope: scope, sourceID: "fixture", title: "History")
    }

    private func allowance(_ provider: MeterProvider, window: Int? = 300, metric: String = "allowance.session") throws -> AllowanceItem {
        let key = MetricKey(provider: provider, scopeID: account.id, metric: metric)
        let allowance = try Allowance(usedPercent: 40, windowMinutes: window)
        let reading = MetricReading(key: key, label: "Session", value: .allowance(allowance), observedAt: now)
        return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                             reading: reading, allowance: allowance, isStale: false)
    }

    private func money(_ provider: MeterProvider, scope: UsageScope, metric: String, role: MoneyRole, days: TimeInterval) throws -> ValueItem {
        let key = MetricKey(provider: provider, scopeID: scope.id, metric: metric)
        let period = try UsagePeriod(start: now.addingTimeInterval(-days * 86_400), end: now, timeZoneID: "UTC")
        let reading = MetricReading(key: key, label: metric, value: .money(try Money(amount: 10, currency: "USD"), role: role, period: period), observedAt: now)
        return ValueItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                         reading: reading, isStale: false)
    }

    private func model(_ provider: MeterProvider, allowances: [AllowanceItem] = [], values: [ValueItem] = [], series: [SeriesDescriptor] = [], scopes: [UsageScope] = []) -> ProviderModel {
        ProviderModel(provider: provider, phase: .ready, allowances: allowances, values: values, series: series,
                      sources: [], scopes: scopes.isEmpty ? [account] : scopes)
    }

    @Test("Each provider opens the tab its headline names, in Limits, Tokens, Cost order")
    func shapes() throws {
        let window = try allowance(.claude)
        let tokens = series(.claude, .tokens(.inputOutputIncludingCache), scope: machine, dataset: "local-transcripts")
        let estimate = series(.claude, .estimatedCost(currency: "USD"), scope: machine, dataset: "local-transcripts")
        let claude = model(.claude, allowances: [window], series: [tokens, estimate])
        #expect(DetailView.shape(claude) == .init(tabs: [.limits, .tokens, .cost], opens: .limits))

        let codex = model(.codex, allowances: [try allowance(.codex)], series: [
            series(.codex, .tokens(.inputOutputIncludingCache), scope: account, dataset: "account"),
            series(.codex, .estimatedCost(currency: "USD"), scope: machine, dataset: "local-transcripts"),
        ])
        #expect(DetailView.shape(codex)?.tabs == [.limits, .tokens, .cost])
        #expect(DetailView.shape(codex)?.opens == .limits)

        let included = model(.codex, allowances: [try allowance(.codex, window: nil, metric: "allowance.included")], series: [
            series(.codex, .tokens(.inputOutputIncludingCache), scope: account, dataset: "account"),
        ])
        #expect(DetailView.shape(included) == .init(tabs: [.limits, .tokens], opens: .limits))

        let grok = model(.grok, allowances: [try allowance(.grok)], series: [
            series(.grok, .tokens(.inputOutputIncludingCache), scope: machine, dataset: "grok"),
            series(.grok, .estimatedCost(currency: "USD"), scope: machine, dataset: "grok"),
        ])
        #expect(DetailView.shape(grok) == .init(tabs: [.limits, .tokens, .cost], opens: .limits))

        let spend = try money(.grok, scope: account, metric: "spend", role: .actualSpend, days: 20)
        #expect(DetailView.shape(model(.grok, values: [spend])) == .init(tabs: [.cost], opens: .cost))
        let billed = model(.grok, values: [spend], series: [
            series(.grok, .tokens(.inputOutputIncludingCache), scope: account, dataset: "account"),
            series(.grok, .actualCost(currency: "USD"), scope: account, dataset: "account"),
        ])
        #expect(DetailView.shape(billed) == .init(tabs: [.tokens, .cost], opens: .cost))
        #expect(DetailView.shownTab(chosen: nil, shape: .init(tabs: [.limits, .cost], opens: .cost)) == .cost)
        #expect(DetailView.shownTab(chosen: .limits, shape: .init(tabs: [.limits, .cost], opens: .cost)) == .limits)

        let activity = model(.grok, series: [
            series(.grok, .tokens(.inputOutputIncludingCache), scope: machine, dataset: "grok"),
            series(.grok, .estimatedCost(currency: "USD"), scope: machine, dataset: "grok"),
        ])
        #expect(DetailView.shape(activity) == .init(tabs: [.tokens, .cost], opens: .tokens))
        let bare = value("tokens.today", .count(3, unit: .tokens(.inputOutputIncludingCache), period: try today()))
        #expect(DetailView.shape(model(.grok, values: [bare])) == nil)
    }

    @Test("Account windows lead the readout, other limits list under Included usage, and the nav names the plan")
    func windowsLeadAndPlanNames() throws {
        func named(_ provider: MeterProvider, _ allowances: [AllowanceItem], plan: String? = "SuperGrok") -> ProviderModel {
            var model = model(provider, allowances: allowances)
            model.plan = plan.map { Plan(code: $0, name: $0) }
            return model
        }

        // Grok's monthly allowance has no window, so it lists under Included usage
        let monthly = named(.grok, [try allowance(.grok, window: nil, metric: "allowance.period")])
        #expect(monthly.windows.isEmpty)
        #expect(monthly.limits.picker.isEmpty)
        #expect(monthly.limits.included.map(\.id.metric) == ["allowance.period"])
        #expect(monthly.planName == "SuperGrok")

        let claude = named(.claude, [
            try allowance(.claude, window: 300, metric: "allowance.five-hour"),
            try allowance(.claude, window: nil, metric: "allowance.window.other"),
        ], plan: "Claude Ultra")
        #expect(claude.limits.picker.map(\.id.metric) == ["allowance.five-hour"])
        #expect(claude.limits.included.map(\.id.metric) == ["allowance.window.other"])
        #expect(claude.planName == "Claude Ultra")

        // A lone model limit fills the picker, but with no account window or pool Limits mounts no readout, so it lists
        // below
        let lonePartial = named(.claude, [try allowance(.claude, window: 300, metric: "allowance.model.fable")], plan: "Claude Ultra")
        #expect(lonePartial.windows.isEmpty)
        #expect(lonePartial.limits.pools.isEmpty)
        #expect(lonePartial.limits.picker.map(\.id.metric) == ["allowance.model.fable"])
        #expect(lonePartial.limits.included.map(\.id.metric) == ["allowance.model.fable"])

        // Pools alone draw no readout, and the nav still names the plan
        let pools = named(.antigravity, [
            try allowance(.antigravity, window: 300, metric: "allowance.group.pool.five-hour"),
            try allowance(.antigravity, window: 10_080, metric: "allowance.group.pool.weekly"),
        ], plan: "Synthetic")
        #expect(!pools.limits.pools.isEmpty)
        #expect(pools.limits.picker.isEmpty)
        #expect(pools.planName == "Synthetic")

        let lengthless = [try allowance(.grok, window: nil, metric: "allowance.period")]
        #expect(model(.grok, allowances: lengthless).planName == nil)
        #expect(named(.grok, lengthless, plan: "").planName == nil)
        // A signed-out account's last plan may no longer be its plan
        let failed = SourceItem(connectionID: "fixture", status: SourceStatus(sourceID: "fixture", attemptedAt: now, lastSuccess: nil, failure: .signedOut),
                                scopeIDs: [account.id], reportsAllowances: true)
        var signedOut = ProviderModel(provider: .grok, phase: .failed(.signedOut), allowances: lengthless, values: [], series: [],
                                      sources: [failed], scopes: [account])
        signedOut.plan = Plan(code: "SuperGrok", name: "SuperGrok")
        #expect(signedOut.planName == nil)
    }

    @Test("VoiceOver reads the plan once, after the name, in the detail header")
    func headerNamesThePlan() {
        var claude = model(.claude)
        #expect(DetailNav.headerLabel(claude) == "Claude Code")
        claude.plan = Plan(code: "max_20x", name: "Claude Ultra")
        #expect(DetailNav.headerLabel(claude) == "Claude Code, Claude Ultra plan")
    }

    @Test("A cost series with no headline opens Cost, and the readout names an estimate's basis")
    func edges() {
        let onlyCost = model(.grok, series: [series(.grok, .estimatedCost(currency: "USD"), scope: machine, dataset: "grok")])
        #expect(onlyCost.headline == nil)
        #expect(DetailView.shape(onlyCost) == .init(tabs: [.cost], opens: .cost))
        #expect(ActivityView.readoutCaption(metric: .estimatedCost(currency: "USD"), rateBasis: nil) == "estimated")
        #expect(ActivityView.readoutCaption(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates") == "at API rates")
    }

    @Test("Providers reads the donut's anchor and keeps Daily's series")
    func providerAnchor() {
        let accountSeries = series(.codex, .tokens(.inputOutputIncludingCache), scope: account, dataset: "account")
        let machineSeries = series(.codex, .tokens(.inputOutputIncludingCache), scope: machine, dataset: "local-transcripts")
        #expect(ActivityView.readoutSeries(mode: .daily, selected: accountSeries, machine: machineSeries).key == accountSeries.key)
        #expect(ActivityView.readoutSeries(mode: .providers, selected: accountSeries, machine: machineSeries).key == machineSeries.key)
        #expect(ActivityView.readoutSeries(mode: .daily, selected: accountSeries, machine: machineSeries).key == accountSeries.key)
        let heading = ActivityView.historyHeading(mode: .providers, descriptor: machineSeries, machine: machineSeries)
        #expect(heading.title == "Token usage")
        #expect(heading.caption == "This machine")
        let alone = ActivityView.historyHeading(mode: .providers, descriptor: machineSeries, machine: nil)
        #expect(alone.title == "Token usage")
        #expect(alone.caption == "This machine")
        #expect(ActivityView.historyHeading(mode: .daily, descriptor: machineSeries, machine: machineSeries).title == "Tokens per day")
    }

    @Test("A missing cost stays missing unless the days say every token was unpriced")
    func estimateClassification() throws {
        let priced = PricingCoverage(pricedTokens: 10, unpricedTokens: 0)
        let mixed = PricingCoverage(pricedTokens: 10, unpricedTokens: 4)
        let explicit = PricingCoverage(pricedTokens: 0, unpricedTokens: 8)
        let quiet = PricingCoverage(pricedTokens: 0, unpricedTokens: 0)
        #expect(ActivityView.estimateKind(amount: nil, tokenAmount: 20, pricing: nil) == .missing)
        #expect(ActivityView.estimateKind(amount: nil, tokenAmount: 20, pricing: explicit) == .unpriced)
        #expect(ActivityView.estimateKind(amount: nil, tokenAmount: nil, pricing: nil) == .missing)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 20, pricing: mixed) == .amount)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 20, pricing: priced) == .amount)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 0, pricing: nil) == .amount)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: nil, pricing: nil) == .amount)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 20, pricing: nil) == .unpriced)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 20, pricing: quiet) == .missing)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 0, pricing: quiet) == .amount)
        #expect(ActivityView.estimateKind(amount: 4, tokenAmount: 20, pricing: mixed) == .amount)
        #expect(ActivityView.estimateKind(amount: 0, tokenAmount: 0, pricing: explicit) == .unpriced)

        let sliver = PricingCoverage(pricedTokens: 39, unpricedTokens: 10_000)
        #expect(ActivityView.coverageLabel(pricing: sliver, kind: .amount) == "<1% of tokens priced")
        #expect(ActivityView.coverageLabel(pricing: PricingCoverage(pricedTokens: 999, unpricedTokens: 1), kind: .amount) == "99% of tokens priced")
        #expect(ActivityView.coverageLabel(pricing: explicit, kind: .amount) == nil)
        #expect(ActivityView.coverageLabel(pricing: sliver, kind: .amount, hasUnmeasuredRecordedDays: true) == nil)
        #expect(ActivityView.coverageLabel(pricing: priced, kind: .amount) == nil)

        let subCent = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                       loaded: true, amount: Decimal(string: "0.009")!, pricing: priced, tokenAmount: 100)
        #expect(subCent.text == "<$0.01")
        let oneCent = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                       loaded: true, amount: Decimal(string: "0.01")!, pricing: priced, tokenAmount: 100)
        #expect(oneCent.text == "$0.01")
        let exactZero = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                         loaded: true, amount: 0, pricing: quiet, tokenAmount: 0)
        #expect(exactZero.text == "$0.00")

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let quietDay = try UsagePeriod(start: start, end: start.addingTimeInterval(86_400), timeZoneID: "UTC")
        let missingDay = try UsagePeriod(start: quietDay.end, end: quietDay.end.addingTimeInterval(86_400), timeZoneID: "UTC")
        let days = [
            UsageDay(period: quietDay, value: .recorded(0, coverage: .complete), pricing: nil),
            UsageDay(period: missingDay, value: .missing, pricing: explicit),
        ]
        let evidence = ActivityView.estimateEvidence(days: days)
        #expect(evidence.amount == 0)
        #expect(evidence.pricing == explicit)
        #expect(ActivityView.estimateKind(amount: evidence.amount, tokenAmount: 0, pricing: evidence.pricing) == .unpriced)

        let costSeries = DailySeries(
            descriptor: series(.claude, .estimatedCost(currency: "USD"), scope: machine, dataset: "local-transcripts"),
            days: [
                UsageDay(period: quietDay, value: .recorded(Decimal(string: "0.29")!, coverage: .partial), pricing: sliver),
                UsageDay(period: missingDay, value: .missing, pricing: explicit),
            ]
        )
        let reader = SeriesReader(series: costSeries, now: missingDay.start)
        #expect(reader.valueLine(reader.days[0]) == "$0.29")
        #expect(reader.detailLine(reader.days[0]) == "<1% of tokens priced")
        #expect(reader.valueText(reader.days[0]) == "$0.29, <1% of tokens priced")
        #expect(reader.valueLine(reader.days[1]) == "unpriced")
        #expect(reader.detailLine(reader.days[1]) == nil)
        #expect(reader.valueText(reader.days[1]) == "unpriced")
        #expect(reader.summary.contains("1 day unpriced"))

        #expect(ActivityView.headerCaption(scope: "This machine", backfilling: false, coverage: "92% of tokens priced", dayBasis: "UTC") == "This machine · 92% of tokens priced · UTC")
        #expect(ActivityView.headerCaption(scope: "This machine", backfilling: true, coverage: "92% of tokens priced", dayBasis: "UTC") == "This machine · updating history… · 92% of tokens priced · UTC")
        #expect(ActivityView.headerCaption(scope: "This machine", backfilling: true, coverage: nil, dayBasis: nil) == "This machine · updating history…")
        #expect(ActivityView.headerCaption(scope: nil, backfilling: true, coverage: nil, dayBasis: nil) == "Updating history…")
        let longCaptions = ActivityView.headerCaptions(scope: "This machine", backfilling: true, coverage: "92% of tokens priced", dayBasis: "America/Los_Angeles")
        #expect(longCaptions == [
            "This machine · updating history… · 92% of tokens priced · America/Los_Angeles",
            "This machine · updating history… · 92% of tokens priced",
            "This machine · updating history…",
            "Updating history…",
        ])
        #expect(ActivityView.headerHelp(captions: ["This machine · 92% of tokens priced"], hasCoverage: true) == "This machine · 92% of tokens priced. Cost counts only tokens with a listed API rate.")
        #expect(ActivityView.headerHelp(captions: ["This machine"], hasCoverage: false) == nil)
        #expect(ActivityView.headerHelp(captions: ["This machine · UTC", "This machine"], hasCoverage: false) == "This machine · UTC")
        let utcSeries = series(.grok, .estimatedCost(currency: "USD"), scope: machine, dataset: "grok.local.completed-turns")
        if TimeZone.current.secondsFromGMT() != 0 {
            #expect(utcSeries.dayBasis == "UTC")
        }
        let backfillingReadout = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                                  loaded: true, amount: Decimal(string: "3363.15")!, pricing: priced, tokenAmount: 100)
        #expect(ActivityView.readoutAccessibilityText(presentation: backfillingReadout, backfilling: true) == "$3,363.15 at API rates, updating history")
        #expect(ActivityView.readoutAccessibilityText(presentation: backfillingReadout, backfilling: false) == "$3,363.15 at API rates")
        #expect(ActivityView.readoutAccessibilityText(presentation: backfillingReadout, backfilling: false, coverage: "92% of tokens priced") == "$3,363.15 at API rates, 92% of tokens priced")
        #expect(ActivityView.readoutAccessibilityText(presentation: backfillingReadout, backfilling: true, coverage: "92% of tokens priced") == "$3,363.15 at API rates, updating history, 92% of tokens priced")

        let omitted = ActivityView.estimateEvidence(days: [
            UsageDay(period: missingDay, value: .missing, pricing: nil),
        ])
        #expect(omitted.amount == nil)
        #expect(omitted.pricing == nil)
        let omittedReadout = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                               loaded: true, amount: omitted.amount, pricing: omitted.pricing, tokenAmount: 20)
        #expect(omittedReadout.text == "0")
        #expect(omittedReadout.hidden == true)

        let partial = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                        loaded: true, amount: 0, pricing: mixed, tokenAmount: 14)
        #expect(partial.text == "$0.00")
        #expect(partial.caption == "at API rates")
        #expect(partial.hidden == false)
        #expect(ActivityView.coverageLabel(pricing: mixed, kind: .amount) == "71% of tokens priced")

        let legacy = ActivityView.readoutPresentation(metric: .estimatedCost(currency: "USD"), rateBasis: "At API rates",
                                                       loaded: true, amount: 0, pricing: nil, tokenAmount: 12)
        #expect(legacy.text == "Unpriced")
        #expect(legacy.hidden == false)

        let cost = series(.grok, .estimatedCost(currency: "USD"), scope: account, dataset: "grok")
        let same = series(.grok, .tokens(.inputOutputIncludingCache), scope: account, dataset: "grok")
        let otherDataset = series(.grok, .tokens(.inputOutputIncludingCache), scope: account, dataset: "other")
        let otherZone = SeriesDescriptor(
            key: SeriesKey(provider: .grok, scopeID: account.id, metric: .tokens(.inputOutputIncludingCache), dataset: "grok", timeZoneID: "America/Los_Angeles"),
            scope: account, sourceID: "fixture", title: "History")
        #expect(ActivityView.tokenCompanion(candidates: [otherDataset, same], of: cost)?.key == same.key)
        #expect(ActivityView.tokenCompanion(candidates: [otherDataset], of: cost) == nil)
        #expect(ActivityView.tokenCompanion(candidates: [otherZone], of: cost) == nil)
    }
}

/// A Grok home whose `x.ai/billing` answer names `tier`
private func grokHome(_ root: URL, _ name: String, tier: String) -> GrokUsageSource {
    let billing = #"{"config":{"creditUsagePercent":40.0,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-10-04T00:00:00+00:00","end":"2026-10-11T00:00:00+00:00"}},"subscription_tier":"\#(tier)"}"#
    var runtime = CLIRuntime()
    runtime.exchange = { _, _, _, _, handler in
        var step = handler(Data(#"{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}"#.utf8))
        while !step.finished, let line = step.input.first {
            let request = try CLIUsageSupport.object(line)
            let id = try #require(request["id"] as? String)
            let result = request["method"] as? String == "_x.ai/billing" ? billing : "{}"
            step = handler(Data(#"{"jsonrpc":"2.0","id":"\#(id)","result":\#(result)}"#.utf8))
        }
        return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
    }
    return GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                           environment: ["GROK_HOME": root.appendingPathComponent(name).path], runtime: runtime)
}

@Suite("Plan per account")
@MainActor
struct PlanPerAccountTests {
    @Test("Each Grok home's chip shows that home's own plan")
    func grokHomes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = try UsageDatabase()
        let store = UsageStore(database: database, sources: [grokHome(root, "personal", tier: "Fixture Personal"),
                                                             grokHome(root, "work", tier: "Fixture Work")])
        await store.sampler.refresh(.user, now: now); await store.sampler.waitForIdle()
        let grok = ProviderModel.build(.grok, snapshots: try await database.snapshots(), store: store, now: now)
        let homes = grok.scoped(to: nil).selectableScopes
        #expect(homes.count == 2)
        let tiers = try await database.snapshots().map { ($0.scopes.first?.id, $0.connection.plan?.name) }
        for home in homes {
            let stored = tiers.first { $0.0 == home.id }?.1
            #expect(stored != nil)
            #expect(grok.scoped(to: home.id).planName == stored)
        }
    }
}
