import Darwin
import Foundation
import os

/// Holds the active `ModelPricing` table for local transcript collectors, backed by the bundled snapshot, an optional
/// pruned disk cache, and bounded conditional refreshes from `https://models.dev/api.json`.
/// Offline instances (`ModelPricingCatalog.offline`) never touch the network or disk.
public final class ModelPricingCatalog: @unchecked Sendable {
    public enum RefreshReason: Sendable {
        /// Normal background cadence (24h TTL)
        case scheduled
        /// A local transcript scan saw a real model missing from the active table (15-minute cooldown)
        case unpricedModel
        /// Explicit user refresh (5-minute cooldown)
        case user
    }

    typealias Fetcher = @Sendable (URLRequest) async throws -> BoundedUsageHTTP.ConditionalResponse

    static let endpoint = URL(string: "https://models.dev/api.json")!
    static let allowedHosts: Set<String> = ["models.dev"]
    static let maximumResponseBytes = 16 * 1_024 * 1_024
    static let scheduledTTL: TimeInterval = 24 * 3_600
    static let unpricedCooldown: TimeInterval = 15 * 60
    static let manualCooldown: TimeInterval = 5 * 60

    private static let logger = Logger(subsystem: AgentMeterStorage.bundleIdentifier, category: "pricing")

    public static let offline = ModelPricingCatalog(bundled: .bundled, cacheURL: nil, fetcher: nil)

    public static func live(cacheURL: URL) -> ModelPricingCatalog {
        ModelPricingCatalog(bundled: .bundled, cacheURL: cacheURL) { request in
            try await BoundedUsageHTTP.fetchConditional(
                request, allowedHosts: allowedHosts, maximumResponseBytes: maximumResponseBytes,
                requestTimeout: 20, resourceTimeout: 20
            )
        }
    }

    private let lock = NSLock()
    private let bundled: ModelPricing
    private let cacheURL: URL?
    private let fetcher: Fetcher?
    private var active: ModelPricing
    private var etag: String?
    private var lastCheckedAt: Date?
    private var lastAttemptAt: Date?
    /// Normalized `"provider:model"` keys already checked against the current remote response, so persistent unlisted
    /// models do not poll every 15 minutes until the 24-hour TTL resets
    private var checkedUnpricedModels = Set<String>()
    private var inFlight: Task<Bool, Never>?
    private var enabled = true
    private var onRatesUpdated: (@Sendable () -> Void)?

    init(bundled: ModelPricing, cacheURL: URL?, fetcher: Fetcher?) {
        self.bundled = bundled
        self.cacheURL = cacheURL
        self.fetcher = fetcher
        if let cacheURL, let cached = Self.loadCache(from: cacheURL, bundled: bundled) {
            self.active = bundled.isAvailable ? bundled.merging(cached.pricing) : cached.pricing
            self.etag = cached.etag
            self.lastCheckedAt = cached.checkedAt
            self.lastAttemptAt = cached.checkedAt
        } else {
            self.active = bundled
        }
    }

    var current: ModelPricing {
        lock.withLock { active }
    }

    var isLive: Bool {
        lock.withLock { fetcher != nil && enabled }
    }

    /// Disables or re-enables remote refreshes. Off cancels any refresh in flight while preserving loaded rates
    public func setEnabled(_ enabled: Bool) {
        lock.withLock {
            self.enabled = enabled
            if !enabled { inFlight?.cancel() }
        }
    }

    func setOnRatesUpdated(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { onRatesUpdated = handler }
    }

    /// Triggers a coalesced background refresh when a scan sees a real unpriced model not yet checked in this TTL window
    func noteUnpricedModels(_ models: Set<String>, now: Date = Date()) {
        guard !models.isEmpty else { return }
        _ = startRefreshIfNeeded(reason: .unpricedModel, unpricedModels: models, now: now)
    }

    /// Starts a background refresh only when enabled, idle, and past the reason's cooldown
    func scheduleRefreshIfNeeded(reason: RefreshReason, now: Date = Date()) {
        _ = startRefreshIfNeeded(reason: reason, unpricedModels: [], now: now)
    }

    /// Refreshes rates from `models.dev` when the reason's cooldown or TTL allows. Returns true only when active rates changed.
    @discardableResult
    public func refreshIfNeeded(reason: RefreshReason, now: Date = Date()) async -> Bool {
        await refreshIfNeeded(reason: reason, unpricedModels: [], now: now)
    }

    @discardableResult
    func refreshIfNeeded(reason: RefreshReason, unpricedModels: Set<String>, now: Date = Date()) async -> Bool {
        guard let task = startRefreshIfNeeded(reason: reason, unpricedModels: unpricedModels, now: now) else { return false }
        return await task.value
    }

    private func startRefreshIfNeeded(reason: RefreshReason, unpricedModels: Set<String>, now: Date) -> Task<Bool, Never>? {
        guard let fetcher else { return nil }
        return lock.withLock {
            guard enabled else { return nil }
            if let existing = inFlight { return existing }
            if let lastCheckedAt, now.timeIntervalSince(lastCheckedAt) >= Self.scheduledTTL {
                checkedUnpricedModels.removeAll()
            }
            if reason == .unpricedModel, !unpricedModels.isEmpty, unpricedModels.isSubset(of: checkedUnpricedModels) {
                return nil
            }
            guard shouldRefresh(reason: reason, now: now) else { return nil }
            let previousETag = etag
            lastAttemptAt = now
            let work = Task { [weak self] () -> Bool in
                guard let self else { return false }
                return await self.performRefresh(fetcher: fetcher, previousETag: previousETag,
                                                 checkedModels: unpricedModels, now: now)
            }
            inFlight = work
            return work
        }
    }

