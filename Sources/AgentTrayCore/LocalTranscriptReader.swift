import CZstd
import Darwin
import Foundation

struct LocalTokenEvent: Sendable {
    let id: String
    let timestamp: Date
    let tokens: TokenBreakdown
    /// As the transcript names it; nil or unlisted is unpriced
    var model: String? = nil
    var sessionID: String? = nil
    /// A session's running total at this event. The day's share is what it adds over the previous event
    var cumulative: TokenBreakdown? = nil
    var baseline = TokenBreakdown()
}

struct LocalTranscriptScan: Sendable {
    var events: [String: LocalTokenEvent] = [:]
    var complete = true
    /// Files modified before this instant were not listed, so earlier days are incomplete
    var since: Date
    /// Unread bytes can hold events up to this instant, so days starting at or before it are withheld
    var unreadThrough: Date?
    /// Files with dropped relevant records or unterminated trailing lines were modified up to this instant
    var incompleteThrough: Date?
    /// True only when the pass consumed its byte budget and stopped with remaining files to backfill
    var hasMoreBackfill = false

    mutating func add(_ event: LocalTokenEvent) {
        // Assistant blocks and resumed session copies can contain the same completed usage
        if let existing = events[event.id] {
            if event.cumulative != nil, existing.timestamp <= event.timestamp { return }
            if event.cumulative == nil, existing.tokens.total >= event.tokens.total { return }
        }
        events[event.id] = event
    }

    /// Builds a `SourceCollection` using `catalog`'s active rates, noting any unlisted real models for background refresh
    func collection(provider: MeterProvider, scope: UsageScope, sourceID: String, timeZoneID: String, now: Date,
                    pricedAs pricingProvider: String, catalog: ModelPricingCatalog) throws -> SourceCollection {
        let batches = try batches(provider: provider, scope: scope, sourceID: sourceID, timeZoneID: timeZoneID, now: now,
                                  pricedAs: pricingProvider, pricing: catalog.current) { models in
            catalog.noteUnpricedModels(models, now: now)
        }
        return SourceCollection(daily: batches, hasMoreBackfill: hasMoreBackfill)
    }

    /// The token series and its estimated cost at `pricing`'s list rates for `pricingProvider`, the models.dev id.
    /// Each day's cost record counts the tokens it could and could not price
    func batches(provider: MeterProvider, scope: UsageScope, sourceID: String, timeZoneID: String, now: Date,
                 pricedAs pricingProvider: String, pricing: ModelPricing = .bundled,
                 onUnpricedRealModels: ((Set<String>) -> Void)? = nil) throws -> [DailyBatch] {
        guard let zone = TimeZone(identifier: timeZoneID) else { throw UsageError.invalidPeriod }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        struct Day { var tokens: Decimal = 0; var cost: Decimal = 0; var priced: Decimal = 0; var unpriced: Decimal = 0 }
        var days: [Date: Day] = [:]
        var unpricedRealModels = Set<String>()

        func count(_ tokens: TokenBreakdown, model: String?, perRequest: Bool, at timestamp: Date) {
            let start = calendar.startOfDay(for: timestamp)
            let total = Decimal(tokens.total)
            days[start, default: Day()].tokens += total
            if let rates = model.flatMap({ pricing.rates(provider: pricingProvider, model: $0) }) {
                days[start]!.cost += rates.cost(tokens, perRequest: perRequest)
                days[start]!.priced += total
            } else {
                days[start]!.unpriced += total
                if let model, ModelPricing.isRealModel(model) {
                    unpricedRealModels.insert("\(pricingProvider):\(ModelPricing.normalize(model))")
                }
            }
        }

        var bySession: [String: [LocalTokenEvent]] = [:]
        for event in events.values {
            if let sessionID = event.sessionID, event.cumulative != nil { bySession[sessionID, default: []].append(event) }
            else { count(event.tokens, model: event.model, perRequest: true, at: event.timestamp) }
        }
        // Cumulative snapshots belong to one session even when copied into a resumed transcript file
        for session in bySession.values {
            var previous = TokenBreakdown()
            for event in session.sorted(by: { $0.cumulative!.total < $1.cumulative!.total }) {
                let cumulative = event.cumulative!
                let delta = cumulative.since(previous.union(event.baseline))
                if delta.total > 0 { count(delta, model: event.model, perRequest: false, at: event.timestamp) }
                previous = previous.union(cumulative)
            }
        }
        if !unpricedRealModels.isEmpty { onUnpricedRealModels?(unpricedRealModels) }
        // A covered day without events is a recorded zero; the coverage filter below still withholds unread days
        let calendarDays = try DailyQuery(from: since, through: now, timeZoneID: timeZoneID).periods
        let covered = calendarDays.filter { period in
            period.start >= since && (unreadThrough.map { period.start > $0 } ?? true)
        }
        func series(_ metric: SeriesMetric, _ title: String) -> SeriesDescriptor {
            SeriesDescriptor(key: SeriesKey(provider: provider, scopeID: scope.id, metric: metric, dataset: "local-transcripts", timeZoneID: timeZoneID),
                             scope: scope, sourceID: sourceID, title: title)
        }
        return [
            DailyBatch(series: series(.tokens(.inputOutputIncludingCache), "Tokens · This machine"),
                       records: covered.map { DailyRecord(period: $0, value: days[$0.start]?.tokens ?? 0, coverage: .partial) }, scanComplete: complete),
            DailyBatch(series: series(.estimatedCost(currency: "USD"), "Estimated cost · This machine"),
                       records: covered.compactMap { period in
                           let day = days[period.start] ?? Day()
                           guard pricing.isAvailable else { return nil }
                           // Every `covered` day is strictly past `unreadThrough`. A day after `incompleteThrough` is
                           // complete on its own; on or before `incompleteThrough`, still write days with priced
                           // tokens (`day.priced > 0`) so a dropped line never freezes Cost updates, while withholding
                           // all-unpriced and quiet (0, 0) rows so incomplete scans never erase last-good estimates
                           let afterIncomplete = incompleteThrough.map { period.start > $0 } ?? true
                           guard complete || afterIncomplete || day.priced > 0 else { return nil }
                           return DailyRecord(period: period, value: day.cost, coverage: .partial,
                                              pricing: PricingCoverage(pricedTokens: day.priced, unpricedTokens: day.unpriced))
                       }, scanComplete: complete),
        ]
    }
}

