import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

@Suite("Daily history")
@MainActor
struct DailyHistoryTests {
    private static let tokens = SeriesMetric.tokens(.inputOutputIncludingCache)

    @MainActor
    private final class Reader: DailyHistoryStore {
        var versions: [SeriesKey: Date] = [:]
        var reads: [SeriesKey] = []
        var fails = false
        var beforeReturn: (() async -> Void)?

        func sourceReads(of descriptor: SeriesDescriptor) -> [Date?] {
            [versions[descriptor.key]]
        }

        func dailySeries(_ descriptor: SeriesDescriptor, query: @autoclosure () throws -> DailyQuery) async -> DailySeries? {
            reads.append(descriptor.key)
            guard !fails, let periods = try? query().periods else { return nil }
            let amount = Decimal(reads.count)
            let days = periods.map { UsageDay(period: $0, value: .recorded(amount, coverage: .partial)) }
            let action = beforeReturn
            beforeReturn = nil
            await action?()
            return DailySeries(descriptor: descriptor, days: days)
        }
    }

    @Test("Every range shares one read, even with duplicate descriptors")
    func rangesShareOneCalendar() async throws {
        let series = ScriptedHistory(.claude).series(Self.tokens)
        let store = Reader(), cache = HistoryCache(), now = Date()
        for range in HistoryRange.allCases {
            await cache.loadDaily([series, series], store: store, now: now)
            let read = try #require(cache.daily(series, range: range, now: now))
            let query = try DailyQuery(endDay: now, range: range, timeZoneID: series.key.timeZoneID)
            #expect(read.days.map(\.period) == query.periods)
            #expect(read.recordedTotal?.amount == Decimal(range.rawValue))
        }
        #expect(store.reads == [series.key])
    }

    @Test("Refresh only the source that collected again, and retry a failed read without losing its history")
    func failedReadsRetry() async throws {
        let mine = ScriptedHistory(.claude).series(Self.tokens)
        let theirs = ScriptedHistory(.codex).series(Self.tokens)
        let cache = HistoryCache(), store = Reader(), now = Date()
        await cache.loadDaily([mine, theirs], store: store, now: now)
        let good = try #require(cache.daily(theirs, range: .longest, now: now))
        store.versions[theirs.key] = now
        store.fails = true
        await cache.loadDaily([mine, theirs], store: store, now: now)
        #expect(cache.daily(theirs, range: .longest, now: now) == good)
        store.fails = false
        await cache.loadDaily([mine, theirs], store: store, now: now)
        #expect(store.reads == [mine.key, theirs.key, theirs.key, theirs.key])
        #expect(cache.daily(theirs, range: .seven, now: now)?.days.last?.value == .recorded(4, coverage: .partial))
    }

    @Test("An older load finishing last cannot overwrite a newer result")
    func olderLoadsLose() async {
        let series = ScriptedHistory(.claude).series(Self.tokens)
        let cache = HistoryCache(), store = Reader(), now = Date()
        store.beforeReturn = {
            store.versions[series.key] = now
            await cache.loadDaily([series], store: store, now: now)
        }
        await cache.loadDaily([series], store: store, now: now)
        await cache.loadDaily([series], store: store, now: now)
        #expect(store.reads.count == 2)
        #expect(cache.daily(series, range: .seven, now: now)?.days.last?.value == .recorded(2, coverage: .partial))
    }

    @Test("Cancellation discards a partial refresh")
    func cancelledRefresh() async {
        let tokens = ScriptedHistory(.claude).series(Self.tokens)
        let cost = ScriptedHistory(.claude).series(.estimatedCost(currency: "USD"))
        let cache = HistoryCache(), store = Reader(), now = Date()
        store.beforeReturn = {
            store.beforeReturn = { withUnsafeCurrentTask { $0?.cancel() } }
        }
        await Task { await cache.loadDaily([tokens, cost], store: store, now: now) }.value
        #expect(store.reads == [tokens.key, cost.key])
        #expect(cache.daily(tokens, range: .seven, now: now) == nil)
        #expect(cache.daily(cost, range: .seven, now: now) == nil)
        await cache.loadDaily([tokens, cost], store: store, now: now)
        #expect(store.reads == [tokens.key, cost.key, tokens.key, cost.key])
    }

