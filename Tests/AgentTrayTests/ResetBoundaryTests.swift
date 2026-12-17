import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private let now = Date(timeIntervalSince1970: 1_796_000_000)
private let account = UsageScope(id: "account", kind: .account, label: "Account")

/// A source that only declares when it is read. The store asks it for its refresh policy; nothing collects here
private struct PolicySource: UsageSource {
    let connection: ProviderConnection
    let sourceID: String
    let refreshPolicy: RefreshPolicy
    var reportsAllowances: Bool { true }
    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [account]) }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { SourceCollection() }
}

/// The gap between a window's reset and the read that reports the new window
@Suite("Reset boundary")
struct ResetBoundaryTests {
    private func reading(used: Double, minutes: Int, resetsIn: TimeInterval) throws -> MetricReading {
        let key = MetricKey(provider: .claude, scopeID: account.id, metric: "allowance.five-hour")
        let allowance = try Allowance(usedPercent: used, resetsAt: now.addingTimeInterval(resetsIn), windowMinutes: minutes)
        return MetricReading(key: key, label: "5 hours", value: .allowance(allowance), observedAt: now)
    }

    @Test("A read schedules the next one 30 s after its soonest reset still ahead, and ignores resets already past")
    func rereadsAfterTheReset() throws {
        let updates: [MetricUpdate] = [.reported(try reading(used: 37, minutes: 300, resetsIn: 600)),
                                       .reported(try reading(used: 12, minutes: 10_080, resetsIn: 86_400)),
                                       .reported(try reading(used: 90, minutes: 300, resetsIn: -60))]
        #expect(UsageSampler.soonestReset(updates, after: now) == now.addingTimeInterval(600))
        #expect(UsageSampler.resetGrace == 30)
        #expect(UsageSampler.soonestReset([.reported(try reading(used: 90, minutes: 300, resetsIn: -60))], after: now) == nil)
    }

