import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

private let epoch = Date(timeIntervalSince1970: 1_790_000_000)
private let connection = ProviderConnection(id: "codex-default", provider: .codex, title: "Codex")
private let scopeA = UsageScope(id: "account-a", kind: .account, label: "Account")
private let scopeB = UsageScope(id: "account-b", kind: .account, label: "Account")
private func reading(_ scope: UsageScope = scopeA, value: Double = 20, time: Date = epoch, metric: String = "weekly") throws -> MetricReading {
    MetricReading(key: MetricKey(provider: .codex, scopeID: scope.id, metric: metric), label: metric,
                  value: .allowance(try Allowance(usedPercent: value)), observedAt: time)
}

@Test func partialFailuresKeepOriginalReadingsAndOmissionsDoNotRefreshThem() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let weekly = try reading()
    let hourly = try reading(metric: "hourly")
    let first = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch)
    try await db.apply(first, updates: [.reported(weekly), .reported(hourly)])
    let second = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(60))
    try await db.apply(second, updates: [.unavailable(weekly.key, .invalidResponse)])
    let snapshot = try #require(await db.snapshots().first)
    #expect(snapshot.metrics.first(where: { $0.key == weekly.key })?.lastGood == weekly)
    #expect(snapshot.metrics.first(where: { $0.key == weekly.key })?.outcome == .unavailable(.invalidResponse))
    #expect(snapshot.metrics.first(where: { $0.key == hourly.key })?.attemptedAt == epoch)
    let third = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(120))
    try await db.apply(third, updates: [.unsupported(weekly.key)])
    #expect(try await db.snapshots().first?.metrics.first(where: { $0.key == weekly.key })?.visibleReading == nil)
}

@Test func aReadThatListsAPrefixInFullRetiresWhatItLeavesOutAndNothingElse() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let weekly = try reading()
    let ended = try reading(metric: "allowance.window.promo")
    let model = try reading(metric: "allowance.model.fable")
    let first = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch)
    try await db.apply(first, updates: [.reported(weekly), .reported(ended), .reported(model)])
    let second = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(60))
    try await db.apply(second, updates: [.reported(model)], complete: ["allowance.window.", "allowance.model."])
    let metrics = try #require(await db.snapshots().first).metrics
    #expect(metrics.first(where: { $0.key == ended.key })?.visibleReading == nil)
    #expect(metrics.first(where: { $0.key == model.key })?.visibleReading == model)
    // Outside the listed prefixes an omission still means the metric was not attempted
    #expect(metrics.first(where: { $0.key == weekly.key })?.visibleReading == weekly)
}

@Test func accountSwitchRejectsInflightResultAndDetachesCurrentState() async throws {
    let db = try UsageDatabase()
    let firstBinding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let attempt = try await db.beginAttempt(binding: firstBinding, sourceID: "limits", now: epoch)
    let active = try await db.setActiveBinding(connection: connection, scopes: [scopeB])
    #expect(active.generation != firstBinding.generation)
    await #expect(throws: UsageError.obsoleteAttempt) { try await db.apply(attempt, updates: [.reported(try reading())]) }
    #expect(try await db.snapshots().first?.metrics.isEmpty == true)
    let next = try await db.beginAttempt(binding: active, sourceID: "limits", now: epoch)
    await #expect(throws: UsageError.invalidOwnership) { try await db.apply(next, updates: [.reported(try reading())]) }
}

@Test func quotaHistoryKeepsAFailedPollInsideItsSegmentAndSplitsOverdueGaps() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let metric = try reading()
    for (index, offset) in [0.0, 60, 120, 180, 600].enumerated() {
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(offset))
        if index == 2 { try await db.apply(attempt, updates: [], failure: .timedOut) }
        else { try await db.apply(attempt, updates: [.reported(try reading(time: attempt.startedAt))]) }
    }
    let points = try await db.quotaHistory(metric.key, from: epoch, through: epoch.addingTimeInterval(600), staleAfter: 150)
    #expect(points.map { $0.reading == nil } == [false, false, true, false, false])
    #expect(points.map(\.segment) == [1, 1, 1, 1, 2])
}

@Test func quotaHistoryTreatsAOnePointDipAsRoundingAndALargerDipAsAReset() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let metric = try reading()
    let reset = epoch.addingTimeInterval(7 * 86_400)
    for (index, used) in [40.0, 41, 40, 38].enumerated() {
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(Double(index) * 300))
        let allowance = try Allowance(usedPercent: used, resetsAt: reset, windowMinutes: 10_080)
        try await db.apply(attempt, updates: [.reported(MetricReading(key: metric.key, label: "Weekly", value: .allowance(allowance), observedAt: attempt.startedAt))])
    }
    let points = try await db.quotaHistory(metric.key, from: epoch, through: epoch.addingTimeInterval(900), staleAfter: 900)
    #expect(points.map(\.segment) == [1, 1, 1, 2])
}

