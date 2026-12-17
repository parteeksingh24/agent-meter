import Foundation

/// Each provider's part of the token total. A provider's total sums the days it recorded in the range, so coverage
/// differs by provider. Partial days count; missing days never do
public struct ProviderShares: Equatable, Sendable {
    public struct Share: Equatable, Sendable, Identifiable {
        public let provider: MeterProvider
        public let total: Decimal
        /// 0 to 100
        public let percent: Double
        public let recordedDays: Int
        public var id: MeterProvider { provider }
    }

    public let anchor: MeterProvider
    public let metric: SeriesMetric
    /// The anchor first, then the others by total, largest first
    public let shares: [Share]
    public let rangeDays: Int

    /// Nil unless the anchor is a token series with a recorded day in the range and another provider recorded the
    /// same unit there too. Only the first series per provider counts, so callers order account history before this
    /// machine's
    public init?(anchor: DailySeries, others: [DailySeries]) {
        let metric = anchor.descriptor.key.metric
        guard case .tokens = metric else { return nil }
        var included = [anchor]
        for series in others where series.descriptor.key.metric == metric
            && !included.contains(where: { $0.descriptor.key.provider == series.descriptor.key.provider }) {
            included.append(series)
        }

        let recorded = included.map { series in
            series.days.compactMap { day -> Decimal? in
                guard case .recorded(let amount, _) = day.value else { return nil }
                return amount
            }
        }
        guard !recorded[0].isEmpty else { return nil }
        let providers = zip(included, recorded).filter { !$0.1.isEmpty }
        let totals = providers.map { $0.1.reduce(0, +) }
        let sum = totals.reduce(0, +)
        guard providers.count > 1, sum > 0 else { return nil }

        let shares = zip(providers, totals).map { provider, total in
            Share(provider: provider.0.descriptor.key.provider, total: total,
                  percent: NSDecimalNumber(decimal: total / sum * 100).doubleValue, recordedDays: provider.1.count)
        }
        self.anchor = anchor.descriptor.key.provider
        self.metric = metric
        self.shares = [shares[0]] + shares.dropFirst().sorted { $0.total > $1.total }
        rangeDays = anchor.days.count
    }
}
