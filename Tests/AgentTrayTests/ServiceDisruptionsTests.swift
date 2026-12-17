import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private let checked = Date(timeIntervalSince1970: 1_791_400_000)
private let account = UsageScope(id: "account", kind: .account, label: "Account")

private func status(_ provider: MeterProvider, _ state: ServiceAvailability, summary: String = "Fixture summary") -> ProviderServiceStatus {
    ProviderServiceStatus(provider: provider, state: state, summary: summary, statusPageURL: URL(string: "https://status.example.com")!,
                          checkedAt: checked, attemptedAt: checked, failure: nil)
}

@Suite("Service disruptions")
struct ServiceDisruptionsTests {
    @Test("A row's allowance captions drop the window name before the reset, and end on the reset alone, so a pill leading the line never truncates it")
    func captionsKeepTheReset() {
        let soon = checked.addingTimeInterval(6_720)
        #expect(ProviderRow.allowanceCaptions(title: "5-hour limit", resetsAt: soon, state: .open(reached: nil), now: checked)
                == ["5-hour limit · resets in 1h 52m", "Resets in 1h 52m"])
        let exhausted = ProviderRow.allowanceCaptions(title: "Weekly limit", resetsAt: checked.addingTimeInterval(3 * 86_400),
                                                      state: .usedUp(stillWorks: nil), now: checked)
        // A used-up row says when it's back: the window's name gives way, then the day stands alone
        #expect(exhausted.count == 2)
        #expect(exhausted[0].hasPrefix("Weekly limit · back "))
        #expect(exhausted[1] == "B" + exhausted[0].dropFirst("Weekly limit · b".count))
        // Without a reset there is only the title, which may give way at its tail
        #expect(ProviderRow.allowanceCaptions(title: "Monthly credits", resetsAt: nil, state: .open(reached: nil), now: checked) == ["Monthly credits"])
        // Beyond a day the reset alone starts the line, so it is capitalized. The day-only form stays lowercase after " · "
        let later = checked.addingTimeInterval(3 * 86_400)
        let open = ProviderRow.allowanceCaptions(title: "Weekly limit", resetsAt: later, state: .open(reached: nil), now: checked)
        #expect(open.count == 3)
        let full = String(open[0].dropFirst("Weekly limit · ".count))
        let day = String(open[1].dropFirst("Weekly limit · ".count))
        #expect(full.first?.isLowercase == true)
        #expect(day.first?.isLowercase == true)
        #expect(day.count < full.count)
        #expect(open[2] == full.capitalizedFirst)
        #expect(open.allSatisfy { $0.first?.isUppercase == true })
    }

    @Test("The icon warns only for an outage at a provider you use, including one a failed check retains")
    func iconDecision() {
        #expect(ServiceDisruptions([status(.claude, .outage)], tracked: [.claude], now: checked).hasOutage == true)
        #expect(ServiceDisruptions([status(.codex, .degraded)], tracked: [.codex], now: checked).hasOutage == false)
        #expect(ServiceDisruptions([status(.codex, .outage)], tracked: [.claude], now: checked).hasOutage == false)

        let later = checked.addingTimeInterval(300)
        let neverRead = ProviderServiceStatus.unknown(.claude).retainingLastGood(after: .timedOut, at: later)
        #expect(ServiceDisruptions([ProviderServiceStatus.unknown(.claude), neverRead], tracked: [.claude], now: checked).hasOutage == false)

        let retained = status(.claude, .outage).retainingLastGood(after: .timedOut, at: later)
        #expect(retained.failure == .timedOut)
        #expect(ServiceDisruptions([retained], tracked: [.claude], now: later).hasOutage == true)
    }

    @Test("An outage no check has confirmed for 15 minutes stops warning, in the icon and beside the name")
    func staleOutage() {
        let failedSince = status(.claude, .outage).retainingLastGood(after: .timedOut, at: checked.addingTimeInterval(16 * 60))
        #expect(ServiceDisruptions([failedSince], tracked: [.claude], now: checked.addingTimeInterval(15 * 60)).hasOutage == true)
        let stale = ServiceDisruptions([failedSince], tracked: [.claude], now: checked.addingTimeInterval(16 * 60))
        #expect(stale.hasOutage == false)
        #expect(stale.statuses.isEmpty)
    }

    @Test("Degraded and outage count for providers you use, in provider order")
    func rows() {
        let all = [status(.grok, .degraded), status(.codex, .degraded, summary: "Elevated error rates for Codex"), status(.claude, .outage)]
        let shown = ServiceDisruptions(all, tracked: [.claude, .codex, .grok], now: checked).statuses
        #expect(shown.map(\.provider) == [.claude, .codex, .grok])
        #expect(shown.map(\.state.label) == ["Outage", "Degraded", "Degraded"])
        #expect(shown[1].summary == "Elevated error rates for Codex")
        let quiet = [status(.claude, .unknown), status(.codex, .operational), status(.grok, .outage)]
        #expect(ServiceDisruptions(quiet, tracked: [.claude, .codex], now: checked).statuses.isEmpty)
    }

    @Test("A provider is in use with a reading or a failure you can act on, not with a missing CLI or no source")
    @MainActor
    func providersInUse() async throws {
        let db = try UsageDatabase()

        let claude = try await db.setActiveBinding(connection: ProviderConnection(id: "claude-default", provider: .claude, title: "Claude Code"),
                                                   scopes: [account])
        let attempt = try await db.beginAttempt(binding: claude, sourceID: "claude.account.v1", now: checked)
        let key = MetricKey(provider: .claude, scopeID: account.id, metric: "allowance.session")
        let reading = MetricReading(key: key, label: "Session", value: .allowance(try Allowance(usedPercent: 40, windowMinutes: 300)), observedAt: checked)
        try await db.apply(attempt, updates: [.reported(reading)], receivedAt: checked)

        let codex = try await db.setActiveBinding(connection: ProviderConnection(id: "codex-default", provider: .codex, title: "Codex"), scopes: [])
        try await db.recordFailure(binding: codex, sourceID: "codex.account.v1", reason: .signedOut, at: checked)
        let grok = try await db.setActiveBinding(connection: ProviderConnection(id: "grok-default", provider: .grok, title: "Grok"), scopes: [])
        try await db.recordFailure(binding: grok, sourceID: "grok.account.v1", reason: .notInstalled, at: checked)

        let store = UsageStore(database: db, sources: [SeededSource("claude-default", .claude, sourceID: "claude.account.v1"),
                                                       SeededSource("codex-default", .codex, sourceID: "codex.account.v1"),
                                                       SeededSource("grok-default", .grok, sourceID: "grok.account.v1")])
        store.startOffline()
        for _ in 0..<100 where store.snapshots.count < 3 || store.revision == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let inUse = store.providersInUse
        await store.sampler.stop()
        #expect(inUse == [.claude, .codex])
    }

    @Test("Each provider you use reads its own disruption, and one you don't use reads none")
    @MainActor
    func inlineStatus() async throws {
        let feed = StatusFeed(["status.claude.com": "major", "status.openai.com": "minor"])
        let store = try await startedStore(using: [.claude, .grok], feed: feed)
        try await until { ServiceDisruptions(store: store).statuses.count == 1 }
        let disruptions = ServiceDisruptions(store: store)
        await store.sampler.stop()

        #expect(disruptions.status(for: .claude)?.state.label == "Outage")
        #expect(disruptions.status(for: .claude)?.summary == "Partial System Outage")
        #expect(disruptions.status(for: .grok) == nil)
        #expect(disruptions.status(for: .codex) == nil)
    }

    @Test("The featured header names its own provider's outage, and nothing for another provider's")
    @MainActor
    func featuredHeader() async throws {
        func headerWord(_ indicators: [String: String]) async throws -> String? {
            let store = try await startedStore(using: [.claude, .codex], feed: StatusFeed(indicators))
            try await until { !ServiceDisruptions(store: store).statuses.isEmpty }
            let suite = "AgentTrayTests.featuredStatus.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let preferences = Preferences(defaults: defaults)
            preferences.toggleFavorite(.provider(.claude))
            let featured = try #require(preferences.featuredReading(store: store))
            let word = ServiceDisruptions(store: store).status(for: featured.provider)?.state.label
            await store.sampler.stop()
            #expect(featured.provider == .claude)
            return word
        }
        #expect(try await headerWord(["status.claude.com": "major"]) == "Outage")
        #expect(try await headerWord(["status.openai.com": "major"]) == nil)
    }

    @Test("Service status off, after rapid changes, checks nothing and names nothing; on checks every vendor; off again clears it")
    @MainActor
    func serviceStatusSwitch() async throws {
        let feed = StatusFeed(["status.claude.com": "major"])
        let suite = "AgentTrayTests.serviceStatus.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.showsServiceStatus = false
        let store = try await seededStore(using: [.claude], feed: feed)
        let wiring = preferences.applyServiceStatus(to: store)
        defer { wiring.cancel() }
        // Rapid changes before launch settle on the last, and launch waits for it
        for _ in 0..<20 {
            preferences.showsServiceStatus = true
            preferences.showsServiceStatus = false
        }
        store.start()
        // Only the sampler's started loop publishes snapshots here, so a reading means the sampler, and the monitor, started
        try await until { store.snapshots.count == 1 }
        store.refresh()
        await store.sampler.refresh(.user)
        await store.sampler.serviceStatuses.waitForIdle()
        #expect(await feed.requests == 0)
        #expect(ServiceDisruptions(store: store).hasOutage == false)
        #expect(ServiceDisruptions(store: store).status(for: .claude) == nil)

        preferences.showsServiceStatus = true
        try await until { ServiceDisruptions(store: store).hasOutage }
        await store.sampler.serviceStatuses.waitForIdle()
        #expect(await feed.requests == 3)
        #expect(ServiceDisruptions(store: store).status(for: .claude)?.state.label == "Outage")

        preferences.showsServiceStatus = false
        try await until { store.serviceStatuses.isEmpty }
        #expect(ServiceDisruptions(store: store).hasOutage == false)
        #expect(ServiceDisruptions(store: store).status(for: .claude) == nil)
        await store.sampler.stop()
    }

    @Test("Service status is on by default, and a change persists")
    @MainActor
    func serviceStatusPersists() throws {
        let suite = "AgentTrayTests.serviceStatusDefault.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = Preferences(defaults: defaults)
        #expect(first.showsServiceStatus == true)
        first.showsServiceStatus = false
        #expect(Preferences(defaults: defaults).showsServiceStatus == false)
    }
}