@Test func quotaHistoryIgnoresSubSecondResetDriftButSplitsOnAMovedReset() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let metric = try reading()
    let reset = epoch.addingTimeInterval(7 * 86_400)
    // The same reset instant, reported with the fractional drift Claude's relative interval produces
    let drifts = [0.029, -0.129, -0.274, 0.111]
    for (index, drift) in drifts.enumerated() {
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(Double(index) * 300))
        let allowance = try Allowance(usedPercent: 40 + Double(index), resetsAt: reset.addingTimeInterval(drift), windowMinutes: 10_080)
        try await db.apply(attempt, updates: [.reported(MetricReading(key: metric.key, label: "Weekly", value: .allowance(allowance), observedAt: attempt.startedAt))])
    }
    let moved = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch.addingTimeInterval(1_200))
    let next = try Allowance(usedPercent: 2, resetsAt: reset.addingTimeInterval(7 * 86_400), windowMinutes: 10_080)
    try await db.apply(moved, updates: [.reported(MetricReading(key: metric.key, label: "Weekly", value: .allowance(next), observedAt: moved.startedAt))])
    let points = try await db.quotaHistory(metric.key, from: epoch, through: epoch.addingTimeInterval(1_200), staleAfter: 900)
    #expect(points.count == 5)
    #expect(Set(points.prefix(4).map(\.segment)).count == 1)
    #expect(points[4].segment != points[3].segment)
}

@Test func dailyRevisionsReplaceAndNeverTurnMissingDaysIntoZero() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .tokens(.providerReported), dataset: "account", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Token usage")
    let query = try DailyQuery(endDay: epoch, range: .seven, timeZoneID: "UTC")
    let day = try #require(query.periods.first)
    #expect(try await db.dailySeries(descriptor, query: query).recordedTotal == nil)
    let stale = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch)
    let first = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch.addingTimeInterval(10))
    try await db.apply(first, updates: [], daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: day, value: 5, coverage: .complete)], scanComplete: true)])
    let revised = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch.addingTimeInterval(20))
    try await db.apply(revised, updates: [], daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: day, value: 7, coverage: .complete)], scanComplete: true)])
    await #expect(throws: UsageError.obsoleteAttempt) { try await db.apply(stale, updates: [], daily: []) }
    let partial = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch.addingTimeInterval(30))
    try await db.apply(partial, updates: [], daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: day, value: 2, coverage: .complete)], scanComplete: false)])
    let result = try await db.dailySeries(descriptor, query: query)
    #expect(result.days.count == 7)
    #expect(result.recordedTotal?.amount == 7)
    #expect(result.recordedTotal?.completeDays == 1)
    #expect(result.days.last?.value == .missing)
    let zero = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch.addingTimeInterval(40))
    try await db.apply(zero, updates: [], daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: query.periods[1], value: 0, coverage: .complete)], scanComplete: true)])
    #expect(try await db.dailySeries(descriptor, query: query).days[1].value == .recorded(0, coverage: .complete))
}

@Test func calendarDaysRespectDSTAndRejectTimezoneRelabeling() async throws {
    let date = try #require(ISO8601DateFormatter().date(from: "2026-11-01T18:00:00Z"))
    let query = try DailyQuery(endDay: date, range: .seven, timeZoneID: "America/Los_Angeles")
    #expect(query.periods.last?.end.timeIntervalSince(query.periods.last!.start) == 90_000)
    let db = try UsageDatabase()
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .tokens(.providerReported), dataset: "account", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Tokens")
    await #expect(throws: UsageError.invalidPeriod) { _ = try await db.dailySeries(descriptor, query: query) }
}

@Test("Each range cut from the longest equals its own read, across clock changes and time zones",
      arguments: [("2026-11-10T04:30:00Z", "America/Los_Angeles"), ("2026-03-20T04:30:00Z", "America/Los_Angeles"),
                  ("2026-04-12T13:30:00Z", "Pacific/Auckland"), ("2026-11-10T04:30:00Z", "UTC"),
                  // Clocks change at midnight, so one day in the range starts at 1:00. The last opens on that day
                  ("2026-09-23T18:00:00Z", "America/Santiago"), ("2026-05-10T18:00:00Z", "Africa/Cairo"),
                  ("2026-09-06T18:00:00Z", "America/Santiago")])
func shorterRangesMatchTheirOwnReads(now: String, timeZoneID: String) async throws {
    let now = try #require(ISO8601DateFormatter().date(from: now))
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .tokens(.providerReported), dataset: "daily", timeZoneID: timeZoneID), scope: scopeA, sourceID: "usage", title: "Tokens")
    let periods = try DailyQuery(endDay: now, range: .longest, timeZoneID: timeZoneID).periods
    let records = periods.enumerated().filter { $0.offset % 3 != 0 }.map { index, period in
        DailyRecord(period: period, value: index % 5 == 0 ? 0 : Decimal(index), coverage: index % 4 == 0 ? .partial : .complete)
    }
    let ticket = try await db.beginAttempt(binding: binding, sourceID: "usage", now: now)
    try await db.apply(ticket, updates: [], daily: [DailyBatch(series: descriptor, records: records, scanComplete: true)], receivedAt: now)
    let longest = try await db.dailySeries(descriptor, query: DailyQuery(endDay: now, range: .longest, timeZoneID: timeZoneID))
    #expect(periods.last.map { $0.start <= now && now < $0.end } == true)
    #expect(zip(periods, periods.dropFirst()).allSatisfy { $0.end == $1.start })
    #expect(longest.recordedTotal?.amount == records.reduce(0) { $0 + $1.value })
    for range in HistoryRange.allCases {
        let read = try await db.dailySeries(descriptor, query: DailyQuery(endDay: now, range: range, timeZoneID: timeZoneID))
        #expect(read.days.count == range.rawValue)
        #expect(longest.days.suffix(range.rawValue).elementsEqual(read.days))
    }
}

