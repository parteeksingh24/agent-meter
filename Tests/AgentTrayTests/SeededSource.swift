import Foundation
@testable import AgentTrayCore

/// A default source for a connection whose readings a test writes straight into the database. The provider row reads
/// only connections its default sources own, so a seeded connection needs one. It never reads anything itself:
/// cancellation records nothing
struct SeededSource: UsageSource {
    let connection: ProviderConnection
    let sourceID: String

    init(_ id: String, _ provider: MeterProvider, sourceID: String) {
        connection = ProviderConnection(id: id, provider: provider, title: provider.displayName)
        self.sourceID = sourceID
    }

    func resolveIdentity() async throws -> SourceIdentity { throw CancellationError() }
    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection { throw CancellationError() }
}
