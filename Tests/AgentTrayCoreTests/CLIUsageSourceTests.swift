import Foundation
import Testing
@testable import AgentTrayCore

@Suite("CLI usage sources")
struct CLIUsageSourceTests {
    private let scope = UsageScope(id: "synthetic-scope", kind: .account, label: "Account")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func data(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
    private func result(_ value: [String: Any] = [:], exit: Int32 = 0) throws -> ProcessResult {
        ProcessResult(standardOutput: try data(value), standardError: Data(), exitCode: exit, timedOut: false)
    }

    @Test("Claude awaits initialize and emits only get_usage, never a user message")
    func claudeSequence() throws {
        let exchange = CLIProtocolExchange(kind: .claude, requests: [.init(id: "usage", method: "get_usage", parameters: ["skip_behaviors": true])])
        let initial = try CLIUsageSupport.object(exchange.initialInput)
        #expect(initial["type"] as? String == "control_request")
        #expect((initial["request"] as? [String: Any])?["subtype"] as? String == "initialize")
        let unrelated = exchange.receive(try data(["type": "control_response", "response": ["request_id": "other", "response": [:]]]))
        #expect(unrelated.input.isEmpty)
        let initialized = exchange.receive(try data(["type": "control_response", "response": ["request_id": "init", "subtype": "success", "response": ["account": [:]]]]))
        #expect(initialized.input.count == 1)
        let usage = try CLIUsageSupport.object(initialized.input[0])
        #expect((usage["request"] as? [String: Any])?["subtype"] as? String == "get_usage")
        #expect((usage["request"] as? [String: Any])?["skip_behaviors"] as? Bool == true)
        #expect(ClaudeUsageSource.arguments.contains("--safe-mode"))
        #expect(ClaudeUsageSource.arguments.contains("--no-session-persistence"))
        #expect(ClaudeUsageSource.arguments.contains("--strict-mcp-config"))
        #expect(ClaudeUsageSource.arguments.last == "{\"mcpServers\":{}}")
        let done = exchange.receive(try data(["type": "control_response", "response": ["request_id": "usage", "response": ["rate_limits_available": false]]]))
        #expect(done.finished)
        #expect(done.input.isEmpty)
    }

    @Test("Codex waits for initialize, sends initialized, and advances only matching responses")
    func codexSequence() throws {
        let exchange = CLIProtocolExchange(kind: .codex, requests: [
            .init(id: "account", method: "account/read", parameters: [:]),
            .init(id: "limits", method: "account/rateLimits/read", parameters: [:]),
            .init(id: "usage", method: "account/usage/read", parameters: [:])
        ])
        let initial = try CLIUsageSupport.object(exchange.initialInput)
        let params = try #require(initial["params"] as? [String: Any])
        #expect((params["clientInfo"] as? [String: String])?["name"] == "agent_meter")
        #expect(exchange.receive(try data(["method": "notification"])).input.isEmpty)
        let first = exchange.receive(try data(["id": "init", "result": ["codexHome": "/synthetic"]]))
        #expect(first.input.count == 2)
        #expect(try CLIUsageSupport.object(first.input[0])["method"] as? String == "initialized")
        #expect(try CLIUsageSupport.object(first.input[1])["method"] as? String == "account/read")
        #expect(exchange.receive(try data(["id": "wrong", "result": [:]])).input.isEmpty)
        let second = exchange.receive(try data(["id": "account", "result": [:]]))
        #expect(try CLIUsageSupport.object(second.input[0])["method"] as? String == "account/rateLimits/read")
        let third = exchange.receive(try data(["id": "limits", "error": ["code": -1, "message": "synthetic private error"]]))
        #expect(try CLIUsageSupport.object(third.input[0])["method"] as? String == "account/usage/read")
        #expect(exchange.receive(try data(["id": "usage", "result": [:]])).finished)
        #expect(throws: SourceFailure.unavailable) { try exchange.response("limits", process: result()) }
    }

    @Test("Failed initialize stops the protocol before account requests")
    func failedInitialize() throws {
        let exchange = CLIProtocolExchange(kind: .codex, requests: [.init(id: "account", method: "account/read", parameters: [:])])
        let step = exchange.receive(try data(["id": "init", "error": ["message": "do not persist"]]))
        #expect(step.finished)
        #expect(step.input.isEmpty)
        #expect(throws: SourceFailure.invalidResponse) { try exchange.response("init", process: result()) }
    }

    @Test("Claude dynamic model windows preserve null and reject negative percentages")
    func claudeWindows() throws {
        let collection = try ClaudeUsageSource.decode(data([
            "rate_limits_available": true,
            "rate_limits": ["five_hour": ["utilization": 3], "seven_day": NSNull(),
                "model_scoped": [["display_name": "Synthetic model", "utilization": 27], ["display_name": "Missing model", "utilization": NSNull()]],
                "seven_day_new_model": ["utilization": -1], "spend": ["used": ["amount_minor": 100, "currency": "USD", "exponent": 2]]]
        ]), scope: scope, now: now)
        #expect(collection.updates.count == 7)
        #expect(collection.updates.contains { if case .unsupported(let key) = $0 { return key.metric == "allowance.weekly" }; return false })
        #expect(collection.updates.contains { if case .reported(let value) = $0 { return value.label == "Synthetic model" }; return false })
        #expect(collection.updates.contains { if case .unavailable(_, .invalidResponse) = $0 { return true }; return false })
        #expect(!collection.updates.contains { if case .reported(let reading) = $0, case .money = reading.value { return true }; return false })
        #expect(collection.updates.allSatisfy { $0.key.provider == .claude && $0.key.scopeID == scope.id })
        // Each answer lists every window Claude Code names, so one it stops listing has ended
        #expect(collection.complete == ["allowance.window.", "allowance.model."])
        let failed = try ClaudeUsageSource.decode(data(["rate_limits_available": false]), scope: scope, now: now)
        #expect(failed.complete.isEmpty)
        let unlisted = try ClaudeUsageSource.decode(data(["rate_limits_available": true]), scope: scope, now: now)
        #expect(unlisted.complete.isEmpty)
    }

    @Test("Claude failed availability does not claim unsupported or zero quotas")
    func claudeUnavailable() throws {
        let collection = try ClaudeUsageSource.decode(data(["rate_limits_available": false, "rate_limits": NSNull()]), scope: scope, now: now)
        #expect(collection.updates.filter { if case .unavailable(_, .unavailable) = $0 { return true }; return false }.count == 4)
    }

    private func claudeExtraUsage(_ extra: Any?, normalized: Bool = false) throws -> [String: (outcome: MetricOutcome, reading: MetricReading?)] {
        var limits: [String: Any] = ["five_hour": ["utilization": 100], "seven_day": NSNull()]
        if normalized { limits["limits"] = [["kind": "session", "percent": 100]] }
        limits["extra_usage"] = extra
        let collection = try ClaudeUsageSource.decode(data(["rate_limits_available": true, "rate_limits": limits]), scope: scope, now: now)
        return Dictionary(uniqueKeysWithValues: collection.updates.map { update in
            switch update {
            case .reported(let reading): (reading.key.metric, (.reported, reading))
            case .unsupported(let key): (key.metric, (.unsupported, nil))
            case .unavailable(let key, let failure): (key.metric, (.unavailable(failure), nil))
            }
        })
    }

    @Test("Both Claude window formats report extra spend and capped budget room", arguments: [true, false])
    func claudeCappedExtraUsage(normalized: Bool) throws {
        let updates = try claudeExtraUsage(["is_enabled": true, "currency": "USD", "used_credits": 275, "monthly_limit": 1200],
                                           normalized: normalized)
        let spend = try #require(updates["spend.monthly"]?.reading)
        let room = try #require(updates["credits.extra-usage"]?.reading)
        #expect(spend.label == "Extra spent")
        #expect(spend.value == .money(try Money(amount: 2.75, currency: "USD"), role: .actualSpend, period: nil))
        #expect(room.label == "Extra left")
        #expect(room.value == .money(try Money(amount: 9.25, currency: "USD"), role: .budget, period: nil))
    }

    @Test("Claude uses the currency's minor digits or the reported precision and floors room at zero")
    func claudeExtraUsagePrecision() throws {
        for (currency, places, expected) in [("JPY", nil, Decimal(150)), ("USD", 3, Decimal(0.15))] {
            var extra: [String: Any] = ["is_enabled": true, "currency": currency, "used_credits": 150, "monthly_limit": 100]
            extra["decimal_places"] = places
            let updates = try claudeExtraUsage(extra)
            let spend = try #require(updates["spend.monthly"]?.reading)
            let room = try #require(updates["credits.extra-usage"]?.reading)
            #expect(spend.value == .money(try Money(amount: expected, currency: currency), role: .actualSpend, period: nil))
            #expect(room.value == .money(try Money(amount: 0, currency: currency), role: .budget, period: nil))
        }
    }

    @Test("Disabled and uncapped extra usage keep the spend and hide the remaining budget", arguments: [true, false])
    func claudeNoExtraBudget(enabled: Bool) throws {
        let limit: Any = enabled ? NSNull() : 800
        let updates = try claudeExtraUsage(["is_enabled": enabled, "currency": "USD", "used_credits": 175, "monthly_limit": limit])
        #expect(updates["spend.monthly"]?.outcome == .reported)
        #expect(updates["credits.extra-usage"]?.outcome == .unsupported)
    }

    @Test("A null spend leaves the full extra usage budget")
    func claudeMissingSpend() throws {
        let updates = try claudeExtraUsage(["is_enabled": true, "currency": "USD", "used_credits": NSNull(), "monthly_limit": 500])
        #expect(updates["spend.monthly"]?.outcome == .unsupported)
        let room = try #require(updates["credits.extra-usage"]?.reading)
        #expect(room.value == .money(try Money(amount: 5, currency: "USD"), role: .budget, period: nil))
    }

    @Test("Null or absent extra usage and missing currency clear both Claude readings")
    func claudeMissingExtraUsage() throws {
        let noCurrency: [String: Any] = ["is_enabled": true, "used_credits": 200, "monthly_limit": 500, "currency": NSNull()]
        for extra: Any? in [nil, NSNull(), noCurrency] {
            let updates = try claudeExtraUsage(extra)
            #expect(updates["spend.monthly"]?.outcome == .unsupported)
            #expect(updates["credits.extra-usage"]?.outcome == .unsupported)
        }
    }

    @Test("Malformed Claude extra usage fails only the readings that use the field")
    func claudeMalformedExtraUsage() throws {
        let valid: [String: Any] = ["is_enabled": true, "currency": "USD", "used_credits": 200, "monthly_limit": 500]
        for (field, malformed, affectsSpend) in [("monthly_limit", "500" as Any, false), ("is_enabled", 1, false),
                                                 ("used_credits", true, true), ("currency", 7, true), ("currency", "US", true)] {
            var extra = valid
            extra[field] = malformed
            let updates = try claudeExtraUsage(extra)
            #expect(updates["allowance.five-hour"]?.outcome == .reported)
            #expect(updates["credits.extra-usage"]?.outcome == .unavailable(.invalidResponse))
            #expect(updates["spend.monthly"]?.outcome == (affectsSpend ? .unavailable(.invalidResponse) : .reported))
        }
        let updates = try claudeExtraUsage("invalid")
        #expect(updates["spend.monthly"]?.outcome == .unavailable(.invalidResponse))
        #expect(updates["credits.extra-usage"]?.outcome == .unavailable(.invalidResponse))
    }

    @Test("Codex weekly primary never becomes a five-hour quota; duplicate limit map is ignored")
    func codexDurationAndCredits() throws {
        let snapshot: [String: Any] = ["limitId": "codex", "primary": ["usedPercent": 9, "windowDurationMins": 10_080, "resetsAt": 1_900_000_000],
                                      "secondary": NSNull(), "credits": ["balance": "12.50", "unlimited": false, "hasCredits": true]]
        let updates = try CodexUsageSource.decodeLimits(data(["rateLimits": snapshot, "rateLimitsByLimitId": ["codex": snapshot,
            "other": ["primary": ["usedPercent": 2, "windowDurationMins": 60]]], "rateLimitResetCredits": ["availableCount": 2]]), scope: scope, now: now)
        #expect(updates.count == 5)
        #expect(updates.filter { $0.key.metric == "allowance.weekly" }.count == 1)
        #expect(updates.contains { if case .unsupported(let key) = $0 { return key.metric == "allowance.five-hour" }; return false })
        #expect(updates.contains { if case .reported(let value) = $0, case .credits(let balance) = value.value { return balance == Decimal(string: "12.50") }; return false })
        #expect(!updates.contains { if case .reported(let reading) = $0, case .money = reading.value { return true }; return false })
    }

    @Test("An untouched Codex window reports no reset until first use, as after a redeemed reset")
    func codexWindowNotStarted() throws {
        func weekly(used: Double, resetsAt: Date, readAt: Date) throws -> Allowance? {
            let snapshot: [String: Any] = ["primary": ["usedPercent": used, "windowDurationMins": 10_080, "resetsAt": resetsAt.timeIntervalSince1970]]
            let updates = try CodexUsageSource.decodeLimits(data(["rateLimits": snapshot]), scope: scope, now: readAt)
            for case .reported(let reading) in updates where reading.key.metric == "allowance.weekly" {
                if case .allowance(let allowance) = reading.value { return allowance }
            }
            return nil
        }
        let week: TimeInterval = 7 * 86_400
        // Each unused read reports a reset one week after itself, a few seconds into the read
        for minutes in [0.0, 5, 10] {
            let read = now.addingTimeInterval(minutes * 60)
            let allowance = try #require(try weekly(used: 0, resetsAt: read.addingTimeInterval(week + 4), readAt: read))
            #expect(allowance.resetsAt == nil)
            #expect(allowance.notStarted)
        }
        // First use two minutes before the next read fixes the reset
        let read = now.addingTimeInterval(16 * 60)
        let opened = now.addingTimeInterval(13 * 60)
        #expect(try weekly(used: 1, resetsAt: opened.addingTimeInterval(week), readAt: read)?.resetsAt == opened.addingTimeInterval(week))
        #expect(try weekly(used: 0, resetsAt: opened.addingTimeInterval(week), readAt: read)?.resetsAt == opened.addingTimeInterval(week))
        // A used window that just opened keeps its reset
        #expect(try weekly(used: 3, resetsAt: read.addingTimeInterval(week), readAt: read)?.resetsAt == read.addingTimeInterval(week))
    }

    @Test("A read without banked resets retires the count, so a redeemed reset never lingers")
    func codexResetsGone() throws {
        let snapshot: [String: Any] = ["primary": ["usedPercent": 100, "windowDurationMins": 10_080, "resetsAt": 1_900_000_000]]
        let updates = try CodexUsageSource.decodeLimits(data(["rateLimits": snapshot]), scope: scope, now: now)
        #expect(updates.contains { if case .unsupported(let key) = $0 { key.metric == "credits.resets" } else { false } })
    }

    @Test("Malformed percentages cannot produce finite quota readings")
    func percentageValidation() throws {
        for value: Any in [-1, true, "25"] {
            let update = CLIUsageSupport.allowance(provider: .codex, scope: scope, metric: "test", label: "Test", percent: value,
                                                  reset: nil, minutes: nil, now: now)
            guard case .unavailable(_, .invalidResponse) = update else { Issue.record("Invalid percentage was reported"); continue }
        }
        #expect(CLIUsageSupport.number(Double.infinity) == nil)
        #expect(CLIUsageSupport.number(Double.nan) == nil)
    }

    @Test("Provider date buckets remain sparse UTC labels with explicit provider-date semantics")
    func providerDates() throws {
        let batch = try CodexUsageSource.decodeDaily(data(["dailyUsageBuckets": [
            ["startDate": "2026-10-01", "tokens": 20], ["startDate": "2026-10-03", "tokens": 40],
            ["startDate": "2026-10-03", "tokens": 40]
        ]]), scope: scope, sourceID: "codex.account-usage.v1")
        #expect(batch.records.count == 2)
        #expect(batch.records.map(\.value) == [20, 40])
        #expect(batch.series.title == "Tokens · provider dates")
        #expect(batch.series.key.dataset == "provider-calendar-dates")
        #expect(batch.series.key.timeZoneID == "UTC")
        #expect(batch.records.allSatisfy { $0.coverage == .partial })
    }

    @Test("Missing, conflicting, negative and invalid-date buckets stay unknown")
    func invalidProviderDates() throws {
        #expect(throws: SourceFailure.unavailable) { try CodexUsageSource.decodeDaily(data(["dailyUsageBuckets": NSNull()]), scope: scope, sourceID: "test") }
        for buckets: [[String: Any]] in [
            [["startDate": "2026-02-30", "tokens": 20]],
            [["startDate": "2026-10-01", "tokens": -1]],
            [["startDate": "2026-10-01", "tokens": 1], ["startDate": "2026-10-01", "tokens": 2]]
        ] {
            #expect(throws: SourceFailure.invalidResponse) { try CodexUsageSource.decodeDaily(data(["dailyUsageBuckets": buckets]), scope: scope, sourceID: "test") }
        }
    }

    @Test("Claude completed assistant blocks deduplicate and include cache tokens once")
    func claudeTranscript() throws {
        let record: [String: Any] = ["type": "assistant", "timestamp": "2026-10-01T12:00:00Z", "requestId": "r1",
            "message": ["id": "m1", "stop_reason": "tool_use", "usage": ["input_tokens": 10, "output_tokens": 20,
                "cache_read_input_tokens": 30, "cache_creation_input_tokens": 40]]]
        let event = try #require(ClaudeLocalUsageSource.event(data(record)))
        var scan = LocalTranscriptScan(since: iso("2026-10-01T00:00:00Z")); scan.add(event); scan.add(event)
        #expect(scan.events.count == 1)
        #expect(event.tokens.total == 100)
        let batch = try scan.batches(provider: .claude, scope: scope, sourceID: "local", timeZoneID: "UTC", now: iso("2026-10-01T12:00:00Z"),
                                     pricedAs: "anthropic")[0]
        #expect(batch.records.map(\.value) == [100])
        #expect(batch.records[0].coverage == .partial)
        var incomplete = record
        incomplete["message"] = ["id": "m1", "usage": ["input_tokens": 10, "output_tokens": 20]]
        #expect(ClaudeLocalUsageSource.event(try data(incomplete)) == nil)
    }

    @Test("Codex cumulative totals are deltas only after completed turns and repeated sessions deduplicate")
    func codexTranscript() throws {
        var state = CodexTranscriptState()
        #expect(state.consume(try data(["type": "session_meta", "timestamp": "2026-10-01T12:00:00Z", "payload": ["id": "s1"]])) == nil)
        func usage(_ input: Int, _ output: Int) throws -> Data {
            try data(["type": "event_msg", "timestamp": "2026-10-01T12:01:00Z", "payload": ["type": "token_count",
                "info": ["total_token_usage": ["input_tokens": input, "output_tokens": output, "cached_input_tokens": 50, "reasoning_output_tokens": 10]]]])
        }
        let complete = try data(["type": "event_msg", "timestamp": "2026-10-01T12:02:00Z", "payload": ["type": "task_complete"]])
        #expect(state.consume(try usage(100, 20)) == nil)
        #expect(state.consume(try usage(100, 20)) == nil)
        let firstValue = state.consume(complete)
        let first = try #require(firstValue)
        #expect(first.tokens.total == 120)
        #expect(state.consume(complete) == nil)
        #expect(state.consume(try usage(200, 50)) == nil)
        let secondValue = state.consume(complete)
        let second = try #require(secondValue)
        #expect(second.tokens.total == 130)
        var scan = LocalTranscriptScan(since: iso("2026-10-01T00:00:00Z")); scan.add(first); scan.add(second); scan.add(first); scan.add(second)
        #expect(scan.events.values.map(\.tokens.total).reduce(0, +) == 250)
    }

    @Test("Codex copied parent burst is excluded from a fork's new completed tokens")
    func codexForkTranscript() throws {
        var state = CodexTranscriptState()
        _ = state.consume(try data(["type": "session_meta", "timestamp": "2026-10-01T12:00:00Z", "payload": ["id": "child", "forked_from_id": "parent"]]))
        for (timestamp, input) in [("2026-10-01T12:00:00.040Z", 100), ("2026-10-01T12:00:10Z", 150)] {
            _ = state.consume(try data(["type": "event_msg", "timestamp": timestamp, "payload": ["type": "token_count", "info": ["total_token_usage": ["input_tokens": input, "output_tokens": 20]]]]))
        }
        let eventValue = state.consume(try data(["type": "event_msg", "timestamp": "2026-10-01T12:00:11Z", "payload": ["type": "task_complete"]]))
        let event = try #require(eventValue)
        #expect(event.tokens.total == 50)
    }

    @Test("Local sources have independent connection and machine identities across account changes")
    func localBindings() async throws {
        let env = ["CODEX_HOME": "/tmp/synthetic-codex", "CLAUDE_CONFIG_DIR": "/tmp/synthetic-claude"]
        let codex = CodexLocalUsageSource(environment: env)
        let claude = ClaudeLocalUsageSource(environment: env)
        #expect(codex.connection.id != CodexUsageSource(environment: env).connection.id)
        #expect(claude.connection.id != ClaudeUsageSource(environment: env).connection.id)
        #expect(try await codex.resolveIdentity().scopes[0].kind == .machine)
        #expect(try await claude.resolveIdentity().scopes[0].label == "This machine")
    }

    @Test("Transcript reader parses an unfinished line once it is terminated, without re-reading earlier lines")
    func unfinishedTranscript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.jsonl")
        try Data("{\"metadata\":1}\n{\"unfinished\":2".utf8).write(to: file)
        let cache = LocalTranscriptCache<Void>()
        var lines: [String] = []
        func scan() throws -> LocalTranscriptScan {
            try LocalTranscriptReader.scan(roots: [root], since: .distantPast, cache: cache, initial: ()) { line, _ in
                lines.append(String(decoding: line, as: UTF8.self)); return nil
            }
        }
        #expect(try !scan().complete)
        #expect(lines == ["{\"metadata\":1}"])
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("}\n".utf8)); try handle.close()
        #expect(try scan().complete)
        #expect(lines == ["{\"metadata\":1}", "{\"unfinished\":2}"])
    }

    @Test("A spawned CLI keeps only its locating variables, the login user, and the login its selection picks")
    func minimalChildEnvironment() {
        let parent = ["PATH": "/usr/bin", "HOME": "/Users/fixture", "TMPDIR": "/tmp/fixture", "LANG": "en_US.UTF-8", "SHELL": "/bin/zsh",
                      "USER": "someone-else", "GROK_HOME": "/tmp/grok", "CODEX_HOME": "/tmp/codex", "OPENAI_API_KEY": "leak",
                      "HTTPS_PROXY": "http://fixture.invalid"]
        // Proxy and CA variables pass through, so a CLI behind a corporate proxy still reaches its service. The
        // selection's variables replace the app's, and an unset one is gone
        let selection = LoginSelection(variables: [.init(name: "CODEX_HOME", value: "/tmp/codex-2"), .init(name: "HOME", value: nil)])
        #expect(CLIUsageSupport.childEnvironment(parent, selection: selection) ==
                ["PATH": "/usr/bin", "TMPDIR": "/tmp/fixture", "LANG": "en_US.UTF-8", "CODEX_HOME": "/tmp/codex-2",
                 "HTTPS_PROXY": "http://fixture.invalid", "USER": NSUserName()])
        #expect(CLIUsageSupport.childEnvironment(parent) == ["PATH": "/usr/bin", "HOME": "/Users/fixture", "TMPDIR": "/tmp/fixture", "LANG": "en_US.UTF-8",
                                                             "HTTPS_PROXY": "http://fixture.invalid", "USER": NSUserName()])
    }

    @Test("Transcript reader rescans a file rewritten in place, at the same length or with new first bytes")
    func rewrittenTranscript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.jsonl")
        let cache = LocalTranscriptCache<Void>()
        var lines: [String] = []
        func write(_ text: String, modified: TimeInterval) throws {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: file.path)
        }
        func scan() throws {
            _ = try LocalTranscriptReader.scan(roots: [root], since: .distantPast, cache: cache, initial: ()) { line, _ in
                lines.append(String(decoding: line, as: UTF8.self)); return nil
            }
        }
        try write("{\"turn\":1}\n", modified: 1_800_000_000); try scan()
        try write("{\"turn\":2}\n", modified: 1_800_000_060); try scan()
        try write("{\"turn\":3}\n{\"turn\":4}\n", modified: 1_800_000_120); try scan()
        try write("{\"turn\":3}\n{\"turn\":4}\n{\"turn\":5}\n", modified: 1_800_000_180); try scan()
        #expect(lines == ["{\"turn\":1}", "{\"turn\":2}", "{\"turn\":3}", "{\"turn\":4}", "{\"turn\":5}"])
    }

    private func iso(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func writeTranscript(_ root: URL, _ path: String, modified: String, lines: [[String: Any]], trailing: String = "") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = Data()
        for line in lines { bytes.append(try data(line)); bytes.append(10) }
        bytes.append(Data(trailing.utf8))
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: iso(modified)], ofItemAtPath: url.path)
    }

    private func codexRollout(_ session: String, turns: [(at: String, input: Int, output: Int)], filler: Int = 0) -> [[String: Any]] {
        var lines: [[String: Any]] = [["type": "session_meta", "timestamp": turns[0].at,
                                       "payload": ["id": session, "cli_version": "0.160.0", "source": "cli"]]]
        for (index, turn) in turns.enumerated() {
            if index == turns.count - 1 {
                lines += Array(repeating: ["type": "response_item", "timestamp": turn.at,
                    "payload": ["type": "custom_tool_call_output", "output": String(repeating: "x", count: 4_096)]], count: filler)
            }
            let usage = ["input_tokens": turn.input, "cached_input_tokens": 0, "output_tokens": turn.output,
                         "reasoning_output_tokens": 0, "total_tokens": turn.input + turn.output]
            lines.append(["type": "event_msg", "timestamp": turn.at, "payload": ["type": "token_count",
                "info": ["total_token_usage": usage, "last_token_usage": usage, "model_context_window": 1_000], "rate_limits": NSNull()]])
            lines.append(["type": "event_msg", "timestamp": turn.at, "payload": ["type": "task_complete", "turn_id": "turn-\(index)"]])
        }
        return lines
    }

    /// Days with tokens by start; quiet covered days are zero records and are checked separately
    private func tokenDays(_ batch: DailyBatch) -> [Date: Decimal] {
        Dictionary(uniqueKeysWithValues: batch.records.filter { $0.value != 0 }.map { ($0.period.start, $0.value) })
    }

    private func utcDays(from first: String, through last: String) -> [Date] {
        Array(stride(from: iso(first), through: iso(last), by: 86_400))
    }

    /// One rollout before the 30-day window, one on Sep 20 too large for a 64 KiB pass, and one today
    private func budgetLimitedCodex() throws -> (home: URL, source: CodexLocalUsageSource) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = home.appendingPathComponent("sessions")
        try writeTranscript(sessions, "2026/08/01/rollout-2026-08-01T10-00-00-outside.jsonl", modified: "2026-08-01T10:05:00Z",
                            lines: codexRollout("outside", turns: [("2026-08-01T10:01:00Z", 9_000, 0)]))
        try writeTranscript(sessions, "2026/09/20/rollout-2026-09-20T10-00-00-older.jsonl", modified: "2026-09-20T11:00:00Z",
                            lines: codexRollout("older", turns: [("2026-09-20T10:01:00Z", 300, 50), ("2026-09-20T11:00:00Z", 400, 100)], filler: 25))
        try writeTranscript(sessions, "2026/10/07/rollout-2026-10-07T18-00-00-today.jsonl", modified: "2026-10-07T19:00:00Z",
                            lines: codexRollout("today", turns: [("2026-10-07T19:00:00Z", 1_000, 200)]))
        var source = CodexLocalUsageSource(environment: ["CODEX_HOME": home.path], timeZoneID: "UTC")
        source.scanBudget = 65_536
        return (home, source)
    }

    @Test("Codex local history reads newest rollouts first and backfills older days on later passes without partial days")
    func codexNewestFirst() async throws {
        let (home, source) = try budgetLimitedCodex()
        defer { try? FileManager.default.removeItem(at: home) }
        let identity = try await source.resolveIdentity()
        let now = iso("2026-10-07T20:00:00Z")
        let firstCollection = try await source.collect(identity: identity, now: now)
        let first = firstCollection.daily[0]
        #expect(tokenDays(first) == [iso("2026-10-07T00:00:00Z"): 1_200])
        #expect(!first.scanComplete)
        #expect(firstCollection.hasMoreBackfill)
        let secondCollection = try await source.collect(identity: identity, now: now)
        let second = secondCollection.daily[0]
        #expect(tokenDays(second) == [iso("2026-09-20T00:00:00Z"): 500, iso("2026-10-07T00:00:00Z"): 1_200])
        #expect(second.records.allSatisfy { $0.coverage == .partial })
        #expect(!secondCollection.hasMoreBackfill)
    }

    @Test("UsageSampler continues budget-limited local backfill immediately without waiting for the 15-minute poll interval")
    func samplerContinuesBudgetLimitedBackfill() async throws {
        let (home, source) = try budgetLimitedCodex()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [source])
        let now = iso("2026-10-07T20:00:00Z")
        await sampler.refresh(.due, now: now)
        await sampler.waitForIdle()
        // Pass 1 set hasMoreBackfill, so the next due refresh runs immediately at the same timestamp instead of waiting 900s
        await sampler.refresh(.due, now: now)
        await sampler.waitForIdle()
        let identity = try await source.resolveIdentity()
        let scope = try #require(identity.scopes.first)
        let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scope.id,
                                                         metric: .tokens(.inputOutputIncludingCache),
                                                         dataset: "local-transcripts", timeZoneID: "UTC"),
                                          scope: scope, sourceID: source.sourceID, title: "Tokens · This machine")
        let query = try DailyQuery(endDay: now, range: .thirty, timeZoneID: "UTC")
        let series = try await db.dailySeries(descriptor, query: query)
        let byDay = Dictionary(uniqueKeysWithValues: series.days.compactMap { day -> (Date, Decimal)? in
            guard case .recorded(let amount, _) = day.value, amount != 0 else { return nil }
            return (day.period.start, amount)
        })
        #expect(byDay == [iso("2026-09-20T00:00:00Z"): 500, iso("2026-10-07T00:00:00Z"): 1_200])
    }

    @Test("Running UsageSampler automatically drains multi-pass backfill without flipping refreshing true")
    func samplerLiveBackfillDoesNotBlockRefresh() async throws {
        let now = Date()
        let dayAgo = now.addingTimeInterval(-2 * 86_400)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("sessions")
        let fmt = ISO8601DateFormatter()
        try writeTranscript(sessions, "older.jsonl", modified: fmt.string(from: dayAgo),
                            lines: codexRollout("older", turns: [(fmt.string(from: dayAgo), 300, 50), (fmt.string(from: dayAgo.addingTimeInterval(60)), 400, 100)], filler: 25))
        try writeTranscript(sessions, "today.jsonl", modified: fmt.string(from: now),
                            lines: codexRollout("today", turns: [(fmt.string(from: now), 1_000, 200)]))
        var source = CodexLocalUsageSource(environment: ["CODEX_HOME": home.path], timeZoneID: "UTC")
        source.scanBudget = 65_536
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [source],
                                   serviceStatuses: ServiceStatusMonitor(provider: ServiceStatusProvider { _ in throw URLError(.cancelled) }))
        let identity = try await source.resolveIdentity()
        let scope = try #require(identity.scopes.first)
        let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scope.id,
                                                         metric: .tokens(.inputOutputIncludingCache),
                                                         dataset: "local-transcripts", timeZoneID: "UTC"),
                                          scope: scope, sourceID: source.sourceID, title: "Tokens · This machine")
        let expectedKey = "\(source.connection.id):\(source.sourceID)"
        let updates = sampler.updates
        let recorder = Task { () -> (sawBackfill: Bool, backfillBlockedRefresh: Bool, endedClean: Bool) in
            var sawBackfill = false
            var backfillBlockedRefresh = false
            var lastBackfilling = false
            for await state in updates {
                if state.backfillingSources.contains(expectedKey) {
                    sawBackfill = true
                    if state.refreshing { backfillBlockedRefresh = true }
                }
                lastBackfilling = !state.backfillingSources.isEmpty
                if sawBackfill && !lastBackfilling { break }
            }
            return (sawBackfill, backfillBlockedRefresh, !lastBackfilling)
        }
        await sampler.start()
        defer { Task { await sampler.stop() } }
        let query = try DailyQuery(endDay: now, range: .seven, timeZoneID: "UTC")
        var total: Decimal = 0
        for _ in 0..<40 {
            let series = try await db.dailySeries(descriptor, query: query)
            total = series.recordedTotal?.amount ?? 0
            if total == 1_700 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await sampler.stop()
        recorder.cancel()
        let recorded = await recorder.value
        #expect(total == 1_700)
        #expect(recorded.sawBackfill)
        #expect(!recorded.backfillBlockedRefresh)
        #expect(recorded.endedClean)
    }

    @Test("A manual refresh that finishes a pending backfill clears the backfilling state")
    func manualRefreshClearsPendingBackfill() async throws {
        actor TwoPassSource: UsageSource {
            nonisolated let connection = ProviderConnection(id: "codex-local", provider: .codex, title: "Codex")
            nonisolated let sourceID = "codex.local-transcripts.v1"
            nonisolated let refreshPolicy: RefreshPolicy = .scheduled(every: 900)
            private var pass = 0
            func resolveIdentity() async throws -> SourceIdentity {
                SourceIdentity(connection: connection, scopes: [UsageScope(id: "host", kind: .machine, label: "This machine")])
            }
            func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
                pass += 1
                return SourceCollection(hasMoreBackfill: pass == 1)
            }
        }
        let source = TwoPassSource()
        let sampler = UsageSampler(database: try UsageDatabase(), sources: [source])
        let key = "\(source.connection.id):\(source.sourceID)"
        var states = sampler.updates.makeAsyncIterator()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        await sampler.refresh(now: start)
        await sampler.waitForIdle()
        #expect(await states.next()?.backfillingSources == [key])
        await sampler.refresh(.user, now: start.addingTimeInterval(0.1))
        await sampler.waitForIdle()
        #expect(await states.next()?.backfillingSources.isEmpty == true)
    }

    @Test("Local history records covered quiet days as zero and leaves unread or out-of-window days absent, never zero")
    func localQuietDaysAreZeroOnlyWhenCovered() async throws {
        let (home, source) = try budgetLimitedCodex()
        defer { try? FileManager.default.removeItem(at: home) }
        let identity = try await source.resolveIdentity()
        let now = iso("2026-10-07T20:00:00Z")
        // The first pass stops inside the Sep 20 rollout, so Sep 20 (500 tokens) and every earlier day stay unreported
        let first = try await source.collect(identity: identity, now: now).daily[0]
        #expect(first.records.map(\.period.start) == utcDays(from: "2026-09-21T00:00:00Z", through: "2026-10-07T00:00:00Z"))
        #expect(first.records.map(\.value) == Array(repeating: 0, count: 16) + [1_200])
        // Once covered, the window runs from Sep 8 through today; Aug 1 and Sep 7 are outside it
        let second = try await source.collect(identity: identity, now: now).daily[0]
        #expect(second.records.map(\.period.start) == utcDays(from: "2026-09-08T00:00:00Z", through: "2026-10-07T00:00:00Z"))
        #expect(tokenDays(second) == [iso("2026-09-20T00:00:00Z"): 500, iso("2026-10-07T00:00:00Z"): 1_200])
        #expect(second.records.filter { $0.value == 0 }.count == 28)
    }

    @Test("Codex reads .jsonl.zst rollouts, prefers plain siblings, handles large archives, and guards corrupt frames")
    func codexCompressedRollouts() async throws {
        /// Builds a valid RFC 8878 single-frame Zstandard stream using uncompressed raw blocks (128 KiB window by default)
        func encodeZstd(_ payload: Data, windowDescriptor: UInt8 = 0x38) -> Data {
            var out = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, windowDescriptor])
            let maxBlock = 128 * 1_024 - 1
            if payload.isEmpty {
                out.append(contentsOf: [0x01, 0x00, 0x00])
                return out
            }
            var offset = payload.startIndex
            while offset < payload.endIndex {
                let end = min(offset + maxBlock, payload.endIndex)
                let size = end - offset
                let last: UInt32 = end == payload.endIndex ? 1 : 0
                let header = last | (UInt32(size) << 3)
                out.append(contentsOf: [UInt8(header & 0xFF), UInt8((header >> 8) & 0xFF), UInt8((header >> 16) & 0xFF)])
                out.append(payload[offset..<end])
                offset = end
            }
            return out
        }

        func writeZstd(_ root: URL, _ path: String, modified: String, data: Data) throws -> URL {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: iso(modified)], ofItemAtPath: file.path)
            return file
        }

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("sessions")
        let archived = home.appendingPathComponent("archived_sessions")
        let now = iso("2026-10-07T20:00:00Z")

        func jsonlBytes(_ lines: [[String: Any]]) throws -> Data {
            var data = Data()
            for object in lines {
                data.append(try JSONSerialization.data(withJSONObject: object))
                data.append(10)
            }
            return data
        }

        let sep20Payload = try jsonlBytes(codexRollout("sep20", turns: [("2026-09-20T12:00:00Z", 500, 100)], filler: 30))
        let sep25Payload = try jsonlBytes(codexRollout("sep25", turns: [("2026-09-25T12:00:00Z", 700, 100)]))
        let oct07Payload = codexRollout("oct07", turns: [("2026-10-07T18:00:00Z", 1_000, 200)])

        // Plain sibling + compressed twin on Oct 7 must prefer the plain sibling (no double-counting)
        try writeTranscript(sessions, "2026/10/07/rollout-oct07.jsonl", modified: "2026-10-07T19:00:00Z", lines: oct07Payload)
        _ = try writeZstd(sessions, "2026/10/07/rollout-oct07.jsonl.zst", modified: "2026-10-07T19:00:00Z",
                          data: encodeZstd(try jsonlBytes(codexRollout("oct07-zst-ignored", turns: [("2026-10-07T18:00:00Z", 9_999, 1)]))))
        // Compressed archives in sessions and archived_sessions (sep20 exceeds small scanBudget once started)
        let sep25File = try writeZstd(sessions, "2026/09/25/rollout-sep25.jsonl.zst", modified: "2026-09-25T13:00:00Z", data: encodeZstd(sep25Payload))
        _ = try writeZstd(archived, "rollout-sep20.jsonl.zst", modified: "2026-09-20T13:00:00Z", data: encodeZstd(sep20Payload))

        var source = CodexLocalUsageSource(environment: ["CODEX_HOME": home.path], timeZoneID: "UTC")
        source.scanBudget = 16_384
        let identity = try await source.resolveIdentity()

        // Pass 1 reads Oct 7 + Sep 25, then starts and finishes Sep 20 even though Sep 20's decoded size exceeds remaining budget
        let first = try await source.collect(identity: identity, now: now)
        #expect(!first.hasMoreBackfill)
        #expect(first.daily[0].scanComplete)
        #expect(tokenDays(first.daily[0]) == [
            iso("2026-09-20T00:00:00Z"): 600,
            iso("2026-09-25T00:00:00Z"): 800,
            iso("2026-10-07T00:00:00Z"): 1_200,
        ])

        // Cache hit: making the unchanged `.jsonl.zst` unreadable still serves cached events cleanly
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sep25File.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sep25File.path) }
        let cached = try await source.collect(identity: identity, now: now)
        #expect(cached.daily[0].scanComplete)
        #expect(tokenDays(cached.daily[0])[iso("2026-09-25T00:00:00Z")] == 800)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sep25File.path)

        // Corrupt, truncated, trailing-garbage, and >8 MiB window archives mark unread without 250ms backfill churn
        let badPayloads: [(String, Data)] = [
            ("truncated", encodeZstd(sep25Payload).dropLast(10)),
            ("trailing", encodeZstd(sep25Payload) + Data([0xAA, 0xBB])),
            ("oversized-window", encodeZstd(sep25Payload, windowDescriptor: 0x70)),
        ]
        for (name, badData) in badPayloads {
            let badHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: badHome) }
            let badSessions = badHome.appendingPathComponent("sessions")
            try writeTranscript(badSessions, "2026/10/07/today.jsonl", modified: "2026-10-07T19:00:00Z", lines: oct07Payload)
            _ = try writeZstd(badSessions, "2026/10/05/\(name).jsonl.zst", modified: "2026-10-05T12:00:00Z", data: badData)
            let badSource = CodexLocalUsageSource(environment: ["CODEX_HOME": badHome.path], timeZoneID: "UTC")
            let badIdentity = try await badSource.resolveIdentity()
            let result = try await badSource.collect(identity: badIdentity, now: now)
            #expect(!result.hasMoreBackfill, "corrupt archive \(name) must not trigger 250ms backfill retry")
            #expect(!result.daily[0].scanComplete, "corrupt archive \(name) must mark scan incomplete")
            // Days strictly after Oct 5 still report; Oct 5 and earlier stay withheld so stored history is never zeroed
            let reportedStarts = result.daily[0].records.map(\.period.start)
            #expect(reportedStarts == [iso("2026-10-06T00:00:00Z"), iso("2026-10-07T00:00:00Z")])
            #expect(tokenDays(result.daily[0]) == [iso("2026-10-07T00:00:00Z"): 1_200])
        }

        // A large truncated archive that exhausts the pass budget caches its failure so older files finish on pass 2 with no retry loop
        let loopHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: loopHome) }
        let loopSessions = loopHome.appendingPathComponent("sessions")
        try writeTranscript(loopSessions, "2026/10/07/today.jsonl", modified: "2026-10-07T19:00:00Z", lines: oct07Payload)
        _ = try writeZstd(loopSessions, "2026/10/05/large-truncated.jsonl.zst", modified: "2026-10-05T12:00:00Z",
                          data: encodeZstd(sep20Payload).dropLast(10))
        try writeTranscript(loopSessions, "2026/10/02/older.jsonl", modified: "2026-10-02T12:00:00Z",
                            lines: codexRollout("oct02", turns: [("2026-10-02T11:00:00Z", 400, 50)]))
        var loopSource = CodexLocalUsageSource(environment: ["CODEX_HOME": loopHome.path], timeZoneID: "UTC")
        loopSource.scanBudget = 16_384
        let loopIdentity = try await loopSource.resolveIdentity()
        let pass1 = try await loopSource.collect(identity: loopIdentity, now: now)
        #expect(pass1.hasMoreBackfill)
        let pass2 = try await loopSource.collect(identity: loopIdentity, now: now)
        #expect(!pass2.hasMoreBackfill)
        #expect(!pass2.daily[0].scanComplete)
        #expect(pass2.daily[0].records.map(\.period.start) == [iso("2026-10-06T00:00:00Z"), iso("2026-10-07T00:00:00Z")])
    }

    @Test("Fast ISO-8601 date parser matches ISO8601DateFormatter across valid and invalid inputs")
    func fastISO8601DateParserParity() {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        let fastSamples = [
            "2026-12-30T18:15:02Z",
            "2026-12-30T18:15:02.5Z",
            "2026-12-30T18:15:02.123Z",
            "2026-12-30T18:15:02.123456Z",
            "2026-12-30T18:15:02.1239Z",
            "2026-12-30T23:59:59.999999999Z",
            "2026-12-30T10:00:00.0009Z",
            "2026-12-30T10:00:01.0001Z",
            "2026-12-30T10:15:02.250-08:00",
            "2026-12-30T23:45:00+05:30",
            "2024-02-29T00:00:00Z",
            "1970-01-01T00:00:00Z",
        ]
        for text in fastSamples {
            let expected = withFrac.date(from: text) ?? whole.date(from: text)
            let fast = CLIUsageSupport.parseISO8601(text)
            #expect(fast != nil, "fast path should parse \(text)")
            if let expected, let fast {
                #expect(abs(fast.timeIntervalSince1970 - expected.timeIntervalSince1970) < 0.000_001, "fast mismatch for \(text)")
            }
        }
        // Millisecond truncation keeps 23:59:59.999999999Z on Dec 30 and preserves exact 1.0s differences
        let endOfDay = CLIUsageSupport.parseISO8601("2026-12-30T23:59:59.999999999Z")!
        #expect(endOfDay < iso("2026-12-31T00:00:00Z"))
        let t0 = CLIUsageSupport.parseISO8601("2026-12-30T10:00:00.0009Z")!
        let t1 = CLIUsageSupport.parseISO8601("2026-12-30T10:00:01.0001Z")!
        #expect(t1.timeIntervalSince(t0) == 1.0)

        let fallbackSamples = [
            "1582-10-05T00:00:00Z",
            "0001-01-01T00:00:00Z",
            "2026-12-30t10:15:02.250-08:00",
            "2026-02-29T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-10-32T00:00:00Z",
            "2026-10-07T25:00:00Z",
            "not-a-date",
            "",
        ]
        for text in fallbackSamples {
            #expect(CLIUsageSupport.parseISO8601(text) == nil, "fast path should reject \(text)")
            let expected = withFrac.date(from: text) ?? whole.date(from: text)
            let actual = CLIUsageSupport.date(text)
            if let expected, let actual {
                #expect(abs(actual.timeIntervalSince1970 - expected.timeIntervalSince1970) < 0.000_001, "fallback mismatch for \(text)")
            } else {
                #expect(actual == expected, "nil mismatch for \(text)")
            }
        }
    }

    @Test("Missing Codex transcript roots preserve last-good local history instead of replacing it with zero")
    func missingCodexTranscriptsPreserveHistory() async throws {
        let (home, source) = try budgetLimitedCodex()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = iso("2026-10-07T20:00:00Z")
        let database = try UsageDatabase()
        let sampler = UsageSampler(database: database, sources: [source])
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let series = try #require(await database.snapshots().first?.series.first { $0.key.metric == .tokens(.inputOutputIncludingCache) })
        let query = try DailyQuery(from: now, through: now, timeZoneID: "UTC")
        #expect(try await database.dailySeries(series, query: query).recordedTotal?.amount == 1_200)
        try FileManager.default.removeItem(at: home.appendingPathComponent("sessions"))
        await sampler.refresh(.user, now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        #expect(try await database.dailySeries(series, query: query).recordedTotal?.amount == 1_200)
    }

    @Test("Codex local history withholds every day while a transcript directory cannot be listed")
    func codexUnreadableDirectoryWithholdsDays() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = home.appendingPathComponent("sessions")
        let locked = sessions.appendingPathComponent("2026/10/06")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: home)
        }
        try writeTranscript(sessions, "2026/10/07/rollout-2026-10-07T18-00-00-today.jsonl", modified: "2026-10-07T19:00:00Z",
                            lines: codexRollout("today", turns: [("2026-10-07T19:00:00Z", 1_000, 200)]))
        try writeTranscript(sessions, "2026/10/06/rollout-2026-10-06T18-00-00-hidden.jsonl", modified: "2026-10-06T19:00:00Z",
                            lines: codexRollout("hidden", turns: [("2026-10-06T19:00:00Z", 500, 100)]))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let source = CodexLocalUsageSource(environment: ["CODEX_HOME": home.path], timeZoneID: "UTC")
        let identity = try await source.resolveIdentity()
        let now = iso("2026-10-07T20:00:00Z")
        let blocked = try await source.collect(identity: identity, now: now).daily[0]
        #expect(blocked.records.isEmpty)
        #expect(!blocked.scanComplete)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        let restored = try await source.collect(identity: identity, now: now).daily[0]
        #expect(restored.records.count == 30)
        #expect(tokenDays(restored) == [iso("2026-10-06T00:00:00Z"): 600, iso("2026-10-07T00:00:00Z"): 1_200])
    }

    @Test("Claude local history shows today's in-progress transcript as partial and omits days before the chart window")
    func claudeToday() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func assistant(_ id: String, at: String, stop: String, input: Int, output: Int, cacheRead: Int = 0) -> [String: Any] {
            ["type": "assistant", "timestamp": at, "requestId": "req-\(id)", "message": ["id": id, "stop_reason": stop,
                "usage": ["input_tokens": input, "output_tokens": output, "cache_read_input_tokens": cacheRead,
                          "cache_creation_input_tokens": 0, "service_tier": "standard"]]]
        }
        let projects = home.appendingPathComponent("projects/-fixture-project")
        try writeTranscript(projects, "11111111-1111-4111-8111-111111111111.jsonl", modified: "2026-08-20T10:00:00Z",
                            lines: [assistant("old", at: "2026-08-20T10:00:00Z", stop: "end_turn", input: 5_000, output: 0)])
        let inFlight = String(decoding: try data(assistant("m3", at: "2026-10-07T19:59:00Z", stop: "end_turn", input: 1_000, output: 0)), as: UTF8.self)
        try writeTranscript(projects, "22222222-2222-4222-8222-222222222222.jsonl", modified: "2026-10-07T19:59:00Z", lines: [
            ["type": "user", "timestamp": "2026-10-07T18:00:00Z", "message": ["role": "user"]],
            assistant("m1", at: "2026-10-07T18:00:01Z", stop: "tool_use", input: 10, output: 20, cacheRead: 70),
            assistant("m1", at: "2026-10-07T18:00:02Z", stop: "tool_use", input: 10, output: 20, cacheRead: 70),
            assistant("m2", at: "2026-10-07T18:05:00Z", stop: "end_turn", input: 1, output: 2)
        ], trailing: inFlight)
        let source = ClaudeLocalUsageSource(environment: ["CLAUDE_CONFIG_DIR": home.path], timeZoneID: "UTC")
        let batch = try await source.collect(identity: try await source.resolveIdentity(), now: iso("2026-10-07T20:00:00Z")).daily[0]
        #expect(batch.records.first?.period.start == iso("2026-09-08T00:00:00Z"))
        #expect(tokenDays(batch) == [iso("2026-10-07T00:00:00Z"): 103])
        #expect(batch.records.allSatisfy { $0.coverage == .partial })
        #expect(!batch.scanComplete)
    }

    @Test("Claude collector verifies the selected account before and after collection under a Claude Code session, passing children only their environment")
    func claudeCollectorFixture() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath()
        let config = try data(["oauthAccount": ["accountUuid": "a1", "organizationUuid": "o1", "emailAddress": "fixture@example.invalid"]])
        let status = try result(["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": "fixture@example.invalid",
                                 "orgId": "o1", "configDirectory": home.path, "subscriptionType": "max", "planTier": "max_20x"])
        let initialized = try data(["type": "control_response", "response": ["request_id": "init", "response": ["account": [
            "email": "fixture@example.invalid", "apiProvider": "firstParty", "subscriptionType": "Claude Ultra"]]]])
        let usage = try data(["type": "control_response", "response": ["request_id": "usage", "response": ["rate_limits_available": true,
            "rate_limits": ["five_hour": ["utilization": 10], "seven_day": ["utilization": 20]]]]])
        let empty = try result()
        // An app opened from a Claude Code shell inherits that session's variables, none of which select a credential
        let session = ["CLAUDE_CODE_MESSAGING_TOKEN": "synthetic-session", "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/fixture.sock",
                       "CLAUDE_CODE_SESSION_ID": "s1", "CLAUDE_CODE_ENTRYPOINT": "cli", "CLAUDE_CODE_EXECPATH": "/tmp/claude",
                       "CLAUDE_CODE_CHILD_SESSION": "1", "CLAUDE_CODE_SESSION_ATTENDED": "1", "CLAUDE_CODE_SUBAGENT_MODEL": "fixture",
                       "CLAUDECODE": "1", "CLAUDE_PID": "1", "CLAUDE_EFFORT": "high", "CLAUDE_AGENT_SDK_VERSION": "0.0.0"]
        let environment = ["LANG": "en_US.UTF-8", "CLAUDE_CONFIG_DIR": "", "AGENT_TRAY_FIXTURE_SECRET": "leak", "HTTPS_PROXY": "http://fixture.invalid"]
            .merging(session) { $1 }
        var runtime = CLIRuntime()
        runtime.read = { _ in config }
        // An empty CLAUDE_CONFIG_DIR selects the default folder, which runs with the variable unset and HOME pinned
        let expected = ["LANG": "en_US.UTF-8", "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "HTTPS_PROXY": "http://fixture.invalid",
                        "USER": NSUserName()]
        runtime.run = { url, arguments, child in
            #expect(child == expected)
            #expect(arguments == ["auth", "status", "--json"])
            return status
        }
        runtime.exchange = { _, args, initial, child, handler in
            #expect(child == expected)
            #expect(args == ClaudeUsageSource.arguments)
            let initialObject = try CLIUsageSupport.object(initial)
            #expect(initialObject["type"] as? String == "control_request")
            #expect(handler(initialized).input.count == 1)
            #expect(handler(usage).finished)
            return empty
        }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: environment, runtime: runtime)
        let identity = try await source.resolveIdentity()
        #expect(identity.scopes[0].id == UsageScope.identity(["claude", "a1", "o1"]))
        let collection = try await source.collect(identity: identity, now: now)
        #expect(collection.updates.count == 4)
        #expect(identity.scopes[0].label == "Account")
        // The plan arrives with the read, under the name Claude Code gives it
        #expect(identity.connection.plan == nil)
        #expect(collection.plan == Plan(code: "max_20x", name: "Claude Ultra"))
        // The account Claude Code recorded must be the one its status reports
        var mismatchedRuntime = runtime
        mismatchedRuntime.read = { _ in try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": "a1", "organizationUuid": "o1",
                                                                                                     "emailAddress": "other@example.invalid"]]) }
        let wrong = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: environment, runtime: mismatchedRuntime)
        await #expect(throws: SourceFailure.unavailable) { try await wrong.resolveIdentity() }
        // A session that starts as another account never reports usage for this one
        let otherSession = try data(["type": "control_response", "response": ["request_id": "init", "response": ["account": ["email": "other@example.invalid", "apiProvider": "firstParty"]]]])
        var otherRuntime = runtime
        otherRuntime.exchange = { _, _, _, _, handler in _ = handler(otherSession); _ = handler(usage); return empty }
        let other = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: environment, runtime: otherRuntime)
        await #expect(throws: SourceFailure.unavailable) { try await other.collect(identity: identity, now: now) }
    }

    @Test("Claude's identity comes from the CLI's auth status and its account config, never its login token")
    func claudeIdentityWithoutToken() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath()
        let config = try data(["oauthAccount": ["accountUuid": "a1", "organizationUuid": "o1", "emailAddress": "fixture@example.invalid"]])
        let status = try result(["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": "fixture@example.invalid",
                                 "orgId": "o1", "configDirectory": home.path])
        let calls = CallLog()
        var runtime = CLIRuntime()
        runtime.run = { url, arguments, _ in calls.append(([url.lastPathComponent] + arguments).joined(separator: " ")); return status }
        runtime.read = { url in calls.append("read " + url.lastPathComponent); return config }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime)
        #expect(try await source.resolveIdentity().scopes.map(\.id) == [UsageScope.identity(["claude", "a1", "o1"])])
        #expect(calls.entries == ["true auth status --json", "read .claude.json"])
    }

    /// Claude Code 2.1.292 and 2.1.295 pick their keychain item by `$USER` and read as signed out without it. The fixture CLI
    /// does the same, and fails outright if an unrelated secret reaches it
    @Test("A signed-in Claude CLI stays signed in under the app's environment, with or without an inherited USER",
          arguments: [nil, "someone-else"])
    func claudeChildKeepsLoginUser(inherited: String?) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath()
        let executable = directory.appendingPathComponent("claude")
        try Data("""
        #!/bin/sh
        [ -n "$OPENAI_API_KEY$AGENT_TRAY_FIXTURE_SECRET" ] && exit 3
        if [ "$USER" = "\(NSUserName())" ]; then
          echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","email":"fixture@example.invalid","orgId":"o1","configDirectory":"\(home.path)"}'
        else
          echo '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'; exit 1
        fi
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var runtime = CLIRuntime()
        runtime.read = { _ in try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": "a1", "organizationUuid": "o1",
                                                                                           "emailAddress": "fixture@example.invalid"]]) }
        var environment = ["PATH": "/usr/bin:/bin", "OPENAI_API_KEY": "leak", "AGENT_TRAY_FIXTURE_SECRET": "leak"]
        environment["USER"] = inherited
        let source = ClaudeUsageSource(executable: executable, environment: environment, runtime: runtime)
        #expect(try await source.resolveIdentity().scopes.map(\.id) == [UsageScope.identity(["claude", "a1", "o1"])])
    }

    /// Claude Code 2.1.295 creates `~/.claude` on its first run, after the source captured its home. Foundation then gives
    /// URLs for that directory a trailing slash, so the same path must still match
    @Test("A first Claude sign-in reads after the CLI creates the default configuration directory")
    func claudeHomeCreatedAfterLaunch() async throws {
        let user = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: user) }
        let home = user.appendingPathComponent(".claude")
        let status = try result(["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": "fixture@example.invalid",
                                 "orgId": "o1", "configDirectory": home.path])
        var runtime = CLIRuntime()
        runtime.run = { _, _, _ in status }
        runtime.read = { _ in try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": "a1", "organizationUuid": "o1",
                                                                                           "emailAddress": "fixture@example.invalid"]]) }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: ["HOME": user.path],
                                       runtime: runtime, userHome: user)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        #expect(try await source.resolveIdentity().scopes.map(\.id) == [UsageScope.identity(["claude", "a1", "o1"])])
    }

    /// Claude Code 2.1.295 keeps its global config at `join(os.homedir(), ".claude.json")` without resolving `~/.claude`, so a
    /// dotfiles symlink must not move the account read next to the link's target
    @Test("A symlinked Claude configuration directory still reads the account from the home directory")
    func claudeHomeSymlinkReadsHomeConfig() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let user = root.appendingPathComponent("user"), target = root.appendingPathComponent("dotfiles/claude")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: user.appendingPathComponent(".claude"), withDestinationURL: target)
        func account(_ id: String, _ email: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": id, "organizationUuid": "o1", "emailAddress": email]])
        }
        try account("a1", "fixture@example.invalid").write(to: user.appendingPathComponent(".claude.json"))
        try account("decoy", "decoy@example.invalid").write(to: root.appendingPathComponent("dotfiles/.claude.json"))
        let status = try result(["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": "fixture@example.invalid",
                                 "orgId": "o1", "configDirectory": user.appendingPathComponent(".claude").path])
        var runtime = CLIRuntime()
        runtime.run = { _, _, _ in status }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: ["HOME": user.path],
                                       runtime: runtime, userHome: user)
        #expect(try await source.resolveIdentity().scopes.map(\.id) == [UsageScope.identity(["claude", "a1", "o1"])])
    }

    /// A fixture `claude` that keeps its login in a file beside itself, as the real CLI keeps one in the keychain. Its
    /// login prints what Claude Code 2.1.295 prints, then waits for a browser callback, which the test sends by creating
    /// `callback`, or for a pasted code on stdin, which Agent Meter never types
    private func signInFixture() throws -> (directory: URL, source: ClaudeUsageSource) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("claude")
        try Data("""
        #!/bin/bash
        dir=$(dirname "$0")
        if [ "$*" = "auth status --json" ]; then
          [ -f "$dir/logged-in" ] && { echo '{"loggedIn":true,"authMethod":"claude.ai"}'; exit 0; }
          echo '{"loggedIn":false,"authMethod":"none"}'; exit 1
        fi
        [ "$*" = "auth login --claudeai" ] || exit 9
        echo "login USER=$USER secret=${AGENT_TRAY_FIXTURE_SECRET:-none}" >> "$dir/login.log"
        [ -f "$dir/fail" ] && { echo "Login failed: fixture" >&2; exit 1; }
        echo "Opening browser to sign in…"
        echo "If the browser didn't open, visit: https://fixture.invalid/oauth"
        printf 'Paste code here if prompted > '
        echo $$ > "$dir/prompted"
        until [ -f "$dir/callback" ]; do
          if read -t 1 code; then echo "typed a code" >> "$dir/login.log"; exit 4; fi
        done
        touch "$dir/logged-in"; echo "Login successful."
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (directory, ClaudeUsageSource(executable: executable, environment: ["PATH": "/usr/bin:/bin", "AGENT_TRAY_FIXTURE_SECRET": "leak"]))
    }

    /// The CLI's process id once it prints its code prompt
    private func prompted(_ directory: URL) async throws -> pid_t {
        let file = directory.appendingPathComponent("prompted")
        for _ in 0..<1200 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(25)) }
        return try #require(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno != ESRCH }

    @Test("Claude sign-in waits at the CLI's code prompt until the browser finishes, as the login user, and leaves a login alone")
    func claudeSignIn() async throws {
        let (directory, source) = try signInFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let task = Task { try await source.signIn(session: SignInSession { _ in }) }
        let pid = try await prompted(directory)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(isRunning(pid))
        try Data().write(to: directory.appendingPathComponent("callback"))
        try await task.value
        try await source.signIn(session: SignInSession { _ in })
        let log = try String(contentsOf: directory.appendingPathComponent("login.log"), encoding: .utf8)
        #expect(log == "login USER=\(NSUserName()) secret=none\n")
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("logged-in").path))
    }

    @Test("A failed Claude sign-in is unavailable, never a login")
    func claudeSignInFails() async throws {
        let (directory, source) = try signInFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("fail"))
        await #expect(throws: SourceFailure.unavailable) { try await source.signIn(session: SignInSession { _ in }) }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("logged-in").path))
    }

    @Test("Cancelling a Claude sign-in at the code prompt stops and reaps the CLI before it returns")
    func claudeSignInCancels() async throws {
        let (directory, source) = try signInFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = ContinuousClock.now
        let task = Task { try await source.signIn(session: SignInSession { _ in }) }
        let pid = try await prompted(directory)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!isRunning(pid))
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("logged-in").path))
    }

    @Test("A Claude sign-in nobody finishes times out and reaps the CLI")
    func claudeSignInTimesOut() async throws {
        let (directory, _) = try signInFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var runtime = CLIRuntime()
        runtime.signIn = { url, arguments, environment, _, _ in
            try await ProcessRunner.exchange(executable: url, arguments: arguments, environment: environment, timeout: 1.5,
                                             outputLimitBytes: 256 * 1_024) { _ in ProcessExchangeStep() }
        }
        let source = ClaudeUsageSource(executable: directory.appendingPathComponent("claude"), environment: ["PATH": "/usr/bin:/bin"], runtime: runtime)
        await #expect(throws: SourceFailure.timedOut) { try await source.signIn(session: SignInSession { _ in }) }
        #expect(!isRunning(try await prompted(directory)))
        #expect(try String(contentsOf: directory.appendingPathComponent("login.log"), encoding: .utf8) == "login USER=\(NSUserName()) secret=none\n")
    }

    @Test("A Claude credential, account, or provider override is unavailable before any process starts",
          arguments: ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"])
    func claudeCredentialOverride(key: String) async {
        var runtime = CLIRuntime()
        runtime.run = { url, _, _ in Issue.record("started \(url.lastPathComponent)"); return try self.result() }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                       environment: ["PATH": "/usr/bin:/bin", "CLAUDECODE": "1", key: "synthetic"], runtime: runtime)
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
    }

    /// A configured folder's login and account: `auth status` runs with the folder's variable, and the account comes from
    /// the folder's own `.claude.json`, never the default login's in the home directory
    private func configuredClaude(_ configured: URL, directory: URL, user: URL) throws -> (ClaudeUsageSource, CallLog) {
        func account(_ id: String, _ email: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": id, "organizationUuid": "o1", "emailAddress": email]])
        }
        try account("a2", "second@example.invalid").write(to: directory.appendingPathComponent(".claude.json"))
        try account("decoy", "decoy@example.invalid").write(to: user.appendingPathComponent(".claude.json"))
        let status = try result(["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty", "email": "second@example.invalid",
                                 "orgId": "o1", "configDirectory": configured.path])
        let calls = CallLog()
        var runtime = CLIRuntime()
        runtime.run = { _, arguments, environment in
            calls.append(arguments.joined(separator: " ") + " CLAUDE_CONFIG_DIR=" + (environment["CLAUDE_CONFIG_DIR"] ?? "unset"))
            return status
        }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                       environment: ["HOME": user.path, "CLAUDE_CONFIG_DIR": configured.path], runtime: runtime, userHome: user)
        return (source, calls)
    }

    @Test("A configured Claude folder reads its own login and account")
    func configuredClaudeFolder() async throws {
        let user = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = user.appendingPathComponent(".claude-2")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: user) }
        let (source, calls) = try configuredClaude(folder, directory: folder, user: user)
        #expect(try await source.resolveIdentity().scopes.map(\.id) == [UsageScope.identity(["claude", "a2", "o1"])])
        #expect(calls.entries == ["auth status --json CLAUDE_CONFIG_DIR=\(folder.path)"])
        #expect(source.connection.id == CLIUsageSupport.connection(provider: .claude, home: folder, local: false).id)
    }

    /// Claude Code hashes the variable's exact value into its keychain item's name, so a symlinked folder keeps the path
    /// you chose, not the folder it points to
    @Test("A symlinked Claude folder passes its link path to the CLI unresolved")
    func symlinkedClaudeFolder() async throws {
        let user = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let target = user.appendingPathComponent("elsewhere/claude"), link = user.appendingPathComponent(".claude-2")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: user) }
        let (source, calls) = try configuredClaude(link, directory: target, user: user)
        #expect(try await source.resolveIdentity().scopes.map(\.id) == [UsageScope.identity(["claude", "a2", "o1"])])
        #expect(calls.entries == ["auth status --json CLAUDE_CONFIG_DIR=\(link.path)"])
    }

    @Test("A relative Claude configuration folder is unavailable before any process starts")
    func relativeClaudeFolder() async {
        var runtime = CLIRuntime()
        runtime.run = { url, _, _ in Issue.record("started \(url.lastPathComponent)"); return try self.result() }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                       environment: ["CLAUDE_CONFIG_DIR": "relative-fixture"], runtime: runtime)
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
    }

    @Test("Matched exchange responses succeed after intentional SIGTERM or SIGKILL shutdown")
    func intentionalExchangeShutdown() throws {
        for exit: Int32 in [15, 9] {
            let exchange = CLIProtocolExchange(kind: .codex, requests: [.init(id: "account", method: "account/read", parameters: [:])])
            _ = exchange.receive(try data(["id": "init", "result": [:]]))
            #expect(exchange.receive(try data(["id": "account", "result": ["account": NSNull()]])).finished)
            let response = try exchange.response("account", process: result(exit: exit))
            #expect(try CLIUsageSupport.object(response)["account"] is NSNull)
        }
    }

    @Test("Claude normalized windows avoid counting legacy model aliases twice")
    func normalizedClaudeWindows() throws {
        let collection = try ClaudeUsageSource.decode(data(["rate_limits_available": true, "rate_limits": [
            "five_hour": ["utilization": 10], "seven_day": ["utilization": 20], "legacy_model_alias": ["utilization": 30],
            "model_scoped": [["display_name": "Fixture model", "utilization": 30]],
            "limits": [["kind": "session", "percent": 10], ["kind": "weekly_all", "percent": 20],
                       ["kind": "weekly_scoped", "percent": 30, "scope": ["model": ["display_name": "Fixture model"]]]]
        ]]), scope: scope, now: now)
        #expect(collection.updates.count == 5)
        #expect(collection.updates.filter { if case .reported = $0 { return true }; return false }.count == 3)
    }

    @Test("Codex resumed subsets reconcile cumulative totals across files without double counting")
    func resumedSubset() throws {
        var scan = LocalTranscriptScan(since: iso("2027-01-15T00:00:00Z"))
        func input(_ count: Int64) -> TokenBreakdown { TokenBreakdown(input: count, output: 0)! }
        let first = LocalTokenEvent(id: "completion1", timestamp: now, tokens: input(100), sessionID: "session", cumulative: input(100))
        let second = LocalTokenEvent(id: "completion2", timestamp: now, tokens: input(50), sessionID: "session", cumulative: input(150))
        let resumedSecond = LocalTokenEvent(id: "completion2", timestamp: now.addingTimeInterval(10), tokens: input(150), sessionID: "session", cumulative: input(150))
        scan.add(first); scan.add(second); scan.add(resumedSecond)
        let batch = try scan.batches(provider: .codex, scope: scope, sourceID: "test", timeZoneID: "UTC", now: now, pricedAs: "openai")[0]
        #expect(batch.records.map(\.value) == [150])
    }

    @Test("Codex fixture executes the production process exchange in a configured CODEX_HOME, without unrelated variables")
    func codexCollectorFixture() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let claims = try data(["email": "fixture@example.invalid", "https://api.openai.com/auth": ["chatgpt_account_id": "workspace", "chatgpt_user_id": "user"]])
        let payload = claims.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        try data(["auth_mode": "chatgpt", "tokens": ["account_id": "workspace", "id_token": "fixture.\(payload).fixture", "access_token": "fixture.\(payload).fixture"]]).write(to: home.appendingPathComponent("auth.json"))
        let script = #"""
        #!/usr/bin/perl
        use strict; use warnings; use JSON::PP;
        $| = 1;
        my $initialized = 0;
        die "inherited an unrelated variable" if exists $ENV{AGENT_TRAY_FIXTURE_SECRET};
        while (my $line = <STDIN>) {
            my $request = decode_json($line);
            my $method = $request->{method};
            die "not initialized" if $method ne "initialize" && !$initialized;
            if ($method eq "initialized") { next; }
            my $result;
            if ($method eq "initialize") { $result = {codexHome => $ENV{CODEX_HOME}}; $initialized = 1; }
            elsif ($method eq "config/read") { $result = {config => {model_provider => "openai", cli_auth_credentials_store => "file"}, origins => {}, layers => []}; }
            elsif ($method eq "account/read") { $result = {account => {type => "chatgpt", email => "fixture\@example.invalid"}}; }
            elsif ($method eq "account/rateLimits/read") { $result = {rateLimits => {limitId => "codex", primary => {usedPercent => 25, windowDurationMins => 10080}, credits => {balance => "2", unlimited => JSON::PP::false}}}; }
            elsif ($method eq "account/usage/read") { $result = {dailyUsageBuckets => [{startDate => "2026-10-01", tokens => 123}]}; }
            else { die "unexpected method"; }
            print encode_json({id => $request->{id}, result => $result}), "\n";
        }
        """#
        let executable = home.appendingPathComponent("codex-fixture")
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("""
        cli_auth_credentials_store='file'
        [model_providers.azure]
        base_url = "https://fixture.invalid"
        env_key = "AZURE_KEY"
        requires_openai_auth = false
        """.utf8).write(to: home.appendingPathComponent("config.toml"))
        let source = CodexUsageSource(executable: executable, environment: ["CODEX_HOME": home.path, "AGENT_TRAY_FIXTURE_SECRET": "leak"])
        let identity = try await source.resolveIdentity()
        #expect(identity.scopes[0].id == UsageScope.identity(["codex", "workspace", "user"]))
        let collection = try await source.collect(identity: identity, now: now)
        #expect(collection.daily[0].records.map(\.value) == [123])
        #expect(collection.updates.contains { if case .reported(let reading) = $0, case .credits(let value) = reading.value { return value == 2 }; return false })
        let wrongClaims = try data(["https://api.openai.com/auth": ["chatgpt_account_id": "workspace", "chatgpt_user_id": "wrong-user"]]).base64EncodedString()
        try data(["tokens": ["account_id": "workspace", "id_token": "fixture.\(payload).fixture", "access_token": "fixture.\(wrongClaims).fixture"]]).write(to: home.appendingPathComponent("auth.json"))
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
        try data(["auth_mode": "apikey", "OPENAI_API_KEY": "synthetic-secret"]).write(to: home.appendingPathComponent("auth.json"))
        await #expect(throws: SourceFailure.signedOut) { try await source.collect(identity: identity, now: now) }
    }

    @Test("Finder PATH discovers NVM Codex in numeric version order and uses its native binary")
    func finderExecutableDiscovery() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        #if arch(arm64)
        let platform = "codex-darwin-arm64", triple = "aarch64-apple-darwin"
        #else
        let platform = "codex-darwin-x64", triple = "x86_64-apple-darwin"
        #endif
        for version in ["v24.9.0", "v24.18.0"] {
            let root = home.appendingPathComponent(".nvm/versions/node/\(version)")
            let package = root.appendingPathComponent("lib/node_modules/@openai/codex")
            let script = package.appendingPathComponent("bin/codex.js")
            let native = package.appendingPathComponent("node_modules/@openai/\(platform)/vendor/\(triple)/bin/codex")
            for file in [script, native] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            }
            let bin = root.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("codex"), withDestinationURL: script)
        }
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CODEX_HOME": "/tmp/fixture-auth-home"]
        let resolved = try CLIUsageSupport.executable("codex", explicit: nil, environment: environment)
        #expect(resolved.path.contains("v24.18.0/"))
        #expect(resolved.path.hasSuffix("vendor/\(triple)/bin/codex"))
        let selection = AccountProvider.codex.defaultSelection(environment)
        #expect(CLIUsageSupport.codexEnvironment(executable: resolved, environment: environment, selection: selection) ==
                environment.merging(["USER": NSUserName()]) { $1 })
        let wrapper = home.appendingPathComponent(".nvm/versions/node/v24.18.0/bin/codex")
        let node = wrapper.deletingLastPathComponent().appendingPathComponent("node")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: node)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
        let child = CLIUsageSupport.codexEnvironment(executable: wrapper, environment: environment, selection: selection)
        #expect(child["PATH"] == wrapper.deletingLastPathComponent().path + ":" + environment["PATH"]!)
        #expect(child["CODEX_HOME"] == environment["CODEX_HOME"])
        #expect(environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
    }

    @Test("Claude confirms logout from the CLI's own status")
    func claudeLogout() async throws {
        let loggedOut = try result(["loggedIn": false], exit: 1)
        var runtime = CLIRuntime()
        runtime.run = { _, _, _ in loggedOut }
        runtime.read = { url in Issue.record("Read \(url.lastPathComponent) while signed out"); throw SourceFailure.unavailable }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime)
        await #expect(throws: SourceFailure.signedOut) { try await source.resolveIdentity() }
    }

    @Test("An ambiguous Claude auth status cannot detach an account")
    func claudeMissingLoggedInField() async throws {
        let empty = try result([:])
        var runtime = CLIRuntime()
        runtime.run = { _, _, _ in empty }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime)
        await #expect(throws: SourceFailure.invalidResponse) { try await source.resolveIdentity() }
    }

    @Test("Claude sign-out requires a JSON boolean", arguments: ["0", "1", "null", "\"false\""])
    func claudeInvalidLoggedInType(value: String) async throws {
        let status = ProcessResult(standardOutput: Data("{\"loggedIn\":\(value)}".utf8), standardError: Data(), exitCode: 1, timedOut: false)
        var runtime = CLIRuntime()
        runtime.run = { _, _, _ in status }
        let source = ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime)
        await #expect(throws: SourceFailure.invalidResponse) { try await source.resolveIdentity() }
    }

    @Test("Codex main quota aliases use the producer's default limit ID", arguments: [true, false])
    func codexDefaultLimitID(explicitNull: Bool) throws {
        var main: [String: Any] = ["primary": ["usedPercent": 25, "windowDurationMins": 10_080], "credits": NSNull()]
        if explicitNull { main["limitId"] = NSNull() }
        let extra: [String: Any] = ["primary": ["usedPercent": 10, "windowDurationMins": 300], "limitName": "Additional"]
        let updates = try CodexUsageSource.decodeLimits(data(["rateLimits": main, "rateLimitsByLimitId": ["codex": main, "extra": extra]]), scope: scope, now: now)
        let allowances = updates.compactMap { update -> MetricReading? in
            if case .reported(let reading) = update, case .allowance = reading.value { return reading }
            return nil
        }
        #expect(allowances.count == 2)
        #expect(allowances.filter { $0.key.metric == "allowance.weekly" }.count == 1)
        #expect(allowances.filter { $0.label.hasPrefix("Additional") }.count == 1)
    }

    @Test("Production no-prompt account and local collectors return sanitized summary only", .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_LIVE_CLI_PROBE"] == "1"))
    func liveProductionSources() async throws {
        for source: any UsageSource in [ClaudeUsageSource(), CodexUsageSource(), GrokUsageSource(), AntigravityUsageSource(),
                                         ClaudeLocalUsageSource(), CodexLocalUsageSource()] {
            let identity = try await source.resolveIdentity()
            let collection = try await source.collect(identity: identity, now: Date())
            #expect(!identity.scopes.isEmpty)
            #expect(collection.updates.allSatisfy { update in identity.scopes.contains { $0.id == update.key.scopeID } })
            #expect(collection.daily.allSatisfy { batch in identity.scopes.contains { $0.id == batch.series.key.scopeID } })
            let readings = collection.updates.filter { if case .reported = $0 { return true }; return false }.count
            print("CLI_PROBE source=\(source.sourceID) scopes=\(identity.scopes.count) reported=\(readings) dailySeries=\(collection.daily.count) dailyRows=\(collection.daily.reduce(0) { $0 + $1.records.count }) scanComplete=\(collection.daily.allSatisfy(\.scanComplete))")
            if source.reportsAllowances { #expect(readings > 0) }
            else { #expect(collection.daily.reduce(0) { $0 + $1.records.count } > 0) }
        }
    }
}

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var entries: [String] { lock.withLock { recorded } }
    func append(_ entry: String) { lock.withLock { recorded.append(entry) } }
}
