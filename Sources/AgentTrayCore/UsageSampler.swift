import Foundation
import os

/// Which sources a refresh reads
public enum RefreshRequest: Sendable {
    /// Sources whose next read is due, as the 15-second tick finds them. A source not yet read is due, so the first
    /// tick after launch reads every source
    case due
    /// Every scheduled source, since a sleeping Mac missed their deadlines. An on-demand source waits for the user
    case afterWake
    /// Every source: the user pressed Refresh
    case user
}

public struct UsageRuntimeState: Equatable, Sendable {
    public let snapshots: [ProviderSnapshot]
    public let refreshing: Bool
    public let storageFailed: Bool
    /// `connectionID:sourceID` keys currently continuing a multi-GB local transcript backfill in the background
    public let backfillingSources: Set<String>

    public init(snapshots: [ProviderSnapshot], refreshing: Bool, storageFailed: Bool, backfillingSources: Set<String> = []) {
        self.snapshots = snapshots
        self.refreshing = refreshing
        self.storageFailed = storageFailed
        self.backfillingSources = backfillingSources
    }
}

/// App-owned sampling continues while the panel is closed. Each scheduled source has its own deadline
public actor UsageSampler {
    private static let logger = Logger(subsystem: AgentMeterStorage.bundleIdentifier, category: "sampling")

    public nonisolated let serviceStatuses: ServiceStatusMonitor
    public nonisolated let pricing: ModelPricingCatalog
    public nonisolated let updates: AsyncStream<UsageRuntimeState>
    private let continuation: AsyncStream<UsageRuntimeState>.Continuation
    private let database: UsageDatabase
    private var sources: [any UsageSource]
    private var accountMembership: Task<Void, Error>?
    private var loop: Task<Void, Never>?
    private struct InFlight {
        let id: UUID
        let task: Task<Void, Never>
        let isBackfill: Bool
    }
    private var running: [String: InFlight] = [:]
    private var stopping = false
    private var nextDue: [String: Date] = [:]
    private var lastLaunched: [String: Date] = [:]
    private var failures: [String: Int] = [:]
    /// The soonest reset an on-demand source's last read reported. Nothing reads the source then, so the first panel
    /// open after it does, once
    private var unreadResets: [String: Date] = [:]
    /// Sources that need another immediate pass once their in-flight run ends (account change or updated pricing)
    private var pendingRerun = Set<String>()
    /// Sources continuing a multi-GB local transcript backfill; kept out of `refreshing` so ⌘R stays responsive
    private var backfillPending = Set<String>()
    private var backfillWake: Task<Void, Never>?
    private var retiringAccountConnections = Set<String>()
    private var lastPublished: UsageRuntimeState?
    private var lastStorageRevision: Int?
    private let export: UsageExportFile?
    private var lastExported: [ProviderSnapshot]?

    public init(database: UsageDatabase, sources: [any UsageSource], serviceStatuses: ServiceStatusMonitor = ServiceStatusMonitor(),
                pricing: ModelPricingCatalog = .offline, export: UsageExportFile? = nil) {
        self.serviceStatuses = serviceStatuses
        self.pricing = pricing
        self.database = database
        self.sources = sources
        self.export = export
        let stream = AsyncStream<UsageRuntimeState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = stream.stream
        continuation = stream.continuation
    }

    public func start() async {
        guard loop == nil, !stopping else { return }
        pricing.setOnRatesUpdated { [weak self] in
            Task { await self?.repriceLocalSources() }
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                if let self, await self.isIdle { await self.database.maintainStorage() }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        await serviceStatuses.start()
    }

    public func stop() async {
        if stopping {
            await serviceStatuses.stop()
            await pricing.stop()
            for work in Array(running.values) { await work.task.value }
            return
        }
        stopping = true
        pricing.setOnRatesUpdated(nil)
        loop?.cancel()
        loop = nil
        backfillWake?.cancel()
        backfillWake = nil
        backfillPending.removeAll()
        let pending = Array(running.values)
        pending.forEach { $0.task.cancel() }
        await serviceStatuses.stop()
        await pricing.stop()
        for work in pending { await work.task.value }
        stopping = false
        await publish()
    }

    /// Wake and manual refresh share in-flight work instead of duplicating requests
    public func refresh(_ request: RefreshRequest = .due, now: Date = Date()) async {
        guard !stopping else { return }
        var started: [String] = []
        for source in sources {
            let key = Self.key(source)
            let wanted = switch (request, source.refreshPolicy) {
            case (.due, _): nextDue[key, default: .distantPast] <= now
            case (.afterWake, .scheduled), (.user, _): true
            case (.afterWake, .onDemand): false
            }
            guard running[key] == nil, wanted else { continue }
            let wasBackfillPending = backfillPending.remove(key) != nil
            let isBackfill = request == .due && wasBackfillPending
            started.append(source.connection.provider.rawValue + "/" + source.sourceID)
            launch(source, key: key, now: now, isBackfill: isBackfill)
        }
        if request != .due || !started.isEmpty {
            Self.logger.info("refresh \(String(describing: request), privacy: .public) started=\(started.joined(separator: ","), privacy: .public) inFlight=\(self.running.count - started.count)")
        }
        await publish()
        if request != .due, loop != nil, !stopping { await serviceStatuses.refresh(force: true, now: now) }
        if !stopping {
            pricing.scheduleRefreshIfNeeded(reason: request == .user ? .user : .scheduled, now: now)
        }
    }

    /// When live pricing refreshes with new rates, local sources re-price immediately from their cached transcript events
    private func repriceLocalSources() async {
        guard !stopping else { return }
        var marked = false
        for source in sources where source.usesModelPricingCatalog {
            let key = Self.key(source)
            nextDue[key] = .distantPast
            if running[key] != nil { pendingRerun.insert(key) }
            marked = true
        }
        if marked { await refresh(.due) }
    }

    /// Opening the panel re-reads limits older than `age`, so a reset redeemed or credits bought on the provider's page
    /// show without waiting for the next poll. Cached readings stay on screen meanwhile. A failing scheduled source keeps
    /// its retry schedule, while a failing on-demand source has none, so opening the panel is its retry. An on-demand
    /// source whose reported reset has passed is read at any age, as a scheduled one is read just after its reset
    public func refreshLimits(olderThan age: TimeInterval, now: Date = Date()) async {
        guard !stopping else { return }
        var started: [String] = []
        for source in sources where source.reportsAllowances {
            let key = Self.key(source)
            let retrying = switch source.refreshPolicy {
            case .scheduled: failures[key, default: 0] > 0
            case .onDemand: false
            }
            let resetPassed = unreadResets[key].map { $0.addingTimeInterval(Self.resetGrace) <= now } ?? false
            guard running[key] == nil, !retrying,
                  resetPassed || lastLaunched[key].map({ now.timeIntervalSince($0) >= age }) ?? true else { continue }
            started.append(source.connection.provider.rawValue + "/" + source.sourceID)
            launch(source, key: key, now: now)
        }
        guard !started.isEmpty else { return }
        Self.logger.info("refresh limits started=\(started.joined(separator: ","), privacy: .public)")
        await publish()
    }

    /// Collects one connection after a sign-in, and returns once that collection finishes. An attempt already running
    /// began before the login changed, so it finishes first and the new one reads the new login
    public func recollect(connectionID: String) async {
        for source in sources.filter({ $0.connection.id == connectionID }) { await running[Self.key(source)]?.task.value }
        guard !stopping else { return }
        let matching = sources.filter { $0.connection.id == connectionID }
        for source in matching where running[Self.key(source)] == nil { launch(source, key: Self.key(source), now: Date()) }
        await publish()
        for source in matching { await running[Self.key(source)]?.task.value }
    }

    /// The sources the account catalog owns for `providers`, every tool's together
    func accountSources(of providers: Set<MeterProvider> = Set(AccountProvider.all.keys)) -> [any UsageSource] {
        sources.filter { AccountProvider.owns($0, among: providers) }
    }

    /// Replaces every account source of `providers` with `replacements`. One change at a time, each after the one before
    func replaceAccountSources(_ replacements: [any UsageSource], of providers: Set<MeterProvider> = Set(AccountProvider.all.keys)) async throws {
        guard replacements.allSatisfy({ AccountProvider.owns($0, among: providers) }),
              Set(replacements.map(Self.key)).count == replacements.count else {
            throw UsageError.invalidOwnership
        }
        let previous = accountMembership
        let work = Task {
            if let previous { _ = try? await previous.value }
            try await self.installAccountSources(replacements, of: providers)
        }
        accountMembership = work
        try await work.value
    }

    private func installAccountSources(_ replacements: [any UsageSource], of providers: Set<MeterProvider>) async throws {
        let owned = { (source: any UsageSource) in AccountProvider.owns(source, among: providers) }
        let old = sources.filter(owned)
        let wanted = Set(replacements.map(Self.key))
        let removed = old.filter { !wanted.contains(Self.key($0)) }
        let retained = Dictionary(uniqueKeysWithValues: old.map { (Self.key($0), $0) })
        // A source keeps running, with its caches, unless its replacement reads another login, as a default source does
        // that was built before the catalog knew Add made its home
        sources = sources.filter { !owned($0) } + replacements.map { replacement in
            retained[Self.key(replacement)].flatMap { Self.sameLogin($0, replacement) ? $0 : nil } ?? replacement
        }
        retiringAccountConnections.formUnion(removed.map { $0.connection.id })
        let pending = removed.compactMap { running[Self.key($0)] }
        pending.forEach { $0.task.cancel() }
        for work in pending { await work.task.value }
        let installed = Set(sources.map { $0.connection.id })
        do {
            let retired = try await database.retireAccountConnections(sourceIDs: AccountProvider.sourceIDs(of: providers), keeping: installed,
                candidates: retiringAccountConnections)
            retiringAccountConnections.subtract(retired.retiredConnectionIDs.union(installed))
            for source in removed where !sources.contains(where: { Self.key($0) == Self.key(source) }) {
                let removedKey = Self.key(source)
                backfillPending.remove(removedKey)
                nextDue[removedKey] = nil
                failures[removedKey] = nil
            }
            for source in sources where owned(source) && retired.affectedRemainingConnectionIDs.contains(source.connection.id) {
                let key = Self.key(source)
                nextDue[key] = nil
                failures[key] = nil
                if running[key] != nil { pendingRerun.insert(key) }
            }
        } catch {
            // UsageDatabase records and logs storage errors
            await publish()
            throw error
        }
        await publish()
    }

    private static func key(_ source: any UsageSource) -> String { source.connection.id + ":" + source.sourceID }

    /// Only two sources that both name their login selection can differ in it
    private static func sameLogin(_ first: any UsageSource, _ second: any UsageSource) -> Bool {
        guard let first = first as? any LoginSelectionSource, let second = second as? any LoginSelectionSource else { return true }
        return first.selection == second.selection
    }

    private func launch(_ source: any UsageSource, key: String, now: Date, isBackfill: Bool = false) {
        let id = UUID()
        backfillPending.remove(key)
        lastLaunched[key] = now
        let task = Task { [weak self] in
            guard let self else { return }
            await self.sample(source, key: key, id: id, now: now)
        }
        running[key] = InFlight(id: id, task: task, isBackfill: isBackfill)
    }

    private var isIdle: Bool { running.isEmpty && backfillWake == nil && !stopping }

    private func scheduleBackfillWake() {
        guard backfillWake == nil else { return }
        backfillWake = Task { [weak self] in
            do { try await Task.sleep(for: Self.backfillPause) } catch { return }
            await self?.runBackfillWake()
        }
    }

    private func runBackfillWake() async {
        backfillWake = nil
        guard !stopping, !Task.isCancelled else { return }
        await refresh(.due)
    }

    public func waitForIdle() async {
        for work in Array(running.values) { await work.task.value }
    }

    private func sample(_ source: any UsageSource, key: String, id: UUID, now: Date) async {
        var previous: ActiveBinding?
        var attempt: CollectionAttempt?
        var succeeded = false
        var superseded = false
        var hasMoreBackfill = false
        var failedReason: SourceFailure?
        let clock = ContinuousClock()
        let started = clock.now
        var identityTime: Duration?
        var collectTime: Duration?
        var nextReset: Date?
        var unreadReset: Date?
        do {
            try Task.checkCancellation()
            previous = try await database.activeBinding(connectionID: source.connection.id)
            let identityStarted = clock.now
            let identity = try await source.resolveIdentity()
            identityTime = clock.now - identityStarted
            try Task.checkCancellation()
            guard identity.connection.id == source.connection.id,
                  identity.connection.provider == source.connection.provider else { throw UsageError.invalidOwnership }
            let connection = Self.keepingRead(identity, of: previous, identityNamesPlan: source.identityNamesPlan)
            let binding = try await database.setActiveBinding(connection: connection, scopes: identity.scopes,
                                                             sourceID: source.sourceID, replacing: previous?.generation)
            let ticket = try await database.beginAttempt(binding: binding, sourceID: source.sourceID, now: now)
            attempt = ticket
            if !ticket.ownedScopeIDs.isEmpty {
                let collectStarted = clock.now
                let result = try await source.collect(identity: identity, now: now)
                collectTime = clock.now - collectStarted
                try Task.checkCancellation()
                let after = try await source.resolveIdentity()
                try Task.checkCancellation()
                guard identity.matches(after) else {
                    _ = try await database.setActiveBinding(connection: after.connection, scopes: after.scopes,
                                                            sourceID: source.sourceID, replacing: ticket.binding.generation)
                    throw UsageError.obsoleteAttempt
                }
                let read = after.connection.planned(result.plan ?? after.connection.plan).signedIn(result.login)
                if read != ticket.binding.connection {
                    _ = try await database.setActiveBinding(connection: read, scopes: after.scopes,
                                                            sourceID: source.sourceID, replacing: ticket.binding.generation)
                }
                try Task.checkCancellation()
                try await database.apply(ticket, updates: result.updates, daily: result.daily, complete: result.complete)
                hasMoreBackfill = result.hasMoreBackfill
                nextReset = Self.soonestReset(result.updates, after: now)
                // A reset inside its grace is still unread: the provider may not have opened the new window
                unreadReset = Self.soonestReset(result.updates, after: now.addingTimeInterval(-Self.resetGrace))
            } else {
                // Aliases share canonical observations; only the owner performs collection
                try await database.apply(ticket, updates: [])
            }
            succeeded = true
        } catch is CancellationError {
            // Cancellation is lifecycle control, not a failed provider reading
        } catch UsageError.obsoleteAttempt {
            superseded = true
        } catch {
            let failure = error as? SourceFailure ?? .unavailable
            failedReason = failure
            do {
                try Task.checkCancellation()
                if failure == .signedOut {
                    let expected = attempt?.binding ?? previous
                    let detached = try await database.setActiveBinding(connection: source.connection, scopes: [],
                                                                       sourceID: source.sourceID, replacing: expected?.generation)
                    try await database.recordFailure(binding: detached, sourceID: source.sourceID, reason: failure, at: now)
                } else if let attempt {
                    try await database.apply(attempt, updates: [], failure: failure)
                } else {
                    // A transient identity lookup failure cannot erase an already proven identity
                    let binding: ActiveBinding
                    if let previous {
                        binding = previous
                    } else {
                        binding = try await database.setActiveBinding(connection: source.connection, scopes: [],
                                                                      sourceID: source.sourceID, replacing: nil)
                    }
                    try await database.recordFailure(binding: binding, sourceID: source.sourceID, reason: failure, at: now)
                }
            } catch is CancellationError {
            } catch UsageError.obsoleteAttempt {
                superseded = true
            } catch {
                // UsageDatabase records and logs storage errors
            }
        }
        let outcome = succeeded ? "ok" : superseded ? "superseded" : failedReason.map { "failed \($0.rawValue)" } ?? "cancelled"
        Self.logger.info("""
            \(source.connection.provider.rawValue, privacy: .public)/\(source.sourceID, privacy: .public) \(outcome, privacy: .public) total=\(Self.ms(clock.now - started))ms \
            identity=\(identityTime.map(Self.ms) ?? -1)ms collect=\(collectTime.map(Self.ms) ?? -1)ms
            """)
        guard running[key]?.id == id else { return }
        running[key] = nil
        if succeeded { failures[key] = 0 }
        else if !Task.isCancelled, !superseded { failures[key, default: 0] += 1 }
        let rerunNow = pendingRerun.remove(key) != nil
        let continueBackfill = succeeded && hasMoreBackfill
        switch source.refreshPolicy {
        case .scheduled(let interval):
            let regular = now.addingTimeInterval(Self.wait(afterFailures: failures[key, default: 0], interval: interval))
            // A window that resets before the next regular read gets its fresh numbers just after the reset instead
            let afterReset = nextReset.map { $0.addingTimeInterval(Self.resetGrace) }
            if rerunNow || continueBackfill {
                nextDue[key] = .distantPast
            } else if superseded {
                nextDue[key] = now
            } else {
                nextDue[key] = min(regular, afterReset ?? regular)
            }
        case .onDemand:
            // Whatever the outcome, the next read waits for the user. A read past a reset's grace spends that reset
            nextDue[key] = .distantFuture
            unreadResets[key] = unreadReset
        }
        if continueBackfill { backfillPending.insert(key) }
        if rerunNow, !stopping, !Task.isCancelled {
            await refresh(.due)
            return
        }
        await publish()
        if continueBackfill, loop != nil, !stopping, !Task.isCancelled {
            scheduleBackfillWake()
        }
    }

    /// A plan and a login are part of the account's stored binding. A plan is named by the identity or by the read, a
    /// login only by the read. What the read names, the identity keeps as stored for the same account, so a relaunch or
    /// a failed read keeps it. When the identity names the plan, its answer stands, even none. A confirmed sign-out
    /// stores a binding with no account, so neither carries past it
    static func keepingRead(_ identity: SourceIdentity, of previous: ActiveBinding?, identityNamesPlan: Bool) -> ProviderConnection {
        guard !identityNamesPlan, identity.connection.plan == nil, let previous, !previous.scopes.isEmpty,
              identity.matches(SourceIdentity(connection: previous.connection, scopes: previous.scopes)) else { return identity.connection }
        return identity.connection.planned(previous.connection.plan).signedIn(previous.connection.login)
    }

    /// `usage.json` follows the same snapshots the interface gets, written only when they change
    private func exportIfChanged(_ snapshots: [ProviderSnapshot]) {
        guard let export, snapshots != lastExported else { return }
        do {
            try export.write(snapshots, at: Date())
            lastExported = snapshots
        } catch {
            Self.logger.error("usage.json write failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
        }
    }

    private static let retryWaits: [TimeInterval] = [60, 300, 600, 900]
    private static let backfillPause: Duration = .milliseconds(250)

    /// How long after a reset to re-read, so the provider has opened the new window. CodexBar waits the same 30 s
    static let resetGrace: TimeInterval = 30

    /// The soonest reset still ahead among the allowances a read reported
    static func soonestReset(_ updates: [MetricUpdate], after now: Date) -> Date? {
        updates.compactMap { update -> Date? in
            guard case .reported(let reading) = update, case .allowance(let allowance) = reading.value,
                  let reset = allowance.resetsAt, reset > now else { return nil }
            return reset
        }.min()
    }

    /// A failed read retries within a minute, then eases off, never waiting longer than the source's normal cadence
    private static func wait(afterFailures count: Int, interval: TimeInterval) -> TimeInterval {
        guard count > 0 else { return interval }
        return min(retryWaits[min(count, retryWaits.count) - 1], interval)
    }

    private static func ms(_ duration: Duration) -> Int {
        Int(duration / .milliseconds(1))
    }

    /// Idle ticks do not make the interface reload
    private func publish() async {
        let snapshots: [ProviderSnapshot]
        do {
            snapshots = try await database.snapshots()
            exportIfChanged(snapshots)
        } catch {
            snapshots = lastPublished?.snapshots ?? []
        }
        let storage = await database.storageStatus
        let activeBackfills = backfillPending.union(running.compactMap { $0.value.isBackfill ? $0.key : nil })
        let state = UsageRuntimeState(snapshots: snapshots,
                                      refreshing: running.values.contains { !$0.isBackfill },
                                      storageFailed: storage.failed,
                                      backfillingSources: activeBackfills)
        // Chart queries can fail and recover between sampler publications
        guard state != lastPublished || storage.revision != lastStorageRevision else { return }
        lastPublished = state
        lastStorageRevision = storage.revision
        continuation.yield(state)
    }
}