@Test("A local scan covers and stores every charted day where clocks change at midnight",
      arguments: [("2026-09-23T18:00:00Z", "America/Santiago"), ("2026-05-10T18:00:00Z", "Africa/Cairo"),
                  // The scan runs on the day that starts at 1:00
                  ("2026-09-06T18:00:00Z", "America/Santiago")])
func localScanSurvivesMidnightClockChanges(now: String, timeZoneID: String) async throws {
    let now = try #require(ISO8601DateFormatter().date(from: now))
    let periods = try DailyQuery(endDay: now, range: .longest, timeZoneID: timeZoneID).periods
    let since = try LocalTranscriptReader.window(now: now, timeZoneID: timeZoneID)
    #expect(since == periods[0].start)
    var scan = LocalTranscriptScan(since: since)
    for (index, period) in periods.enumerated() {
        for (edge, time) in [("first", period.start), ("last", period.end.addingTimeInterval(-60))] where time <= now {
            scan.add(LocalTokenEvent(id: "\(index)-\(edge)", timestamp: time, tokens: try #require(TokenBreakdown(input: Int64(100 + index), output: 0))))
        }
    }
    let batches = try scan.batches(provider: .codex, scope: scopeA, sourceID: "local", timeZoneID: timeZoneID, now: now, pricedAs: "openai")
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let ticket = try await db.beginAttempt(binding: binding, sourceID: "local", now: now)
    try await db.apply(ticket, updates: [], daily: batches, receivedAt: now)
    let days = try await db.dailySeries(batches[0].series, query: DailyQuery(endDay: now, range: .longest, timeZoneID: timeZoneID)).days
    #expect(days.map(\.value) == periods.indices.map { index in
        .recorded(Decimal((100 + index) * (index == periods.count - 1 ? 1 : 2)), coverage: .partial)
    })
}

@Test("A record stored under other day bounds is missing, not shifted onto a requested day")
func dailyReadsMatchExactPeriods() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let db = try UsageDatabase(url: url)
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .tokens(.providerReported), dataset: "daily", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Tokens")
    let query = try DailyQuery(endDay: epoch, range: .seven, timeZoneID: "UTC")
    let ticket = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch)
    try await db.apply(ticket, updates: [], daily: [DailyBatch(series: descriptor, records: query.periods[...3].map { DailyRecord(period: $0, value: 5, coverage: .complete) }, scanComplete: true)], receivedAt: epoch)
    let late = try UsagePeriod(start: query.periods[1].start.addingTimeInterval(3_600), end: query.periods[1].end.addingTimeInterval(3_600), timeZoneID: "UTC")
    let renamed = try UsagePeriod(start: query.periods[2].start, end: query.periods[2].end, timeZoneID: "Europe/London")
    let direct = try DatabaseQueue(path: url.path)
    try await direct.write { [query] db in
        // The payload still describes the requested day, but its storage key disagrees.
        try db.execute(sql: "UPDATE daily SET start = start + 3600 WHERE start = ?",
                       arguments: [query.periods[3].start.timeIntervalSince1970])
        for (day, period) in [(1, late), (2, renamed)] {
            try db.execute(sql: "UPDATE daily SET start = ?, payload = ? WHERE start = ?",
                           arguments: [period.start.timeIntervalSince1970, try JSONEncoder().encode(DailyRecord(period: period, value: 9, coverage: .complete)),
                                       query.periods[day].start.timeIntervalSince1970])
        }
    }
    let days = try await db.dailySeries(descriptor, query: query).days
    #expect(days.map(\.period) == query.periods)
    #expect(days.map(\.value) == [.recorded(5, coverage: .complete)] + Array(repeating: .missing, count: 6))
}

@Test func persistenceSurvivesReopenAndRejectsConflictingSourceOwnership() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("usage.sqlite")
    let db = try UsageDatabase(url: url)
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let attempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch)
    try await db.apply(attempt, updates: [.reported(try reading())])
    let reopened = try UsageDatabase(url: url)
    #expect(try await reopened.snapshots().first?.metrics.first?.lastGood == reading())
    let other = try await reopened.beginAttempt(binding: binding, sourceID: "other", now: epoch)
    await #expect(throws: UsageError.invalidOwnership) { try await reopened.apply(other, updates: [.reported(try reading())]) }
}