/// Every vendor's Statuspage feed, by host. Hosts without an indicator read operational; non-Statuspage feeds fail to
/// parse and stay unknown
private actor StatusFeed {
    let indicators: [String: String]
    private(set) var requests = 0

    init(_ indicators: [String: String]) { self.indicators = indicators }

    func fetch(_ request: URLRequest) -> Data {
        requests += 1
        let indicator = indicators[request.url?.host ?? ""] ?? "none"
        let summary = ["major": "Partial System Outage", "minor": "Elevated error rates"][indicator] ?? "All Systems Operational"
        return Data(#"{"status":{"indicator":"\#(indicator)","description":"\#(summary)"}}"#.utf8)
    }
}

/// Each provider reports a session allowance, so each is in use
@MainActor
private func seededStore(using providers: [MeterProvider], feed: StatusFeed) async throws -> UsageStore {
    let db = try UsageDatabase()
    for provider in providers {
        let binding = try await db.setActiveBinding(connection: ProviderConnection(id: "\(provider.rawValue)-default", provider: provider,
                                                                                  title: provider.displayName), scopes: [account])
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "\(provider.rawValue).account.v1", now: checked)
        let key = MetricKey(provider: provider, scopeID: account.id, metric: "allowance.session")
        let reading = MetricReading(key: key, label: "Session", value: .allowance(try Allowance(usedPercent: 40, windowMinutes: 300)),
                                    observedAt: checked)
        try await db.apply(attempt, updates: [.reported(reading)], receivedAt: checked)
    }
    return UsageStore(database: db, sources: providers.map { SeededSource("\($0.rawValue)-default", $0, sourceID: "\($0.rawValue).account.v1") },
                      serviceStatuses: ServiceStatusMonitor(provider: ServiceStatusProvider { await feed.fetch($0) }))
}

@MainActor
private func startedStore(using providers: [MeterProvider], feed: StatusFeed) async throws -> UsageStore {
    let store = try await seededStore(using: providers, feed: feed)
    store.start()
    try await until { store.snapshots.count == providers.count }
    return store
}

@MainActor
private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    #expect(condition())
}
