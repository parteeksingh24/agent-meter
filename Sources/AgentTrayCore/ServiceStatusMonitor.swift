import Foundation

/// Vendor-wide status is independent of usage, accounts, and credentials. One consumer owns the update stream.
/// The owner's `start()` and the user's `setEnabled(_:)` are separate inputs; checks run only while both allow them.
public actor ServiceStatusMonitor {
    public static let interval: TimeInterval = 300
    public static let minimumInterval: TimeInterval = 60
    public nonisolated let updates: AsyncStream<[ProviderServiceStatus]>
    private let continuation: AsyncStream<[ProviderServiceStatus]>.Continuation
    private let provider: ServiceStatusProvider
    private var readings: [MeterProvider: ProviderServiceStatus]
    private var running: [MeterProvider: Task<Void, Never>] = [:]
    private var lastAttempt: [MeterProvider: Date] = [:]
    private var loop: Task<Void, Never>?
    private var stopping = false
    private var started = false
    private var enabled = true

    public init(provider: ServiceStatusProvider = ServiceStatusProvider()) {
        self.provider = provider
        let initial = ServiceStatusProvider.monitored.map(ProviderServiceStatus.unknown)
        readings = Dictionary(uniqueKeysWithValues: initial.map { ($0.provider, $0) })
        let stream = AsyncStream<[ProviderServiceStatus]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = stream.stream
        continuation = stream.continuation
        continuation.yield(initial)
    }

    deinit {
        loop?.cancel()
        for task in running.values { task.cancel() }
        continuation.finish()
    }

    var isPolling: Bool { loop != nil }

    public var snapshots: [ProviderServiceStatus] {
        ServiceStatusProvider.monitored.map { readings[$0]! }
    }

    public func start() {
        guard !stopping else { return }
        started = true
        resume()
    }

    public func stop() async {
        started = false
        await halt()
    }

    /// Off cancels checks without recording a failure and publishes no statuses, so nothing warns. Readings are kept,
    /// and turning it back on publishes them and resumes polling at the usual cadence.
    public func setEnabled(_ enabled: Bool) async {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled {
            continuation.yield(snapshots)
            resume()
        } else {
            continuation.yield([])
            await halt()
        }
    }

    private func resume() {
        guard started, enabled, !stopping, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Self.minimumInterval)) } catch { return }
                if !Task.isCancelled { await self?.refresh() }
            }
        }
        refresh()
    }

    private func halt() async {
        if stopping {
            for task in Array(running.values) { await task.value }
            return
        }
        stopping = true
        loop?.cancel()
        loop = nil
        let pending = Array(running.values)
        for task in pending { task.cancel() }
        for task in pending { await task.value }
        stopping = false
        // A switch flipped on while this drained resumes now, and one flipped off, or a stop, keeps it halted
        resume()
    }

    /// Manual and wake checks obey the one-minute floor and share in-flight work.
    public func refresh(force: Bool = false, now: Date = Date()) {
        guard enabled, !stopping else { return }
        let interval = force ? Self.minimumInterval : Self.interval
        for service in ServiceStatusProvider.monitored {
            guard running[service] == nil else { continue }
            if let last = lastAttempt[service], now.timeIntervalSince(last) < interval { continue }
            lastAttempt[service] = now
            running[service] = Task { [weak self, provider] in
                do {
                    let reading = try await provider.status(for: service, now: now)
                    try Task.checkCancellation()
                    await self?.complete(service, reading: reading)
                } catch is CancellationError {
                    await self?.complete(service, reading: nil)
                } catch {
                    guard !Task.isCancelled else {
                        await self?.complete(service, reading: nil)
                        return
                    }
                    await self?.failed(service, failure: error as? ServiceStatusFailure ?? .unavailable, at: now)
                }
            }
        }
    }

    public func waitForIdle() async {
        for task in Array(running.values) { await task.value }
    }

    private func failed(_ service: MeterProvider, failure: ServiceStatusFailure, at now: Date) {
        complete(service, reading: readings[service]!.retainingLastGood(after: failure, at: now))
    }

    private func complete(_ service: MeterProvider, reading: ProviderServiceStatus?) {
        running[service] = nil
        guard !stopping, !Task.isCancelled, let reading else { return }
        readings[service] = reading
        continuation.yield(snapshots)
    }
}