@Test func staleIdentityResolutionCannotReinstallDetachedAccount() async throws {
    let db = try UsageDatabase()
    let a = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let b = try await db.setActiveBinding(connection: connection, scopes: [scopeB])
    await #expect(throws: UsageError.obsoleteAttempt) {
        _ = try await db.setActiveBinding(connection: connection, scopes: [scopeA], replacing: a.generation)
    }
    #expect(try await db.activeBinding(connectionID: connection.id)?.generation == b.generation)
}

@Test func failedAliasCannotPoisonCanonicalMetric() async throws {
    let db = try UsageDatabase()
    let a = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let alias = ProviderConnection(id: "alias", provider: .codex, title: "Alias")
    let b = try await db.setActiveBinding(connection: alias, scopes: [scopeA])
    let first = try await db.beginAttempt(binding: a, sourceID: "limits", now: epoch)
    try await db.apply(first, updates: [.reported(try reading())])
    let second = try await db.beginAttempt(binding: b, sourceID: "limits", now: epoch.addingTimeInterval(60))
    #expect(second.ownedScopeIDs.isEmpty)
    try await db.apply(second, updates: [], failure: .permissionDenied)
    #expect(try await db.snapshots().allSatisfy { $0.metrics.first?.outcome == .reported })
    #expect(try await db.snapshots().first(where: { $0.id == "alias" })?.sources.first?.failure == .permissionDenied)
    try await db.recordFailure(binding: a, sourceID: "limits", reason: .unavailable, at: epoch.addingTimeInterval(120))
    try await db.recordFailure(binding: b, sourceID: "limits", reason: .timedOut, at: epoch.addingTimeInterval(180))
    let snapshot = try #require(await db.snapshots().first { $0.id == "alias" })
    #expect(snapshot.metrics.first?.outcome == .unavailable(.unavailable))
    #expect(snapshot.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 20)))
}

@Test func failedOwnerTakeoverRejectsOldResultsEvenAfterOwnershipReturns() async throws {
    let db = try UsageDatabase()
    let owner = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let alias = try await db.setActiveBinding(connection: ProviderConnection(id: "alias", provider: .codex, title: "Alias"), scopes: [scopeA])
    let first = try await db.beginAttempt(binding: owner, sourceID: "limits", now: epoch)
    try await db.apply(first, updates: [.reported(try reading())], receivedAt: epoch)
    try await db.recordFailure(binding: owner, sourceID: "limits", reason: .unavailable, at: epoch.addingTimeInterval(1))
    let oldRetry = try await db.beginAttempt(binding: owner, sourceID: "limits", now: epoch.addingTimeInterval(2))
    let takeover = try await db.beginAttempt(binding: alias, sourceID: "limits", now: epoch.addingTimeInterval(3))
    await #expect(throws: UsageError.obsoleteAttempt) {
        try await db.apply(oldRetry, updates: [.reported(try reading(value: 99, time: oldRetry.startedAt))], receivedAt: epoch.addingTimeInterval(3))
    }
    try await db.apply(takeover, updates: [.reported(try reading(value: 30, time: takeover.startedAt))], receivedAt: epoch.addingTimeInterval(3))
    #expect(try await db.snapshots().first?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 30)))
    try await db.recordFailure(binding: alias, sourceID: "limits", reason: .timedOut, at: epoch.addingTimeInterval(4))
    let returned = try await db.beginAttempt(binding: owner, sourceID: "limits", now: epoch.addingTimeInterval(5))
    await #expect(throws: UsageError.obsoleteAttempt) {
        try await db.apply(oldRetry, updates: [], failure: .timedOut, receivedAt: epoch.addingTimeInterval(5))
    }
    try await db.apply(returned, updates: [.reported(try reading(value: 40, time: returned.startedAt))], receivedAt: epoch.addingTimeInterval(5))
    let snapshots = try await db.snapshots()
    #expect(snapshots.map(\.id) == ["alias", "codex-default"])
    #expect(snapshots.first { $0.id == "codex-default" }?.sources.first?.lastSuccess == epoch.addingTimeInterval(5))
    let history = try await db.quotaHistory(try reading().key, from: epoch, through: epoch.addingTimeInterval(5), staleAfter: 900)
    #expect(history.map { $0.reading?.value } == [.allowance(try Allowance(usedPercent: 20)), nil,
        .allowance(try Allowance(usedPercent: 30)), nil, .allowance(try Allowance(usedPercent: 40))])
}

