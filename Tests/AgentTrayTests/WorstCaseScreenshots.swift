import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// An account that reports the windows it is given, read `age` ago, or fails as told
struct ScriptedAccount: UsageSource {
    let connection: ProviderConnection
    let sourceID: String
    var windows: [(metric: String, label: String, minutes: Int?, used: Double)] = []
    var identityFailure: SourceFailure?
    var collectFailure: SourceFailure?
    var age: TimeInterval = 0
    /// Seconds from the read to a metric's reset, in place of the default; `nil` reports no reset at all
    var resets: [String: TimeInterval?] = [:]
    /// Balances and counts reported beside the windows, such as Codex's credits or Grok's prepaid balance
    var values: [(metric: String, label: String, value: MetricValue)] = []
    var refreshPolicy: RefreshPolicy = .scheduled(every: 300)
    var reportsAllowances: Bool { true }
    var scopeKind: ScopeKind = .account
    var scopeLabel = "Account"

    init(_ provider: MeterProvider, plan: Plan? = nil) {
        connection = ProviderConnection(id: "\(provider.rawValue)-account", provider: provider, title: provider.displayName,
                                        subtitle: "Account", plan: plan)
        sourceID = "\(provider.rawValue).scripted.v1"
    }

    func resolveIdentity() async throws -> SourceIdentity {
        if let identityFailure { throw identityFailure }
        return SourceIdentity(connection: connection, scopes: [UsageScope(id: "\(connection.provider.rawValue)-scope", kind: scopeKind, label: scopeLabel)])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        if let collectFailure { throw collectFailure }
        let read = now.addingTimeInterval(-age)
        let scope = identity.scopes[0].id
        return SourceCollection(updates: try windows.map { window in
            let key = MetricKey(provider: connection.provider, scopeID: scope, metric: window.metric)
            let offset = resets[window.metric] ?? Double(window.minutes ?? 43_200) * 30
            let allowance = try Allowance(usedPercent: window.used, resetsAt: offset.map { read.addingTimeInterval($0) },
                                          windowMinutes: window.minutes)
            return .reported(MetricReading(key: key, label: window.label, value: .allowance(allowance), observedAt: read))
        } + values.map { value in
            .reported(MetricReading(key: MetricKey(provider: connection.provider, scopeID: scope, metric: value.metric),
                                    label: value.label, value: value.value, observedAt: read))
        })
    }
}

/// One Codex home's account: its weekly window at `used`, or signed out without an account
private struct CodexHomeAccount: UsageSource {
    let connection: ProviderConnection
    let sourceID = "codex.account-usage.v1"
    var reportsAllowances: Bool { true }
    let scope: UsageScope?
    let used: Double

    init(_ home: URL, account: String?, used: Double, plan: Plan? = nil) {
        let base = CLIUsageSupport.connection(provider: .codex, home: home, local: false)
        connection = ProviderConnection(id: base.id, provider: .codex, title: base.title, subtitle: base.subtitle, plan: plan)
        scope = account.map { UsageScope(id: $0, kind: .account, label: "Account") }
        self.used = used
    }

    func resolveIdentity() async throws -> SourceIdentity {
        guard let scope else { throw SourceFailure.signedOut }
        return SourceIdentity(connection: connection, scopes: [scope])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        guard let scope else { throw SourceFailure.signedOut }
        let key = MetricKey(provider: .codex, scopeID: scope.id, metric: "allowance.weekly")
        let allowance = try Allowance(usedPercent: used, resetsAt: now.addingTimeInterval(3 * 86_400), windowMinutes: 10_080)
        return SourceCollection(updates: [.reported(MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: now))])
    }
}

private final class PopoverWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}

