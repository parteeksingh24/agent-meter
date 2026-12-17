import AgentTrayCore
import Foundation

/// The vendor incidents worth showing: degraded or outage, for providers you use, in provider order
struct ServiceDisruptions: Equatable {
    let statuses: [ProviderServiceStatus]

    /// Three missed five-minute checks. A retained outage older than this may be over, so it stops warning
    static let freshness: TimeInterval = 15 * 60

    init(_ all: [ProviderServiceStatus], tracked: Set<MeterProvider>, now: Date = Date()) {
        statuses = MeterProvider.allCases.filter(tracked.contains).compactMap { provider in
            all.first { status in
                guard status.provider == provider, status.isDisrupted, let checkedAt = status.checkedAt else { return false }
                return now.timeIntervalSince(checkedAt) <= Self.freshness
            }
        }
    }

    /// The icon warns only for an outage. Statuspage reports "minor" (degraded) often, so degraded stays a word
    var hasOutage: Bool { statuses.contains { $0.state == .outage } }

    /// The provider's row, featured header, and detail show this status
    func status(for provider: MeterProvider) -> ProviderServiceStatus? {
        statuses.first { $0.provider == provider }
    }
}

extension ServiceDisruptions {
    @MainActor
    init(store: UsageStore) {
        self.init(store.serviceStatuses, tracked: store.providersInUse)
    }
}

extension UsageStore {
    /// A provider counts once any of its rows is in use, so a vendor you don't use never warns you
    var providersInUse: Set<MeterProvider> {
        Set(rows.filter { ProviderModel.build($0, store: self).isInUse }.map(\.provider))
    }
}

extension ServiceAvailability {
    /// The word beside a disrupted provider's name. Operational and unknown are never disruptions, so never shown
    var label: String {
        switch self {
        case .degraded: "Degraded"
        case .outage: "Outage"
        case .operational: "Operational"
        case .unknown: "Unknown"
        }
    }
}
