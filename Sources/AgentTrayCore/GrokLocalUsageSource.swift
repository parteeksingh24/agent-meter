import Foundation
import IOKit

public struct GrokLocalUsageSource: UsageSource {
    public let connection: ProviderConnection
    public let sourceID: String
    private let sessionsDirectory: URL
    private let timeZoneID: String
    private let machineID: String?
    private let cache = GrokSessionCache()

    /// The default home's activity. It keeps the ID it had before Grok kept more than one home, so its history stays its own
    public static let defaultConnection = ProviderConnection(id: "grok-local", provider: .grok, title: "Grok activity", subtitle: "This machine")

    public init(connection: ProviderConnection = defaultConnection,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                timeZoneID: String = TimeZone.current.identifier,
                machineID: String? = nil) {
        self.connection = connection; self.sourceID = "grok.local.v1"
        let home = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : $0 }.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? homeDirectory.appendingPathComponent(".grok")
        self.sessionsDirectory = home.appendingPathComponent("sessions")
        self.timeZoneID = timeZoneID
        self.machineID = (machineID ?? Self.systemMachineID()).map { UsageScope.identity(["grok", "machine", $0, home.standardizedFileURL.path]) }
    }

    private static func systemMachineID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }

    public func resolveIdentity() async throws -> SourceIdentity {
        guard connection.provider == .grok else { throw UsageError.invalidOwnership }
        guard let machineID else { throw SourceFailure.unavailable }
        return SourceIdentity(connection: connection, scopes: [UsageScope(id: machineID, kind: .machine, label: "This machine")])
    }

    public func collect(identity supplied: SourceIdentity, now: Date) async throws -> SourceCollection {
        let identity = try await resolveIdentity()
        guard identity.matches(supplied), let scope = identity.scopes.first else { throw UsageError.invalidOwnership }
        guard FileManager.default.fileExists(atPath: sessionsDirectory.path) else {
            return SourceCollection(updates: HTTPUsageSupport.unavailable(provider: .grok, scope: scope, names: ["tokenHistory", "estimatedCostHistory"], error: SourceFailure.unavailable))
        }
        let periods = try DailyQuery(endDay: now, range: .thirty, timeZoneID: timeZoneID).periods
        let activeStart = periods[0].start
        let directory = sessionsDirectory
        let cache = self.cache
        let scanned: (records: [GrokCompletedRecord], complete: Bool) = try await CLIUsageSupport.utilityScan {
            var scanComplete = true
            var records: [GrokCompletedRecord] = []
            let listing = try Self.sessionFiles(in: directory)
            scanComplete = listing.complete
            let urls = listing.urls.sorted(by: { $0.path < $1.path })
            var activePaths = Set<String>()
            for url in urls {
                try Task.checkCancellation()
                activePaths.insert(url.path)
                do {
                    var beforeURL = url
                    beforeURL.removeAllCachedResourceValues()
                    let before = try beforeURL.resourceValues(forKeys: [.fileResourceIdentifierKey, .fileSizeKey, .contentModificationDateKey])
                    let stamp = GrokSessionCache.Stamp(fileID: before.fileResourceIdentifier as? NSObject,
                                                       size: before.fileSize, modified: before.contentModificationDate)
                    if let stamp, let hit = cache.entry(for: url.path, matching: stamp, activeStart: activeStart) {
                        records.append(contentsOf: hit.records)
                        if !hit.complete { scanComplete = false }
                        continue
                    }
                    var fileRecords: [GrokCompletedRecord] = []
                    var fileComplete = true
                    var cacheable = true
                    do {
                        let data = try HTTPUsageSupport.read(url, limit: 32 * 1024 * 1024)
                        for (index, line) in data.split(separator: 10).enumerated() {
                            if index.isMultiple(of: 256) { try Task.checkCancellation() }
                            guard line.range(of: Data("turn_completed".utf8)) != nil else { continue }
                            try Task.checkCancellation()
                            do {
                                let dto = try HTTPUsageSupport.decode(GrokRecordDTO.self, from: Data(line))
                                if let record = try dto.completed(fallbackSession: url.deletingLastPathComponent().lastPathComponent, occurrence: index),
                                   record.date >= activeStart {
                                    fileRecords.append(record)
                                }
                            } catch { fileComplete = false }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch SourceFailure.invalidResponse {
                        // Cache stable oversize/invalid files so they aren't re-read every 5 minutes
                        fileComplete = false
                    } catch {
                        fileComplete = false
                        cacheable = false
                    }
                    var afterURL = url
                    afterURL.removeAllCachedResourceValues()
                    let after = try afterURL.resourceValues(forKeys: [.fileResourceIdentifierKey, .fileSizeKey, .contentModificationDateKey])
                    let afterStamp = GrokSessionCache.Stamp(fileID: after.fileResourceIdentifier as? NSObject,
                                                            size: after.fileSize, modified: after.contentModificationDate)
                    let mutated: Bool
                    if let stamp, let afterStamp {
                        mutated = stamp != afterStamp
                    } else {
                        mutated = before.fileSize == nil || after.fileSize == nil ||
                            before.contentModificationDate == nil || after.contentModificationDate == nil ||
                            before.fileSize != after.fileSize || before.contentModificationDate != after.contentModificationDate
                    }
                    if mutated {
                        fileComplete = false
                    } else if cacheable, let stamp {
                        cache.store(GrokSessionCache.Entry(stamp: stamp, cutoff: activeStart, records: fileRecords, complete: fileComplete), for: url.path)
                    }
                    records.append(contentsOf: fileRecords)
                    if !fileComplete { scanComplete = false }
                } catch is CancellationError {
                    throw CancellationError()
                } catch { scanComplete = false }
            }
            cache.prune(keeping: activePaths, activeStart: activeStart)
            try Task.checkCancellation()
            let finalListing = try Self.sessionFiles(in: directory)
            scanComplete = scanComplete && finalListing.complete && Set(urls) == Set(finalListing.urls)
            return (records, scanComplete)
        }
        let daily = try Self.daily(records: scanned.records, scope: scope, sourceID: sourceID,
            start: activeStart, end: now, timeZoneID: timeZoneID, scanComplete: scanned.complete)
        // Grok days are always stored as partial, so submitting an incomplete scan would overwrite prior higher totals
        guard daily.allSatisfy(\.scanComplete) else {
            return SourceCollection(updates: HTTPUsageSupport.unavailable(provider: .grok, scope: scope,
                names: ["tokenHistory", "estimatedCostHistory"], error: SourceFailure.invalidResponse), daily: [])
        }
        return SourceCollection(updates: [], daily: daily)
    }

    private static func sessionFiles(in directory: URL) throws -> (urls: [URL], complete: Bool) {
        var complete = true
        var urls: [URL] = []
        guard let enumerator = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles],
            errorHandler: { _, _ in complete = false; return true }) else { throw SourceFailure.permissionDenied }
        for case let url as URL in enumerator where url.lastPathComponent == "updates.jsonl" {
            do {
                let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if attributes.isRegularFile == true, attributes.isSymbolicLink != true { urls.append(url) }
                else { complete = false }
            } catch { complete = false }
        }
        return (urls, complete)
    }

    static func daily(records: [GrokCompletedRecord], scope: UsageScope, sourceID: String, start: Date, end: Date,
                      timeZoneID: String = "UTC", scanComplete: Bool) throws -> [DailyBatch] {
        guard let zone = TimeZone(identifier: timeZoneID) else { throw UsageError.invalidPeriod }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var tokens: [UsagePeriod: Decimal] = [:]
        var costs: [UsagePeriod: Decimal] = [:]
        var sessionPrompts: [String: String] = [:]
        var copiedTurns: Set<String> = []
        var complete = scanComplete
        for record in records {
            guard record.date >= start, record.date <= end else { continue }
            if let previous = sessionPrompts[record.key] {
                if previous != record.fingerprint { complete = false }
                continue
            }
            sessionPrompts[record.key] = record.fingerprint
            // Forks copy completed turns into another session; exact prompt/model data is the same fact
            if !copiedTurns.insert(record.forkKey).inserted { continue }
            let day = try UsagePeriod.day(containing: record.date, in: calendar, timeZoneID: timeZoneID)
            if let count = record.tokens { tokens[day, default: 0] += Decimal(count) }
            if let ticks = record.costTicks { costs[day, default: 0] += ticks / Decimal(10_000_000_000 as Int64) }
        }
        let series: [(SeriesMetric, String, [UsagePeriod: Decimal])] = [
            (.tokens(.inputOutputIncludingCache), "Token usage", tokens), (.estimatedCost(currency: "USD"), "Estimated cost", costs)]
        return series.map { metric, title, values in
            DailyBatch(series: SeriesDescriptor(key: SeriesKey(provider: .grok, scopeID: scope.id, metric: metric,
                dataset: "grok.local.completed-turns", timeZoneID: timeZoneID), scope: scope, sourceID: sourceID, title: title),
                records: values.map { DailyRecord(period: $0.key, value: $0.value, coverage: .partial) }
                    .sorted { $0.period.start < $1.period.start }, scanComplete: complete)
        }
    }
}

