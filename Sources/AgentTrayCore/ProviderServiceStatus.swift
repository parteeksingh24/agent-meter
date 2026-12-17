import Foundation

public enum ServiceAvailability: String, Equatable, Sendable {
    case operational, degraded, outage, unknown
}

public enum ServiceStatusFailure: String, Error, Equatable, Sendable {
    case unavailable, timedOut, invalidResponse
}

public struct ProviderServiceStatus: Equatable, Sendable, Identifiable {
    public let provider: MeterProvider
    public let state: ServiceAvailability
    public let summary: String
    public let statusPageURL: URL
    /// Last accepted feed reading, unchanged when a later check fails.
    public let checkedAt: Date?
    public let attemptedAt: Date?
    public let failure: ServiceStatusFailure?
    public var id: MeterProvider { provider }
    public var isDisrupted: Bool { state == .degraded || state == .outage }

    /// Before the first check of a provider in `ServiceStatusProvider.monitored`
    static func unknown(_ provider: MeterProvider) -> Self {
        Self(provider: provider, state: .unknown, summary: "Status unknown",
             statusPageURL: ServiceStatusProvider.endpoint(for: provider)!.pageURL,
             checkedAt: nil, attemptedAt: nil, failure: nil)
    }

    func retainingLastGood(after failure: ServiceStatusFailure, at now: Date) -> Self {
        Self(provider: provider, state: state, summary: summary, statusPageURL: statusPageURL,
             checkedAt: checkedAt, attemptedAt: now, failure: failure)
    }
}
