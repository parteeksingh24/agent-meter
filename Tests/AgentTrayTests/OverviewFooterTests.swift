import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// The overview footer names a provider that is retrying, then the newest success across providers
@Suite("Overview footer")
struct OverviewFooterTests {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    private func provider(_ provider: MeterProvider, failure: SourceFailure? = nil, success: Date? = nil,
                          readsOnItsOwn: Bool = true) -> ProviderModel {
        let source = SourceItem(connectionID: provider.rawValue,
                                status: SourceStatus(sourceID: "fixture", attemptedAt: now, lastSuccess: success, failure: failure),
                                readsOnItsOwn: readsOnItsOwn)
        let phase: ProviderModel.Phase = failure.map { .failed($0) } ?? .ready
        return ProviderModel(provider: provider, phase: phase, allowances: [], values: [], series: [], sources: [source], scopes: [])
    }

    private func status(_ shown: [ProviderModel], latest: Date? = nil, refreshing: Bool = false) -> PanelFooter.Status {
        PanelFooter.overviewStatus(shown: shown, latestSuccess: latest ?? now, refreshing: refreshing, now: now)
    }

    @Test("One retrying provider leads, and VoiceOver reads the same words")
    func oneRetrying() {
        let footer = status([provider(.codex, failure: .timedOut), provider(.grok, success: now)])
        #expect(footer.keeps == "Codex retrying")
        #expect(footer.text == "Updated just now")
        #expect(footer.failure == nil)
        #expect(footer.isError == false)
        #expect(footer.spoken == "Codex retrying · Updated just now")
    }

    @Test("The provider's display name is the one its row uses")
    func displayName() {
        let footer = status([provider(.claude, failure: .unavailable)])
        #expect(footer.spoken == "Claude Code retrying · Updated just now")
    }

    @Test("Two or more retrying providers share one count")
    func severalRetrying() {
        let two = status([provider(.codex, failure: .timedOut), provider(.grok, failure: .invalidResponse)])
        #expect(two.spoken == "2 providers retrying · Updated just now")
        let three = status([provider(.claude, failure: .timedOut), provider(.codex, failure: .unavailable),
                            provider(.antigravity, failure: .invalidResponse)])
        #expect(three.spoken == "3 providers retrying · Updated just now")
    }

    @Test("The age is the newest success, even when another provider has been failing")
    func ageFromNewestSuccess() {
        let failing = provider(.codex, failure: .timedOut, success: now.addingTimeInterval(-600))
        let fresh = provider(.grok, success: now)
        let footer = status([failing, fresh], latest: now.addingTimeInterval(-360))
        #expect(footer.spoken == "Codex retrying · Updated 6 min ago")
    }

    @Test("A quiet overview keeps the age alone, including before the first read")
    func noRetry() {
        let quiet = status([provider(.codex, success: now), provider(.grok)])
        #expect(quiet.keeps == nil)
        #expect(quiet.spoken == "Updated just now")
        let waiting = PanelFooter.overviewStatus(shown: [], latestSuccess: nil, refreshing: false, now: now)
        #expect(waiting.spoken == "Not updated yet")
        let refreshing = PanelFooter.overviewStatus(shown: [], latestSuccess: nil, refreshing: true, now: now)
        #expect(refreshing.spoken == "Updating…")
    }

    @Test("Signed out, a missing CLI, and an on-demand failure do not lead the overview")
    func leavesOtherFailures() {
        let signedOut = status([provider(.codex, failure: .signedOut), provider(.grok, success: now)])
        #expect(signedOut.spoken == "Updated just now")
        let denied = status([provider(.codex, failure: .permissionDenied)])
        #expect(denied.keeps == nil)
        let missing = status([provider(.claude, failure: .notInstalled)])
        #expect(missing.keeps == nil)
        let outdated = status([provider(.antigravity, failure: .outdated)])
        #expect(outdated.keeps == nil)
        let onDemand = status([provider(.antigravity, failure: .timedOut, readsOnItsOwn: false)])
        #expect(onDemand.spoken == "Updated just now")
        // A signed-out neighbor does not hide the provider that is retrying, and it does not add to the count
        let mixed = status([provider(.codex, failure: .signedOut), provider(.grok, failure: .timedOut),
                            provider(.claude, failure: .notInstalled)])
        #expect(mixed.spoken == "Grok retrying · Updated just now")
    }

    @Test("A retrying provider signed back in keeps the age of the reading it shows, with no other success to date")
    func ageFromShownReading() throws {
        let read = now.addingTimeInterval(-1_200)
        let key = MetricKey(provider: .codex, scopeID: "account", metric: "allowance.five-hour")
        let allowance = try Allowance(usedPercent: 37, resetsAt: now.addingTimeInterval(3_600), windowMinutes: 300)
        let reading = MetricReading(key: key, label: "5 hours", value: .allowance(allowance), observedAt: read)
        let item = AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .unavailable(.timedOut),
                                                    attemptedAt: now), reading: reading, allowance: allowance, isStale: true)
        let source = SourceItem(connectionID: "codex", status: SourceStatus(sourceID: "fixture", attemptedAt: now, lastSuccess: nil,
                                                                            failure: .timedOut))
        let codex = ProviderModel(provider: .codex, phase: .ready, allowances: [item], values: [], series: [], sources: [source], scopes: [])
        let footer = PanelFooter.overviewStatus(shown: [codex], latestSuccess: nil, refreshing: false, now: now)
        #expect(footer.spoken == "Codex retrying · Updated 20 min ago")
    }
}