struct GrokCompletedRecord: Sendable {
    let date: Date
    let key: String
    let forkKey: String
    let fingerprint: String
    let tokens: Int64?
    let costTicks: Decimal?
}

private final class GrokSessionCache: @unchecked Sendable {
    struct Stamp: Equatable {
        let fileID: NSObject
        let size: Int
        let modified: Date

        init?(fileID: NSObject?, size: Int?, modified: Date?) {
            guard let fileID, let size, let modified else { return nil }
            self.fileID = fileID
            self.size = size
            self.modified = modified
        }

        static func == (lhs: Stamp, rhs: Stamp) -> Bool {
            lhs.size == rhs.size && lhs.modified == rhs.modified && lhs.fileID.isEqual(rhs.fileID)
        }
    }

    struct Entry {
        let stamp: Stamp
        let cutoff: Date
        let records: [GrokCompletedRecord]
        let complete: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func entry(for path: String, matching stamp: Stamp, activeStart: Date) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let existing = entries[path], existing.stamp == stamp, existing.cutoff <= activeStart else { return nil }
        return existing
    }

    func store(_ entry: Entry, for path: String) {
        lock.lock(); defer { lock.unlock() }
        entries[path] = entry
    }

    func prune(keeping paths: Set<String>, activeStart: Date) {
        lock.lock(); defer { lock.unlock() }
        var kept: [String: Entry] = [:]
        kept.reserveCapacity(entries.count)
        for (path, entry) in entries where paths.contains(path) {
            if entry.cutoff < activeStart {
                kept[path] = Entry(stamp: entry.stamp, cutoff: activeStart,
                                   records: entry.records.filter { $0.date >= activeStart }, complete: entry.complete)
            } else {
                kept[path] = entry
            }
        }
        entries = kept
    }
}
struct GrokRecordDTO: Decodable {
    let timestamp: Double?
    let params: Params?
    struct Params: Decodable {
        let sessionId: String?
        let update: Update?
        let _meta: Meta?
    }
    struct Meta: Decodable { let agentTimestampMs: Double?; let eventId: String? }
    struct Update: Decodable { let sessionUpdate: String?; let prompt_id: String?; let usage: Totals? }
    struct Totals: Codable {
        let inputTokens: Int64?
        let outputTokens: Int64?
        let cachedReadTokens: Int64?
        let cacheCreationTokens: Int64?
        let reasoningTokens: Int64?
        let costUsdTicks: Decimal?
        let modelUsage: [String: Totals]?
        func validate() throws {
            for value in [inputTokens, outputTokens, cachedReadTokens, cacheCreationTokens, reasoningTokens] { _ = try HTTPUsageSupport.count(value) }
            if let costUsdTicks, costUsdTicks.isNaN || costUsdTicks < 0 { throw SourceFailure.invalidResponse }
            if let inputTokens {
                guard try HTTPUsageSupport.sum([cachedReadTokens ?? 0, cacheCreationTokens ?? 0]) <= inputTokens else { throw SourceFailure.invalidResponse }
            }
            if let reasoningTokens, let outputTokens, reasoningTokens > outputTokens { throw SourceFailure.invalidResponse }
            for model in modelUsage?.values ?? Dictionary<String, Totals>().values { try model.validate() }
        }
    }
    func completed(fallbackSession: String, occurrence: Int) throws -> GrokCompletedRecord? {
        guard let params, let update = params.update, update.sessionUpdate == "turn_completed" else { return nil }
        guard let usage = update.usage else { return nil }
        try usage.validate()
        let timestampMs = params._meta?.agentTimestampMs ?? timestamp.map { $0 > 1e12 ? $0 : $0 * 1000 }
        guard let timestampMs, timestampMs.isFinite, timestampMs >= 0 else { throw SourceFailure.invalidResponse }
        let date = Date(timeIntervalSince1970: timestampMs / 1000)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let totals = String(decoding: try encoder.encode(usage), as: UTF8.self)
        let fingerprint = UsageScope.identity([String(timestampMs), totals])
        let session = params.sessionId ?? fallbackSession
        // `_meta.eventId` is unique per emitted event; `prompt_id` (e.g. `t3-xai-prompt-1`) can restart across resumes
        let eventIdentity = CLIUsageSupport.string(params._meta?.eventId) ?? CLIUsageSupport.string(update.prompt_id)
        let key = UsageScope.identity([session, eventIdentity ?? "line:\(occurrence)"])
        // A fork copies a turn with its timestamp and totals. Without a prompt id, those alone identify the copy
        let forkKey = UsageScope.identity([CLIUsageSupport.string(update.prompt_id) ?? "", fingerprint])
        let tokens: Int64?
        if let input = usage.inputTokens, let output = usage.outputTokens { tokens = try HTTPUsageSupport.sum([input, output]) }
        else { tokens = nil }
        return GrokCompletedRecord(date: date, key: key, forkKey: forkKey, fingerprint: fingerprint, tokens: tokens, costTicks: usage.costUsdTicks)
    }
}