    @Test("A used-up window is back, one with room resets, an untouched one has not started, and a section is back only when all of it is")
    func resetCaptionsFollowTheWindow() throws {
        func item(used: Double, resetsIn: TimeInterval?) throws -> AllowanceItem {
            let key = MetricKey(provider: .antigravity, scopeID: account.id, metric: "allowance.group.pool.five-hour")
            let allowance = try Allowance(usedPercent: used, resetsAt: resetsIn.map(now.addingTimeInterval), windowMinutes: 300)
            let read = MetricReading(key: key, label: "Claude and GPT · 5 hours", value: .allowance(allowance), observedAt: now)
            return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: read, outcome: .reported, attemptedAt: now),
                                 reading: read, allowance: allowance, isStale: false)
        }
        let usedUp = try item(used: 100, resetsIn: 8_940), open = try item(used: 10, resetsIn: 8_940)
        #expect(usedUp.resetPhrase(now: now) == "back in 2h 29m")
        #expect(open.resetPhrase(now: now) == "resets in 2h 29m")
        #expect(try item(used: 0, resetsIn: nil).resetPhrase(now: now) == "not started")
        #expect(try item(used: 100, resetsIn: -60).resetPhrase(now: now) == "reset · updating")
        let reset = now.addingTimeInterval(8_940), moment = Format.resetMoment(reset, now: now)
        #expect(AllowanceItem.sharedReset(reset, of: [usedUp, usedUp], now: now) == "Back \(moment)")
        #expect(AllowanceItem.sharedReset(reset, of: [usedUp, open], now: now) == "Resets \(moment)")
        #expect(AllowanceItem.sharedReset(now.addingTimeInterval(-60), of: [usedUp, usedUp], now: now) == "Reset · updating")
    }

    @Test("VoiceOver says \"not current\" wherever a limit's value dims as stale, as the readout always has")
    func staleLimitsSayNotCurrent() throws {
        let key = MetricKey(provider: .antigravity, scopeID: account.id, metric: "allowance.group.pool.weekly")
        let allowance = try Allowance(usedPercent: 0, resetsAt: nil, windowMinutes: 10_080)
        let read = MetricReading(key: key, label: "Claude and GPT · weekly", value: .allowance(allowance), observedAt: now)
        func item(stale: Bool) -> AllowanceItem {
            AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: read, outcome: .reported, attemptedAt: now),
                          reading: read, allowance: allowance, isStale: stale)
        }
        // What a failed read left on screen: the pool row's value and meter dim, and its caption still says "Not started"
        #expect(item(stale: true).spokenValue("Not started") == "100% left, Not started, not current")
        #expect(item(stale: false).spokenValue("Not started") == "100% left, Not started")
        #expect(item(stale: true).spokenValue(nil) == "100% left, not current")
        #expect(item(stale: false).spokenValue("resets Thu 09:00, in 3d") == "100% left, resets Thu 09:00, in 3d")
    }

    @Test("Past its reset, last window's number dims and the row says it is updating, never \"resets soon\"")
    func pastResetReadsUpdating() throws {
        let read = try reading(used: 37, minutes: 300, resetsIn: -600)
        guard case .allowance(let allowance) = read.value else { return }
        let item = AllowanceItem(state: MetricState(key: read.key, sourceID: "fixture", lastGood: read, outcome: .reported, attemptedAt: now),
                                 reading: read, allowance: allowance, isStale: true, updatingAfterReset: true)
        let model = ProviderModel(provider: .claude, phase: .ready, allowances: [item], values: [], series: [], sources: [], scopes: [account])
        #expect(ProviderRow.statusOptions(model, now: now) == ["5-hour limit reset · updating", "Reset · updating"])
        #expect(Format.resetPhrase(now.addingTimeInterval(-600), now: now) == "reset · updating")
        #expect(Format.untilPhrase(now.addingTimeInterval(-600), now: now) == "updating")
    }

    @Test("Past its reset, an on-demand source's row says how long ago its limit reset, since no read follows the reset on its own")
    @MainActor
    func pastResetOnDemandGivesAge() async throws {
        let db = try UsageDatabase()
        var sources: [any UsageSource] = []
        for (provider, policy) in [(MeterProvider.antigravity, RefreshPolicy.onDemand), (.claude, .scheduled(every: 300))] {
            let source = PolicySource(connection: ProviderConnection(id: "\(provider.rawValue)-default", provider: provider,
                                                                     title: provider.displayName),
                                      sourceID: "\(provider.rawValue).account.v1", refreshPolicy: policy)
            sources.append(source)
            let read = now.addingTimeInterval(-300)
            let binding = try await db.setActiveBinding(connection: source.connection, scopes: [account])
            let attempt = try await db.beginAttempt(binding: binding, sourceID: source.sourceID, now: read)
            let key = MetricKey(provider: provider, scopeID: account.id, metric: "allowance.five-hour")
            let allowance = try Allowance(usedPercent: 37, resetsAt: now.addingTimeInterval(-60), windowMinutes: 300)
            try await db.apply(attempt, updates: [.reported(MetricReading(key: key, label: "5 hours", value: .allowance(allowance),
                                                                          observedAt: read))], receivedAt: read)
        }
        let store = UsageStore(database: db, sources: sources)
        let snapshots = try await db.snapshots()
        func row(_ provider: MeterProvider) -> ProviderModel {
            ProviderModel.build(provider, snapshots: snapshots.filter { $0.connection.provider == provider }, store: store, now: now)
        }
        let onDemand = row(.antigravity), scheduled = row(.claude)
        #expect(onDemand.isStale)
        #expect(ProviderRow.statusOptions(onDemand, now: now) == ["5-hour limit reset 1 min ago", "Reset 1 min ago"])
        #expect(scheduled.isStale)
        #expect(ProviderRow.statusOptions(scheduled, now: now) == ["5-hour limit reset · updating", "Reset · updating"])
    }

    /// An on-demand Antigravity and a scheduled Claude Code, each with a five-hour reading taken `readAgo` before now that
    /// resets `resetsIn` from now, then optionally a failed read. `signedBackInTo` signs out and back in, to the same
    /// account or another, before that failed read, as the sampler does. `otherReadAgo` reads that other account first
    @MainActor
    private func models(readAgo: TimeInterval, resetsIn: TimeInterval, failure: SourceFailure? = nil,
                        signedBackInTo: UsageScope? = nil,
                        otherReadAgo: TimeInterval? = nil) async throws -> (onDemand: ProviderModel, scheduled: ProviderModel) {
        let db = try UsageDatabase()
        var sources: [any UsageSource] = []
        for (provider, policy) in [(MeterProvider.antigravity, RefreshPolicy.onDemand), (.claude, .scheduled(every: 300))] {
            let source = PolicySource(connection: ProviderConnection(id: "\(provider.rawValue)-default", provider: provider,
                                                                     title: provider.displayName),
                                      sourceID: "\(provider.rawValue).account.v1", refreshPolicy: policy)
            sources.append(source)
            func read(_ scope: UsageScope, ago: TimeInterval) async throws -> ActiveBinding {
                let read = now.addingTimeInterval(-ago)
                let binding = try await db.setActiveBinding(connection: source.connection, scopes: [scope])
                let attempt = try await db.beginAttempt(binding: binding, sourceID: source.sourceID, now: read)
                let key = MetricKey(provider: provider, scopeID: scope.id, metric: "allowance.five-hour")
                let allowance = try Allowance(usedPercent: 37, resetsAt: now.addingTimeInterval(resetsIn), windowMinutes: 300)
                try await db.apply(attempt, updates: [.reported(MetricReading(key: key, label: "5 hours", value: .allowance(allowance),
                                                                              observedAt: read))], receivedAt: read)
                return binding
            }
            if let signedBackInTo, let otherReadAgo { _ = try await read(signedBackInTo, ago: otherReadAgo) }
            let binding = try await read(account, ago: readAgo)
            if let signedBackInTo {
                let detached = try await db.setActiveBinding(connection: source.connection, scopes: [])
                try await db.recordFailure(binding: detached, sourceID: source.sourceID, reason: .signedOut, at: now.addingTimeInterval(-60))
                let rebound = try await db.setActiveBinding(connection: source.connection, scopes: [signedBackInTo])
                if let failure {
                    let retry = try await db.beginAttempt(binding: rebound, sourceID: source.sourceID, now: now.addingTimeInterval(-30))
                    try await db.apply(retry, updates: [], failure: failure)
                }
            } else if let failure {
                try await db.recordFailure(binding: binding, sourceID: source.sourceID, reason: failure, at: now.addingTimeInterval(-30))
            }
        }
        let store = UsageStore(database: db, sources: sources)
        let snapshots = try await db.snapshots()
        func model(_ provider: MeterProvider) -> ProviderModel {
            ProviderModel.build(provider, snapshots: snapshots.filter { $0.connection.provider == provider }, store: store, now: now)
        }
        return (model(.antigravity), model(.claude))
    }

    @Test("Past its reset, an on-demand limit says how long ago it reset wherever a scheduled one says it is updating")
    @MainActor
    func pastResetOnDemandLimitsGiveAge() async throws {
        let (onDemand, scheduled) = try await models(readAgo: 300, resetsIn: -60)
        let lazy = try #require(onDemand.allowances.first), eager = try #require(scheduled.allowances.first)
        let reset = now.addingTimeInterval(-60)
        #expect(!lazy.readsOnItsOwn && !onDemand.readsOnItsOwn)
        #expect(eager.readsOnItsOwn && scheduled.readsOnItsOwn)
        // The headroom readout's caption, so the number never reads as what is left now, and what VoiceOver reads
        #expect(lazy.readoutCaption(now: now) == "left before reset")
        #expect(eager.readoutCaption(now: now) == "left")
        #expect(lazy.spokenValue("reset, 1 min ago", caption: lazy.readoutCaption(now: now))
                == "63% left before reset, reset, 1 min ago, not current")
        #expect(eager.spokenValue("reset, updating", caption: eager.readoutCaption(now: now))
                == "63% left, reset, updating, not current")
        // Limits rows and the featured block's second window
        #expect(lazy.resetPhrase(now: now) == "reset 1 min ago")
        #expect(eager.resetPhrase(now: now) == "reset · updating")
        // The headroom readout's side, under "Reset", and what VoiceOver reads after it
        #expect(Format.untilPhrase(reset, now: now, readsOnItsOwn: lazy.readsOnItsOwn) == "1 min ago")
        #expect(Format.untilPhrase(reset, now: now, readsOnItsOwn: eager.readsOnItsOwn) == "updating")
        // A pool section's header
        #expect(AllowanceItem.sharedReset(reset, of: [lazy, lazy], now: now) == "Reset 1 min ago")
        #expect(AllowanceItem.sharedReset(reset, of: [eager, eager], now: now) == "Reset · updating")
        // A used-up pool beside the lead, in the overview caption
        let open = now.addingTimeInterval(3_600)
        func reached(_ readsOnItsOwn: Bool) -> LeadState {
            .open(reached: ReachedPartials(phrase: "other models at 0%", resetsAt: reset, readsOnItsOwn: readsOnItsOwn))
        }
        #expect(ProviderRow.allowanceCaptions(title: "5-hour limit", resetsAt: open, state: reached(false), now: now).first
                == "5-hour limit · other models at 0% · reset 1 min ago")
        #expect(ProviderRow.allowanceCaptions(title: "5-hour limit", resetsAt: open, state: reached(true), now: now).first
                == "5-hour limit · other models at 0% · reset · updating")
    }

    @Test("After a failed read, an on-demand source keeps its age in gray and asks for Refresh, never saying it is retrying")
    @MainActor
    func failedOnDemandReadWaitsForRefresh() async throws {
        let (onDemand, scheduled) = try await models(readAgo: 1_200, resetsIn: 3_600, failure: .timedOut)
        #expect(onDemand.failure == .timedOut && scheduled.failure == .timedOut)
        #expect(onDemand.allowances.first?.readoutCaption(now: now) == "left", "the window has not reset")
        // The overview row's caption names the failure, as the footer does
        #expect(ProviderRow.statusOptions(onDemand, now: now) == ["Timed out · updated 20 min ago", "Timed out"])
        #expect(ProviderRow.statusOptions(scheduled, now: now)
                == ["Limits updated 20 min ago · retrying", "Updated 20 min ago · retrying"])
        // The detail's footer
        let lazyFooter = PanelFooter.detailStatus(onDemand, refreshing: false, now: now)
        #expect(lazyFooter.failure == nil && lazyFooter.text == "Timed out · Updated 20 min ago" && !lazyFooter.isError)
        let eagerFooter = PanelFooter.detailStatus(scheduled, refreshing: false, now: now)
        #expect(eagerFooter.failure == nil && eagerFooter.text == "Updated 20 min ago · retrying" && !eagerFooter.isError)
        // With nothing to show: the row's caption, and the Limits tab's heading and advice. The advice says who tries
        // again, so the heading never adds "retrying"
        for failure in [SourceFailure.timedOut, .unavailable] {
            let lazy = failure == .timedOut ? "Timed out" : "Unavailable"
            #expect(ProviderRow.failureOptions(failure, retrying: onDemand.readsOnItsOwn) == [lazy])
            #expect(ProviderRow.failureOptions(failure, retrying: scheduled.readsOnItsOwn) == ["\(lazy) · retrying"])
            #expect(AccountRecovery.copy(provider: .antigravity, failure: failure, signIn: nil, method: nil, hasLocalHistory: false,
                                         retrying: onDemand.readsOnItsOwn)
                    == .init(title: lazy, detail: "Refresh to try again.", isError: false, action: nil))
            #expect(AccountRecovery.copy(provider: .claude, failure: failure, signIn: nil, method: nil, hasLocalHistory: false,
                                         retrying: scheduled.readsOnItsOwn)
                    == .init(title: lazy, detail: "Agent Meter retries on its own.", isError: false, action: nil))
        }
        // A failure that needs you reads the same either way
        #expect(SourceFailure.signedOut.status(retrying: false) == "Signed out")
        #expect(ProviderRow.failureOptions(.outdated, retrying: false) == ["CLI needs an update"])
    }

    @Test("After signing out and back in to the same account, a failed read keeps the age of the readings on screen")
    @MainActor
    func failedReadAfterSigningBackInKeepsItsAge() async throws {
        let (onDemand, scheduled) = try await models(readAgo: 1_200, resetsIn: 3_600, failure: .timedOut, signedBackInTo: account)
        #expect(onDemand.failure == .timedOut && scheduled.failure == .timedOut)
        #expect(onDemand.isStale && scheduled.isStale)
        #expect(ProviderRow.statusOptions(onDemand, now: now) == ["Timed out · updated 20 min ago", "Timed out"])
        #expect(ProviderRow.statusOptions(scheduled, now: now)
                == ["Limits updated 20 min ago · retrying", "Updated 20 min ago · retrying"])
        #expect(PanelFooter.detailStatus(onDemand, refreshing: false, now: now).text == "Timed out · Updated 20 min ago")
        #expect(PanelFooter.detailStatus(scheduled, refreshing: false, now: now).text == "Updated 20 min ago · retrying")
    }

    @Test("Signed back in to the same account before any read lands, every footer gives the age of the readings on screen")
    @MainActor
    func signedBackInBeforeAnyReadKeepsItsAge() async throws {
        let (onDemand, scheduled) = try await models(readAgo: 1_200, resetsIn: 3_600, signedBackInTo: account)
        for model in [onDemand, scheduled] {
            #expect(model.freshness.failing == nil && model.freshness.lastSuccess == nil)
            for refreshing in [false, true] {
                #expect(PanelFooter.detailStatus(model, refreshing: refreshing, now: now).text == "Updated 20 min ago")
                #expect(PanelFooter.overviewStatus(shown: [model], latestSuccess: nil, refreshing: refreshing, now: now).text
                        == "Updated 20 min ago")
            }
        }
    }

    @Test("Signed back in to another account that was never read, a failed read shows nothing of the first account's")
    @MainActor
    func failedReadAfterSwitchingAccountsShowsNoOldAge() async throws {
        let other = UsageScope(id: "other", kind: .account, label: "Other")
        let (onDemand, scheduled) = try await models(readAgo: 1_200, resetsIn: 3_600, failure: .timedOut, signedBackInTo: other)
        #expect(onDemand.failure == .timedOut && scheduled.failure == .timedOut)
        #expect(onDemand.headline == nil && scheduled.headline == nil)
        #expect(PanelFooter.detailStatus(onDemand, refreshing: false, now: now).text == "Not updated yet")
        #expect(PanelFooter.detailStatus(scheduled, refreshing: false, now: now).text == "Not updated yet")
    }

    @Test("Signed back in to another account read earlier, a failed read dates that account's readings, never the first's")
    @MainActor
    func failedReadAfterSwitchingBackGivesThatAccountsAge() async throws {
        let other = UsageScope(id: "other", kind: .account, label: "Other")
        let (onDemand, scheduled) = try await models(readAgo: 1_200, resetsIn: 3_600, failure: .timedOut, signedBackInTo: other,
                                                     otherReadAgo: 2_700)
        #expect(onDemand.allowances.map(\.id.scopeID) == ["other"] && scheduled.allowances.map(\.id.scopeID) == ["other"])
        #expect(ProviderRow.statusOptions(onDemand, now: now) == ["Timed out · updated 45 min ago", "Timed out"])
        #expect(ProviderRow.statusOptions(scheduled, now: now)
                == ["Limits updated 45 min ago · retrying", "Updated 45 min ago · retrying"])
        #expect(PanelFooter.detailStatus(onDemand, refreshing: false, now: now).text == "Timed out · Updated 45 min ago")
        #expect(PanelFooter.detailStatus(scheduled, refreshing: false, now: now).text == "Updated 45 min ago · retrying")
    }

    @Test("Signed back in beside a working local scan, a failed read dates the account's limits, never the scan")
    @MainActor
    func failedReadAfterSigningBackInBesideAScan() async throws {
        let db = try UsageDatabase()
        let codex = PolicySource(connection: ProviderConnection(id: "codex-default", provider: .codex, title: "Codex"),
                                 sourceID: "codex.account.v1", refreshPolicy: .scheduled(every: 300))
        let scan = PolicySource(connection: ProviderConnection(id: "codex-local", provider: .codex, title: "Codex", subtitle: "This machine"),
                                sourceID: "codex.local.v1", refreshPolicy: .scheduled(every: 300))
        let read = now.addingTimeInterval(-1_200)
        let binding = try await db.setActiveBinding(connection: codex.connection, scopes: [account])
        let attempt = try await db.beginAttempt(binding: binding, sourceID: codex.sourceID, now: read)
        let key = MetricKey(provider: .codex, scopeID: account.id, metric: "allowance.five-hour")
        let allowance = try Allowance(usedPercent: 37, resetsAt: now.addingTimeInterval(3_600), windowMinutes: 300)
        try await db.apply(attempt, updates: [.reported(MetricReading(key: key, label: "5 hours", value: .allowance(allowance), observedAt: read))],
                           receivedAt: read)
        let detached = try await db.setActiveBinding(connection: codex.connection, scopes: [])
        try await db.recordFailure(binding: detached, sourceID: codex.sourceID, reason: .signedOut, at: now.addingTimeInterval(-60))
        let rebound = try await db.setActiveBinding(connection: codex.connection, scopes: [account])
        let retry = try await db.beginAttempt(binding: rebound, sourceID: codex.sourceID, now: now.addingTimeInterval(-30))
        try await db.apply(retry, updates: [], failure: .timedOut)
        let machine = try await db.setActiveBinding(connection: scan.connection,
                                                    scopes: [UsageScope(id: "machine", kind: .machine, label: "This machine")])
        try await db.apply(try await db.beginAttempt(binding: machine, sourceID: scan.sourceID, now: now.addingTimeInterval(-10)), updates: [])
        let store = UsageStore(database: db, sources: [codex, scan])
        let model = ProviderModel.build(.codex, snapshots: try await db.snapshots(), store: store, now: now)
        #expect(ProviderRow.statusOptions(model, now: now) == ["Limits updated 20 min ago · retrying", "Updated 20 min ago · retrying"])
        #expect(PanelFooter.detailStatus(model, refreshing: false, now: now).text == "Limits updated 20 min ago · retrying")
    }

    @Test("A limit that failed to read beside a source that answered dates itself, not the newer answer")
    @MainActor
    func failedMetricBesideAHealthySourceGivesItsOwnAge() async throws {
        let db = try UsageDatabase()
        let claude = PolicySource(connection: ProviderConnection(id: "claude-default", provider: .claude, title: "Claude Code"),
                                  sourceID: "claude.account.v1", refreshPolicy: .scheduled(every: 300))
        let read = now.addingTimeInterval(-10_800)
        let binding = try await db.setActiveBinding(connection: claude.connection, scopes: [account])
        let key = MetricKey(provider: .claude, scopeID: account.id, metric: "allowance.five-hour")
        let allowance = try Allowance(usedPercent: 37, resetsAt: now.addingTimeInterval(3_600), windowMinutes: 300)
        try await db.apply(try await db.beginAttempt(binding: binding, sourceID: claude.sourceID, now: read),
                           updates: [.reported(MetricReading(key: key, label: "5 hours", value: .allowance(allowance), observedAt: read))],
                           receivedAt: read)
        try await db.apply(try await db.beginAttempt(binding: binding, sourceID: claude.sourceID, now: now.addingTimeInterval(-30)),
                           updates: [.unavailable(key, .timedOut)])
        let store = UsageStore(database: db, sources: [claude])
        let model = ProviderModel.build(.claude, snapshots: try await db.snapshots(), store: store, now: now)
        #expect(model.freshness.failing == nil && model.isStale)
        #expect(ProviderRow.statusOptions(model, now: now) == ["Limits updated 3h ago · retrying", "Updated 3h ago · retrying"])
        #expect(PanelFooter.detailStatus(model, refreshing: false, now: now).text == "Updated just now")
    }

    @Test("An on-demand row names an outage the same way, while a scheduled row keeps saying it retries")
    @MainActor
    func unavailableOnDemandReadNamesItself() async throws {
        let (onDemand, scheduled) = try await models(readAgo: 300, resetsIn: 3_600, failure: .unavailable)
        #expect(ProviderRow.statusOptions(onDemand, now: now) == ["Unavailable · updated 5 min ago", "Unavailable"])
        #expect(ProviderRow.statusOptions(scheduled, now: now) == ["Limits updated 5 min ago · retrying", "Updated 5 min ago · retrying"])
    }

    @Test("A failed read just after a reset leads with the reset, the more useful news, and the footer keeps the failure")
    @MainActor
    func resetOutranksAFailedOnDemandRead() async throws {
        let (onDemand, scheduled) = try await models(readAgo: 300, resetsIn: -60, failure: .timedOut)
        #expect(ProviderRow.statusOptions(onDemand, now: now) == ["5-hour limit reset 1 min ago", "Reset 1 min ago"])
        #expect(ProviderRow.statusOptions(scheduled, now: now) == ["5-hour limit reset · updating", "Reset · updating"])
        #expect(PanelFooter.detailStatus(onDemand, refreshing: false, now: now).text == "Timed out · Updated 5 min ago")
    }

    @Test("After a failed first read, the detail has no tabs and its heading names the failure, so the footer says only that it has not updated")
    @MainActor
    func failedFirstOnDemandReadFooter() async throws {
        func models(_ failure: SourceFailure) async throws -> (onDemand: ProviderModel, scheduled: ProviderModel) {
            let db = try UsageDatabase()
            var sources: [any UsageSource] = []
            for (provider, policy) in [(MeterProvider.antigravity, RefreshPolicy.onDemand), (.claude, .scheduled(every: 300))] {
                let source = PolicySource(connection: ProviderConnection(id: "\(provider.rawValue)-default", provider: provider,
                                                                         title: provider.displayName),
                                          sourceID: "\(provider.rawValue).account.v1", refreshPolicy: policy)
                sources.append(source)
                let binding = try await db.setActiveBinding(connection: source.connection, scopes: [])
                try await db.recordFailure(binding: binding, sourceID: source.sourceID, reason: failure, at: now.addingTimeInterval(-30))
            }
            let store = UsageStore(database: db, sources: sources)
            let snapshots = try await db.snapshots()
            func model(_ provider: MeterProvider) -> ProviderModel {
                ProviderModel.build(provider, snapshots: snapshots.filter { $0.connection.provider == provider }, store: store, now: now)
            }
            return (model(.antigravity), model(.claude))
        }
        let (onDemand, scheduled) = try await models(.timedOut)
        #expect(DetailView.shape(onDemand) == nil && DetailView.shape(scheduled) == nil)
        #expect(PanelFooter.detailStatus(onDemand, refreshing: false, now: now).text == "Not updated yet")
        #expect(PanelFooter.detailStatus(scheduled, refreshing: false, now: now).text == "Not updated yet")
        #expect(PanelFooter.detailStatus(scheduled, refreshing: true, now: now).text == "Updating…")
        // A missing CLI's heading names it too
        let (missing, _) = try await models(.notInstalled)
        #expect(PanelFooter.detailStatus(missing, refreshing: false, now: now).text == "Not updated yet")
    }

    @Test("With no tabs, a failed read's heading names only the failure, and its sentence says who tries again", arguments: [
        (SourceFailure.timedOut, "Timed out"), (.unavailable, "Unavailable"),
    ])
    @MainActor
    func noTabsHeading(failure: SourceFailure, heading: String) throws {
        func model(readsOnItsOwn: Bool) -> ProviderModel {
            let source = SourceItem(connectionID: "claude", status: SourceStatus(sourceID: "claude.account.v1", attemptedAt: now,
                                                                                 lastSuccess: nil, failure: failure),
                                    scopeIDs: [], reportsAllowances: true, readsOnItsOwn: readsOnItsOwn)
            return ProviderModel(provider: .claude, phase: .failed(failure), allowances: [], values: [], series: [], sources: [source], scopes: [])
        }
        let scheduled = model(readsOnItsOwn: true), onDemand = model(readsOnItsOwn: false)
        #expect(DetailView.shape(scheduled) == nil && DetailView.shape(onDemand) == nil)
        #expect(UnavailableState.shown(scheduled) == .recovery(failure) && UnavailableState.shown(onDemand) == .recovery(failure))
        let store = UsageStore(database: try UsageDatabase(), sources: [])
        #expect(AccountRecovery.copy(scheduled, failure: failure, store: store)
                == .init(title: heading, detail: "Agent Meter retries on its own.", isError: false, action: nil))
        #expect(AccountRecovery.copy(onDemand, failure: failure, store: store)
                == .init(title: heading, detail: "Refresh to try again.", isError: false, action: nil))
    }

    @Test("With tabs, a missing or outdated CLI keeps naming itself in the footer in gray, never as retrying", arguments: [
        (SourceFailure.notInstalled, "CLI not installed"), (.outdated, "CLI needs an update"),
    ])
    @MainActor
    func cliFailureWithTabsFooter(failure: SourceFailure, status: String) async throws {
        let (_, scheduled) = try await models(readAgo: 1_200, resetsIn: 3_600, failure: failure)
        #expect(DetailView.shape(scheduled)?.tabs == [.limits])
        #expect(PanelFooter.detailStatus(scheduled, refreshing: false, now: now) == .init(text: "\(status) · Updated 20 min ago"))
    }
}
