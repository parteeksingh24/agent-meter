import AgentTrayCore
import SwiftUI

@MainActor
protocol DailyHistoryStore {
    func sourceReads(of descriptor: SeriesDescriptor) -> [Date?]
    func dailySeries(_ descriptor: SeriesDescriptor, query: @autoclosure () throws -> DailyQuery) async -> DailySeries?
}

@MainActor
protocol QuotaHistoryStore {
    func quotaHistory(_ metric: MetricState, from: Date, now: Date) async -> [QuotaSample]?
}

extension UsageStore: DailyHistoryStore, QuotaHistoryStore {}

@MainActor
@Observable
final class HistoryCache {
    private struct Version: Equatable {
        let day: Date
        let sourceReads: [Date?]
    }

    private var daily: [SeriesKey: [UsageDay]] = [:]
    private var quota: [MetricKey: [QuotaSample]] = [:]
    @ObservationIgnored private var dailyReads: [SeriesKey: (version: Version, order: Int)] = [:]
    @ObservationIgnored private var latestQuotaLoad: [MetricKey: Int] = [:]
    @ObservationIgnored private var loadCount = 0

    nonisolated init() {}

    func daily(_ descriptor: SeriesDescriptor, range: HistoryRange, now: Date = Date()) -> DailySeries? {
        guard let days = daily[descriptor.key], let today = days.last?.period,
              today.start <= now, now < today.end else { return nil }
        return DailySeries(descriptor: descriptor, days: days.suffix(range.rawValue))
    }

    func quota(_ key: MetricKey) -> [QuotaSample]? {
        quota[key]
    }

    func loadDaily(_ descriptors: [SeriesDescriptor], store: any DailyHistoryStore, now: Date = Date()) async {
        loadCount += 1
        let order = loadCount
        var loaded: [(DailySeries, Version)] = []
        var seen = Set<SeriesKey>()
        for descriptor in descriptors where seen.insert(descriptor.key).inserted {
            guard !Task.isCancelled else { return }
            let version = Version(day: descriptor.dayStamp(now), sourceReads: store.sourceReads(of: descriptor))
            guard dailyReads[descriptor.key]?.version != version else { continue }
            let series = await store.dailySeries(descriptor, query: try DailyQuery(
                endDay: now, range: .longest, timeZoneID: descriptor.key.timeZoneID))
            if let series { loaded.append((series, version)) }
        }

        guard !Task.isCancelled else { return }
        for (series, version) in loaded {
            let key = series.descriptor.key
            guard order > (dailyReads[key]?.order ?? 0) else { continue }
            dailyReads[key] = (version, order)
            if daily[key] != series.days { daily[key] = series.days }
        }
    }

    @discardableResult
    func loadQuota(_ item: AllowanceItem, store: any QuotaHistoryStore, now: Date = Date()) async -> [QuotaSample] {
        let days = QuotaHistory.span(for: item.allowance) <= 7 * 86_400 ? HistoryRange.seven : .thirty
        loadCount += 1
        let load = loadCount
        latestQuotaLoad[item.id] = load
        let samples = await store.quotaHistory(item.state, from: Calendar.current.date(byAdding: .day, value: -days.rawValue, to: now) ?? now, now: now)
        // Preserve the last good cached history when a database read fails (`nil`), rather than overwriting with empty
        if let samples, latestQuotaLoad[item.id] == load { quota[item.id] = samples }
        return quota[item.id] ?? samples ?? []
    }

    func prefetch(_ models: [ProviderModel], store: UsageStore) async {
        await loadDaily(models.flatMap(\.series), store: store)
        var seen = Set<MetricKey>()
        for item in models.flatMap(\.allowances) where item.allowance.windowMinutes != nil && seen.insert(item.id).inserted {
            if Task.isCancelled { return }
            await loadQuota(item, store: store)
        }
    }
}

extension SeriesDescriptor {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: key.timeZoneID) ?? .gmt
        return calendar
    }

    /// Start of today in the series' own timezone; a new value means the requested days moved
    func dayStamp(_ now: Date) -> Date {
        calendar.startOfDay(for: now)
    }
}

private struct HistoryCacheKey: EnvironmentKey {
    static let defaultValue = HistoryCache()
}

extension EnvironmentValues {
    var historyCache: HistoryCache {
        get { self[HistoryCacheKey.self] }
        set { self[HistoryCacheKey.self] = newValue }
    }
}
