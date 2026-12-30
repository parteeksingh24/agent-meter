import Foundation
@testable import AgentTray
@testable import AgentTrayCore

extension UsageStore {
    /// Starts sampling without polling live vendor status or pricing feeds during tests
    @MainActor
    func startOffline() {
        showServiceStatus(false)
        sampler.pricing.setEnabled(false)
        start()
    }
}

/// This Mac's token history, one partial day of it, as a local transcript scan reports it. It keeps reporting whatever
/// the account does, and fails only while `failing` returns a failure
struct Local: UsageSource {
    let connection: ProviderConnection
    let sourceID: String
    let failure: @Sendable () -> SourceFailure?
    private let scope = UsageScope(id: "fixture-machine", kind: .machine, label: "This machine")

    init(_ provider: MeterProvider, failing: @escaping @Sendable () -> SourceFailure? = { nil }) {
        connection = ProviderConnection(id: "\(provider.rawValue)-local", provider: provider, title: provider.displayName, subtitle: "This machine")
        sourceID = "\(provider.rawValue).local.v1"
        failure = failing
    }

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        if let failure = failure() { throw failure }
        let series = SeriesDescriptor(key: SeriesKey(provider: connection.provider, scopeID: scope.id, metric: .tokens(.inputOutputIncludingCache),
                                                     dataset: "local-transcripts", timeZoneID: "UTC"),
                                      scope: scope, sourceID: sourceID, title: "Tokens · This machine")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = calendar.startOfDay(for: now)
        let day = try UsagePeriod(start: start, end: start.addingTimeInterval(86_400), timeZoneID: "UTC")
        return SourceCollection(daily: [DailyBatch(series: series, records: [DailyRecord(period: day, value: 1_200, coverage: .partial)],
                                                   scanComplete: true)])
    }
}