/// Renders the real panel with worst-case readings: used-up and untouched windows, long limit names, a sign-out, a
/// failed read, and a stale one, into PNGs in `AGENT_TRAY_SCREENSHOTS`
@Suite("Worst-case screenshots", .serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] != nil))
@MainActor
struct WorstCaseScreenshots {
    /// Menu anchors stay alive until the next menu replaces theirs; closing them under an open menu crashes AppKit
    private var menus: [NSWindow] = []
    private let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] ?? "/tmp")

    @Test("Used-up and untouched windows with long limit names")
    func extremes() async throws {
        var claude = ScriptedAccount(.claude)
        claude.windows = [("allowance.five-hour", "5 hours", 300, 0), ("allowance.weekly", "Weekly", 10_080, 100),
                          ("allowance.model.long", "Fable Extended Context Preview Model", 10_080, 100)]
        var codex = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
        codex.windows = [("allowance.weekly", "Weekly", 10_080, 0),
                         ("allowance.limit.long.weekly", "GPT-5.5-Codex-Max Extended Reasoning Research Preview · Weekly", 10_080, 100)]
        var grok = ScriptedAccount(.grok, plan: Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool))
        grok.windows = [("allowance.weekly", "Weekly", 10_080, 100)]
        let store = try await running([claude, codex, grok])
        let window = host(store, route: .overview)
        try await capture(window, "extremes-overview")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "extremes-overview-dark")
        for (row, name) in [(RowID.provider(.grok), "extremes-grok"), (.provider(.codex), "extremes-codex"), (.provider(.claude), "extremes-claude")] {
            try await capture(host(store, route: .detail(row)), name)
        }
        await store.sampler.stop()
    }

    @Test("Used-up rows say what still works, Grok on prepaid credits, and Antigravity's pools, used up, reached, untouched, not installed, and signed out")
    func usedUpAndAntigravity() async throws {
        let pool = "allowance.group.claude-gpt"
        func antigravity(gemini: (Double, Double), pool used: (Double, Double)) -> ScriptedAccount {
            var account = ScriptedAccount(.antigravity)
            account.windows = [("allowance.five-hour", "5 hours", 300, gemini.0), ("allowance.weekly", "Weekly", 10_080, gemini.1),
                               ("\(pool).five-hour", "Claude and GPT · 5 hours", 300, used.0),
                               ("\(pool).weekly", "Claude and GPT · Weekly", 10_080, used.1)]
            // An untouched pool reports no reset, as the epoch reads
            if used == (0, 0) { account.resets = ["\(pool).five-hour": TimeInterval?.none, "\(pool).weekly": TimeInterval?.none] }
            return account
        }
        var credits = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
        credits.windows = [("allowance.five-hour", "5 hours", 300, 40), ("allowance.weekly", "Weekly", 10_080, 100)]
        credits.values = [("credits.balance", "Credits", .credits(2_000)), ("credits.resets", "Resets available", .credits(1))]
        // The widest back time, 4h 59m, beside credits: "Back in 4h 59m · credits available" runs 2 pt past the caption
        var fiveHourCredits = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
        fiveHourCredits.windows = [("allowance.five-hour", "5 hours", 300, 100), ("allowance.weekly", "Weekly", 10_080, 40)]
        fiveHourCredits.resets = ["allowance.five-hour": 17_940]
        fiveHourCredits.values = [("credits.balance", "Credits", .credits(2_000))]
        var banked = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
        banked.windows = [("allowance.weekly", "Weekly", 10_080, 100)]
        banked.values = [("credits.balance", "Credits", .credits(0)), ("credits.resets", "Resets available", .credits(1))]
        var grok = ScriptedAccount(.grok, plan: Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool))
        grok.windows = [("allowance.weekly", "Weekly", 10_080, 100)]
        grok.values = [("credits.balance", "Prepaid balance", .money(try Money(amount: 12.5, currency: "USD"), role: .balance, period: nil))]
        var missing = ScriptedAccount(.antigravity)
        missing.identityFailure = .notInstalled
        var outdated = ScriptedAccount(.antigravity)
        outdated.identityFailure = .outdated
        // Claude Code takes the featured block, so the rows below show each caption
        var claude = ScriptedAccount(.claude)
        claude.windows = [("allowance.five-hour", "5 hours", 300, 37), ("allowance.weekly", "Weekly", 10_080, 57)]
        var extraUsage = ScriptedAccount(.claude)
        extraUsage.windows = [("allowance.weekly", "Weekly", 10_080, 100)]
        extraUsage.values = [
            ("spend.monthly", "Extra spent", .money(try Money(amount: 4.75, currency: "USD"), role: .actualSpend, period: nil)),
            ("credits.extra-usage", "Extra left", .money(try Money(amount: 10.25, currency: "USD"), role: .budget, period: nil)),
        ]
        // One Gemini window leaves no picker, so the header over the readout has to name the pool
        var loneGemini = antigravity(gemini: (30, 60), pool: (10, 20))
        loneGemini.windows.removeFirst()
        let scenes: [(name: String, sources: [any UsageSource], details: [MeterProvider])] = [
            ("usedup-credits", [claude, credits, antigravity(gemini: (20, 6), pool: (0, 0))], [.codex, .antigravity]),
            ("usedup-five-hour-credits", [claude, fiveHourCredits], []),
            ("usedup-banked", [claude, banked, antigravity(gemini: (20, 30), pool: (100, 40))], [.codex, .antigravity]),
            ("usedup-gemini", [claude, antigravity(gemini: (100, 70), pool: (10, 20))], [.antigravity]),
            ("usedup-missing", [claude, missing], [.antigravity]),
            ("antigravity-outdated", [claude, outdated], [.antigravity]),
            // The real source, so the block offers its sign-in. Nothing presses it
            ("antigravity-signed-out", [claude, signedOutAntigravity()], [.antigravity]),
            ("antigravity-lone-gemini", [claude, loneGemini], [.antigravity]),
            ("usedup-grok", [claude, grok], [.grok]),
            ("usedup-claude", [extraUsage], [.claude]),
        ]
        for scene in scenes {
            let store = try await running(scene.sources)
            for dark in [false, true] {
                let suffix = dark ? "-dark" : ""
                let overview = host(store, route: .overview)
                if dark { overview.appearance = NSAppearance(named: .darkAqua) }
                try await capture(overview, "\(scene.name)-overview\(suffix)")
                for provider in scene.details {
                    let detail = host(store, route: .detail(.provider(provider)))
                    if dark { detail.appearance = NSAppearance(named: .darkAqua) }
                    try await capture(detail, "\(scene.name)-\(provider.rawValue)\(suffix)")
                }
            }
            await store.sampler.stop()
        }
    }

    @Test("Antigravity with only the weekly third-party bucket, selected beside both Gemini windows")
    func weeklyThirdParty() async throws {
        var account = ScriptedAccount(.antigravity)
        account.refreshPolicy = .onDemand
        let metric = "allowance.group.claude-gpt.weekly"
        account.windows = [("allowance.five-hour", "5 hours", 300, 30), ("allowance.weekly", "Weekly", 10_080, 60),
                           (metric, "Claude and GPT · Weekly", 10_080, 100)]
        account.resets = [metric: 2 * 86_400.0]
        let store = try await running([account])
        let key = MetricKey(provider: .antigravity, scopeID: "antigravity-scope", metric: metric)
        for dark in [false, true] {
            let window = host(store, route: .detail(.provider(.antigravity), opening: .detail(scopeID: nil, metric: key)))
            if dark { window.appearance = NSAppearance(named: .darkAqua) }
            try await capture(window, "antigravity-weekly-\(dark ? "dark" : "light")")
        }
        await store.sampler.stop()
    }

    @Test("A missing CLI under Limits, beside this Mac's token history, links its install guide while Tokens stays")
    func missingWithHistory() async throws {
        var claude = ScriptedAccount(.claude)
        claude.identityFailure = .notInstalled
        let store = try await running([claude, Local(.claude)])
        for dark in [false, true] {
            let detail = host(store, route: .detail(.provider(.claude)))
            if dark { detail.appearance = NSAppearance(named: .darkAqua) }
            try await capture(detail, "missing-history-claude\(dark ? "-dark" : "")")
        }
        await store.sampler.stop()
    }

    @Test("An unused Codex window after a redeemed reset: not started, the week before, and how it ended")
    func unusedWindow() async throws {
        var codex = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
        codex.windows = [("allowance.weekly", "Weekly", 10_080, 0)]
        codex.resets = ["allowance.weekly": TimeInterval?.none]
        codex.values = [("credits.balance", "Credits", .credits(0)), ("credits.resets", "Resets available", .credits(0))]
        // The week before ran out with three days to go, and its reset was redeemed 20 hours ago
        let database = try UsageDatabase()
        let now = Date()
        let identity = try await codex.resolveIdentity()
        let binding = try await database.setActiveBinding(connection: codex.connection, scopes: identity.scopes,
                                                          sourceID: codex.sourceID, replacing: nil)
        let key = MetricKey(provider: .codex, scopeID: identity.scopes[0].id, metric: "allowance.weekly")
        let redeemed = now.addingTimeInterval(-20 * 3_600)
        for time in stride(from: now.addingTimeInterval(-7 * 86_400), to: now.addingTimeInterval(-60), by: 1_800) {
            let used = time < redeemed ? min(100, 62 + time.timeIntervalSince(now.addingTimeInterval(-7 * 86_400)) / 10_000) : 0
            let allowance = try Allowance(usedPercent: used, resetsAt: time < redeemed ? now.addingTimeInterval(3 * 86_400) : nil,
                                          windowMinutes: 10_080)
            let attempt = try await database.beginAttempt(binding: binding, sourceID: codex.sourceID, now: time)
            try await database.apply(attempt, updates: [.reported(MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: time))])
        }
        let store = try await running([codex], database: database)
        for dark in [false, true] {
            let detail = host(store, route: .detail(.provider(.codex)))
            if dark { detail.appearance = NSAppearance(named: .darkAqua) }
            try await capture(detail, "unused-codex\(dark ? "-dark" : "")")
        }
        await store.sampler.stop()
    }

    @Test("Quota estimates: announced and silent run-outs, and labels low enough to flip above the ray")
    func estimates() async throws {
        let hour = 3_600.0
        // Percent used now and the window's shape: `curve` 1 is a steady rate, below 1 starts fast and eases
        let scenes: [(name: String, minutes: Int, elapsed: TimeInterval, used: Double, curve: Double)] = [
            ("runout", 300, 3 * hour, 80, 1.2), ("silent", 300, 3 * hour, 61.8, 1), ("near", 300, 4.5 * hour, 97, 1),
            ("19", 300, 3 * hour, 48.6, 1), ("10", 300, 3 * hour, 54, 1.4), ("2", 300, 3 * hour, 58.8, 0.8),
            ("late-10", 300, 4.75 * hour, 85.5, 1), ("burst-10", 300, 4.75 * hour, 85.5, 4), ("weekly", 10_080, 135 * hour, 86, 1.2),
        ]
        for scene in scenes {
            let metric = scene.minutes == 300 ? "allowance.five-hour" : "allowance.weekly"
            let label = scene.minutes == 300 ? "5 hours" : "Weekly"
            var claude = ScriptedAccount(.claude)
            claude.windows = [(metric, label, scene.minutes, scene.used)]
            let remaining = Double(scene.minutes) * 60 - scene.elapsed
            claude.resets = [metric: remaining]
            let database = try UsageDatabase()
            let now = Date()
            let identity = try await claude.resolveIdentity()
            let binding = try await database.setActiveBinding(connection: claude.connection, scopes: identity.scopes,
                                                              sourceID: claude.sourceID, replacing: nil)
            let key = MetricKey(provider: .claude, scopeID: identity.scopes[0].id, metric: metric)
            for step in 1..<60 {
                let fraction = Double(step) / 60
                let time = now.addingTimeInterval(scene.elapsed * (fraction - 1))
                let allowance = try Allowance(usedPercent: scene.used * pow(fraction, scene.curve), resetsAt: now.addingTimeInterval(remaining),
                                              windowMinutes: scene.minutes)
                let attempt = try await database.beginAttempt(binding: binding, sourceID: claude.sourceID, now: time)
                try await database.apply(attempt, updates: [.reported(MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: time))])
            }
            let store = try await running([claude], database: database)
            for dark in [false, true] {
                for (screen, route) in [("overview", PanelView.Route.overview), ("detail", .detail(.provider(.claude)))] {
                    let window = host(store, route: route)
                    if dark { window.appearance = NSAppearance(named: .darkAqua) }
                    try await capture(window, "estimate-\(scene.name)-\(screen)\(dark ? "-dark" : "")")
                }
            }
            await store.sampler.stop()
        }
    }

    @Test("On-demand Antigravity past a reset, after a failed read, and after an answer it can't read, beside the same account read on a schedule")
    func onDemand() async throws {
        let pool = "allowance.group.claude-gpt"
        var claude = ScriptedAccount(.claude)
        claude.windows = [("allowance.five-hour", "5 hours", 300, 37), ("allowance.weekly", "Weekly", 10_080, 57)]
        for (policy, name) in [(RefreshPolicy.onDemand, "ondemand"), (.scheduled(every: 300), "scheduled")] {
            // Read 5 minutes ago; the 5-hour windows reset 1 minute ago
            var reset = ScriptedAccount(.antigravity)
            reset.refreshPolicy = policy
            reset.age = 300
            reset.windows = [("allowance.five-hour", "5 hours", 300, 64), ("allowance.weekly", "Weekly", 10_080, 30),
                             ("\(pool).five-hour", "Claude and GPT · 5 hours", 300, 80), ("\(pool).weekly", "Claude and GPT · Weekly", 10_080, 40)]
            reset.resets = ["allowance.five-hour": 240, "\(pool).five-hour": 240]
            // The first read times out, so nothing is on screen
            var failedFirst = ScriptedAccount(.antigravity)
            failedFirst.refreshPolicy = policy
            failedFirst.collectFailure = .timedOut
            // The first answer is one Agent Meter can't read
            var unsupportedFirst = failedFirst
            unsupportedFirst.collectFailure = .invalidResponse
            // A read 20 minutes ago, then one that timed out: the last good reading stays
            var failedLater = failedFirst
            let database = try UsageDatabase()
            let identity = try await failedLater.resolveIdentity()
            let binding = try await database.setActiveBinding(connection: failedLater.connection, scopes: identity.scopes,
                                                              sourceID: failedLater.sourceID, replacing: nil)
            let read = Date().addingTimeInterval(-1_200)
            let attempt = try await database.beginAttempt(binding: binding, sourceID: failedLater.sourceID, now: read)
            let key = MetricKey(provider: .antigravity, scopeID: identity.scopes[0].id, metric: "allowance.five-hour")
            let allowance = try Allowance(usedPercent: 64, resetsAt: read.addingTimeInterval(9_000), windowMinutes: 300)
            try await database.apply(attempt, updates: [.reported(MetricReading(key: key, label: "5 hours", value: .allowance(allowance),
                                                                                observedAt: read))])
            failedLater.collectFailure = .timedOut
            for (scene, account, base) in [("reset", reset, UsageDatabase?.none), ("failed-first", failedFirst, nil),
                                            ("unsupported-first", unsupportedFirst, nil), ("failed-later", failedLater, database)] {
                let store = try await running([claude, account], database: base)
                try await capture(host(store, route: .overview), "\(name)-\(scene)-overview")
                try await capture(host(store, route: .detail(.provider(.antigravity))), "\(name)-\(scene)-antigravity")
                if scene == "reset" {
                    // Antigravity pinned leads the featured block with its readout, and Customize notes when it updates
                    let pin = FeaturedChoice.pinned(MetricKey(provider: .antigravity, scopeID: "antigravity-scope", metric: "allowance.five-hour"))
                    try await capture(host(store, route: .overview, featured: pin), "\(name)-reset-featured-overview")
                    try await capture(host(store, route: .customize, featured: pin), "\(name)-customize-antigravity")
                    try await capture(host(store, route: .customize), "\(name)-customize-automatic")
                }
                await store.sampler.stop()
            }
        }
    }

    @Test("A first read that hasn't answered draws the skeleton where the state block will start")
    func loading() async throws {
        Self.registerFonts()
        // A store that never started has made no read, so every provider is still loading
        let store = UsageStore(database: try UsageDatabase(), sources: [ScriptedAccount(.antigravity)],
                               serviceStatuses: Self.statusMonitor([:]), openURL: { _ in })
        for dark in [false, true] {
            let detail = host(store, route: .detail(.provider(.antigravity)))
            if dark { detail.appearance = NSAppearance(named: .darkAqua) }
            try await capture(detail, "loading-antigravity\(dark ? "-dark" : "")")
        }
    }

    @Test("A sign-out, a failed first read, and a stale read")
    func failures() async throws {
        var claude = ScriptedAccount(.claude)
        claude.identityFailure = .signedOut
        var codex = ScriptedAccount(.codex)
        codex.collectFailure = .invalidResponse
        var grok = ScriptedAccount(.grok)
        grok.windows = [("allowance.weekly", "Weekly", 10_080, 42)]
        grok.age = 5 * 3_600
        let store = try await running([claude, codex, grok])
        try await capture(host(store, route: .overview), "failures-overview")
        for (row, name) in [(RowID.provider(.grok), "failures-grok"), (.provider(.codex), "failures-codex"), (.provider(.claude), "failures-claude")] {
            try await capture(host(store, route: .detail(row)), name)
        }
        await store.sampler.stop()
    }

    /// The break-ui states, each through the same scripted accounts the app's sources would feed: `demo` is an ordinary
    /// week, `worst` puts one catalog failure on each row, `empty` has no CLI installed, and `one` has a single provider
    /// with a single limit
    enum BreakState: String, CaseIterable {
        case demo, worst, empty, one

        var sources: [ScriptedAccount] {
            var claude = ScriptedAccount(.claude)
            var codex = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
            var grok = ScriptedAccount(.grok, plan: Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool))
            switch self {
            case .demo:
                claude.windows = [("allowance.five-hour", "5 hours", 300, 37), ("allowance.weekly", "Weekly", 10_080, 57),
                                  ("allowance.model.fable", "Fable", 10_080, 61)]
                codex.windows = [("allowance.five-hour", "5 hours", 300, 12), ("allowance.weekly", "Weekly", 10_080, 35)]
                grok.windows = [("allowance.weekly", "Weekly", 10_080, 79)]
            case .worst:
                // A used-up weekly limit, a reset that already passed, six model limits with a CJK-and-emoji name, a
                // rounding edge, and a 36-character model name
                claude.windows = [("allowance.five-hour", "5 hours", 300, 37), ("allowance.weekly", "Weekly", 10_080, 100),
                                  ("allowance.model.fable", "Fable", 10_080, 100), ("allowance.model.opus", "Opus 王秀英 Preview 🦊", 10_080, 40),
                                  ("allowance.model.sonnet", "Sonnet", 10_080, 0), ("allowance.model.haiku", "Haiku", 10_080, 99.6),
                                  ("allowance.model.long", "Fable Extended Context Preview Model", 10_080, 1)]
                claude.resets = ["allowance.five-hour": -600]
                // A 99.6% rounding edge on the gating window, no reset on the weekly, and Codex's longest limit name
                codex.windows = [("allowance.five-hour", "5 hours", 300, 99.6), ("allowance.weekly", "Weekly", 10_080, 1),
                                 ("allowance.limit.long.weekly", "GPT-5.5-Codex-Max Extended Reasoning Research Preview · Weekly", 10_080, 100)]
                codex.resets = ["allowance.weekly": nil]
                // A monthly plan period, untouched
                grok.windows = [("allowance.period", "Monthly", nil, 0)]
            case .empty:
                claude.identityFailure = .notInstalled
                codex.identityFailure = .notInstalled
                grok.identityFailure = .notInstalled
            case .one:
                // One provider with one limit, resetting in 61 seconds, read one minute ago
                claude.windows = [("allowance.five-hour", "5 hours", 300, 99)]
                claude.resets = ["allowance.five-hour": 121]
                claude.age = 60
                codex.identityFailure = .notInstalled
                grok.identityFailure = .notInstalled
            }
            return [claude, codex, grok]
        }

        /// Status-page indicators by host: an outage at Anthropic and a disruption at xAI in the worst case
        var statuses: [String: String] {
            switch self {
            case .demo, .empty: [:]
            case .worst: ["status.claude.com": "major", "status.x.ai": "minor"]
            case .one: ["status.claude.com": "minor"]
            }
        }
    }

    @Test("break-ui: every state, every screen, light and dark", arguments: BreakState.allCases)
    mutating func breakUI(_ state: BreakState) async throws {
        let store = try await running(state.sources, statuses: state.statuses)
        let screens: [(String, PanelView.Route)] = [("overview", .overview), ("claude", .detail(.provider(.claude))),
                                                     ("codex", .detail(.provider(.codex))), ("grok", .detail(.provider(.grok))),
                                                     ("customize", .customize)]
        for (name, route) in screens {
            for dark in [false, true] {
                let window = host(store, route: route)
                if dark { window.appearance = NSAppearance(named: .darkAqua) }
                try await capture(window, "bu-\(state.rawValue)-\(name)-\(dark ? "dark" : "light")")
            }
        }
        for dark in [false, true] {
            try await capture(menuBar(store, dark: dark), "bu-\(state.rawValue)-menubar-\(dark ? "dark" : "light")")
            try await captureMenu(store, dark: dark, "bu-\(state.rawValue)-menu-\(dark ? "dark" : "light")")
        }
        await store.sampler.stop()
    }

    /// Customize's Featured limit menu, opened the way its trigger opens it, with every reported limit in it
    private mutating func captureMenu(_ store: UsageStore, dark: Bool, _ name: String) async throws {
        _ = NSApplication.shared
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let options = CustomizeView.featuredOptions(preferences, rows: store.rows) { ProviderModel.build($0, store: store) }
        let window = PopoverWindow(contentRect: NSRect(x: 0, y: 400, width: Theme.Layout.popoverWidth, height: 200),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let anchor = NSView(frame: NSRect(x: 150, y: 160, width: 260, height: 28))
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 200))
        window.contentView?.addSubview(anchor)
        window.orderFront(nil)
        MenuPanel.open(options: options.map { MenuOption(title: $0.menuTitle, section: $0.section) }, selected: 0,
                       label: Text("Featured limit"), below: anchor) { _ in }
        try await Task.sleep(for: .milliseconds(400))
        let panel = try #require(NSApp.windows.first { $0 is MenuPanel })
        panel.appearance = window.appearance
        try await Task.sleep(for: .milliseconds(200))
        let view = try #require(panel.contentView)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
        // The next open dismisses this menu itself, as a second click on a trigger would
        menus.append(window)
    }

    @Test("Length-less allowances list under Included usage, and the plan hangs under the name")
    func includedPlan() async throws {
        var mixed = ScriptedAccount(.claude, plan: Plan(code: "max_20x", name: "Claude Ultra"))
        mixed.windows = [("allowance.window.burst", "Burst", nil, 100), ("allowance.window.other", "Other window", nil, 20)]
        mixed.resets = ["allowance.window.burst": 3 * 86_400.0, "allowance.window.other": 5 * 86_400.0]
        let store = try await running([mixed])
        for dark in [false, true] {
            let window = host(store, route: .detail(.provider(.claude)))
            if dark { window.appearance = NSAppearance(named: .darkAqua) }
            try await capture(window, "plan-included-mixed-\(dark ? "dark" : "light")")
        }
        let overview = host(store, route: .overview)
        try await capture(overview, "plan-included-mixed-overview")
        await store.sampler.stop()
    }

    @Test("Plan under the detail name: a short name, chips below it, a long name and plan beside a Degraded pill, and none")
    func planUnderName() async throws {
        var claude = ScriptedAccount(.claude, plan: Plan(code: "max_20x", name: "Claude Ultra"))
        claude.windows = [("allowance.five-hour", "5 hours", 300, 57), ("allowance.weekly", "Weekly", 10_080, 43)]
        var grok = ScriptedAccount(.grok, plan: Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool))
        grok.windows = [("allowance.weekly", "Weekly", 10_080, 79)]
        var antigravity = ScriptedAccount(.antigravity)
        antigravity.windows = [("allowance.five-hour", "5 hours", 300, 75), ("allowance.weekly", "Weekly", 10_080, 40)]
        let store = try await running([claude, grok, antigravity])
        for provider in [MeterProvider.claude, .grok, .antigravity] {
            for dark in [false, true] {
                let window = host(store, route: .detail(.provider(provider)))
                if dark { window.appearance = NSAppearance(named: .darkAqua) }
                try await capture(window, "plan-\(provider.rawValue)-\(dark ? "dark" : "light")")
            }
        }
        await store.sampler.stop()
        // No current source reports a resource, so the capture fakes one to keep the plan-above-chips layout covered
        claude.scopeKind = .resource
        claude.scopeLabel = "northwind-prod · eastus"
        let chips = try await running([claude])
        for dark in [false, true] {
            let window = host(chips, route: .detail(.provider(.claude)))
            if dark { window.appearance = NSAppearance(named: .darkAqua) }
            try await capture(window, "plan-claude-chips-\(dark ? "dark" : "light")")
        }
        await chips.sampler.stop()

        Self.registerFonts()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try AccountHome(url: root.appendingPathComponent(".codex"))
        try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
        let id = AccountID(provider: .codex, home: home)
        let preferences = root.appendingPathComponent("instances.json")
        let longName = "Aleksandra Wiśniewska-Kowalczyk · Northwind Industries"
        try AccountDocument(providers: ["codex": .init(instances: [id.rawValue: .init(enabled: true, displayName: longName)])]).write(preferences)
        let codex = CodexHomeAccount(home.url, account: "account", used: 57, plan: CodexUsageSource.plan("enterprise_cbp_automation"))
        let named = UsageStore(database: try UsageDatabase(), sources: [codex], accountPreferences: preferences,
                               accountEnvironment: ["HOME": root.path, "CODEX_HOME": home.url.path],
                               accountExecutable: URL(fileURLWithPath: "/usr/bin/true"), accountProviders: [.codex],
                               serviceStatuses: Self.statusMonitor(["status.openai.com": "minor"]), openURL: { _ in })
        named.start()
        for _ in 0..<300 where named.snapshots.isEmpty || named.refreshing || named.accounts[.codex] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        for dark in [false, true] {
            let window = host(named, route: .detail(.account(.codex, id)))
            if dark { window.appearance = NSAppearance(named: .darkAqua) }
            try await capture(window, "plan-codex-\(dark ? "dark" : "light")")
        }
        await named.sampler.stop()
    }

    @Test("break-ui: Codex accounts with a long diacritic name, a two-letter name, CJK and emoji, and a signed-out home")
    mutating func codexAccounts() async throws {
        Self.registerFonts()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let names = [("default", nil), ("northwind", "Aleksandra Wiśniewska-Kowalczyk · Northwind Industries"), ("jo", "Jo"),
                     ("client", "王秀英的客户账号 🦊"), ("old", "Konstantin Oberhauser-Wettstein (signed out)")]
        var homes: [AccountHome] = []
        var instances: [String: AccountPreference] = [:]
        for (folder, name) in names {
            let home = try AccountHome(url: root.appendingPathComponent(folder == "default" ? ".codex" : folder))
            try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
            homes.append(home)
            instances[AccountID(provider: .codex, home: home).rawValue] = .init(enabled: true, displayName: name)
        }
        let preferences = root.appendingPathComponent("instances.json")
        try AccountDocument(providers: ["codex": .init(registrations: Array(homes.dropFirst()), instances: instances)]).write(preferences)
        let sources: [any UsageSource] = homes.enumerated().map { index, home in
            CodexHomeAccount(home.url, account: index == 4 ? nil : "account-\(index)", used: [12, 88, 100, 3, 0][index],
                             plan: CodexUsageSource.plan("enterprise_cbp_automation"))
        }
        let store = UsageStore(database: try UsageDatabase(), sources: sources, accountPreferences: preferences,
                               accountEnvironment: ["HOME": root.path, "CODEX_HOME": homes[0].url.path],
                               accountExecutable: URL(fileURLWithPath: "/usr/bin/true"), accountProviders: [.codex], serviceStatuses: Self.statusMonitor(["status.openai.com": "minor"]),
                               openURL: { _ in })
        store.start()
        for _ in 0..<300 where store.snapshots.count < sources.count || store.refreshing || store.accounts[.codex] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            for (screen, route) in [("overview", PanelView.Route.overview), ("accounts", .accounts(from: .customize)),
                                    ("customize", .customize), ("detail", .detail(.provider(.codex))),
                                    ("detail-northwind", .detail(.account(.codex, AccountID(provider: .codex, home: homes[1]))))] {
                let window = host(store, route: route)
                if dark { window.appearance = NSAppearance(named: .darkAqua) }
                try await capture(window, "bu-codex-\(screen)-\(mode)")
            }
            try await captureMenu(store, dark: dark, "bu-codex-menu-\(mode)")
        }
        await store.sampler.stop()
    }

    /// Status pages that answer from `indicators` by host, in each page's own format, so the pills never depend on
    /// what the real pages say today
    static func statusMonitor(_ indicators: [String: String]) -> ServiceStatusMonitor {
        ServiceStatusMonitor(provider: ServiceStatusProvider { request in
            let host = request.url?.host ?? ""
            let indicator = indicators[host] ?? "none"
            guard host == "status.x.ai" else {
                return Data(#"{"status":{"indicator":"\#(indicator)","description":"Status"}}"#.utf8)
            }
            let item = indicator == "none" ? "" : """
                <item><title>[Grok Build] Elevated errors</title><pubDate>Mon, 30 Nov 2026 09:00:00 GMT</pubDate>\
                <category>\(indicator == "major" ? "outage" : "disruption")</category><category>active</category></item>
                """
            return Data("""
                <?xml version='1.0' encoding='utf-8'?><rss version="2.0"><channel><title>SpaceXAI System Status</title>\
                <link>https://status.x.ai</link>\(item)</channel></rss>
                """.utf8)
        })
    }

    /// The status item in each glyph, as the menu bar draws it: the template glyph and the featured number
    private func menuBar(_ store: UsageStore, dark: Bool) -> NSWindow {
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let reading = preferences.featuredReading(store: store)
        let strip = HStack(spacing: 18) {
            ForEach(Preferences.Glyph.allCases) { glyph in
                HStack(spacing: Theme.Spacing.xxs) {
                    Image(nsImage: MenuBarGlyph.image(glyph, reading: reading)).renderingMode(.template)
                    if let number = preferences.iconNumber(reading) { Text(number).monospacedDigit() }
                }
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12)
        .frame(height: 24)
        let window = PopoverWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 24), styleMask: [.borderless],
                                   backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: strip)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)
        return window
    }

    private func running(_ sources: [any UsageSource], statuses: [String: String] = [:],
                         database: UsageDatabase? = nil) async throws -> UsageStore {
        Self.registerFonts()
        // Terminal is always installed and the longest name a command's caption gives, so every Mac draws the same row
        let terminal = UserDefaults(suiteName: UUID().uuidString)!
        TerminalChoice(defaults: terminal).saved = .terminal
        let store = UsageStore(database: try database ?? UsageDatabase(), sources: sources, serviceStatuses: Self.statusMonitor(statuses),
                               terminalDefaults: terminal, openURL: { _ in })
        store.start()
        for _ in 0..<500 where store.snapshots.count < sources.count || store.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        return store
    }

    private func host(_ store: UsageStore, route: PanelView.Route, featured: FeaturedChoice = .automatic) -> NSWindow {
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        preferences.featured = featured
        let root = PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: route)
            .environment(\.accentChoice, .neon)
        let window = PopoverWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        return window
    }

    private func capture(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(600))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }

    private static func registerFonts() {
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/AgentTray/Resources/Fonts")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: fonts.path)) ?? [] where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(name) as CFURL, .process, nil)
        }
    }
}