@Test func preTakeoverAliasFailureCannotPoisonItsNewOwnership() async throws {
    let db = try UsageDatabase()
    let owner = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let alias = try await db.setActiveBinding(connection: ProviderConnection(id: "alias", provider: .codex, title: "Alias"), scopes: [scopeA])
    let first = try await db.beginAttempt(binding: owner, sourceID: "limits", now: epoch)
    try await db.apply(first, updates: [.reported(try reading())], receivedAt: epoch)
    let nonOwner = try await db.beginAttempt(binding: alias, sourceID: "limits", now: epoch.addingTimeInterval(1))
    try await db.recordFailure(binding: owner, sourceID: "limits", reason: .unavailable, at: epoch.addingTimeInterval(2))
    #expect(try await db.snapshots().first?.metrics.first?.outcome == .unavailable(.unavailable))
    let takeover = try await db.beginAttempt(binding: alias, sourceID: "limits", now: epoch.addingTimeInterval(4))
    await #expect(throws: UsageError.obsoleteAttempt) {
        try await db.apply(nonOwner, updates: [], failure: .timedOut, receivedAt: epoch.addingTimeInterval(4))
    }
    try await db.apply(takeover, updates: [.reported(try reading(value: 45, time: takeover.startedAt))], receivedAt: epoch.addingTimeInterval(4))
    let snapshot = try #require(await db.snapshots().first { $0.id == "alias" })
    #expect(snapshot.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 45)))
    #expect(snapshot.sources.first?.lastSuccess == epoch.addingTimeInterval(4))
    #expect(snapshot.sources.first?.failure == nil)
}

@Test func invalidTimestampsPeriodsCurrenciesAndConflictingBatchesRollBack() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let ticket = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch)
    await #expect(throws: UsageError.invalidValue) {
        try await db.apply(ticket, updates: [.reported(try reading(time: epoch.addingTimeInterval(31_536_000)))], receivedAt: epoch)
    }
    let malformed = try JSONDecoder().decode(UsagePeriod.self, from: Data(#"{"start":10,"end":0,"timeZoneID":"not-a-zone"}"#.utf8))
    let bad = MetricReading(key: try reading().key, label: "Invalid", value: .count(1, unit: .requests, period: malformed), observedAt: epoch)
    await #expect(throws: UsageError.invalidPeriod) { try await db.apply(ticket, updates: [.reported(bad)], receivedAt: epoch) }
    let query = try DailyQuery(endDay: epoch, range: .seven, timeZoneID: "UTC")
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .actualCost(currency: "invalid"), dataset: "daily", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Cost")
    let record = DailyRecord(period: query.periods[0], value: 1, coverage: .complete)
    await #expect(throws: UsageError.invalidValue) {
        try await db.apply(ticket, updates: [], daily: [DailyBatch(series: descriptor, records: [record], scanComplete: true)], receivedAt: epoch)
    }
    let valid = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .tokens(.providerReported), dataset: "daily", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Tokens")
    await #expect(throws: UsageError.invalidValue) {
        try await db.apply(ticket, updates: [], daily: [DailyBatch(series: valid, records: [record], scanComplete: true), DailyBatch(series: valid, records: [DailyRecord(period: record.period, value: 2, coverage: .complete)], scanComplete: true)], receivedAt: epoch)
    }
    #expect(try await db.snapshots().first?.metrics.isEmpty == true)
    #expect(try await db.snapshots().first?.series.isEmpty == true)
}

@Test func openDayIsPartialAndCanBeRevisedUntilComplete() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let query = try DailyQuery(endDay: epoch, range: .seven, timeZoneID: "UTC")
    let day = try #require(query.periods.last)
    let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: .tokens(.providerReported), dataset: "daily", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Tokens")
    for (index, amount) in [5, 8].enumerated() {
        let ticket = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch.addingTimeInterval(Double(index)))
        try await db.apply(ticket, updates: [], daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: day, value: Decimal(amount), coverage: .complete)], scanComplete: true)], receivedAt: epoch.addingTimeInterval(Double(index)))
    }
    #expect(try await db.dailySeries(descriptor, query: query).days.last?.value == .recorded(8, coverage: .partial))
    let future = try UsagePeriod(start: day.end, end: day.end.addingTimeInterval(86_400), timeZoneID: "UTC")
    let ticket = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch.addingTimeInterval(2))
    await #expect(throws: UsageError.invalidPeriod) {
        try await db.apply(ticket, updates: [], daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: future, value: 1, coverage: .complete)], scanComplete: true)], receivedAt: epoch.addingTimeInterval(2))
    }
}

@Test func observationRetentionKeepsRecentCoverageAndMonotonicTickets() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let old = epoch.addingTimeInterval(-91 * 86_400)
    let first = try await db.beginAttempt(binding: binding, sourceID: "limits", now: old)
    try await db.apply(first, updates: [.reported(try reading(time: old))], receivedAt: old)
    let second = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch)
    try await db.apply(second, updates: [.reported(try reading())], receivedAt: epoch)
    let samples = try await db.quotaHistory(try reading().key, from: old, through: epoch, staleAfter: 900)
    #expect(second.order > first.order)
    #expect(samples.count == 1)
    #expect(samples.first?.attemptedAt == epoch)
}

@Test func sampleRetentionUsesAttemptTimestampRatherThanWallClock() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let historical = Date(timeIntervalSince1970: 1_577_836_800) // 2020-01-01 UTC
    let attempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: historical)
    try await db.apply(attempt, updates: [.reported(try reading(time: historical))])
    let samples = try await db.quotaHistory(try reading().key, from: historical.addingTimeInterval(-60),
                                            through: historical.addingTimeInterval(60), staleAfter: 900)
    #expect(samples.count == 1)
    #expect(samples.first?.attemptedAt == historical)
}

