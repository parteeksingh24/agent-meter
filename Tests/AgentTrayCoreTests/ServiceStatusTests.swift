import Foundation
import Testing
@testable import AgentTrayCore

private func statusFixture(_ name: String, extension ext: String = "json") throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "ServiceStatus"))
    return try Data(contentsOf: url)
}

private func statusJSON(_ indicator: String) -> Data {
    Data("{\"status\":{\"indicator\":\"\(indicator)\",\"description\":\"Vendor summary\"}}".utf8)
}

private actor StatusReplies {
    var requests: [URLRequest] = []
    var failure: SourceFailure?
    var data: Data
    var delay: Duration = .zero
    private var paused = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(data: Data) { self.data = data }
    func configure(failure: SourceFailure? = nil, data: Data? = nil, delay: Duration = .zero) {
        self.failure = failure
        if let data { self.data = data }
        self.delay = delay
    }
    func pause() { paused = true }
    func resume() {
        paused = false
        let pending = waiting
        waiting = []
        for continuation in pending { continuation.resume() }
    }
    func fetch(_ request: URLRequest) async throws -> Data {
        requests.append(request)
        if paused { await withCheckedContinuation { waiting.append($0) } }
        try await Task.sleep(for: delay)
        if let failure { throw failure }
        return data
    }
}

@Suite("Vendor service status")
struct ServiceStatusTests {
    private let now = Date(timeIntervalSince1970: 1_791_847_200)

    @Test("All three provider mappings parse trimmed live responses", arguments: [
        (MeterProvider.codex, "openai", "json", ServiceAvailability.operational, "https://status.openai.com/api/v2/status.json"),
        (.claude, "claude", "json", .degraded, "https://status.claude.com/api/v2/status.json"),
        (.grok, "xai", "xml", .operational, "https://status.x.ai/feed.xml")
    ])
    func capturedResponses(_ service: MeterProvider, _ fixture: String, _ ext: String,
                           _ state: ServiceAvailability, _ url: String) async throws {
        let replies = StatusReplies(data: try statusFixture(fixture, extension: ext))
        let client = ServiceStatusProvider { try await replies.fetch($0) }
        let reading = try await client.status(for: service, now: now)
        #expect(reading.provider == service)
        #expect(reading.state == state)
        #expect(reading.checkedAt == now)
        #expect(reading.attemptedAt == now)
        #expect(reading.failure == nil)
        let request = try #require(await replies.requests.first)
        #expect(request.url?.absoluteString == url)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "AgentMeter/1.0")
        #expect(request.httpBody == nil)
        #expect(Set(request.allHTTPHeaderFields?.keys.map { $0.lowercased() } ?? []) == ["accept", "user-agent"])
    }

    @Test("Statuspage distinguishes degradation from outages", arguments: [
        ("none", ServiceAvailability.operational), ("minor", .degraded), ("major", .outage), ("critical", .outage)
    ])
    func statuspageSeverity(_ indicator: String, _ state: ServiceAvailability) async throws {
        let client = ServiceStatusProvider { _ in statusJSON(indicator) }
        #expect(try await client.status(for: .codex).state == state)
    }