/// Parse progress per transcript. Transcripts are append-only, so an unchanged file is reused and a grown file resumes
final class LocalTranscriptCache<State>: @unchecked Sendable {
    struct Entry {
        let identifier: UInt64?
        var size = -1
        var modified = Date.distantPast
        var offset: UInt64 = 0
        /// Hash of the first `headLength` bytes when reading began, to tell a rewritten file from a grown one
        var headLength = 0
        var headHash: Int?
        var droppingLine = false
        var dropped = false
        var failed = false
        var state: State
        var events: [LocalTokenEvent] = []
    }

    private let lock = NSLock()
    private var stored: [String: Entry] = [:]

    var entries: [String: Entry] {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

enum LocalTranscriptReader {
    static let passBudget = 1_024 * 1_024 * 1_024
    private static let readChunkSize = 512 * 1_024
    private static let fileLimit = 10_000
    private static let lineLimit = 1_024 * 1_024
    private static let oversizedPrefixLimit = 4_096

    private struct TranscriptFile {
        let url: URL
        let identifier: UInt64?
        let size: Int
        let modified: Date
        let isCompressed: Bool
    }

    private enum CompressedReadOutcome {
        case completed
        case budgetExhausted
        case corrupt
        case ioFailed
    }

    /// Start of the longest chart range, so every charted day can be fully covered
    static func window(now: Date, timeZoneID: String) throws -> Date {
        try DailyQuery.start(of: .longest, endDay: now, timeZoneID: timeZoneID)
    }

    /// Reads at most `budget` new bytes per pass, newest files first; later passes continue from the cache.
    /// `isRelevant` is a fast per-line prefix filter (first 4 KiB): lines it rejects are skipped without decoding and,
    /// when oversized (>1 MiB), without marking the file incomplete.
    /// When `supportsZstd` is true, compressed `.jsonl.zst` archives are also listed and stream-decoded (preferring a
    /// plain `.jsonl` sibling when both exist), marking any unreadable archive unread so stored history stays intact
    static func scan<State>(roots: [URL], since: Date, budget: Int = passBudget, supportsZstd: Bool = false,
                            cache: LocalTranscriptCache<State>, initial: State,
                            isRelevant: (Data) -> Bool = { _ in true },
                            consume: (Data, inout State) -> LocalTokenEvent?) throws -> LocalTranscriptScan {
        var scan = LocalTranscriptScan(since: since)
        var files = try list(roots: roots, since: since, supportsZstd: supportsZstd, scan: &scan).sorted { $0.modified > $1.modified }
        if files.count > fileLimit {
            scan.complete = false
            scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, files[fileLimit].modified)
            files.removeLast(files.count - fileLimit)
        }
        let previous = cache.entries
        var current: [String: LocalTranscriptCache<State>.Entry] = [:]
        var remaining = budget
        var zstdReader: OpaquePointer?
        defer { if let zstdReader { AMZstdFree(zstdReader) } }
        var decodeBuffer = Data()
        for file in files {
            try Task.checkCancellation()
            var entry = previous[file.url.path].flatMap { $0.identifier == file.identifier && $0.offset <= UInt64(file.size) ? $0 : nil }
                ?? .init(identifier: file.identifier, state: initial)
            if file.isCompressed {
                if entry.size != file.size || entry.modified != file.modified {
                    let outcome = try readCompressed(file, into: &entry, initial: initial, remaining: &remaining,
                                                     zstdReader: &zstdReader, decodeBuffer: &decodeBuffer,
                                                     isRelevant: isRelevant, consume: consume)
                    switch outcome {
                    case .completed:
                        break
                    case .budgetExhausted:
                        scan.complete = false
                        scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, file.modified)
                        if remaining == 0 && remaining < budget { scan.hasMoreBackfill = true }
                        continue
                    case .corrupt:
                        entry = .init(identifier: file.identifier, size: file.size, modified: file.modified, failed: true, state: initial)
                        scan.complete = false
                        scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, file.modified)
                        current[file.url.path] = entry
                        continue
                    case .ioFailed:
                        scan.complete = false
                        scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, file.modified)
                        continue
                    }
                } else if entry.failed {
                    scan.complete = false
                    scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, file.modified)
                    current[file.url.path] = entry
                    continue
                }
            } else if entry.size != file.size || entry.modified != file.modified {
                // An append grows the file and keeps its first bytes. A new date at the same size, or changed first
                // bytes, is a rewrite in place, so the cached offset and events no longer describe the file
                if entry.offset > 0, entry.size == file.size || head(file.url, length: entry.headLength) != entry.headHash {
                    entry = .init(identifier: file.identifier, state: initial)
                }
                if entry.offset == 0 {
                    entry.headLength = min(file.size, 4_096)
                    entry.headHash = head(file.url, length: entry.headLength)
                }
                if try read(file, into: &entry, remaining: &remaining, isRelevant: isRelevant, consume: consume) {
                    entry.size = file.size; entry.modified = file.modified
                } else {
                    scan.complete = false
                    scan.unreadThrough = max(scan.unreadThrough ?? .distantPast, file.modified)
                    if remaining == 0 && remaining < budget { scan.hasMoreBackfill = true }
                }
            }
            // A dropped relevant record or an unterminated trailing line leaves this file partially read
            if entry.dropped || entry.droppingLine || entry.offset < UInt64(file.size) {
                scan.complete = false
                scan.incompleteThrough = max(scan.incompleteThrough ?? .distantPast, file.modified)
            }
            for event in entry.events { scan.add(event) }
            current[file.url.path] = entry
        }
        cache.entries = current
        return scan
    }

    private static func list(roots: [URL], since: Date, supportsZstd: Bool, scan: inout LocalTranscriptScan) throws -> [TranscriptFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]
        var plainFiles: [TranscriptFile] = []
        var compressedFiles: [TranscriptFile] = []
        var plainPaths = Set<String>()
        var failed = false
        for root in roots {
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            guard let enumeration = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles],
                                                                   errorHandler: { _, _ in failed = true; return false }) else {
                failed = true; continue
            }
            for case let url as URL in enumeration {
                let isPlain = url.pathExtension == "jsonl"
                let isCompressed = !isPlain && supportsZstd && url.lastPathComponent.hasSuffix(".jsonl.zst")
                guard isPlain || isCompressed else { continue }
                try Task.checkCancellation()
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, let modified = values.contentModificationDate else { failed = true; continue }
                if isPlain {
                    plainPaths.insert(url.standardizedFileURL.path)
                    if modified >= since {
                        plainFiles.append(TranscriptFile(url: url, identifier: values.fileIdentifier, size: size, modified: modified, isCompressed: false))
                    }
                } else if modified >= since {
                    compressedFiles.append(TranscriptFile(url: url, identifier: values.fileIdentifier, size: size, modified: modified, isCompressed: true))
                }
            }
        }
        // Prefer the plain `.jsonl` sibling whenever both representations exist, matching Codex rollout discovery
        let dedupedCompressed = compressedFiles.filter { !plainPaths.contains(String($0.url.standardizedFileURL.path.dropLast(4))) }
        if failed {
            // An unreadable entry can hide events for any day, and a short total would replace the stored one.
            // Withhold every day this pass; the next listing that succeeds reports them again
            scan.complete = false
            scan.unreadThrough = .distantFuture
        }
        return plainFiles + dedupedCompressed
    }

    private static func head(_ url: URL, length: Int) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: length) ?? Data(), bytes.count == length else { return nil }
        var hasher = Hasher()
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    private static func feedChunk<State>(_ chunk: Data, position: UInt64, trackOffsets: Bool,
                                         into entry: inout LocalTranscriptCache<State>.Entry, buffer: inout Data,
                                         isRelevant: (Data) -> Bool,
                                         consume: (Data, inout State) -> LocalTokenEvent?) {
        func emit(_ line: Data) {
            if isRelevant(line.prefix(oversizedPrefixLimit)), let event = consume(line, &entry.state) {
                entry.events.append(event)
            }
        }
        chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let count = raw.count
            var lineOffset = 0
            while lineOffset < count {
                let newlineOffset: Int?
                if let found = memchr(base.advanced(by: lineOffset), 10, count - lineOffset) {
                    newlineOffset = base.distance(to: found)
                } else {
                    newlineOffset = nil
                }
                let end = newlineOffset ?? count
                let length = end - lineOffset
                let sliceRange = (chunk.startIndex + lineOffset)..<(chunk.startIndex + end)
                if buffer.isEmpty && !entry.droppingLine, let newlineOffset, length <= lineLimit {
                    emit(chunk[sliceRange])
                    lineOffset = newlineOffset + 1
                    if trackOffsets { entry.offset = position + UInt64(lineOffset) }
                    continue
                }
                if !entry.droppingLine {
                    if buffer.count + length > lineLimit {
                        var prefix = Data(buffer.prefix(oversizedPrefixLimit))
                        if prefix.count < oversizedPrefixLimit {
                            let needed = min(oversizedPrefixLimit - prefix.count, length)
                            prefix.append(contentsOf: chunk[(chunk.startIndex + lineOffset)..<(chunk.startIndex + lineOffset + needed)])
                        }
                        buffer.removeAll(keepingCapacity: true)
                        entry.droppingLine = true
                        if isRelevant(prefix) { entry.dropped = true }
                    } else {
                        buffer.append(contentsOf: chunk[sliceRange])
                    }
                }
                guard let newlineOffset else { break }
                if !entry.droppingLine { emit(buffer) }
                buffer.removeAll(keepingCapacity: true)
                entry.droppingLine = false
                lineOffset = newlineOffset + 1
                if trackOffsets { entry.offset = position + UInt64(lineOffset) }
            }
        }
        // Skipped bytes of an oversized record need not be read again; a buffered line restarts at its first byte
        if trackOffsets && entry.droppingLine { entry.offset = position + UInt64(chunk.count) }
    }

    /// Returns true once the bytes present at listing time are consumed; only newline-terminated records are parsed
    private static func read<State>(_ file: TranscriptFile, into entry: inout LocalTranscriptCache<State>.Entry, remaining: inout Int,
                                    isRelevant: (Data) -> Bool,
                                    consume: (Data, inout State) -> LocalTokenEvent?) throws -> Bool {
        guard remaining > 0, let handle = try? FileHandle(forReadingFrom: file.url) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: entry.offset)) != nil else { return false }
        var position = entry.offset
        var buffer = Data()
        while remaining > 0 {
            try Task.checkCancellation()
            let next: Data?
            do { next = try handle.read(upToCount: min(readChunkSize, remaining)) } catch { return false }
            guard let chunk = next, !chunk.isEmpty else { break }
            remaining -= chunk.count
            feedChunk(chunk, position: position, trackOffsets: true, into: &entry, buffer: &buffer,
                      isRelevant: isRelevant, consume: consume)
            position += UInt64(chunk.count)
        }
        return position >= UInt64(file.size)
    }

    /// Stream-decodes an immutable `.jsonl.zst` rollout atomically. Once started, finishes the archive even if its
    /// decoded size exceeds the remaining pass budget so a large archive never restarts forever
    private static func readCompressed<State>(_ file: TranscriptFile, into entry: inout LocalTranscriptCache<State>.Entry,
                                              initial: State, remaining: inout Int, zstdReader: inout OpaquePointer?,
                                              decodeBuffer: inout Data, isRelevant: (Data) -> Bool,
                                              consume: (Data, inout State) -> LocalTokenEvent?) throws -> CompressedReadOutcome {
        guard remaining > 0 else { return .budgetExhausted }
        let startingBudget = remaining
        if zstdReader == nil {
            guard let created = AMZstdCreate() else { return .ioFailed }
            zstdReader = created
        }
        guard let reader = zstdReader else { return .ioFailed }
        let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return .ioFailed }
        defer { close(fd) }
        let resetResult = AMZstdReset(reader, fd)
        if resetResult == -1 { return .corrupt }
        guard resetResult == 0 else { return .ioFailed }
        if decodeBuffer.count < readChunkSize { decodeBuffer = Data(count: readChunkSize) }
        var candidate = LocalTranscriptCache<State>.Entry(identifier: file.identifier, state: initial)
        var lineBuffer = Data()
        while true {
            try Task.checkCancellation()
            let readCount = decodeBuffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -2 }
                return Int(AMZstdRead(reader, base, readChunkSize))
            }
            if readCount == -1 { return .corrupt }
            if readCount < 0 {
                remaining = startingBudget
                return .ioFailed
            }
            if readCount == 0 {
                candidate.size = file.size
                candidate.modified = file.modified
                // An unterminated trailing line or active oversized line leaves the archive partially parsed
                candidate.offset = lineBuffer.isEmpty && !candidate.droppingLine ? UInt64(file.size) : 0
                entry = candidate
                return .completed
            }
            remaining = max(0, remaining - readCount)
            feedChunk(decodeBuffer.prefix(readCount), position: 0, trackOffsets: false,
                      into: &candidate, buffer: &lineBuffer, isRelevant: isRelevant, consume: consume)
        }
    }

    /// Reads the top-level `"type"` and nested `"payload"."type"` string values from a JSON line prefix without
    /// decoding the whole line. Ignores deeper `"type"` keys and returns nil for any field not found, so callers fail safe
    static func jsonLineTypes(in prefix: Data) -> (topLevel: String?, payload: String?) {
        prefix.withUnsafeBytes { bytes in
            var i = 0
            var depth = 0
            var inPayload = false
            var topLevel: String?
            var payloadType: String?
            let count = bytes.count
            func skipWhitespace() {
                while i < count, bytes[i] == 32 || bytes[i] == 9 || bytes[i] == 10 || bytes[i] == 13 { i += 1 }
            }
            func readString() -> String? {
                guard i < count, bytes[i] == 34 else { return nil }
                i += 1
                let start = i
                var escaped = false
                while i < count {
                    let b = bytes[i]
                    if escaped { escaped = false; i += 1; continue }
                    if b == 92 { escaped = true; i += 1; continue }
                    if b == 34 {
                        let result = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[start..<i]), as: UTF8.self)
                        i += 1
                        return result
                    }
                    i += 1
                }
                return nil
            }
            while i < count {
                let b = bytes[i]
                if b == 123 || b == 91 { // '{' or '['
                    depth += 1; i += 1
                } else if b == 125 || b == 93 { // '}' or ']'
                    if b == 125 && depth == 2 && inPayload { inPayload = false }
                    depth = max(0, depth - 1); i += 1
                } else if b == 34 { // '"'
                    guard let key = readString() else { break }
                    if depth == 1 || (depth == 2 && inPayload) {
                        skipWhitespace()
                        if i < count, bytes[i] == 58 { // ':'
                            i += 1
                            skipWhitespace()
                            if depth == 1, key == "type", topLevel == nil, i < count, bytes[i] == 34 {
                                topLevel = readString()
                            } else if depth == 1, key == "payload", i < count, bytes[i] == 123 {
                                depth += 1; inPayload = true; i += 1
                            } else if depth == 2, inPayload, key == "type", payloadType == nil, i < count, bytes[i] == 34 {
                                payloadType = readString()
                            }
                        }
                    }
                } else {
                    i += 1
                }
                if topLevel != nil && payloadType != nil { break }
            }
            return (topLevel, payloadType)
        }
    }

    static func identity(connection: ProviderConnection, home: URL) -> SourceIdentity {
        SourceIdentity(connection: connection, scopes: [UsageScope(
            id: UsageScope.identity([connection.provider.rawValue, "machine", home.path]), kind: .machine, label: "This machine")])
    }
}
