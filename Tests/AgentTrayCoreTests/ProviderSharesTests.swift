import Foundation
import Testing
@testable import AgentTrayCore

/// One series ending on October 7 in its own timezone; nil is a missing day
private func series(_ provider: MeterProvider, _ values: [Decimal?], metric: SeriesMetric = .tokens(.inputOutputIncludingCache),
                    timeZoneID: String = "UTC", coverage: DayCoverage = .complete) throws -> DailySeries {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: timeZoneID))
    let end = calendar.date(from: DateComponents(year: 2026, month: 10, day: 7))!
    let days = try values.enumerated().map { index, value in
        let start = calendar.date(byAdding: .day, value: index - values.count + 1, to: end)!
        let period = try UsagePeriod(start: start, end: calendar.date(byAdding: .day, value: 1, to: start)!, timeZoneID: timeZoneID)
        return UsageDay(period: period, value: value.map { .recorded($0, coverage: coverage) } ?? .missing)
    }
    let key = SeriesKey(provider: provider, scopeID: provider.rawValue, metric: metric, dataset: "test", timeZoneID: timeZoneID)
    let scope = UsageScope(id: provider.rawValue, kind: .machine, label: "This machine")
    return DailySeries(descriptor: SeriesDescriptor(key: key, scope: scope, sourceID: "test", title: "Tokens"), days: days)
}

@Test func eachProviderTotalsItsOwnRecordedDaysIncludingZeroAndPartialDays() throws {
    let claude = try series(.claude, [100, nil, 300, 400, 0, 600, 700], timeZoneID: "America/Los_Angeles")
    let grok = try series(.grok, [50, 50, nil, 100, 100, nil, 300], coverage: .partial)

    let shares = try #require(ProviderShares(anchor: claude, others: [grok]))

    #expect(shares.anchor == .claude)
    #expect(shares.rangeDays == 7)
    #expect(shares.shares.map(\.provider) == [.claude, .grok])
    #expect(shares.shares.map(\.total) == [2100, 600])
    #expect(shares.shares.map(\.recordedDays) == [6, 5])
    #expect(abs(shares.shares[0].percent - 77.7778) < 0.001)
    #expect(abs(shares.shares[1].percent - 22.2222) < 0.001)
}

@Test func aProviderWithTwoRecordedDaysCountsBesideOneWithTwentyEight() throws {
    let claude = try series(.claude, [nil, nil] + Array(repeating: 1000, count: 28))
    let grok = try series(.grok, Array(repeating: nil, count: 27) + [2000, nil, 2000])

    let shares = try #require(ProviderShares(anchor: claude, others: [grok]))

    #expect(shares.rangeDays == 30)
    #expect(shares.shares.map(\.recordedDays) == [28, 2])
    #expect(shares.shares.map(\.total) == [28000, 4000])
    #expect(shares.shares.map(\.percent) == [87.5, 12.5])
}

@Test func providersWithoutACommonDayStillShare() throws {
    let claude = try series(.claude, [100, nil, 300, nil])
    let grok = try series(.grok, [nil, 200, nil, 400])

    let shares = try #require(ProviderShares(anchor: claude, others: [grok]))

    #expect(shares.shares.map(\.total) == [400, 600])
    #expect(shares.shares.map(\.percent) == [40, 60])
    #expect(shares.shares.map(\.recordedDays) == [2, 2])
}

@Test func oneProviderAloneHasNoShares() throws {
    let claude = try series(.claude, [100, 200, 300])
    let sameProvider = try series(.claude, [10, 20, 30])
    let grokWithoutRecords = try series(.grok, [nil, nil, nil])

    #expect(ProviderShares(anchor: claude, others: []) == nil)
    #expect(ProviderShares(anchor: claude, others: [sameProvider]) == nil)
    #expect(ProviderShares(anchor: claude, others: [grokWithoutRecords]) == nil)
    #expect(ProviderShares(anchor: try series(.claude, [nil, nil, nil]), others: [try series(.grok, [1, 2, 3])]) == nil)
    #expect(ProviderShares(anchor: claude, others: [grokWithoutRecords, try series(.codex, [nil, 5, nil])])?.shares.map(\.provider) == [.claude, .codex])
}

@Test func providersThatRecordedOnlyZerosHaveNoShares() throws {
    let claude = try series(.claude, [0, nil, 0])
    let grok = try series(.grok, [nil, 0, 0])

    #expect(ProviderShares(anchor: claude, others: [grok]) == nil)
}

@Test func seriesInAnotherUnitAreLeftOut() throws {
    let claude = try series(.claude, [100, 100, 100])
    let codexAccount = try series(.codex, [900, 900, 900], metric: .tokens(.providerReported))
    let grok = try series(.grok, [300, nil, 600])

    let shares = try #require(ProviderShares(anchor: claude, others: [codexAccount, grok]))

    #expect(shares.shares.map(\.provider) == [.claude, .grok])
    #expect(shares.shares.map(\.total) == [300, 900])
    #expect(shares.shares.map(\.percent) == [25, 75])
    #expect(shares.shares.map(\.recordedDays) == [3, 2])
    #expect(ProviderShares(anchor: codexAccount, others: [claude, grok]) == nil)
}
