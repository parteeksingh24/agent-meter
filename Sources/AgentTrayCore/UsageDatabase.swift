import Darwin
import Foundation
import GRDB
import os

/// The single writer for account bindings, current readings, and observation history.
public actor UsageDatabase {
    private static let logger = Logger(subsystem: AgentMeterStorage.bundleIdentifier, category: "storage")
    private let database: DatabaseQueue
    private let fileURL: URL?
    private var attemptedAutoVacuumConversion = false
    private var lastIncrementalVacuumAt: Date?
    private var readFailed = false {
        didSet { if readFailed != oldValue { storageRevision += 1 } }
    }
    private var writeFailed = false {
        didSet { if writeFailed != oldValue { storageRevision += 1 } }
    }
    private var storageRevision = 0
    var storageStatus: (failed: Bool, revision: Int) { (storageFailed, storageRevision) }

    // A successful read cannot establish that history writes have recovered
    public var storageFailed: Bool { readFailed || writeFailed }

    public init(url: URL? = nil) throws {
        try self.init(url: url, availableCapacity: nil)
    }

    init(url: URL?, availableCapacity: (@Sendable (URL) -> Int64?)?) throws {
        fileURL = url
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        var createdFreshFile = false
        do {
            if let url {
                let directory = url.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
                // Create missing database files at 0600 before SQLite opens them so journals and WAL sidecars inherit it
                let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
                if fd >= 0 {
                    let status = fchmod(fd, S_IRUSR | S_IWUSR)
                    let saved = errno
                    close(fd)
                    if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: saved) ?? .EIO) }
                    createdFreshFile = true
                } else if errno != EEXIST {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                database = try DatabaseQueue(path: url.path, configuration: configuration)
                if createdFreshFile {
                    try database.writeWithoutTransaction { db in
                        try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
                    }
                }
            } else {
                database = try DatabaseQueue(configuration: configuration)
            }
        } catch {
            Self.logStorageError(error, operation: "open")
            throw error
        }
        var migrator = DatabaseMigrator()
        migrator.registerMigration("usage-v1") { db in
            try db.execute(sql: """
                CREATE TABLE binding (connection TEXT PRIMARY KEY, payload BLOB NOT NULL);
                CREATE TABLE revision (id INTEGER PRIMARY KEY CHECK(id = 1), value INTEGER NOT NULL);
                INSERT INTO revision VALUES (1, 0);
                CREATE TABLE owner (provider TEXT NOT NULL, scope TEXT NOT NULL, source TEXT NOT NULL,
                    connection TEXT NOT NULL, PRIMARY KEY(provider, scope, source));
                CREATE TABLE source (connection TEXT NOT NULL, source TEXT NOT NULL, generation TEXT NOT NULL,
                    revision INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(connection, source));
                CREATE TABLE metric (key TEXT PRIMARY KEY, provider TEXT NOT NULL, scope TEXT NOT NULL,
                    source TEXT NOT NULL, revision INTEGER NOT NULL, payload BLOB NOT NULL);
                CREATE INDEX metric_scope ON metric(provider, scope);
                CREATE TABLE observation (key TEXT NOT NULL, attempt INTEGER NOT NULL, time DOUBLE NOT NULL,
                    reading BLOB, PRIMARY KEY(key, attempt));
                CREATE INDEX observation_time ON observation(key, time);
                CREATE INDEX observation_retention ON observation(time);
                CREATE TABLE series (key TEXT PRIMARY KEY, provider TEXT NOT NULL, scope TEXT NOT NULL,
                    source TEXT NOT NULL, payload BLOB NOT NULL);
                CREATE INDEX series_scope ON series(provider, scope);
                CREATE TABLE daily (series TEXT NOT NULL REFERENCES series(key), start DOUBLE NOT NULL,
                    revision INTEGER NOT NULL, complete INTEGER NOT NULL, payload BLOB NOT NULL,
                    PRIMARY KEY(series, start));
                """)
        }
        migrator.registerMigration("binding-sources-v1") { db in
            try db.execute(sql: """
                CREATE TABLE binding_source (connection TEXT NOT NULL, source TEXT NOT NULL,
                    PRIMARY KEY(connection, source));
                INSERT OR IGNORE INTO binding_source SELECT connection, source FROM source;
                INSERT OR IGNORE INTO binding_source SELECT connection, source FROM owner;
                """)
            for row in try Row.fetchAll(db, sql: "SELECT payload FROM binding") {
                guard let binding = try Self.knownBinding(row["payload"]) else { continue }
                let connection = binding.connection
                guard connection.provider == .codex, connection.title == "Codex",
                      connection.id.utf8.count == 64,
                      connection.id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      try String.fetchOne(db, sql: "SELECT source FROM binding_source WHERE connection = ? LIMIT 1",
                                          arguments: [connection.id]) == nil else { continue }
                let source: String
                // v1 native bindings had fixed labels; user display names were never stored here
                switch connection.subtitle {
                case "Account": source = "codex.account-usage.v1"
                case "This machine": source = "codex.local-transcripts.v1"
                default: continue
                }
                try db.execute(sql: "INSERT INTO binding_source VALUES (?, ?)", arguments: [connection.id, source])
            }
        }
        migrator.registerMigration("observation-keys-v1") { db in
            let beforeCount = try Int64.fetchOne(db, sql: "SELECT COUNT(*) FROM observation") ?? 0
            if beforeCount > 0, let url {
                let pages = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
                let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0
                let logicalBytes = pages * pageSize
                var freshURL = url
                freshURL.removeAllCachedResourceValues()
                let fileBytes = (try? freshURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                let requiredBytes = max(logicalBytes, fileBytes)
                let dir = url.deletingLastPathComponent()
                let available = availableCapacity?(dir) ?? Self.availableVolumeCapacity(at: dir)
                if requiredBytes > 0, (available ?? 0) < requiredBytes {
                    throw POSIXError(.ENOSPC)
                }
            }
            try db.execute(sql: """
                CREATE TABLE observation_key (
                    id INTEGER PRIMARY KEY,
                    key TEXT NOT NULL UNIQUE
                );
                CREATE TABLE sample (
                    keyID INTEGER NOT NULL REFERENCES observation_key(id),
                    attempt INTEGER NOT NULL,
                    time DOUBLE NOT NULL,
                    reading BLOB,
                    PRIMARY KEY(keyID, attempt)
                );
                INSERT INTO observation_key (key) SELECT DISTINCT key FROM observation;
                INSERT INTO sample (keyID, attempt, time, reading)
                    SELECT k.id, o.attempt, o.time, o.reading
                    FROM observation o
                    JOIN observation_key k ON k.key = o.key;
                """)
            let afterCount = try Int64.fetchOne(db, sql: "SELECT COUNT(*) FROM sample") ?? 0
            guard afterCount == beforeCount else { throw UsageError.invalidValue }
            try db.execute(sql: """
                DROP TABLE observation;
                CREATE INDEX observation_time ON sample(keyID, time, attempt);
                CREATE INDEX observation_retention ON sample(time);
                CREATE VIEW observation AS
                    SELECT k.key AS key, s.attempt AS attempt, s.time AS time, s.reading AS reading
                    FROM sample s
                    JOIN observation_key k ON k.id = s.keyID;
                CREATE TRIGGER observation_insert INSTEAD OF INSERT ON observation
                BEGIN
                    INSERT INTO observation_key (key) VALUES (NEW.key) ON CONFLICT(key) DO NOTHING;
                    INSERT INTO sample (keyID, attempt, time, reading)
                        VALUES ((SELECT id FROM observation_key WHERE key = NEW.key), NEW.attempt, NEW.time, NEW.reading);
                END;
                CREATE TRIGGER observation_delete INSTEAD OF DELETE ON observation
                BEGIN
                    DELETE FROM sample
                        WHERE keyID = (SELECT id FROM observation_key WHERE key = OLD.key)
                          AND attempt = OLD.attempt;
                END;
                """)
        }
        do {
            try migrator.migrate(database)
        } catch {
            Self.logStorageError(error, operation: "migrate")
            throw error
        }
    }

    private static func availableVolumeCapacity(at directory: URL) -> Int64? {
        var dir = directory
        dir.removeAllCachedResourceValues()
        let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
    }

    public func activeBinding(connectionID: String) throws -> ActiveBinding? {
        try storage("activeBinding", mode: .read) { db in
            try Self.fetchPayload(db, sql: "SELECT payload FROM binding WHERE connection = ?", arguments: [connectionID])
        }
    }

    /// Retires every connection of `sourceIDs` that isn't installed: the candidates, and any binding a run before this
    /// one saved
    func retireAccountConnections(sourceIDs: Set<String>, keeping installed: Set<String>, candidates: Set<String>) throws
        -> (retiredConnectionIDs: Set<String>, affectedRemainingConnectionIDs: Set<String>) {
        try storage("retireAccountConnections", mode: .write) { db in
            let sources = sourceIDs.sorted()
            let placeholders = databaseQuestionMarks(count: sources.count)
            let persisted = try String.fetchAll(db, sql: """
                SELECT connection FROM binding_source WHERE source IN (\(placeholders))
                """, arguments: StatementArguments(sources))
            let retired = candidates.union(persisted).subtracting(installed)
            var affected = Set<String>()
            for connection in retired {
                for owner in try Row.fetchAll(db, sql: """
                    SELECT provider, scope, source FROM owner WHERE connection = ? AND source IN (\(placeholders))
                    """, arguments: StatementArguments([connection] + sources)) {
                    let provider: String = owner["provider"]
                    let scope: String = owner["scope"]
                    let source: String = owner["source"]
                    for row in try Row.fetchAll(db, sql: """
                        SELECT binding.payload FROM binding
                        JOIN binding_source ON binding_source.connection = binding.connection
                        WHERE binding_source.source = ?
                        """, arguments: [source]) {
                        let binding: ActiveBinding = try Self.decode(row["payload"])
                        if installed.contains(binding.connection.id), binding.connection.provider.rawValue == provider,
                           binding.scopes.contains(where: { $0.id == scope }) {
                            affected.insert(binding.connection.id)
                        }
                    }
                }
            }
            for connection in retired {
                try db.execute(sql: "DELETE FROM source WHERE connection = ?", arguments: [connection])
                try db.execute(sql: "DELETE FROM owner WHERE connection = ?", arguments: [connection])
                try db.execute(sql: "DELETE FROM binding WHERE connection = ?", arguments: [connection])
                try db.execute(sql: "DELETE FROM binding_source WHERE connection = ?", arguments: [connection])
            }
            return (retired, affected)
        }
    }

    /// Explicit connection changes retain the previous account's scoped history
    @discardableResult
    public func setActiveBinding(connection: ProviderConnection, scopes: [UsageScope]) throws -> ActiveBinding {
        try changeBinding(connection: connection, scopes: scopes, expectation: .any)
    }

    /// Identity reads can suspend; only the generation they started from may be replaced
    @discardableResult
    public func setActiveBinding(connection: ProviderConnection, scopes: [UsageScope], replacing generation: UUID?) throws -> ActiveBinding {
        try changeBinding(connection: connection, scopes: scopes, expectation: .generation(generation))
    }

    func setActiveBinding(connection: ProviderConnection, scopes: [UsageScope], sourceID: String,
                          replacing generation: UUID?) throws -> ActiveBinding {
        guard !sourceID.isEmpty else { throw UsageError.invalidOwnership }
        return try changeBinding(connection: connection, scopes: scopes, expectation: .generation(generation), sourceID: sourceID)
    }

    private enum BindingExpectation { case any, generation(UUID?) }

    private func changeBinding(connection: ProviderConnection, scopes: [UsageScope], expectation: BindingExpectation,
                               sourceID: String? = nil) throws -> ActiveBinding {
        try Task.checkCancellation()
        guard !connection.id.isEmpty, scopes.allSatisfy({ !$0.id.isEmpty }),
              Set(scopes.map(\.id)).count == scopes.count else { throw UsageError.invalidOwnership }
        return try storage("changeBinding", mode: .write) { db in
            let old: ActiveBinding? = try Self.fetchPayload(db, sql: "SELECT payload FROM binding WHERE connection = ?", arguments: [connection.id])
            let unchanged = old?.connection.provider == connection.provider &&
                Set(old?.scopes.map(\.id) ?? []) == Set(scopes.map(\.id))
            if case .generation(let expected) = expectation, old?.generation != expected {
                guard unchanged, let old else { throw UsageError.obsoleteAttempt }
                if let sourceID {
                    try db.execute(sql: "INSERT OR IGNORE INTO binding_source VALUES (?, ?)", arguments: [connection.id, sourceID])
                }
                return old
            }
            let generation = unchanged ? (old?.generation ?? UUID()) : UUID()
            let binding = ActiveBinding(connection: connection, generation: generation, scopes: scopes)
            try db.execute(sql: "INSERT INTO binding VALUES (?, ?) ON CONFLICT(connection) DO UPDATE SET payload=excluded.payload",
                           arguments: [connection.id, try Self.encode(binding)])
            if !unchanged {
                try db.execute(sql: "DELETE FROM source WHERE connection = ?", arguments: [connection.id])
                try db.execute(sql: "DELETE FROM owner WHERE connection = ?", arguments: [connection.id])
            }
            if let sourceID {
                try db.execute(sql: "INSERT OR IGNORE INTO binding_source VALUES (?, ?)", arguments: [connection.id, sourceID])
            }
            return binding
        }
    }

    public func beginAttempt(binding: ActiveBinding, sourceID: String, now: Date) throws -> CollectionAttempt {
        try makeAttempt(binding: binding, sourceID: sourceID, now: now, purpose: .collection)
    }

    public func recordFailure(binding: ActiveBinding, sourceID: String, reason: SourceFailure, at now: Date) throws {
        let attempt = try makeAttempt(binding: binding, sourceID: sourceID, now: now, purpose: .failure)
        try apply(attempt, updates: [], failure: reason)
    }

    private enum AttemptPurpose { case collection, failure }

    private func makeAttempt(binding: ActiveBinding, sourceID: String, now: Date, purpose: AttemptPurpose) throws -> CollectionAttempt {
        try Task.checkCancellation()
        guard now.timeIntervalSince1970.isFinite else { throw UsageError.invalidValue }
        return try storage("makeAttempt", mode: .write) { db in
            try Self.checkBinding(db, binding)
            try db.execute(sql: "INSERT OR IGNORE INTO binding_source VALUES (?, ?)",
                           arguments: [binding.connection.id, sourceID])
            try db.execute(sql: "UPDATE revision SET value = value + 1 WHERE id = 1")
            let order = try Int64.fetchOne(db, sql: "SELECT value FROM revision WHERE id = 1")!
            if purpose == .collection {
                for scope in binding.scopes {
                    try db.execute(sql: "INSERT OR IGNORE INTO owner VALUES (?, ?, ?, ?)",
                                   arguments: [binding.connection.provider.rawValue, scope.id, sourceID, binding.connection.id])
                    let owner = try String.fetchOne(db, sql: "SELECT connection FROM owner WHERE provider = ? AND scope = ? AND source = ?",
                                                   arguments: [binding.connection.provider.rawValue, scope.id, sourceID])
                    if let owner, owner != binding.connection.id {
                        let status: SourceStatus? = try Self.fetchPayload(db, sql: "SELECT payload FROM source WHERE connection = ? AND source = ?",
                                                                        arguments: [owner, sourceID])
                        if status?.failure != nil {
                            try db.execute(sql: "UPDATE owner SET connection = ? WHERE provider = ? AND scope = ? AND source = ? AND connection = ?",
                                           arguments: [binding.connection.id, binding.connection.provider.rawValue, scope.id, sourceID, owner])
                            // Invalidate old tickets even if this connection later regains ownership
                            try db.execute(sql: "UPDATE source SET revision = ? WHERE connection = ? AND source = ?",
                                           arguments: [order, owner, sourceID])
                        }
                    }
                }
            }
            let owned = try Self.ownedScopes(db, binding: binding, sourceID: sourceID)
            return CollectionAttempt(binding: binding, sourceID: sourceID, order: order, startedAt: now, ownedScopeIDs: owned)
        }
    }

    /// Omitted metrics are unattempted. Only explicit unsupported updates remove a current capability.
    public func apply(_ attempt: CollectionAttempt, updates: [MetricUpdate], daily: [DailyBatch] = [], complete: [String] = [],
                      failure: SourceFailure? = nil, receivedAt: Date = Date()) throws {
        try Task.checkCancellation()
        guard receivedAt.timeIntervalSince1970.isFinite, attempt.startedAt <= receivedAt.addingTimeInterval(300) else { throw UsageError.invalidValue }
        try storage("apply", mode: .write) { db in
            try Self.checkBinding(db, attempt.binding)
            let connection = attempt.binding.connection
            let scopeIDs = Set(attempt.binding.scopes.map(\.id))
            let ownedScopeIDs = try Self.ownedScopes(db, binding: attempt.binding, sourceID: attempt.sourceID)
            guard ownedScopeIDs == attempt.ownedScopeIDs else { throw UsageError.obsoleteAttempt }
            let oldSource = try Row.fetchOne(db, sql: "SELECT revision, payload FROM source WHERE connection = ? AND source = ?",
                                            arguments: [connection.id, attempt.sourceID])
            if let revision: Int64 = oldSource?["revision"], revision >= attempt.order { throw UsageError.obsoleteAttempt }
            guard Set(updates.map(\.key)).count == updates.count else { throw UsageError.invalidOwnership }
            var effective = updates
            if let failure {
                guard updates.isEmpty, daily.isEmpty else { throw UsageError.invalidValue }
                for row in try Row.fetchAll(db, sql: "SELECT payload FROM metric WHERE provider = ? AND source = ?", arguments: [connection.provider.rawValue, attempt.sourceID]) {
                    let state: MetricState = try Self.decode(row["payload"])
                    if ownedScopeIDs.contains(state.key.scopeID), state.outcome != .unsupported {
                        effective.append(.unavailable(state.key, failure))
                    }
                }
            } else if !complete.isEmpty {
                let listed = Set(updates.map(\.key))
                for row in try Row.fetchAll(db, sql: "SELECT payload FROM metric WHERE provider = ? AND source = ?", arguments: [connection.provider.rawValue, attempt.sourceID]) {
                    let state: MetricState = try Self.decode(row["payload"])
                    if ownedScopeIDs.contains(state.key.scopeID), state.outcome != .unsupported, !listed.contains(state.key),
                       complete.contains(where: state.key.metric.hasPrefix) {
                        effective.append(.unsupported(state.key))
                    }
                }
            }
            for update in effective {
                let key = update.key
                guard key.provider == connection.provider, scopeIDs.contains(key.scopeID) else { throw UsageError.invalidOwnership }
                guard ownedScopeIDs.contains(key.scopeID) else { continue }
                let encodedKey = try Self.key(key)
                let old: MetricState? = try Self.fetchPayload(db, sql: "SELECT payload FROM metric WHERE key = ?", arguments: [encodedKey])
                guard old == nil || old?.sourceID == attempt.sourceID else { throw UsageError.invalidOwnership }
                let oldRevision = try Int64.fetchOne(db, sql: "SELECT revision FROM metric WHERE key = ?", arguments: [encodedKey]) ?? 0
                if oldRevision >= attempt.order { continue }
                let state: MetricState
                let observed: MetricReading?
                switch update {
                case .reported(let reading):
                    try Self.validate(reading, receivedAt: receivedAt)
                    state = MetricState(key: key, sourceID: attempt.sourceID, lastGood: reading, outcome: .reported, attemptedAt: attempt.startedAt)
                    observed = reading
                case .unavailable(_, let reason):
                    state = MetricState(key: key, sourceID: attempt.sourceID, lastGood: old?.lastGood, outcome: .unavailable(reason), attemptedAt: attempt.startedAt)
                    observed = nil
                case .unsupported:
                    state = MetricState(key: key, sourceID: attempt.sourceID, lastGood: old?.lastGood, outcome: .unsupported, attemptedAt: attempt.startedAt)
                    observed = nil
                }
                try db.execute(sql: """
                    INSERT INTO metric VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET
                    revision=excluded.revision, payload=excluded.payload
                    """, arguments: [encodedKey, key.provider.rawValue, key.scopeID, attempt.sourceID, attempt.order, try Self.encode(state)])
                try db.execute(sql: "INSERT INTO observation_key (key) VALUES (?) ON CONFLICT(key) DO NOTHING", arguments: [encodedKey])
                try db.execute(sql: """
                    INSERT INTO sample (keyID, attempt, time, reading)
                    VALUES ((SELECT id FROM observation_key WHERE key = ?), ?, ?, ?)
                    """, arguments: [encodedKey, attempt.order, attempt.startedAt.timeIntervalSince1970, try observed.map(Self.encode)])
            }
            var dailyKeys = Set<String>()
            for batch in daily {
                for record in batch.records {
                    let key = try Self.key(batch.series.key) + ":" + String(record.period.start.timeIntervalSince1970)
                    guard dailyKeys.insert(key).inserted else { throw UsageError.invalidValue }
                }
            }
            for batch in daily {
                let descriptor = batch.series
                guard descriptor.key.provider == connection.provider, scopeIDs.contains(descriptor.key.scopeID),
                      descriptor.scope.id == descriptor.key.scopeID, descriptor.sourceID == attempt.sourceID,
                      TimeZone(identifier: descriptor.key.timeZoneID) != nil else { throw UsageError.invalidOwnership }
                guard ownedScopeIDs.contains(descriptor.key.scopeID) else { continue }
                switch descriptor.key.metric {
                case .actualCost(let currency), .estimatedCost(let currency), .includedCost(let currency):
                    _ = try Money(amount: 0, currency: currency)
                default: break
                }
                let seriesKey = try Self.key(descriptor.key)
                let owner = try String.fetchOne(db, sql: "SELECT source FROM series WHERE key = ?", arguments: [seriesKey])
                guard owner == nil || owner == attempt.sourceID else { throw UsageError.invalidOwnership }
                try db.execute(sql: "INSERT INTO series VALUES (?, ?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET payload=excluded.payload",
                               arguments: [seriesKey, descriptor.key.provider.rawValue, descriptor.key.scopeID, descriptor.sourceID, try Self.encode(descriptor)])
                guard Set(batch.records.map { $0.period.start }).count == batch.records.count else { throw UsageError.invalidValue }
                for record in batch.records {
                    try Self.validate(record, series: descriptor, receivedAt: receivedAt)
                    let stored = DailyRecord(period: record.period, value: record.value,
                                             coverage: batch.scanComplete && record.period.end <= receivedAt ? record.coverage : .partial,
                                             pricing: record.pricing)
                    let complete = stored.coverage == .complete
                    try db.execute(sql: """
                        INSERT INTO daily VALUES (?, ?, ?, ?, ?) ON CONFLICT(series, start) DO UPDATE SET
                        revision=excluded.revision, complete=excluded.complete, payload=excluded.payload
                        WHERE excluded.revision > daily.revision AND (excluded.complete = 1 OR daily.complete = 0)
                        """, arguments: [seriesKey, record.period.start.timeIntervalSince1970, attempt.order, complete, try Self.encode(stored)])
                }
                if batch.scanComplete {
                    // When a source switches timezone (e.g. Grok moving to local days or the Mac changing timezone),
                    // replace the superseded timezone sibling only once a complete scan lands so last-good history survives failed reads
                    for row in try Row.fetchAll(db, sql: """
                        SELECT key, payload FROM series
                        WHERE provider = ? AND scope = ? AND source = ? AND key != ?
                        """, arguments: [descriptor.key.provider.rawValue, descriptor.key.scopeID, descriptor.sourceID, seriesKey]) {
                        let old: SeriesDescriptor = try Self.decode(row["payload"])
                        guard old.key.metric == descriptor.key.metric,
                              old.key.dataset == descriptor.key.dataset,
                              old.key.timeZoneID != descriptor.key.timeZoneID else { continue }
                        let oldKey: String = row["key"]
                        try db.execute(sql: "DELETE FROM daily WHERE series = ?", arguments: [oldKey])
                        try db.execute(sql: "DELETE FROM series WHERE key = ?", arguments: [oldKey])
                    }
                }
            }
            let previous: SourceStatus? = try oldSource.map { try Self.decode($0["payload"]) }
            let status = SourceStatus(sourceID: attempt.sourceID, attemptedAt: attempt.startedAt,
                                      lastSuccess: failure == nil ? attempt.startedAt : previous?.lastSuccess, failure: failure)
            try db.execute(sql: """
                INSERT INTO source VALUES (?, ?, ?, ?, ?) ON CONFLICT(connection, source) DO UPDATE SET
                generation=excluded.generation, revision=excluded.revision, payload=excluded.payload
                """, arguments: [connection.id, attempt.sourceID, attempt.binding.generation.uuidString, attempt.order, try Self.encode(status)])
            // Keep high-frequency observations for 90 days; daily provider history remains intact
            try db.execute(sql: "DELETE FROM sample WHERE time < ?", arguments: [attempt.startedAt.addingTimeInterval(-90 * 86_400).timeIntervalSince1970])
        }
    }

    /// Converts pre-existing mode-0 databases to incremental auto-vacuum (once per launch when disk space suffices)
    /// and periodically reclaims free pages. Failures log without marking storage reads or writes as failed
    @discardableResult
    func maintainStorage(now: Date = Date(), minimumFreelistPages: Int = 256, maxPagesToReclaim: Int = 128,
                         interval: TimeInterval = 3600, force: Bool = false) -> Bool {
        guard let fileURL else { return false }
        var didWork = false
        do {
            if !attemptedAutoVacuumConversion || force {
                // Record the attempt before the first throwing read so lock contention or a failed VACUUM
                // does not block the database actor on the next 15-second idle tick
                attemptedAutoVacuumConversion = true
                let info = try database.read { db -> (mode: Int, logicalBytes: Int64) in
                    let mode = try Int.fetchOne(db, sql: "PRAGMA auto_vacuum") ?? 0
                    let pages = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
                    let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0
                    return (mode, pages * pageSize)
                }
                if info.mode == 0 {
                    var freshURL = fileURL
                    freshURL.removeAllCachedResourceValues()
                    let fileBytes = (try? freshURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    let requiredBytes = max(info.logicalBytes, fileBytes)
                    let available = Self.availableVolumeCapacity(at: fileURL.deletingLastPathComponent()) ?? 0
                    if requiredBytes > 0, available >= requiredBytes * 2 {
                        try database.writeWithoutTransaction { db in
                            try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
                            try db.execute(sql: "VACUUM")
                        }
                        didWork = true
                    }
                } else if info.mode == 1 {
                    try database.writeWithoutTransaction { db in
                        try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
                    }
                    didWork = true
                }
            }
            let due = force || lastIncrementalVacuumAt.map { now.timeIntervalSince($0) >= interval } ?? true
            guard due else { return didWork }
            lastIncrementalVacuumAt = now
            let state = try database.read { db -> (mode: Int, freelist: Int) in
                let mode = try Int.fetchOne(db, sql: "PRAGMA auto_vacuum") ?? 0
                let freelist = try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
                return (mode, freelist)
            }
            if state.mode == 2, state.freelist >= minimumFreelistPages {
                try database.writeWithoutTransaction { db in
                    try db.execute(sql: "PRAGMA incremental_vacuum(\(maxPagesToReclaim))")
                }
                didWork = true
            }
        } catch {
            if !force { lastIncrementalVacuumAt = now }
            Self.logStorageError(error, operation: "maintain")
        }
        return didWork
    }

    public func snapshots() throws -> [ProviderSnapshot] {
        try storage("snapshots", mode: .read) { db in
            try Row.fetchAll(db, sql: "SELECT payload FROM binding ORDER BY connection").compactMap { row in
                guard let binding = try Self.knownBinding(row["payload"]) else { return nil }
                let collectors = Set(try String.fetchAll(db, sql: "SELECT source FROM binding_source WHERE connection = ?",
                                                         arguments: [binding.connection.id]))
                if !collectors.isEmpty, collectors.isSubset(of: Self.retiredSourceIDs) { return nil }
                let ids = binding.scopes.map(\.id)
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                let arguments = StatementArguments([binding.connection.provider.rawValue] + ids)
                let metrics: [MetricState] = try Row.fetchAll(db, sql: "SELECT payload FROM metric WHERE provider = ? AND scope IN (\(placeholders))", arguments: arguments).map { try Self.decode($0["payload"]) }
                let series: [SeriesDescriptor] = try Row.fetchAll(db, sql: "SELECT payload FROM series WHERE provider = ? AND scope IN (\(placeholders))", arguments: arguments).map { try Self.decode($0["payload"]) }
                let sources: [SourceStatus] = try Row.fetchAll(db, sql: "SELECT payload FROM source WHERE connection = ? AND generation = ?", arguments: [binding.connection.id, binding.generation.uuidString]).map { try Self.decode($0["payload"]) }
                return ProviderSnapshot(connection: binding.connection, scopes: binding.scopes,
                                        metrics: metrics.sorted { $0.key.metric < $1.key.metric },
                                        series: series, sources: sources)
            }
        }
    }

    /// Returns days in query order. Only records with matching day boundaries and time zones count.
    public func dailySeries(_ descriptor: SeriesDescriptor, query: DailyQuery) throws -> DailySeries {
        guard query.periods.allSatisfy({ $0.timeZoneID == descriptor.key.timeZoneID }) else { throw UsageError.invalidPeriod }
        guard let first = query.periods.first, let last = query.periods.last else { return DailySeries(descriptor: descriptor, days: []) }
        return try storage("dailySeries", mode: .read) { db in
            let rows = try Row.fetchCursor(db, sql: "SELECT start, payload FROM daily WHERE series = ? AND start BETWEEN ? AND ?",
                                           arguments: [try Self.key(descriptor.key), first.start.timeIntervalSince1970,
                                                       last.start.timeIntervalSince1970])
            var recorded: [Double: DailyRecord] = [:]
            while let row = try rows.next() {
                recorded[row["start"]] = try Self.decode(row["payload"])
            }
            return DailySeries(descriptor: descriptor, days: query.periods.map { period in
                guard let record = recorded[period.start.timeIntervalSince1970], record.period == period else {
                    return UsageDay(period: period, value: .missing)
                }
                if case .estimatedCost = descriptor.key.metric, let pricing = record.pricing, pricing.isUnpriced {
                    return UsageDay(period: period, value: .missing, pricing: pricing)
                }
                return UsageDay(period: period, value: .recorded(record.value, coverage: record.coverage), pricing: record.pricing)
            })
        }
    }

    public func quotaHistory(_ key: MetricKey, from: Date, through: Date, staleAfter: TimeInterval) throws -> [QuotaSample] {
        try storage("quotaHistory", mode: .read) { db in
            // `previous` is the last reading, so a failed poll between two readings leaves them in one segment
            var segment = 0; var previous: MetricReading?; var previousTime: Date?
            return try Row.fetchAll(db, sql: """
                SELECT s.time, s.reading
                FROM sample s
                JOIN observation_key k ON k.id = s.keyID
                WHERE k.key = ? AND s.time >= ? AND s.time <= ?
                ORDER BY s.time, s.attempt
                """, arguments: [try Self.key(key), from.timeIntervalSince1970, through.timeIntervalSince1970]).map { row in
                let time = Date(timeIntervalSince1970: row["time"])
                let data: Data? = row["reading"]
                guard let reading: MetricReading = try data.map(Self.decode) else {
                    return QuotaSample(attemptedAt: time, reading: nil, segment: segment)
                }
                var reset = false
                if case let .allowance(old)? = previous?.value, case let .allowance(new) = reading.value {
                    // Claude reports its reset as a relative interval, so consecutive samples drift by fractions of a
                    // second. A real reset moves the instant by a whole window, so only a moved minute counts
                    let moved: Bool
                    switch (old.resetsAt, new.resetsAt) {
                    case (nil, nil): moved = false
                    case let (a?, b?): moved = abs(a.timeIntervalSince(b)) > 60
                    default: moved = true
                    }
                    // Observed readings are whole points, so a one-point dip is treated as rounding; a reset drops much further
                    reset = moved || new.usedPercent < old.usedPercent - 1
                }
                if previous == nil || reset || previousTime.map({ time.timeIntervalSince($0) > staleAfter }) == true { segment += 1 }
                previous = reading; previousTime = time
                return QuotaSample(attemptedAt: time, reading: reading, segment: segment)
            }
        }
    }

    private enum StorageMode { case read, write }

    private func storage<T>(_ operation: String, mode: StorageMode, _ body: (Database) throws -> T) throws -> T {
        do {
            let result: T
            switch mode {
            case .read:
                result = try database.read(body)
                readFailed = false
            case .write:
                result = try database.write(body)
                writeFailed = false
            }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as UsageError {
            throw error
        } catch {
            switch mode {
            case .read: readFailed = true
            case .write: writeFailed = true
            }
            Self.logStorageError(error, operation: operation)
            throw error
        }
    }

    private static func logStorageError(_ error: Error, operation: String) {
        if let error = error as? DatabaseError {
            logger.error("\(operation, privacy: .public) failed: SQLite code \(error.resultCode.rawValue) extended code \(error.extendedResultCode.rawValue)")
        } else {
            logger.error("\(operation, privacy: .public) failed: non-SQLite error code \((error as NSError).code)")
        }
    }

    private static func checkBinding(_ db: Database, _ binding: ActiveBinding) throws {
        let active: ActiveBinding? = try fetchPayload(db, sql: "SELECT payload FROM binding WHERE connection = ?", arguments: [binding.connection.id])
        guard active?.generation == binding.generation else { throw UsageError.obsoleteAttempt }
    }
    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    private static func decode<T: Decodable>(_ data: Data) throws -> T { try JSONDecoder().decode(T.self, from: data) }

    /// Sources this build no longer runs, for a provider it still meters. A connection only they collected stays on disk
    /// as history and reads as absent, so a retired reading never stands in for a current one
    static let retiredSourceIDs: Set<String> = ["grok.billing.v1"]

    /// A binding for a provider this build no longer meters stays on disk as history and reads as absent. Every
    /// other query filters by provider, so these bindings are the only rows that would otherwise reach a decoder
    private static func knownBinding(_ data: Data) throws -> ActiveBinding? {
        struct Probe: Decodable {
            struct Connection: Decodable { let provider: String }
            let connection: Connection
        }
        let probe: Probe = try decode(data)
        guard MeterProvider(rawValue: probe.connection.provider) != nil else { return nil }
        return try decode(data)
    }
    private static func key<T: Encodable>(_ value: T) throws -> String { String(decoding: try encode(value), as: UTF8.self) }
    private static func fetchPayload<T: Decodable>(_ db: Database, sql: String, arguments: StatementArguments) throws -> T? {
        try Data.fetchOne(db, sql: sql, arguments: arguments).map(decode)
    }
    private static func ownedScopes(_ db: Database, binding: ActiveBinding, sourceID: String) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT scope FROM owner WHERE provider = ? AND source = ? AND connection = ?",
                                arguments: [binding.connection.provider.rawValue, sourceID, binding.connection.id]))
    }

    private static func validate(_ period: UsagePeriod?) throws {
        if let period {
            _ = try UsagePeriod(start: period.start, end: period.end, timeZoneID: period.timeZoneID)
        }
    }

    private static func validate(_ reading: MetricReading, receivedAt: Date) throws {
        // Providers can be slightly ahead of the local clock, but not indefinitely fresh
        guard reading.observedAt.timeIntervalSince1970.isFinite,
              reading.observedAt <= receivedAt.addingTimeInterval(300) else { throw UsageError.invalidValue }
        switch reading.value {
        case .allowance(let value):
            _ = try Allowance(usedPercent: value.usedPercent, resetsAt: value.resetsAt, windowMinutes: value.windowMinutes, period: value.period)
            if let reset = value.resetsAt, !reset.timeIntervalSince1970.isFinite { throw UsageError.invalidValue }
            try validate(value.period)
        case .money(let value, _, let period):
            _ = try Money(amount: value.amount, currency: value.currency)
            try validate(period)
        case .credits(let value):
            guard !value.isNaN, value >= 0 else { throw UsageError.invalidValue }
        case .count(let value, _, let period):
            guard value >= 0 else { throw UsageError.invalidValue }
            try validate(period)
        }
    }

    private static func validate(_ record: DailyRecord, series: SeriesDescriptor, receivedAt: Date) throws {
        guard record.period.timeZoneID == series.key.timeZoneID, !record.value.isNaN,
              record.period.start <= receivedAt else { throw UsageError.invalidPeriod }
        var calendar = Calendar(identifier: .gregorian)
        guard let zone = TimeZone(identifier: series.key.timeZoneID) else { throw UsageError.invalidPeriod }
        calendar.timeZone = zone
        guard try UsagePeriod.day(containing: record.period.start, in: calendar, timeZoneID: series.key.timeZoneID) == record.period else {
            throw UsageError.invalidPeriod
        }
        if series.key.metric.isCount {
            var original = record.value; var rounded = Decimal()
            NSDecimalRound(&rounded, &original, 0, .plain)
            guard record.value >= 0, record.value == rounded else { throw UsageError.invalidValue }
        }
        switch series.key.metric {
        case .actualCost(let currency), .estimatedCost(let currency), .includedCost(let currency):
            _ = try Money(amount: record.value, currency: currency)
        default: break
        }
        if let pricing = record.pricing {
            guard case .estimatedCost = series.key.metric, !pricing.pricedTokens.isNaN, !pricing.unpricedTokens.isNaN,
                  pricing.pricedTokens >= 0, pricing.unpricedTokens >= 0 else { throw UsageError.invalidValue }
        }
    }
}
