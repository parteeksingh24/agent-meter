import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// The worst cases the break-ui pass found in the panel's copy, kept as regressions
@Suite("Worst-case copy")
struct WorstCaseCopyTests {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    @Test("Only a real 0 or 100 left reads 0% or 100%; a sliver reads 1% and a barely used window 99%")
    func honestRounding() {
        let cases: [(Double, String)] = [(0, "0%"), (0.4, "1%"), (0.5, "1%"), (0.99, "1%"), (1, "1%"), (32, "32%"),
                                         (98.6, "99%"), (99.0, "99%"), (99.63, "99%"), (100, "100%")]
        for (left, text) in cases { #expect(Format.left(left) == text, "\(left)") }
    }

    @Test("A long used-up limit is cut in the middle, so the narrowest caption still says it is at 0%")
    func reachedKeepsItsNews() throws {
        let key = MetricKey(provider: .codex, scopeID: "account", metric: "allowance.limit.long.weekly")
        let items = try [("allowance.weekly", "Weekly", 20.0), ("allowance.limit.long.weekly",
                          "GPT-5.5-Codex-Max Extended Reasoning Research Preview · Weekly", 100)].map { metric, label, used in
            let key = MetricKey(provider: .codex, scopeID: key.scopeID, metric: metric)
            let allowance = try Allowance(usedPercent: used, windowMinutes: 10_080)
            let reading = MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: now)
            return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                                 reading: reading, allowance: allowance, isStale: false)
        }
        let codex = ProviderModel(provider: .codex, phase: .ready, allowances: items, values: [], series: [], sources: [], scopes: [])
        let options = ProviderRow.statusOptions(codex, now: now)
        #expect(options.first == "Weekly limit · GPT-5.5-Codex-Max Extended Reasoning Research Preview · Weekly at 0%")
        #expect(options.allSatisfy { $0.hasSuffix(" at 0%") })
        #expect(options.last == "GPT-…ekly at 0%")
    }

    @Test("Usage reported past 100 reads 0% left, never \"over\": Claude, Codex, and Grok report 0 to 100")
    func neverOver() throws {
        let key = MetricKey(provider: .claude, scopeID: "account", metric: "allowance.weekly")
        let allowance = try Allowance(usedPercent: 112, windowMinutes: 10_080)
        let reading = MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: now)
        let item = AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: now),
                                 reading: reading, allowance: allowance, isStale: false)
        #expect(item.headroom.value == "0%")
        #expect(item.headroom.caption == "left")
        #expect(item.isExhausted)
    }
}