    @Test("Each series ends on its own timezone's day, and an ended day is a miss until the next load")
    func daysEndPerTimezone() async throws {
        let utc = ScriptedHistory(.claude), auckland = ScriptedHistory(.codex, timeZoneID: "Pacific/Auckland")
        let store = UsageStore(database: try UsageDatabase(), sources: [])
        let cache = HistoryCache(), now = Date()
        let series = [utc, auckland].map { $0.series(Self.tokens) }
        await cache.loadDaily(series, store: store, now: now)
        for one in series {
            let today = try #require(cache.daily(one, range: .seven, now: now)?.days.last?.period)
            #expect(today.start <= now && now < today.end)
            let lastMoment = today.end.addingTimeInterval(-1)
            #expect(cache.daily(one, range: .seven, now: lastMoment)?.days.last?.period == today)
            #expect(cache.daily(one, range: .seven, now: today.end) == nil)
        }
        let next = try #require(cache.daily(series[0], range: .seven, now: now)?.days.last?.period.end)
        await cache.loadDaily([series[0]], store: store, now: next)
        let rolled = try #require(cache.daily(series[0], range: .seven, now: next))
        #expect(rolled.days.count == 7)
        #expect(rolled.days.last?.period.start == next)
        #expect(rolled.days.last?.value == .missing)
    }

    @Test("A renamed series draws its history under its current name")
    func historyTakesTheCurrentDescriptor() async throws {
        let claude = ScriptedHistory(.claude)
        let store = Reader()
        let cache = HistoryCache(), series = claude.series(Self.tokens), now = Date()
        await cache.loadDaily([series], store: store, now: now)
        let renamed = SeriesDescriptor(key: series.key, scope: UsageScope(id: series.scope.id, kind: .machine, label: "Studio"),
                                       sourceID: series.sourceID, title: "Renamed")
        #expect(cache.daily(renamed, range: .seven, now: now)?.descriptor == renamed)
    }

    @Test("Only a successful collection by the matching source changes its history version")
    func sourceVersions() async throws {
        let claude = ScriptedHistory(.claude), codex = ScriptedHistory(.codex)
        let store = UsageStore(database: try UsageDatabase(), sources: [claude, codex])
        store.showServiceStatus(false)
        store.start()
        for _ in 0..<300 where store.snapshots.flatMap(\.series).count < 4 || store.refreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        let mine = claude.series(Self.tokens), theirs = codex.series(Self.tokens)
        let before = store.sourceReads(of: mine), other = store.sourceReads(of: theirs)
        try #require(before.compactMap { $0 }.count == 1 && other.compactMap { $0 }.count == 1)
        await store.sampler.recollect(connectionID: codex.connection.id)
        for _ in 0..<300 where store.sourceReads(of: theirs) == other {
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.sampler.stop()
        #expect(store.sourceReads(of: mine) == before)
        #expect(store.sourceReads(of: theirs) != other)
    }

    @Test("Reading history publishes nothing while storage is healthy")
    func readsDoNotRedrawThePanel() async throws {
        let store = UsageStore(database: try UsageDatabase(), sources: [])
        var changes = 0
        let watch = store.objectWillChange.sink { changes += 1 }
        await HistoryCache().loadDaily([ScriptedHistory(.claude).series(Self.tokens)], store: store)
        #expect(changes == 0)
        watch.cancel()
    }

    @Test("Cost ticks under $100 keep the digits that tell them apart, and whole ticks stay short", arguments: [
        (["0", "0.5", "1"], ["$0", "$0.50", "$1"]), (["0", "0.1", "0.2"], ["$0", "$0.10", "$0.20"]),
        (["0", "2.5", "5"], ["$0", "$2.50", "$5"]), (["0", "0.025", "0.05"], ["$0", "$0.025", "$0.05"]),
        (["0", "0.0025", "0.005"], ["$0", "$0.0025", "$0.005"]), (["-0.5", "0", "0.5"], ["-$0.50", "$0", "$0.50"]),
        (["0", "50", "100"], ["$0", "$50", "$100"]), (["0.999", "4.999", "41.8", "123.45", "1000"], ["$1", "$5", "$41.80", "$123", "$1K"]),
    ])
    func costTicks(values: [String], labels: [String]) {
        let cost = SeriesMetric.estimatedCost(currency: "USD")
        #expect(values.map { Format.axisValue(Decimal(string: $0)!, metric: cost) } == labels)
    }

    @Test("A row's cost total stays in whole units, and tokens read the same on both")
    func rowTotals() {
        #expect(Format.rowValue(13.92, metric: .estimatedCost(currency: "USD")) == "$14")
        #expect(Format.rowValue(2_500, metric: .actualCost(currency: "USD")) == "$2.5K")
        #expect(Format.axisValue(2_090_000, metric: Self.tokens) == "2.09M")
        #expect(Format.rowValue(2_090_000, metric: Self.tokens) == "2.09M")
    }
}
