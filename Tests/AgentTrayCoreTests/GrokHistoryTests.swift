import Foundation
import Testing
@testable import AgentTrayCore

/// A Grok home's account is its folder, as `main` stores it, whoever its agent says is signed in
@Suite("Grok history under the home scope")
struct GrokHistoryTests {
    private let now = Date()
    private let sourceID = "grok.agent-billing.v1"
    private static let weekly = #""result":{"config":{"creditUsagePercent":75.0,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-17T20:23:34.360+00:00","end":"2026-11-24T20:23:34.360+00:00"}},"subscription_tier":"SuperGrok"}"#
    private static let principal = #""result":{"methodId":"oauth","email":"fixture@example.invalid","principalType":"user","principalId":"principal-a"}"#

    /// Answers each ACP request by its method. Nothing is read from disk
    final class Agent: @unchecked Sendable {
        let answers: [String: String]
        init(_ answers: [String: String]) { self.answers = answers }

        var runtime: CLIRuntime {
            var runtime = CLIRuntime()
            runtime.read = { url in Issue.record("Read \(url.lastPathComponent)"); throw SourceFailure.unavailable }
            runtime.run = { url, _, _ in Issue.record("Ran \(url.lastPathComponent)"); throw SourceFailure.unavailable }
            runtime.exchange = { [answers] _, _, _, _, handler in
                var step = handler(Data(#"{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}"#.utf8))
                while !step.finished, let line = step.input.first {
                    let request = try CLIUsageSupport.object(line)
                    let method = try #require(request["method"] as? String), id = try #require(request["id"] as? String)
                    let answer = answers[method] ?? #""error":{"code":-32601,"message":"Method not found"}"#
                    step = handler(Data(#"{"jsonrpc":"2.0","id":"\#(id)",\#(answer)}"#.utf8))
                }
                return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
            }
            return runtime
        }
    }

    func source(home: String) -> GrokUsageSource {
        let agent = Agent(["_x.ai/auth/info": Self.principal, "_x.ai/billing": Self.weekly])
        return GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: ["GROK_HOME": home], runtime: agent.runtime)
    }

    /// The scope `main` stores a Grok home's readings under
    func mainScope(_ home: String) -> UsageScope {
        UsageScope(id: UsageScope.identity(["grok", home, "account"]), kind: .account, label: "Account")
    }

    func weeklyKey(_ scope: UsageScope) -> MetricKey { MetricKey(provider: .grok, scopeID: scope.id, metric: "allowance.weekly") }

    func used(_ database: UsageDatabase, _ key: MetricKey) async throws -> [Double?] {
        try await database.quotaHistory(key, from: now.addingTimeInterval(-86_400), through: now, staleAfter: 86_400).map { sample in
            guard case .allowance(let allowance)? = sample.reading?.value else { return nil }
            return allowance.usedPercent
        }
    }

    @Test("A Grok home's account scope is the one main stores for that home, though its agent names a principal")
    func scopeMatchesMain() async throws {
        for home in ["/tmp/fixture/.grok", "/tmp/fixture/.grok-2"] {
            let identity = try await source(home: home).resolveIdentity()
            #expect(identity.scopes == [mainScope(home)])
        }
    }

    @Test("Two Grok folders signed in to one account are two accounts")
    func twoFoldersTwoAccounts() async throws {
        let one = try await source(home: "/tmp/fixture/.grok").resolveIdentity()
        let two = try await source(home: "/tmp/fixture/.grok-2").resolveIdentity()
        #expect(one.scopes != two.scopes)
    }

    @Test("A Grok home's history from main reads on under the same scope, with no move")
    func historyContinues() async throws {
        let home = "/tmp/fixture/.grok"
        let grok = source(home: home)
        let database = try UsageDatabase()
        let binding = try await database.setActiveBinding(connection: grok.connection, scopes: [mainScope(home)])
        for (time, percent) in [(now.addingTimeInterval(-7_200), 30.0), (now.addingTimeInterval(-3_600), 40)] {
            let attempt = try await database.beginAttempt(binding: binding, sourceID: sourceID, now: time)
            let reading = MetricReading(key: weeklyKey(mainScope(home)), label: "Weekly",
                                        value: .allowance(try Allowance(usedPercent: percent, windowMinutes: 10_080)), observedAt: time)
            try await database.apply(attempt, updates: [.reported(reading)], receivedAt: time)
        }

        let sampler = UsageSampler(database: database, sources: [grok])
        await sampler.refresh(.user, now: now)
        await sampler.waitForIdle()
        let snapshot = try #require(try await database.snapshots().first { $0.id == grok.connection.id })
        #expect(snapshot.scopes == [mainScope(home)])
        #expect(try await used(database, weeklyKey(mainScope(home))) == [30, 40, 75])
    }
}