@Test func emptyDailyBatchesStillValidateCurrencyMetadata() async throws {
    let db = try UsageDatabase()
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    for metric in [SeriesMetric.actualCost(currency: "invalid"), .estimatedCost(currency: "invalid"), .includedCost(currency: "invalid")] {
        let ticket = try await db.beginAttempt(binding: binding, sourceID: "usage", now: epoch)
        let series = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scopeA.id, metric: metric, dataset: "daily", timeZoneID: "UTC"), scope: scopeA, sourceID: "usage", title: "Cost")
        await #expect(throws: UsageError.invalidValue) {
            try await db.apply(ticket, updates: [], daily: [DailyBatch(series: series, records: [], scanComplete: true)], receivedAt: epoch)
        }
    }
    #expect(try await db.snapshots().first?.series.isEmpty == true)
}

@Test func anAntigravityReadingSurvivesReopeningTheDatabase() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let antigravity = ProviderConnection(id: "antigravity-account", provider: .antigravity, title: "Antigravity", subtitle: "Account")
    let key = MetricKey(provider: .antigravity, scopeID: scopeA.id, metric: "allowance.weekly")
    let weekly = MetricReading(key: key, label: "Weekly", value: .allowance(try Allowance(usedPercent: 0, windowMinutes: 10_080)), observedAt: epoch)
    do {
        let db = try UsageDatabase(url: url)
        let binding = try await db.setActiveBinding(connection: antigravity, scopes: [scopeA])
        try await db.apply(try await db.beginAttempt(binding: binding, sourceID: "antigravity.agy-usage.v1", now: epoch), updates: [.reported(weekly)])
    }
    let snapshot = try #require(await UsageDatabase(url: url).snapshots().first)
    #expect(snapshot.connection.provider == .antigravity)
    #expect(snapshot.metrics.first?.lastGood == weekly)
}

@Test func freshDatabaseUsesPrivatePermissionsWithoutAlteringExistingParentsOrFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-meter-perms-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let nested = root.appendingPathComponent("fresh-dir")
    let freshURL = nested.appendingPathComponent("usage.sqlite")
    _ = try UsageDatabase(url: freshURL)
    let dirMode = try #require((FileManager.default.attributesOfItem(atPath: nested.path)[.posixPermissions] as? NSNumber)?.intValue)
    let fileMode = try #require((FileManager.default.attributesOfItem(atPath: freshURL.path)[.posixPermissions] as? NSNumber)?.intValue)
    #expect(dirMode & 0o777 == 0o700)
    #expect(fileMode & 0o777 == 0o600)

    let sharedDir = root.appendingPathComponent("existing-dir")
    try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sharedDir.path)
    let existingURL = sharedDir.appendingPathComponent("usage.sqlite")
    let first = try UsageDatabase(url: existingURL)
    let binding = try await first.setActiveBinding(connection: connection, scopes: [scopeA])
    try await first.apply(try await first.beginAttempt(binding: binding, sourceID: "limits", now: epoch), updates: [.reported(try reading())])
    let sharedDirMode = try #require((FileManager.default.attributesOfItem(atPath: sharedDir.path)[.posixPermissions] as? NSNumber)?.intValue)
    #expect(sharedDirMode & 0o777 == 0o755)

    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: existingURL.path)
    let reopened = try UsageDatabase(url: existingURL)
    let reopenedMode = try #require((FileManager.default.attributesOfItem(atPath: existingURL.path)[.posixPermissions] as? NSNumber)?.intValue)
    #expect(reopenedMode & 0o777 == 0o640)
    #expect(try await reopened.snapshots().first?.metrics.count == 1)
}

@Test func walSidecarsInheritPrivatePermissionsFromFreshDatabase() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-meter-wal-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("usage.sqlite")
    _ = try UsageDatabase(url: url)

    let queue = try DatabaseQueue(path: url.path)
    try queue.writeWithoutTransaction { db in
        try db.execute(sql: "PRAGMA journal_mode=WAL")
        try db.execute(sql: "UPDATE revision SET value = value + 1")
    }
    let walPath = url.path + "-wal"
    let shmPath = url.path + "-shm"
    #expect(FileManager.default.fileExists(atPath: walPath))
    #expect(FileManager.default.fileExists(atPath: shmPath))
    let walMode = try #require((FileManager.default.attributesOfItem(atPath: walPath)[.posixPermissions] as? NSNumber)?.intValue)
    let shmMode = try #require((FileManager.default.attributesOfItem(atPath: shmPath)[.posixPermissions] as? NSNumber)?.intValue)
    #expect(walMode & 0o077 == 0)
    #expect(shmMode & 0o077 == 0)
    _ = queue
}

