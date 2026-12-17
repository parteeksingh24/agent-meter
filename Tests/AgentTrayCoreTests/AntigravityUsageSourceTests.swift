import Foundation
import Testing
@testable import AgentTrayCore

/// `agy usage --json` 1.5.24's answer, with the fields Agent Meter reads and illustrative values, in the shape captured on
/// Dec 5, 2026. Claude and GPT is untouched, so its buckets report the Unix epoch
private let live = #"""
{"conversation_id":"","status":"SUCCESS","response":"Usage","duration_seconds":0,"num_turns":0,
 "usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},
 "command":{"name":"usage","data":{"description":"Quota","groups":[
   {"name":"Gemini Models","description":"Models within this group","buckets":[
     {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9,"reset_time":"2026-12-14T08:00:00Z"},
     {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-06T12:00:00Z"}]},
   {"name":"Claude and GPT models","description":"Models within this group","buckets":[
     {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
     {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
"""#

/// `agy usage --json` 1.5.29's answer, in the shape captured on Dec 11, 2026, with illustrative values. A bucket whose
/// window has not started has no `reset_time`, where 1.5.24 wrote the Unix epoch
private let withoutResets = #"""
{"conversation_id":"","status":"SUCCESS","response":"Usage","duration_seconds":0,"num_turns":0,
 "usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},
 "command":{"name":"usage","data":{"description":"Quota","groups":[
   {"name":"Gemini Models","description":"Models within this group","buckets":[
     {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-14T08:00:00Z"},
     {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","disabled":true,"remaining_fraction":1}]},
   {"name":"Claude and GPT models","description":"Models within this group","buckets":[
     {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},
     {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}
"""#

@Suite("Antigravity plan limits through agy usage")
struct AntigravityUsageSourceTests {
    private let now = Date(timeIntervalSince1970: 1_796_500_000)
    private let scope = UsageScope(id: "antigravity-account", kind: .account, label: "Account")
    private let pool = "allowance.group.\(UsageScope.identity(["Claude and GPT models"]))"

    private struct Window: Equatable {
        let metric: String
        let label: String
        let used: Double
        let minutes: Int?
        let resetsAt: Date?
    }

    private func windows(_ updates: [MetricUpdate]) -> [Window] {
        updates.compactMap { update in
            guard case .reported(let reading) = update, case .allowance(let allowance) = reading.value else { return nil }
            return Window(metric: reading.key.metric, label: reading.label, used: (allowance.usedPercent * 100).rounded() / 100,
                          minutes: allowance.windowMinutes, resetsAt: allowance.resetsAt)
        }
    }

    private func unsupported(_ updates: [MetricUpdate]) -> [String] {
        updates.compactMap { if case .unsupported(let key) = $0 { key.metric } else { nil } }
    }

    private func decode(_ body: String) throws -> [MetricUpdate] {
        try AntigravityUsageSource.decode(Data(body.utf8), scope: scope, now: now)
    }

    @Test("Gemini's windows are the account's; Claude and GPT is a pool named after its group")
    func liveShape() throws {
        let read = windows(try decode(live))
        #expect(read == [
            Window(metric: "allowance.weekly", label: "Weekly", used: 10, minutes: 10_080, resetsAt: CLIUsageSupport.date("2026-12-14T08:00:00Z")),
            Window(metric: "allowance.five-hour", label: "5 hours", used: 25, minutes: 300, resetsAt: CLIUsageSupport.date("2026-12-06T12:00:00Z")),
            Window(metric: "\(pool).weekly", label: "Claude and GPT · Weekly", used: 0, minutes: 10_080, resetsAt: nil),
            Window(metric: "\(pool).five-hour", label: "Claude and GPT · 5 hours", used: 0, minutes: 300, resetsAt: nil),
        ])
        #expect(unsupported(try decode(live)).isEmpty)
    }

    @Test("A bucket without a reset_time, as agy 1.5.29 answers for a window that has not started, reads with no reset")
    func missingReset() throws {
        let updates = try decode(withoutResets)
        #expect(windows(updates) == [
            Window(metric: "allowance.weekly", label: "Weekly", used: 100, minutes: 10_080, resetsAt: CLIUsageSupport.date("2026-12-14T08:00:00Z")),
            Window(metric: "\(pool).weekly", label: "Claude and GPT · Weekly", used: 0, minutes: 10_080, resetsAt: nil),
            Window(metric: "\(pool).five-hour", label: "Claude and GPT · 5 hours", used: 0, minutes: 300, resetsAt: nil),
        ])
        #expect(unsupported(updates) == ["allowance.five-hour"])
    }

    @Test("A used bucket without a reset_time keeps its percent, and a null reset_time reads as a missing one")
    func usedWithoutReset() throws {
        let used = withoutResets.replacingOccurrences(of: #""window":"weekly","remaining_fraction":1}"#,
                                                      with: #""window":"weekly","remaining_fraction":0.4}"#)
        #expect(windows(try decode(used))[1] == Window(metric: "\(pool).weekly", label: "Claude and GPT · Weekly", used: 60,
                                                       minutes: 10_080, resetsAt: nil))
        let null = withoutResets.replacingOccurrences(of: #""window":"weekly","remaining_fraction":1}"#,
                                                      with: #""window":"weekly","remaining_fraction":1,"reset_time":null}"#)
        #expect(windows(try decode(null)) == windows(try decode(withoutResets)))
    }

    @Test("A whole and a fractional remaining_fraction both read as percent used")
    func fractionTypes() throws {
        let whole = live.replacingOccurrences(of: #""remaining_fraction":0.9"#, with: #""remaining_fraction":0"#)
        #expect(windows(try decode(whole)).first?.used == 100)
        let half = live.replacingOccurrences(of: #""remaining_fraction":0.9"#, with: #""remaining_fraction":0.5"#)
        #expect(windows(try decode(half)).first?.used == 50)
    }

    @Test("A disabled bucket reads as unsupported, so its last reading never lingers, and an unknown window is skipped")
    func skipped() throws {
        let body = live
            .replacingOccurrences(of: #""id":"3p-weekly","#, with: #""id":"3p-weekly","disabled":true,"#)
            .replacingOccurrences(of: #""window":"5h","remaining_fraction":1,"#, with: #""window":"daily","remaining_fraction":1,"#)
        let updates = try decode(body)
        #expect(windows(updates).map(\.metric) == ["allowance.weekly", "allowance.five-hour"])
        #expect(unsupported(updates).count == 1)
        #expect(unsupported(updates).allSatisfy { $0.hasPrefix("allowance.group.") && $0.hasSuffix(".weekly") })
    }

    @Test("Two buckets for one window fail as an unsupported response, not a guess between them")
    func duplicateWindow() throws {
        let body = live.replacingOccurrences(of: #""window":"5h","remaining_fraction":0.75"#, with: #""window":"weekly","remaining_fraction":0.75"#)
        #expect(throws: SourceFailure.invalidResponse) { try decode(body) }
    }

    @Test("A Gemini window missing from a successful answer is unsupported, not zero")
    func missingMain() throws {
        let body = live.replacingOccurrences(of: #""window":"5h","remaining_fraction":0.75"#, with: #""window":"hourly","remaining_fraction":0.75"#)
        let updates = try decode(body)
        #expect(!windows(updates).map(\.metric).contains("allowance.five-hour"))
        #expect(unsupported(updates) == ["allowance.five-hour"])
    }

    @Test("A warning line before the JSON is passed over")
    func warningLine() throws {
        #expect(windows(try decode("Warning: a newer version is available\n" + live.replacingOccurrences(of: "\n", with: ""))).count == 4)
    }

    @Test("A malformed fraction, reset, status, or command fails as an unsupported response")
    func malformed() {
        let bodies = [
            "not json",
            live.replacingOccurrences(of: #""remaining_fraction":0.9"#, with: #""remaining_fraction":"0.9""#),
            live.replacingOccurrences(of: #""remaining_fraction":0.9"#, with: #""remaining_fraction":1.2"#),
            live.replacingOccurrences(of: #""remaining_fraction":0.9,"#, with: ""),
            live.replacingOccurrences(of: #""reset_time":"2026-12-14T08:00:00Z""#, with: #""reset_time":"next week""#),
            live.replacingOccurrences(of: #""status":"SUCCESS""#, with: #""status":"ERROR""#),
            live.replacingOccurrences(of: #""name":"usage""#, with: #""name":"chat""#),
            live.replacingOccurrences(of: #""groups":["#, with: #""buckets":["#),
        ]
        for body in bodies {
            #expect(throws: SourceFailure.invalidResponse) { try decode(body) }
        }
    }

    @Test("A run that started a conversation is never accepted as a quota read")
    func conversation() {
        for body in [live.replacingOccurrences(of: #""num_turns":0"#, with: #""num_turns":1"#),
                     live.replacingOccurrences(of: #""conversation_id":"""#, with: #""conversation_id":"c-1""#)] {
            #expect(throws: SourceFailure.invalidResponse) { try decode(body) }
        }
    }

    @Test("Collection runs agy usage --json with its own login, no auto-update, and none of the app's secrets")
    func run() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var runtime = CLIRuntime()
        runtime.read = { url in Issue.record("Read \(url.lastPathComponent)"); throw SourceFailure.unavailable }
        runtime.run = { _, arguments, child in
            #expect(arguments == ["usage", "--json"])
            #expect(child["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true")
            #expect(child["GEMINI_API_KEY"] == nil)
            #expect(child["HOME"] == home.path)
            return ProcessResult(standardOutput: Data(live.utf8), standardError: Data(), exitCode: 0, timedOut: false)
        }
        let source = AntigravityUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                            environment: ["HOME": home.path, "GEMINI_API_KEY": "leak"], runtime: runtime)
        let identity = try await source.resolveIdentity()
        #expect(identity.connection.provider == .antigravity)
        #expect(identity.connection.plan == nil)
        let collection = try await source.collect(identity: identity, now: now)
        #expect(windows(collection.updates).count == 4)
    }

    @Test("Exit status says signed out, outdated, or unavailable")
    func failures() async throws {
        let cases: [(Int32, String, SourceFailure)] = [
            (1, "Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.", .signedOut),
            (2, #"error: unexpected argument "usage" found"#, .outdated),
            (1, "Error: network unreachable", .unavailable),
        ]
        for (exit, stderr, failure) in cases {
            var runtime = CLIRuntime()
            runtime.run = { _, _, _ in ProcessResult(standardOutput: Data(), standardError: Data(stderr.utf8), exitCode: exit, timedOut: false) }
            let source = AntigravityUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: [:], runtime: runtime)
            let identity = try await source.resolveIdentity()
            await #expect(throws: failure) { try await source.collect(identity: identity, now: now) }
        }
    }

    @Test("Without the agy CLI, Antigravity's limits read as not installed")
    func notInstalled() async {
        let source = AntigravityUsageSource(environment: ["PATH": "/nonexistent", "HOME": "/nonexistent"])
        await #expect(throws: SourceFailure.notInstalled) { try await source.resolveIdentity() }
    }
}