    @Test("Unknown indicators and malformed feeds fail without guessing", arguments: [
        (MeterProvider.codex, #"{"status":{"indicator":"new-state","description":"New state"}}"#),
        (.codex, #"{"status":{"indicator":"none"}}"#),
        (.codex, "not JSON"),
        (.grok, "<rss><channel><title>SpaceXAI System Status</title>"),
        (.grok, "<rss><channel><title>Other Vendor</title></channel></rss>"),
        (.grok, "<rss><channel><title>SpaceXAI System Status</title><entries><item><category>active</category><category>outage</category></item></entries></channel></rss>"),
        (.grok, #"<!DOCTYPE rss [<!ENTITY injected "SpaceXAI System Status">]><rss><channel><title>&injected;</title></channel></rss>"#)
    ])
    func invalidFeeds(_ service: MeterProvider, _ body: String) async throws {
        let client = ServiceStatusProvider { _ in Data(body.utf8) }
        await #expect(throws: ServiceStatusFailure.self) { try await client.status(for: service) }
    }

    @Test("xAI uses active categories, ignores resolved history, and chooses the worst active severity")
    func xaiIncidents() async throws {
        let captured = String(decoding: try statusFixture("xai", extension: "xml"), as: UTF8.self)
        for (categories, state) in [
            ("<category>disruption</category><category>active</category>", ServiceAvailability.degraded),
            ("<category>outage</category><category>active</category>", .outage),
            ("<category>partial outage</category><category>active</category>", .outage)
        ] {
            let body = captured.replacingOccurrences(of: "</channel>", with:
                "<item><title><![CDATA[Active & current]]></title>\(categories)</item></channel>")
            let client = ServiceStatusProvider { _ in Data(body.utf8) }
            let result = try await client.status(for: .grok)
            #expect(result.state == state)
            #expect(result.summary == "Active & current")
        }
        let body = captured.replacingOccurrences(of: "</channel>", with: """
            <item><title>API outage</title><category>active</category><category>outage</category></item>
            <item><title>Voice disruption</title><category>active</category><category>disruption</category></item></channel>
            """)
        let client = ServiceStatusProvider { _ in Data(body.utf8) }
        #expect(try await client.status(for: .grok).state == .outage)
        #expect(try await client.status(for: .grok).summary == "API outage")
    }

    @Test("xAI rejects missing, unrecognized, and contradictory incident categories", arguments: [
        "", "<category>outage</category>", "<category>active</category><category>new-severity</category>",
        "<category>active</category><category>resolved</category><category>outage</category>"
    ])
    func ambiguousXAI(_ categories: String) async throws {
        let body = "<rss><channel><title>SpaceXAI System Status</title><item>\(categories)</item></channel></rss>"
        let client = ServiceStatusProvider { _ in Data(body.utf8) }
        await #expect(throws: ServiceStatusFailure.invalidResponse) { try await client.status(for: .grok) }
    }

    @Test("Oversized responses fail and summaries remain bounded plain text")
    func boundedResponses() async throws {
        let huge = ServiceStatusProvider { _ in Data(repeating: 32, count: 1_048_577) }
        await #expect(throws: ServiceStatusFailure.invalidResponse) { try await huge.status(for: .codex) }
        let body = #"{"status":{"indicator":"minor","description":"<b>API</b>\n\u0000\u202e issues"}}"#
        let client = ServiceStatusProvider { _ in Data(body.utf8) }
        #expect(try await client.status(for: .codex).summary == "API issues")
    }

    @Test("Public checks disable cookies, stored credentials, and redirects")
    func credentialFreeTransport() async throws {
        let config = BoundedUsageHTTP.configuration(requestTimeout: 12, resourceTimeout: 12)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.urlCache == nil)
        let response = BoundedUsageResponse(maximumResponseBytes: 1_048_576)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let original = URL(string: "https://status.openai.com/api/v2/status.json")!
        let destination = URLRequest(url: URL(string: "https://example.com")!)
        let allowed = await withCheckedContinuation { continuation in
            response.urlSession(session, task: session.dataTask(with: original),
                willPerformHTTPRedirection: HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil, headerFields: nil)!,
                newRequest: destination) { continuation.resume(returning: $0) }
        }
        #expect(allowed == nil)
    }

    @Test("Failed checks preserve the last good status and original successful timestamp")
    func lastGoodStatus() async throws {
        let replies = StatusReplies(data: statusJSON("minor"))
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        #expect(await monitor.snapshots.count == 3)
        #expect(await monitor.snapshots.allSatisfy { $0.state == .unknown && $0.checkedAt == nil })
        await monitor.refresh(now: now)
        await monitor.waitForIdle()
        let before = try #require(await monitor.snapshots.first { $0.provider == .codex })
        #expect(before.state == .degraded)
        await replies.configure(failure: .timedOut)
        await monitor.refresh(now: now.addingTimeInterval(300))
        await monitor.waitForIdle()
        let after = try #require(await monitor.snapshots.first { $0.provider == .codex })
        #expect(after.state == .degraded)
        #expect(after.summary == before.summary)
        #expect(after.checkedAt == now)
        #expect(after.attemptedAt == now.addingTimeInterval(300))
        #expect(after.failure == .timedOut)
        await replies.configure(data: statusJSON("none"))
        await monitor.refresh(now: now.addingTimeInterval(600))
        await monitor.waitForIdle()
        let recovered = try #require(await monitor.snapshots.first { $0.provider == .codex })
        #expect(recovered.state == .operational)
        #expect(recovered.checkedAt == now.addingTimeInterval(600))
        #expect(recovered.failure == nil)
    }

    @Test("The update stream exposes initial unknowns and preserves a known reading on malformed responses")
    func updateStream() async throws {
        let replies = StatusReplies(data: statusJSON("major"))
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        var iterator = monitor.updates.makeAsyncIterator()
        let initial = try #require(await iterator.next())
        #expect(initial.count == 3)
        #expect(initial.allSatisfy { $0.state == .unknown })
        await monitor.refresh(now: now)
        await monitor.waitForIdle()
        let first = try #require(await iterator.next()?.first { $0.provider == .codex })
        #expect(first.state == .outage)
        await replies.configure(data: statusJSON("unrecognized"))
        await monitor.refresh(now: now.addingTimeInterval(300))
        await monitor.waitForIdle()
        let last = try #require(await iterator.next()?.first { $0.provider == .codex })
        #expect(last.state == .outage)
        #expect(last.checkedAt == now)
        #expect(last.failure == .invalidResponse)
    }

    @Test("Antigravity has no verified status feed, so it is never checked or shown")
    func antigravityUnmonitored() async throws {
        let replies = StatusReplies(data: statusJSON("none"))
        let client = ServiceStatusProvider { try await replies.fetch($0) }
        await #expect(throws: ServiceStatusFailure.unavailable) { try await client.status(for: .antigravity) }
        #expect(await replies.requests.isEmpty)
        let monitor = ServiceStatusMonitor(provider: client)
        await monitor.refresh(now: now)
        await monitor.waitForIdle()
        #expect(await monitor.snapshots.map(\.provider) == [.claude, .codex, .grok])
        #expect(await replies.requests.count == 3)
    }

    @Test("A public feed denial never asks the user to sign in")
    func publicFeedDenial() async throws {
        let client = ServiceStatusProvider { _ in throw SourceFailure.signedOut }
        await #expect(throws: ServiceStatusFailure.unavailable) { try await client.status(for: .codex) }
    }

    @Test("First failed checks remain unknown and expose a sanitized failure")
    func unknownOnFirstFailure() async throws {
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { _ in throw URLError(.timedOut) })
        await monitor.refresh(now: now)
        await monitor.waitForIdle()
        #expect(await monitor.snapshots.allSatisfy {
            $0.state == .unknown && $0.checkedAt == nil && $0.attemptedAt == now && $0.failure == .timedOut
        })
    }

    @Test("Normal polls, manual refreshes, and overlapping checks obey the cadence")
    func pollingCadence() async throws {
        let replies = StatusReplies(data: statusJSON("none"))
        await replies.pause()
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        await monitor.refresh(now: now)
        await monitor.refresh(force: true, now: now.addingTimeInterval(60))
        await replies.resume()
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 3)
        await monitor.refresh(force: true, now: now.addingTimeInterval(59))
        await monitor.refresh(now: now.addingTimeInterval(299))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 3)
        await monitor.refresh(now: now.addingTimeInterval(300))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 6)
        await monitor.refresh(force: true, now: now.addingTimeInterval(359))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 6)
        await monitor.refresh(force: true, now: now.addingTimeInterval(360))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 9)
        #expect(await monitor.snapshots.first { $0.provider == .codex }?.state == .operational)
    }

    @Test("Stopping cancels checks without recording failures, and restart respects the poll floor")
    func cancellation() async throws {
        let replies = StatusReplies(data: statusJSON("minor"))
        await replies.configure(delay: .seconds(30))
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        await monitor.refresh(now: now)
        await monitor.stop()
        #expect(await monitor.snapshots.allSatisfy { $0.attemptedAt == nil && $0.failure == nil })
        await replies.configure()
        await monitor.refresh(force: true, now: now.addingTimeInterval(60))
        await monitor.waitForIdle()
        #expect(await monitor.snapshots.first { $0.provider == .codex }?.state == .degraded)
    }

    @Test("The usage sampler starts vendor checks independently of accounts and forwards wake refreshes")
    func appLifecycle() async throws {
        let replies = StatusReplies(data: statusJSON("none"))
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [], serviceStatuses: monitor)
        await sampler.start()
        await sampler.start()
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 3)
        #expect(await monitor.snapshots.first { $0.provider == .codex }?.state == .operational)
        let first = try #require(await monitor.snapshots.first { $0.provider == .codex }?.attemptedAt)
        await sampler.refresh(.user, now: first.addingTimeInterval(59))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 3)
        await sampler.refresh(.user, now: first.addingTimeInterval(60))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 6)
        await sampler.stop()
        await sampler.refresh(.user, now: first.addingTimeInterval(120))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 6)
    }

    @Test("Switching on while a switch-off drains waits for the drain, so a later stop leaves nothing polling")
    func switchDuringDrain() async throws {
        let replies = StatusReplies(data: statusJSON("none"))
        await replies.pause()
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        await monitor.start()
        while await replies.requests.count < 3 { await Task.yield() }
        let off = Task { await monitor.setEnabled(false) }
        while await monitor.isPolling { await Task.yield() }
        await monitor.setEnabled(true)
        #expect(await monitor.isPolling == false)
        await replies.resume()
        await off.value
        #expect(await monitor.isPolling == true)
        await monitor.stop()
        #expect(await monitor.isPolling == false)
    }

    @Test("A switched-off monitor makes no requests under a started sampler, and switching it on checks every vendor")
    func switchedOff() async throws {
        let replies = StatusReplies(data: statusJSON("major"))
        let monitor = ServiceStatusMonitor(provider: ServiceStatusProvider { try await replies.fetch($0) })
        var updates = monitor.updates.makeAsyncIterator()
        await monitor.setEnabled(false)
        #expect(await updates.next()?.count == 0)
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [], serviceStatuses: monitor)
        await sampler.start()
        await sampler.refresh(.user, now: now.addingTimeInterval(600))
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 0)
        await monitor.setEnabled(true)
        await monitor.waitForIdle()
        #expect(await replies.requests.count == 3)
        #expect(await updates.next()?.first { $0.provider == .codex }?.state == .outage)
        await sampler.stop()
    }
}