@Test func observationKeyMigrationPreservesQuotaHistoryAndLegacySQLInterface() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-meter-migrate-keys-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("usage.sqlite")

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let metricKey = MetricKey(provider: .codex, scopeID: scopeA.id, metric: "weekly")
    let encodedKey = String(decoding: try encoder.encode(metricKey), as: UTF8.self)
    let reset = epoch.addingTimeInterval(7 * 86_400)
    let r1 = MetricReading(key: metricKey, label: "Weekly", value: .allowance(try Allowance(usedPercent: 20, resetsAt: reset, windowMinutes: 10_080)), observedAt: epoch)
    let r2 = MetricReading(key: metricKey, label: "Weekly", value: .allowance(try Allowance(usedPercent: 20, resetsAt: reset, windowMinutes: 10_080)), observedAt: epoch.addingTimeInterval(300))
    let r3 = MetricReading(key: metricKey, label: "Weekly", value: .allowance(try Allowance(usedPercent: 18, resetsAt: reset.addingTimeInterval(61), windowMinutes: 10_080)), observedAt: epoch.addingTimeInterval(900))

    // Seed a pre-observation-keys-v1 database with explicit mode-0 auto_vacuum
    do {
        let legacy = try DatabaseQueue(path: url.path)
        try await legacy.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA auto_vacuum = NONE")
        }
        #expect(try await legacy.read { try Int.fetchOne($0, sql: "PRAGMA auto_vacuum") } == 0)
        try await legacy.write { db in
            try db.execute(sql: """
                CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES ('usage-v1'), ('binding-sources-v1');
                CREATE TABLE binding (connection TEXT PRIMARY KEY, payload BLOB NOT NULL);
                CREATE TABLE revision (id INTEGER PRIMARY KEY CHECK(id = 1), value INTEGER NOT NULL);
                INSERT INTO revision VALUES (1, 4);
                CREATE TABLE owner (provider TEXT NOT NULL, scope TEXT NOT NULL, source TEXT NOT NULL,
                    connection TEXT NOT NULL, PRIMARY KEY(provider, scope, source));
                CREATE TABLE source (connection TEXT NOT NULL, source TEXT NOT NULL, generation TEXT NOT NULL,
                    revision INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(connection, source));
                CREATE TABLE metric (key TEXT PRIMARY KEY, provider TEXT NOT NULL, scope TEXT NOT NULL,
                    source TEXT NOT NULL, revision INTEGER NOT NULL, payload BLOB NOT NULL);
                CREATE INDEX metric_scope ON metric(provider, scope);
                CREATE TABLE observation (key TEXT NOT NULL, attempt INTEGER NOT NULL, time DOUBLE NOT NULL,
                    reading BLOB, PRIMARY KEY(key, attempt));
                CREATE INDEX observation_time ON observation(key, time);
                CREATE INDEX observation_retention ON observation(time);
                CREATE TABLE series (key TEXT PRIMARY KEY, provider TEXT NOT NULL, scope TEXT NOT NULL,
                    source TEXT NOT NULL, payload BLOB NOT NULL);
                CREATE INDEX series_scope ON series(provider, scope);
                CREATE TABLE daily (series TEXT NOT NULL REFERENCES series(key), start DOUBLE NOT NULL,
                    revision INTEGER NOT NULL, complete INTEGER NOT NULL, payload BLOB NOT NULL,
                    PRIMARY KEY(series, start));
                CREATE TABLE binding_source (connection TEXT NOT NULL, source TEXT NOT NULL,
                    PRIMARY KEY(connection, source));
                """)
            try db.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)", arguments: [encodedKey, 1, epoch.timeIntervalSince1970, try encoder.encode(r1)])
            try db.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)", arguments: [encodedKey, 2, epoch.addingTimeInterval(300).timeIntervalSince1970, try encoder.encode(r2)])
            try db.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)", arguments: [encodedKey, 3, epoch.addingTimeInterval(600).timeIntervalSince1970, nil])
            try db.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)", arguments: [encodedKey, 4, epoch.addingTimeInterval(900).timeIntervalSince1970, try encoder.encode(r3)])
        }
    }

    let db = try UsageDatabase(url: url)
    let samples = try await db.quotaHistory(metricKey, from: epoch, through: epoch.addingTimeInterval(900), staleAfter: 450)
    #expect(samples.count == 4)
    #expect(samples.map { $0.reading == nil } == [false, false, true, false])
    #expect(samples.map(\.segment) == [1, 1, 1, 2])
    #expect(samples.first?.reading == r1)
    #expect(samples.last?.reading == r3)

    // Verify legacy SQL INSERT/DELETE against the observation view and mode-0 -> mode-2 maintenance conversion
    let inspector = try DatabaseQueue(path: url.path)
    try await inspector.write { conn in
        #expect(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM observation_key") == 1)
        try conn.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)", arguments: [encodedKey, 5, epoch.addingTimeInterval(1200).timeIntervalSince1970, nil])
        #expect(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM sample") == 5)
        try conn.execute(sql: "DELETE FROM observation WHERE key = ? AND attempt = ?", arguments: [encodedKey, 5])
        #expect(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM sample") == 4)
    }

    #expect(await db.maintainStorage(force: true) == true)
    let reopened = try DatabaseQueue(path: url.path)
    let mode = try await reopened.read { try Int.fetchOne($0, sql: "PRAGMA auto_vacuum") }
    #expect(mode == 2)
}