    /// Stops any in-flight refresh and waits for it to settle
    public func stop() async {
        let pending = lock.withLock { () -> Task<Bool, Never>? in
            let work = inFlight
            work?.cancel()
            return work
        }
        _ = await pending?.value
    }

    private func shouldRefresh(reason: RefreshReason, now: Date) -> Bool {
        let cooldown: TimeInterval
        let reference: Date?
        switch reason {
        case .scheduled:
            // After a failed attempt, wait at least the unpriced cooldown before retrying automatically
            if let lastAttemptAt, lastCheckedAt == nil || lastAttemptAt > lastCheckedAt! {
                return now.timeIntervalSince(lastAttemptAt) >= Self.unpricedCooldown
            }
            cooldown = Self.scheduledTTL
            reference = lastCheckedAt
        case .unpricedModel:
            cooldown = Self.unpricedCooldown
            reference = lastAttemptAt
        case .user:
            cooldown = Self.manualCooldown
            reference = lastAttemptAt
        }
        guard let reference else { return true }
        return now.timeIntervalSince(reference) >= cooldown
    }

    private func performRefresh(fetcher: Fetcher, previousETag: String?, checkedModels: Set<String>, now: Date) async -> Bool {
        defer { lock.withLock { inFlight = nil } }
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("AgentMeter/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let previousETag, !previousETag.isEmpty {
            request.setValue(previousETag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            try Task.checkCancellation()
            let response = try await fetcher(request)
            try Task.checkCancellation()
            switch response {
            case .notModified(let newETag):
                let snapshotToSave: (ModelPricing, String?)? = lock.withLock {
                    guard enabled else { return nil }
                    lastCheckedAt = now
                    checkedUnpricedModels.formUnion(checkedModels)
                    if let newETag, !newETag.isEmpty { etag = newETag }
                    return (active, etag)
                }
                if let snapshotToSave {
                    persistCache(pricing: snapshotToSave.0, etag: snapshotToSave.1, checkedAt: now)
                }
                return false
            case .ok(let data, let newETag):
                let fetched = Self.utcDateString(now)
                let parsed = try ModelPricing(modelsDev: data, fetched: fetched)
                guard parsed.isPlausibleRemote(against: bundled) else {
                    Self.logger.error("Rejected implausible models.dev pricing response")
                    return false
                }
                let result: (changed: Bool, merged: ModelPricing, callback: (@Sendable () -> Void)?)? = lock.withLock {
                    guard enabled else { return nil }
                    let merged = active.isAvailable ? active.merging(parsed) : parsed
                    let changed = merged.rates != active.rates
                    active = merged
                    etag = newETag
                    lastCheckedAt = now
                    if changed { checkedUnpricedModels.removeAll() }
                    checkedUnpricedModels.formUnion(checkedModels)
                    return (changed, merged, onRatesUpdated)
                }
                guard let result else { return false }
                persistCache(pricing: result.merged, etag: newETag, checkedAt: now)
                if result.changed {
                    Self.logger.info("Updated model pricing from models.dev")
                    result.callback?()
                }
                return result.changed
            }
        } catch is CancellationError {
            return false
        } catch {
            Self.logger.info("Model pricing refresh skipped: \(String(describing: HTTPUsageSupport.failure(error)), privacy: .public)")
            return false
        }
    }

    private func persistCache(pricing: ModelPricing, etag: String?, checkedAt: Date) {
        guard let cacheURL else { return }
        let object = pricing.prunedSnapshotObject(fetched: pricing.fetched, etag: etag, bundledCommit: bundled.commit, checkedAt: checkedAt)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              data.count <= 2 * 1_024 * 1_024 else { return }
        let folder = cacheURL.deletingLastPathComponent()
        let files = FileManager.default
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = folder.appendingPathComponent(".model-pricing-\(UUID().uuidString).json")
            guard files.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
            if rename(temporary.path, cacheURL.path) != 0 {
                unlink(temporary.path)
            }
        } catch {
            Self.logger.error("Model pricing cache write failed")
        }
    }

    private struct CachedPricing {
        let pricing: ModelPricing
        let etag: String?
        let checkedAt: Date?
    }

    private static func loadCache(from url: URL, bundled: ModelPricing) -> CachedPricing? {
        guard let data = try? CLIUsageSupport.read(url, limit: 2 * 1_024 * 1_024),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pricing = try? ModelPricing(snapshot: data), pricing.isPlausibleRemote(against: bundled) else {
            return nil
        }
        // When an app update ships a newer bundled snapshot, ignore an older cache built against a previous commit
        if bundled.isAvailable, let bundledCommit = bundled.commit, root["bundledCommit"] as? String != bundledCommit {
            return nil
        }
        if bundled.isAvailable, let bundledDate = bundled.fetched, let cachedDate = pricing.fetched, cachedDate < bundledDate {
            return nil
        }
        let checkedAt = CLIUsageSupport.number(root["checkedAt"]).map(Date.init(timeIntervalSince1970:))
        return CachedPricing(pricing: pricing, etag: root["etag"] as? String, checkedAt: checkedAt)
    }

    private static func utcDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
