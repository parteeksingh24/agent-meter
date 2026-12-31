import Foundation
import Testing
@testable import AgentTrayCore

@Suite("Bounded HTTP and Grok local history")
struct HTTPUsageSourceTests {
    private let now = Date(timeIntervalSince1970: 1_791_331_200)
    private let account = UsageScope(id: "test-account", kind: .account, label: "Account")

    @Test("Grok's local source keeps its canonical id")
    func canonicalSourceIDs() {
        #expect(GrokLocalUsageSource().sourceID == "grok.local.v1")
    }

    @Test("Requests accept only pinned HTTPS hosts")
    func hostAllowlist() throws {
        try BoundedUsageHTTP.validate(URL(string: "https://\(syntheticHost)/feed.xml")!, allowedHosts: [syntheticHost])
        for endpoint in ["http://\(syntheticHost)", "https://\(syntheticHost).evil.example", "https://secret@\(syntheticHost)", "https://\(syntheticHost):444", "https://localhost"] {
            #expect(throws: SourceFailure.invalidResponse) { try BoundedUsageHTTP.validate(URL(string: endpoint)!, allowedHosts: [syntheticHost]) }
        }
    }

    @Test("The URLSession delegate rejects redirects")
    func rejectsRedirects() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "https://\(syntheticHost)/feed.xml")!)
        let task = session.dataTask(with: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: [:])!
        let delegate = RejectUsageRedirects()
        let result = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: URL(string: "https://other.example")!)) { continuation.resume(returning: $0) }
        }
        #expect(result == nil)
    }

    @Test("Invalid JSON is sanitized at the boundary")
    func invalidSchema() {
        #expect(throws: SourceFailure.invalidResponse) { try HTTPUsageSupport.decode(GrokRecordDTO.self, from: Data("not json".utf8)) }
    }

    @Test("HTTP streams stop on overflow before accepting the complete response")
    func boundedHTTPStream() async throws {
        let stream = SyntheticHTTPStream(chunks: 64)
        let request = SyntheticUsageProtocol.register(stream)
        defer { SyntheticUsageProtocol.remove(request) }
        await #expect(throws: SourceFailure.invalidResponse) {
            try await boundedFetch(request)
        }
        try await stream.waitForStop()
        #expect(stream.deliveredChunks >= 17)
        #expect(stream.deliveredChunks < 64)
        #expect(stream.stopped)
    }

    @Test("The exact 16 MiB HTTP boundary remains accepted")
    func exactHTTPBoundary() async throws {
        let stream = SyntheticHTTPStream(chunks: 16)
        let request = SyntheticUsageProtocol.register(stream)
        defer { SyntheticUsageProtocol.remove(request) }
        let data = try await boundedFetch(request)
        #expect(data.count == syntheticLimit)
    }

    @Test("The synthetic response gate releases accepted HTTP bodies")
    func acceptedHTTPResponseGate() async throws {
        let stream = SyntheticHTTPStream(chunks: 1, waitsForResponseAcceptance: true)
        let request = SyntheticUsageProtocol.register(stream)
        defer { SyntheticUsageProtocol.remove(request) }
        let data = try await fetchWithResponseGate(request, stream: stream)
        #expect(data.count == 1024 * 1024)
        #expect(stream.deliveredChunks == 1)
    }

    @Test("HTTP rejects oversized declared bodies without receiving their contents")
    func oversizedHTTPContentLength() async throws {
        for waitsForResponseAcceptance in [false, true] {
            let stream = SyntheticHTTPStream(chunks: 64, contentLength: syntheticLimit + 1,
                                             waitsForResponseAcceptance: waitsForResponseAcceptance)
            let request = SyntheticUsageProtocol.register(stream)
            defer { SyntheticUsageProtocol.remove(request) }
            await #expect(throws: SourceFailure.invalidResponse) {
                if waitsForResponseAcceptance {
                    try await fetchWithResponseGate(request, stream: stream)
                } else {
                    try await boundedFetch(request)
                }
            }
            try await stream.waitForStop()
            #expect(stream.stopped)
            if waitsForResponseAcceptance { #expect(stream.deliveredChunks == 0) }
        }
    }

    @Test(arguments: [401, 403, 302, 500])
    func httpStatusesRejectBodiesAndExposeOnlySanitizedFailures(_ status: Int) async throws {
        let expected: SourceFailure = switch status {
        case 401: .signedOut
        case 403: .permissionDenied
        case 302: .invalidResponse
        default: .unavailable
        }
        for waitsForResponseAcceptance in [false, true] {
            let stream = SyntheticHTTPStream(chunks: 64, status: status, waitsForResponseAcceptance: waitsForResponseAcceptance)
            let request = SyntheticUsageProtocol.register(stream)
            defer { SyntheticUsageProtocol.remove(request) }
            await #expect(throws: expected) {
                if waitsForResponseAcceptance {
                    try await fetchWithResponseGate(request, stream: stream)
                } else {
                    try await boundedFetch(request)
                }
            }
            try await stream.waitForStop()
            #expect(stream.stopped)
            if waitsForResponseAcceptance { #expect(stream.deliveredChunks == 0) }
        }
    }

    @Test("Cancellation stops an active HTTP stream and remains cancellation at the client boundary")
    func cancelsHTTPStream() async throws {
        let stream = SyntheticHTTPStream(chunks: 64)
        let request = SyntheticUsageProtocol.register(stream)
        defer { SyntheticUsageProtocol.remove(request) }
        let task = Task {
            try await boundedFetch(request)
        }
        for _ in 0..<100 {
            if stream.deliveredChunks > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(stream.deliveredChunks > 0)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await stream.waitForStop()
        #expect(stream.stopped)
        #expect(stream.deliveredChunks < 64)
    }

    @Test("Cancellation before HTTP startup does not start the transport")
    func cancelsHTTPBeforeStartup() async throws {
        let stream = SyntheticHTTPStream(chunks: 64)
        let request = SyntheticUsageProtocol.register(stream)
        defer { SyntheticUsageProtocol.remove(request) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await boundedFetch(request)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(stream.deliveredChunks == 0)
    }

    @Test("The bounded receiver rejects redirects before following credential requests")
    func boundedReceiverRejectsRedirects() async throws {
        let receiver = BoundedUsageResponse(maximumResponseBytes: syntheticLimit)
        let session = URLSession(configuration: syntheticHTTPConfiguration(), delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "https://\(syntheticHost)/feed.xml")!)
        let task = session.dataTask(with: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: [:])!
        let result = await withCheckedContinuation { continuation in
            receiver.urlSession(session, task: task, willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: URL(string: "https://other.example")!)) { continuation.resume(returning: $0) }
        }
        #expect(result == nil)
    }

    @Test("Sessions have no persistent cookies, cache, or credential store")
    func isolatedHTTPConfiguration() {
        let configuration = BoundedUsageHTTP.configuration(requestTimeout: 8, resourceTimeout: 12)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.timeoutIntervalForRequest == 8)
        #expect(configuration.timeoutIntervalForResource == 12)
    }

    @Test("Shared HTTP transport keeps a caller's host, timeouts, and 1 MiB receive cap")
    func sharedProfileTransport() async throws {
        let configuration = BoundedUsageHTTP.configuration(requestTimeout: 15, resourceTimeout: 20)
        configuration.protocolClasses = [SyntheticUsageProtocol.self]
        #expect(configuration.timeoutIntervalForRequest == 15)
        #expect(configuration.timeoutIntervalForResource == 20)
        for chunks in [1, 64] {
            let stream = SyntheticHTTPStream(chunks: chunks)
            let request = SyntheticUsageProtocol.register(stream, host: "status.claude.com")
            defer { SyntheticUsageProtocol.remove(request) }
            #expect(throws: SourceFailure.invalidResponse) { try BoundedUsageHTTP.validate(request.url!, allowedHosts: [syntheticHost]) }
            if chunks == 1 {
                let data = try await BoundedUsageHTTP.fetch(request, allowedHosts: ["status.claude.com"],
                    maximumResponseBytes: 1_024 * 1_024, configuration: configuration)
                #expect(data.count == 1_024 * 1_024)
            } else {
                await #expect(throws: SourceFailure.invalidResponse) {
                    try await BoundedUsageHTTP.fetch(request, allowedHosts: ["status.claude.com"],
                        maximumResponseBytes: 1_024 * 1_024, configuration: configuration)
                }
                try await stream.waitForStop()
                #expect(stream.deliveredChunks >= 2 && stream.deliveredChunks < 64)
            }
        }
    }

    @Test("Grok inclusive token accounting counts cache and reasoning only once")
    func grokInclusiveTokens() throws {
        let row = try grokRecord(session: "session", prompt: "prompt")
        #expect(row.tokens == 120)
        let batches = try GrokLocalUsageSource.daily(records: [row], scope: account, sourceID: "local", start: now.addingTimeInterval(-86400 * 30), end: now, scanComplete: true)
        #expect(batches[0].records.first?.value == 120)
        #expect(batches[1].records.first?.value == Decimal(string: "1.25"))
        #expect(batches[1].series.key.metric == .estimatedCost(currency: "USD"))
        #expect(batches.allSatisfy { $0.records.allSatisfy { $0.coverage == .partial } })
    }

    @Test("Grok resumes and forked copies do not duplicate completed turns")
    func grokDeduplication() throws {
        let a = try grokRecord(session: "session", prompt: "prompt")
        let copied = try grokRecord(session: "fork", prompt: "prompt")
        let differentPrompt = try grokRecord(session: "session", prompt: "another")
        let batches = try GrokLocalUsageSource.daily(records: [a, a, copied, differentPrompt], scope: account, sourceID: "local", start: now.addingTimeInterval(-30 * 86400), end: now, scanComplete: true)
        #expect(batches[0].records.first?.value == 240)
        #expect(batches[1].records.first?.value == Decimal(string: "2.5"))
        #expect(batches[0].scanComplete)
    }

    @Test("Grok forks of a turn without a prompt id count once")
    func grokPromptlessFork() throws {
        func promptless(_ session: String, input: Int = 100) throws -> GrokCompletedRecord {
            let dto = try decode(GrokRecordDTO.self, "{\"timestamp\":1791244800,\"params\":{\"sessionId\":\"\(session)\",\"_meta\":{\"agentTimestampMs\":1791244800000},\"update\":{\"sessionUpdate\":\"turn_completed\",\"usage\":{\"inputTokens\":\(input),\"outputTokens\":20,\"costUsdTicks\":12500000000}}}}")
            return try #require(try dto.completed(fallbackSession: session, occurrence: 3))
        }
        let batches = try GrokLocalUsageSource.daily(records: [promptless("parent"), promptless("fork"), promptless("other", input: 200)],
            scope: account, sourceID: "grok", start: now.addingTimeInterval(-30 * 86400), end: now, scanComplete: true)
        #expect(batches[0].records.map(\.value) == [340])
        #expect(batches[1].records.map(\.value) == [2.5])
    }

    @Test("Grok restarted prompt IDs with distinct event IDs count independently instead of failing the scan")
    func grokRestartedPromptIDs() throws {
        let first = try decode(GrokRecordDTO.self, #"{"timestamp":1791244800,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791244800000,"eventId":"evt-1"},"update":{"sessionUpdate":"turn_completed","prompt_id":"t3-xai-prompt-1","usage":{"inputTokens":100,"outputTokens":20,"costUsdTicks":10000000000}}}}"#)
        let second = try decode(GrokRecordDTO.self, #"{"timestamp":1791246600,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791246600000,"eventId":"evt-2"},"update":{"sessionUpdate":"turn_completed","prompt_id":"t3-xai-prompt-1","usage":{"inputTokens":200,"outputTokens":40,"costUsdTicks":20000000000}}}}"#)
        let a = try #require(try first.completed(fallbackSession: "s1", occurrence: 0))
        let b = try #require(try second.completed(fallbackSession: "s1", occurrence: 1))
        let batches = try GrokLocalUsageSource.daily(records: [a, b], scope: account, sourceID: "local", start: now.addingTimeInterval(-30 * 86400), end: now, scanComplete: true)
        #expect(batches.allSatisfy { $0.scanComplete })
        #expect(batches[0].records.first?.value == 360)
        #expect(batches[1].records.first?.value == 3)
    }

    @Test("Grok conflicting resumed turn data cannot replace complete history")
    func grokConflictingRecords() throws {
        let a = try grokRecord(session: "session", prompt: "prompt")
        let b = try grokRecord(session: "session", prompt: "prompt", input: 101)
        let batches = try GrokLocalUsageSource.daily(records: [a, b], scope: account, sourceID: "local", start: now.addingTimeInterval(-30 * 86400), end: now, scanComplete: true)
        #expect(batches.allSatisfy { !$0.scanComplete })
    }

    @Test("Grok absent token metadata remains missing while known cost survives")
    func grokMissingTokenFields() throws {
        let dto = try decode(GrokRecordDTO.self, #"{"timestamp":1791244800,"params":{"sessionId":"s","update":{"sessionUpdate":"turn_completed","prompt_id":"p","usage":{"inputTokens":0,"costUsdTicks":0}}}}"#)
        let row = try #require(try dto.completed(fallbackSession: "s", occurrence: 0))
        #expect(row.tokens == nil)
        let batches = try GrokLocalUsageSource.daily(records: [row], scope: account, sourceID: "local", start: now.addingTimeInterval(-30 * 86400), end: now, scanComplete: true)
        #expect(batches[0].records.isEmpty)
        #expect(batches[1].records.first?.value == 0)
    }

    @Test("Grok completed turns without usage metadata are missing records, not corrupt scans")
    func grokMissingUsageRecord() throws {
        let dto = try decode(GrokRecordDTO.self, #"{"timestamp":1791244800,"params":{"update":{"sessionUpdate":"turn_completed"}}}"#)
        #expect(try dto.completed(fallbackSession: "session", occurrence: 0) == nil)
    }

    @Test("Grok rejects negative counts and cache counts exceeding inclusive input")
    func grokInvalidTokens() throws {
        #expect(throws: SourceFailure.invalidResponse) { try grokRecord(session: "s", prompt: "p", input: -1) }
        #expect(throws: SourceFailure.invalidResponse) { try grokRecord(session: "s", prompt: "p", input: 2) }
    }

    @Test("Grok local source uses an independent machine connection and scope")
    func grokMachineIdentity() async throws {
        let source = GrokLocalUsageSource(environment: [:], homeDirectory: URL(fileURLWithPath: "/synthetic"), machineID: "machine")
        let identity = try await source.resolveIdentity()
        #expect(identity.connection.id == "grok-local")
        #expect(identity.scopes.first?.kind == .machine)
        #expect(identity.scopes.first?.id.count == 64)
        #expect(identity.scopes.first?.label == "This machine")
    }

    @Test("Grok local source caches unchanged session files and invalidates on append or replacement")
    func grokLocalSessionCaching() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionDir = root.appendingPathComponent("sessions/s1")
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let updatesFile = sessionDir.appendingPathComponent("updates.jsonl")
        let turn1 = #"{"timestamp":1791244800,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791244800000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"inputTokens":100,"outputTokens":20,"cachedReadTokens":30,"cacheCreationTokens":10,"reasoningTokens":5,"costUsdTicks":12500000000}}}}"#
        let turn2 = #"{"timestamp":1791245100,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791245100000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p2","usage":{"inputTokens":200,"outputTokens":40,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":25000000000}}}}"#
        try Data((turn1 + "\n").utf8).write(to: updatesFile)

        let source = GrokLocalUsageSource(environment: ["GROK_HOME": root.path], homeDirectory: root, timeZoneID: "UTC", machineID: "machine")
        let identity = try await source.resolveIdentity()
        let now = Date(timeIntervalSince1970: 1_791_250_000)

        let first = try await source.collect(identity: identity, now: now)
        let second = try await source.collect(identity: identity, now: now)
        #expect(first.updates.isEmpty)
        #expect(second.updates.isEmpty)
        let tokens1 = first.daily.first(where: { $0.series.key.metric == .tokens(.inputOutputIncludingCache) })?.records.first?.value
        let tokens2 = second.daily.first(where: { $0.series.key.metric == .tokens(.inputOutputIncludingCache) })?.records.first?.value
        #expect(tokens1 == Decimal(120))
        #expect(tokens2 == Decimal(120))

        // Unreadable mode with unchanged inode/size/mtime proves the cached result is reused without re-reading
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: updatesFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: updatesFile.path) }
        let cached = try await source.collect(identity: identity, now: now)
        #expect(cached.updates.isEmpty)
        let tokensCached = cached.daily.first(where: { $0.series.key.metric == .tokens(.inputOutputIncludingCache) })?.records.first?.value
        #expect(tokensCached == Decimal(120))

        // Append a second turn with a newer mtime -> invalidates cache and sums both turns
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: updatesFile.path)
        try Data((turn1 + "\n" + turn2 + "\n").utf8).write(to: updatesFile)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_791_246_000)], ofItemAtPath: updatesFile.path)
        let appended = try await source.collect(identity: identity, now: now)
        #expect(appended.updates.isEmpty)
        let tokensAppended = appended.daily.first(where: { $0.series.key.metric == .tokens(.inputOutputIncludingCache) })?.records.first?.value
        #expect(tokensAppended == Decimal(360))

        // Atomically replace file with equal-size content and identical mtime -> inode change invalidates cache
        let preservedMtime = Date(timeIntervalSince1970: 1_791_247_000)
        let turn3a = #"{"timestamp":1791244800,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791244800000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p3","usage":{"inputTokens":500,"outputTokens":50,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":5000000000}}}}"#
        let turn3b = #"{"timestamp":1791244800,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791244800000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p4","usage":{"inputTokens":700,"outputTokens":50,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":5000000000}}}}"#
        #expect(turn3a.utf8.count == turn3b.utf8.count)
        try Data((turn3a + "\n").utf8).write(to: updatesFile)
        try FileManager.default.setAttributes([.modificationDate: preservedMtime], ofItemAtPath: updatesFile.path)
        let firstReplaced = try await source.collect(identity: identity, now: now)
        #expect(firstReplaced.updates.isEmpty)
        let tokens3a = firstReplaced.daily.first(where: { $0.series.key.metric == .tokens(.inputOutputIncludingCache) })?.records.first?.value
        #expect(tokens3a == Decimal(550))

        let staging = sessionDir.appendingPathComponent("updates.jsonl.tmp")
        try Data((turn3b + "\n").utf8).write(to: staging)
        try FileManager.default.setAttributes([.modificationDate: preservedMtime], ofItemAtPath: staging.path)
        _ = try FileManager.default.replaceItemAt(updatesFile, withItemAt: staging)
        let replaced = try await source.collect(identity: identity, now: now)
        #expect(replaced.updates.isEmpty)
        let tokensReplaced = replaced.daily.first(where: { $0.series.key.metric == .tokens(.inputOutputIncludingCache) })?.records.first?.value
        #expect(tokensReplaced == Decimal(750))
    }

    @Test("Incomplete or cached-failed Grok scans withhold daily replacements so stored totals do not drop")
    func grokIncompleteScanPreservesPersistedTotals() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let s1 = root.appendingPathComponent("sessions/s1")
        let s2 = root.appendingPathComponent("sessions/s2")
        try FileManager.default.createDirectory(at: s1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: s2, withIntermediateDirectories: true)
        let f1 = s1.appendingPathComponent("updates.jsonl")
        let f2 = s2.appendingPathComponent("updates.jsonl")
        let turn1 = #"{"timestamp":1791244800,"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1791244800000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"inputTokens":100,"outputTokens":20,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":10000000000}}}}"#
        let turn2 = #"{"timestamp":1791245100,"params":{"sessionId":"s2","_meta":{"agentTimestampMs":1791245100000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p2","usage":{"inputTokens":200,"outputTokens":40,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":20000000000}}}}"#
        let turn2Recovered = #"{"timestamp":1791245400,"params":{"sessionId":"s2","_meta":{"agentTimestampMs":1791245400000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p3","usage":{"inputTokens":300,"outputTokens":60,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":30000000000}}}}"#
        try Data((turn1 + "\n").utf8).write(to: f1)
        try Data((turn2 + "\n").utf8).write(to: f2)

        let source = GrokLocalUsageSource(environment: ["GROK_HOME": root.path], homeDirectory: root, timeZoneID: "UTC", machineID: "machine")
        let identity = try await source.resolveIdentity()
        let database = try UsageDatabase()
        let binding = try await database.setActiveBinding(connection: source.connection, scopes: identity.scopes)
        let now = Date(timeIntervalSince1970: 1_791_250_000)

        // 1. Successful two-file collection stores 360 tokens
        let ok = try await source.collect(identity: identity, now: now)
        #expect(ok.updates.isEmpty)
        let tokenSeries = try #require(ok.daily.first { $0.series.key.metric == .tokens(.inputOutputIncludingCache) }?.series)
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: source.sourceID, now: now), updates: ok.updates, daily: ok.daily, receivedAt: now)
        let query = try DailyQuery(endDay: now, range: .seven, timeZoneID: "UTC")
        #expect(try await database.dailySeries(tokenSeries, query: query).days.last?.value == .recorded(360, coverage: .partial))

        // 2. Corrupt file 2 -> scan is incomplete; daily replacements are withheld so stored 360 stays intact
        try Data("{\"params\":{\"update\":{\"sessionUpdate\":\"turn_completed\"}}broken\n".utf8).write(to: f2)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: f2.path)
        let failed = try await source.collect(identity: identity, now: now.addingTimeInterval(60))
        #expect(failed.daily.isEmpty)
        #expect(!failed.updates.isEmpty)
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: source.sourceID, now: now.addingTimeInterval(60)),
                                 updates: failed.updates, daily: failed.daily, receivedAt: now.addingTimeInterval(60))
        #expect(try await database.dailySeries(tokenSeries, query: query).days.last?.value == .recorded(360, coverage: .partial))

        // 3. Cached failure hit on subsequent poll also withholds daily replacements
        let cachedFailed = try await source.collect(identity: identity, now: now.addingTimeInterval(120))
        #expect(cachedFailed.daily.isEmpty)
        #expect(!cachedFailed.updates.isEmpty)
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: source.sourceID, now: now.addingTimeInterval(120)),
                                 updates: cachedFailed.updates, daily: cachedFailed.daily, receivedAt: now.addingTimeInterval(120))
        #expect(try await database.dailySeries(tokenSeries, query: query).days.last?.value == .recorded(360, coverage: .partial))

        // 4. Recovery replaces file 2 with valid data -> stored total updates to 120 + 360 = 480
        try Data((turn2Recovered + "\n").utf8).write(to: f2)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(180)], ofItemAtPath: f2.path)
        let recovered = try await source.collect(identity: identity, now: now.addingTimeInterval(180))
        #expect(recovered.updates.isEmpty)
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: source.sourceID, now: now.addingTimeInterval(180)),
                                 updates: recovered.updates, daily: recovered.daily, receivedAt: now.addingTimeInterval(180))
        #expect(try await database.dailySeries(tokenSeries, query: query).days.last?.value == .recorded(480, coverage: .partial))
    }

    @Test("Grok local history buckets into local and DST days and replaces a prior UTC series once a complete scan lands")
    func grokLocalTimezoneAndReplacement() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let s1 = root.appendingPathComponent("sessions/s1")
        try FileManager.default.createDirectory(at: s1, withIntermediateDirectories: true)
        let f1 = s1.appendingPathComponent("updates.jsonl")
        // 2026-10-06T03:30:00Z is 2026-10-05 20:30 PDT in America/Los_Angeles
        let lateEvening = 1_791_257_400
        let turn = #"{"timestamp":\#(lateEvening),"params":{"sessionId":"s1","_meta":{"agentTimestampMs":\#(lateEvening * 1000)},"update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"inputTokens":100,"outputTokens":20,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":12500000000}}}}"#
        try Data((turn + "\n").utf8).write(to: f1)

        let database = try UsageDatabase()
        let utcSource = GrokLocalUsageSource(environment: ["GROK_HOME": root.path], homeDirectory: root, timeZoneID: "UTC", machineID: "machine")
        let localSource = GrokLocalUsageSource(environment: ["GROK_HOME": root.path], homeDirectory: root, timeZoneID: "America/Los_Angeles", machineID: "machine")
        let identity = try await localSource.resolveIdentity()
        let binding = try await database.setActiveBinding(connection: localSource.connection, scopes: identity.scopes)
        let now = Date(timeIntervalSince1970: Double(lateEvening + 300))

        // Seed the prior UTC series
        let utcRead = try await utcSource.collect(identity: identity, now: now)
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: utcSource.sourceID, now: now),
                                 updates: utcRead.updates, daily: utcRead.daily, receivedAt: now)
        #expect(Set(try await database.snapshots().flatMap(\.series).map(\.key.timeZoneID)) == ["UTC"])

        // An incomplete local scan keeps the old UTC series intact
        let incompleteBatches = utcRead.daily.map {
            DailyBatch(series: SeriesDescriptor(key: SeriesKey(provider: .grok, scopeID: identity.scopes[0].id, metric: $0.series.key.metric,
                                                               dataset: $0.series.key.dataset, timeZoneID: "America/Los_Angeles"),
                                                scope: $0.series.scope, sourceID: $0.series.sourceID, title: $0.series.title),
                       records: [], scanComplete: false)
        }
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: localSource.sourceID, now: now.addingTimeInterval(60)),
                                 updates: [], daily: incompleteBatches, receivedAt: now.addingTimeInterval(60))
        #expect(Set(try await database.snapshots().flatMap(\.series).map(\.key.timeZoneID)) == ["UTC", "America/Los_Angeles"])

        // A complete local scan replaces the superseded UTC sibling and buckets into Oct 5 PDT (not Oct 6 UTC)
        let localRead = try await localSource.collect(identity: identity, now: now.addingTimeInterval(120))
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: localSource.sourceID, now: now.addingTimeInterval(120)),
                                 updates: localRead.updates, daily: localRead.daily, receivedAt: now.addingTimeInterval(120))
        let storedSeries = try await database.snapshots().flatMap(\.series)
        #expect(Set(storedSeries.map(\.key.timeZoneID)) == ["America/Los_Angeles"])
        let localTokenSeries = try #require(storedSeries.first { $0.key.metric == .tokens(.inputOutputIncludingCache) })
        let localDays = try await database.dailySeries(localTokenSeries, query: DailyQuery(endDay: now, range: .seven, timeZoneID: "America/Los_Angeles")).days
        let recorded = try #require(localDays.first { if case .recorded(120, _) = $0.value { true } else { false } })
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        #expect(pacific.component(.day, from: recorded.period.start) == 5)

        // A DST spring-forward day in America/Santiago (2026-09-06, 23h long) buckets and validates cleanly
        let santiago = try #require(TimeZone(identifier: "America/Santiago"))
        var chileCal = Calendar(identifier: .gregorian)
        chileCal.timeZone = santiago
        let dstNoon = try #require(chileCal.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12)))
        let dstEpoch = Int(dstNoon.timeIntervalSince1970)
        let dstDTO = try decode(GrokRecordDTO.self, #"{"timestamp":\#(dstEpoch),"params":{"sessionId":"s-dst","_meta":{"agentTimestampMs":\#(dstEpoch * 1000)},"update":{"sessionUpdate":"turn_completed","prompt_id":"p-dst","usage":{"inputTokens":50,"outputTokens":10,"costUsdTicks":5000000000}}}}"#)
        let dstRow = try #require(try dstDTO.completed(fallbackSession: "s-dst", occurrence: 0))
        let dstBatches = try GrokLocalUsageSource.daily(records: [dstRow], scope: identity.scopes[0], sourceID: localSource.sourceID,
                                                        start: dstNoon.addingTimeInterval(-86_400), end: dstNoon.addingTimeInterval(3_600),
                                                        timeZoneID: "America/Santiago", scanComplete: true)
        let dstDay = try #require(dstBatches[0].records.first?.period)
        #expect(dstDay.end.timeIntervalSince(dstDay.start) == 23 * 3_600)
        try await database.apply(try await database.beginAttempt(binding: binding, sourceID: localSource.sourceID, now: dstNoon.addingTimeInterval(3_600)),
                                 updates: [], daily: dstBatches, receivedAt: dstNoon.addingTimeInterval(3_600))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T { try HTTPUsageSupport.decode(type, from: Data(json.utf8)) }
    private func reportedCount(_ updates: [MetricUpdate]) -> Int { updates.filter { if case .reported = $0 { return true }; return false }.count }
    private func grokRecord(session: String, prompt: String, input: Int = 100) throws -> GrokCompletedRecord {
        let dto = try decode(GrokRecordDTO.self, "{\"timestamp\":1791244800,\"params\":{\"sessionId\":\"\(session)\",\"_meta\":{\"agentTimestampMs\":1791244800000},\"update\":{\"sessionUpdate\":\"turn_completed\",\"prompt_id\":\"\(prompt)\",\"usage\":{\"inputTokens\":\(input),\"outputTokens\":20,\"cachedReadTokens\":30,\"cacheCreationTokens\":10,\"reasoningTokens\":5,\"costUsdTicks\":12500000000}}}}")
        return try #require(try dto.completed(fallbackSession: session, occurrence: 0))
    }
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("http-collector-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private actor ReplyQueue {
    enum Reply { case data(String), failure(SourceFailure) }
    var replies: [Reply]
    var requests: [URLRequest] = []
    init(_ replies: [Reply]) { self.replies = replies }
    func fetch(_ request: URLRequest) throws -> Data {
        requests.append(request)
        guard !replies.isEmpty else { throw SourceFailure.invalidResponse }
        switch replies.removeFirst() {
        case .data(let json): return Data(json.utf8)
        case .failure(let failure): throw failure
        }
    }
}

private let syntheticHost = "status.x.ai"
private let syntheticLimit = 16 * 1_024 * 1_024

private func boundedFetch(_ request: URLRequest) async throws -> Data {
    try await BoundedUsageHTTP.fetch(request, allowedHosts: [syntheticHost], maximumResponseBytes: syntheticLimit,
                                     configuration: syntheticHTTPConfiguration())
}

private func syntheticHTTPConfiguration() -> URLSessionConfiguration {
    let configuration = BoundedUsageHTTP.configuration(requestTimeout: 8, resourceTimeout: 12)
    configuration.protocolClasses = [SyntheticUsageProtocol.self]
    return configuration
}

// URLProtocol has no response-disposition callback, so this delegate gates body delivery on the real receiver's decision
private func fetchWithResponseGate(_ request: URLRequest, stream: SyntheticHTTPStream,
                                   receiver: BoundedUsageResponse = BoundedUsageResponse(maximumResponseBytes: syntheticLimit)) async throws -> Data {
    let delegate = SyntheticResponseGate(receiver: receiver, stream: stream)
    let session = URLSession(configuration: syntheticHTTPConfiguration(), delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let response: BoundedUsageHTTP.ConditionalResponse = try await withCheckedThrowingContinuation { continuation in
        receiver.start(request, session: session, continuation: continuation)
    }
    guard case .ok(let data, _) = response else { throw SourceFailure.invalidResponse }
    return data
}

private final class SyntheticResponseGate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let receiver: BoundedUsageResponse
    private let stream: SyntheticHTTPStream

    init(receiver: BoundedUsageResponse, stream: SyntheticHTTPStream) {
        self.receiver = receiver
        self.stream = stream
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        receiver.urlSession(session, dataTask: dataTask, didReceive: response) { [stream] disposition in
            completionHandler(disposition)
            if disposition == .allow { stream.acceptResponse() }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        receiver.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        receiver.urlSession(session, task: task, didCompleteWithError: error)
    }
}

private final class SyntheticHTTPStream: @unchecked Sendable {
    let chunks: Int
    let status: Int
    let contentLength: Int?
    let waitsForResponseAcceptance: Bool
    private let lock = NSLock()
    private var count = 0
    private var isStopped = false
    private var pendingBody: (@Sendable () -> Void)?
    var deliveredChunks: Int { lock.lock(); defer { lock.unlock() }; return count }
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return isStopped }

    init(chunks: Int, status: Int = 200, contentLength: Int? = nil, waitsForResponseAcceptance: Bool = false) {
        self.chunks = chunks; self.status = status; self.contentLength = contentLength
        self.waitsForResponseAcceptance = waitsForResponseAcceptance
    }
    func prepareBody(_ delivery: @escaping @Sendable () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !isStopped else { return }
        pendingBody = delivery
    }
    func acceptResponse() {
        lock.lock()
        let delivery = pendingBody
        pendingBody = nil
        lock.unlock()
        delivery?()
    }
    func deliver() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !isStopped, count < chunks else { return false }
        count += 1
        return true
    }
    func stop() { lock.lock(); isStopped = true; pendingBody = nil; lock.unlock() }
    func waitForStop() async throws {
        for _ in 0..<100 {
            if stopped { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The synthetic HTTP transport did not stop")
    }
}

private final class SyntheticHTTPRegistry: @unchecked Sendable {
    let lock = NSLock()
    var streams: [URL: SyntheticHTTPStream] = [:]
}

private final class SyntheticUsageProtocol: URLProtocol, @unchecked Sendable {
    private static let registry = SyntheticHTTPRegistry()
    private let queue = DispatchQueue(label: "synthetic-http-stream")
    private let chunk = Data(repeating: 0x61, count: 1024 * 1024)

    static func register(_ stream: SyntheticHTTPStream, host: String = syntheticHost) -> URLRequest {
        let url = URL(string: "https://\(host)/synthetic/\(UUID().uuidString)")!
        registry.lock.lock(); defer { registry.lock.unlock() }
        registry.streams[url] = stream
        return URLRequest(url: url)
    }
    static func remove(_ request: URLRequest) {
        registry.lock.lock(); defer { registry.lock.unlock() }
        registry.streams.removeValue(forKey: request.url!)
    }
    private var stream: SyntheticHTTPStream? {
        Self.registry.lock.lock(); defer { Self.registry.lock.unlock() }
        return Self.registry.streams[request.url!]
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let stream else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        var headers = ["Content-Type": "application/json", "X-Synthetic-Private-Detail": "must-not-escape"]
        if let contentLength = stream.contentLength { headers["Content-Length"] = String(contentLength) }
        if stream.status == 302 { headers["Location"] = "https://other.example/private" }
        let response = HTTPURLResponse(url: request.url!, statusCode: stream.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if stream.waitsForResponseAcceptance { stream.prepareBody { [self] in sendChunk(stream) } }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stream.waitsForResponseAcceptance { sendChunk(stream) }
    }
    private func sendChunk(_ stream: SyntheticHTTPStream) {
        queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
            guard !stream.stopped else { return }
            if stream.deliver() {
                client?.urlProtocol(self, didLoad: chunk)
                sendChunk(stream)
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
    override func stopLoading() { stream?.stop() }
}