@Test func freshDatabaseEnablesIncrementalAutoVacuumAndReclaimsFreelistPages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-meter-incvac-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("usage.sqlite")
    let db = try UsageDatabase(url: url)

    let inspector = try DatabaseQueue(path: url.path)
    let mode = try await inspector.read { try Int.fetchOne($0, sql: "PRAGMA auto_vacuum") }
    #expect(mode == 2)

    // Populate then delete enough rows to build >256 freelist pages
    let binding = try await db.setActiveBinding(connection: connection, scopes: [scopeA])
    let old = epoch.addingTimeInterval(-100 * 86_400)
    let bigLabel = String(repeating: "x", count: 2_000)
    let metricKey = MetricKey(provider: .codex, scopeID: scopeA.id, metric: "weekly")
    for i in 0..<700 {
        let t = old.addingTimeInterval(Double(i))
        let attempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: t)
        let reading = MetricReading(key: metricKey, label: bigLabel, value: .allowance(try Allowance(usedPercent: Double(i % 100))), observedAt: t)
        try await db.apply(attempt, updates: [.reported(reading)], receivedAt: t)
    }
    let triggerAttempt = try await db.beginAttempt(binding: binding, sourceID: "limits", now: epoch)
    try await db.apply(triggerAttempt, updates: [.reported(try reading())], receivedAt: epoch)

    let beforeFree = try await inspector.read { try Int.fetchOne($0, sql: "PRAGMA freelist_count") ?? 0 }
    #expect(beforeFree >= 256)
    #expect(await db.maintainStorage(minimumFreelistPages: 256, maxPagesToReclaim: 128, force: true) == true)
    let afterFree = try await inspector.read { try Int.fetchOne($0, sql: "PRAGMA freelist_count") ?? 0 }
    #expect(afterFree == beforeFree - 128)
}

@Test func observationMigrationFailsCleanlyWhenDiskSpaceIsLowAndRetriesOnceSpaceReturns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-meter-enospc-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("usage.sqlite")

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let metricKey = MetricKey(provider: .claude, scopeID: scopeA.id, metric: "allowance.weekly")
    let encodedKey = String(decoding: try encoder.encode(metricKey), as: UTF8.self)
    let r1 = MetricReading(key: metricKey, label: "Weekly", value: .allowance(try Allowance(usedPercent: 25, windowMinutes: 10_080)), observedAt: epoch)

    do {
        let legacy = try DatabaseQueue(path: url.path)
        try await legacy.write { db in
            try db.execute(sql: """
                CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES ('usage-v1'), ('binding-sources-v1');
                CREATE TABLE binding (connection TEXT PRIMARY KEY, payload BLOB NOT NULL);
                CREATE TABLE revision (id INTEGER PRIMARY KEY CHECK(id = 1), value INTEGER NOT NULL);
                INSERT INTO revision VALUES (1, 1);
                CREATE TABLE owner (provider TEXT NOT NULL, scope TEXT NOT NULL, source TEXT NOT NULL,
                    connection TEXT NOT NULL, PRIMARY KEY(provider, scope, source));
                CREATE TABLE source (connection TEXT NOT NULL, source TEXT NOT NULL, generation TEXT NOT NULL,
                    revision INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(connection, source));
                CREATE TABLE metric (key TEXT PRIMARY KEY, provider TEXT NOT NULL, scope TEXT NOT NULL,
                    source TEXT NOT NULL, revision INTEGER NOT NULL, payload BLOB NOT NULL);
                CREATE TABLE observation (key TEXT NOT NULL, attempt INTEGER NOT NULL, time DOUBLE NOT NULL,
                    reading BLOB, PRIMARY KEY(key, attempt));
                CREATE TABLE series (key TEXT PRIMARY KEY, provider TEXT NOT NULL, scope TEXT NOT NULL,
                    source TEXT NOT NULL, payload BLOB NOT NULL);
                CREATE TABLE daily (series TEXT NOT NULL REFERENCES series(key), start DOUBLE NOT NULL,
                    revision INTEGER NOT NULL, complete INTEGER NOT NULL, payload BLOB NOT NULL,
                    PRIMARY KEY(series, start));
                CREATE TABLE binding_source (connection TEXT NOT NULL, source TEXT NOT NULL,
                    PRIMARY KEY(connection, source));
                """)
            try db.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)", arguments: [encodedKey, 1, epoch.timeIntervalSince1970, try encoder.encode(r1)])
        }
    }

    // Low space rejects migration before rewriting observation
    #expect(throws: POSIXError(.ENOSPC)) {
        _ = try UsageDatabase(url: url, availableCapacity: { _ in 1024 })
    }
    let untouched = try DatabaseQueue(path: url.path)
    #expect(try await untouched.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM observation") } == 1)

    // Once space returns, reopening migrates cleanly with the row intact
    let migrated = try UsageDatabase(url: url, availableCapacity: { _ in 100 * 1024 * 1024 })
    let samples = try await migrated.quotaHistory(metricKey, from: epoch, through: epoch.addingTimeInterval(60), staleAfter: 450)
    #expect(samples.count == 1)
    #expect(samples.first?.reading == r1)
}
