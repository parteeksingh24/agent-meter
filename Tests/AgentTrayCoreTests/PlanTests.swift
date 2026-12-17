import Foundation
import Testing
@testable import AgentTrayCore

/// A source that learns its plan from the read, as Claude Code and Grok do
private struct LatePlanSource: UsageSource {
    let connection = ProviderConnection(id: "late", provider: .grok, title: "Grok")
    let sourceID = "late.v1"
    private let scope = UsageScope(id: "late-scope", kind: .account, label: "Account")

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        SourceCollection(plan: Plan(code: "SuperGrok", name: "SuperGrok"))
    }
}

/// What each scripted billing request answers, in order
private final class Script: @unchecked Sendable {
    enum Answer { case billing(String), authRequired, timeout }
    private let lock = NSLock()
    private var answers: [Answer]
    init(_ answers: [Answer]) { self.answers = answers }
    func next() -> Answer { lock.withLock { answers.removeFirst() } }
}

private let grokBilling = #"{"config":{"creditUsagePercent":75.0,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-17T20:23:34.360+00:00","end":"2026-11-24T20:23:34.360+00:00"}},"subscription_tier":"Fixture Tier"}"#

private func grokFixture(_ script: Script, home: URL) -> GrokUsageSource {
    var runtime = CLIRuntime()
    runtime.exchange = { _, _, _, _, handler in
        var step = handler(Data(#"{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}"#.utf8))
        while !step.finished, let line = step.input.first {
            let request = try CLIUsageSupport.object(line)
            let id = try #require(request["id"] as? String)
            var body = #""result":{}"#
            if request["method"] as? String == "_x.ai/billing" {
                switch script.next() {
                case .timeout: throw SourceFailure.timedOut
                case .billing(let billing): body = #""result":\#(billing)"#
                case .authRequired: body = #""error":{"code":-32000,"message":"Authentication required","data":"Authentication required to fetch billing data"}"#
                }
            }
            step = handler(Data(#"{"jsonrpc":"2.0","id":"\#(id)",\#(body)}"#.utf8))
        }
        return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
    }
    return GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: ["GROK_HOME": home.path], runtime: runtime)
}

private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

/// A Claude Code fixture signed in as one made-up account. `reads` is false for a session that times out, and `planned`
/// false for an account that reports no plan. `usageAvailable` is the usage answer's `rate_limits_available`
private func claudeFixture(reads: Bool, planned: Bool = true, usageAvailable: Any = true) throws -> ClaudeUsageSource {
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath()
    let config = try json(["oauthAccount": ["accountUuid": "a1", "organizationUuid": "o1", "emailAddress": "fixture@example.invalid"]])
    var auth: [String: Any] = ["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty",
                               "email": "fixture@example.invalid", "orgId": "o1", "configDirectory": home.path]
    var account: [String: Any] = ["email": "fixture@example.invalid", "apiProvider": "firstParty"]
    if planned { auth["planTier"] = "fixture_tier"; account["subscriptionType"] = "Fixture Tier" }
    let status = ProcessResult(standardOutput: try json(auth), standardError: Data(), exitCode: 0, timedOut: false)
    let initialized = try json(["type": "control_response", "response": ["request_id": "init", "response": ["account": account]]])
    let usage = try json(["type": "control_response", "response": ["request_id": "usage", "response": ["rate_limits_available": usageAvailable,
        "rate_limits": ["five_hour": ["utilization": 10], "seven_day": ["utilization": 20]]]]])
    var runtime = CLIRuntime()
    runtime.read = { _ in config }
    runtime.run = { _, _, _ in status }
    runtime.exchange = { _, _, _, _, handler in
        guard reads else { throw SourceFailure.timedOut }
        _ = handler(initialized); _ = handler(usage)
        return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
    }
    return ClaudeUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: ["CLAUDE_CONFIG_DIR": ""], runtime: runtime)
}

@Suite("Plan names")
struct PlanTests {
    private let unifiedWithoutTier = #"{"config":{"isUnifiedBillingUser":true}}"#

    @Test("A binding stored before plans had names decodes its bare code, and a named plan round-trips")
    func decoding() throws {
        #expect(try JSONDecoder().decode(Plan.self, from: Data(#""pro""#.utf8)) == Plan(code: "pro", name: nil))
        let plan = Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: "X Subscription")
        #expect(try JSONDecoder().decode(Plan.self, from: JSONEncoder().encode(plan)) == plan)
    }

    @Test("Codex plans read as OpenAI labels them, and a code with no label keeps the code alone", arguments: [
        ("plus", "ChatGPT Plus"), ("prolite", "ChatGPT Pro 100"), ("pro", "ChatGPT Pro 200"), ("promax", "ChatGPT Pro 500"),
        ("team", "ChatGPT Business"), ("business", "ChatGPT Enterprise"),
        ("enterprise_cbp_automation", "ChatGPT Enterprise (Automation)"), ("sci", "ChatGPT Academic Researchers"),
        ("sci_plus", "ChatGPT Academic Researchers Plus"), ("hc_consumption", "ChatGPT Enterprise"), ("law", "ChatGPT Enterprise"),
        ("finserv", "ChatGPT Enterprise"), ("next_year", nil),
    ] as [(String, String?)])
    func codex(code: String, name: String?) {
        #expect(CodexUsageSource.plan(code) == Plan(code: code, name: name))
    }

    @Test("Claude's plan takes Claude Code's own name, so a renamed tier needs no table")
    func claude() {
        #expect(ClaudeUsageSource.plan(code: "max_20x", named: "Claude Ultra") == Plan(code: "max_20x", name: "Claude Ultra"))
        // An older CLI answers with the wire code again, which is no name
        #expect(ClaudeUsageSource.plan(code: "max_20x", named: "max") == Plan(code: "max_20x", name: nil))
        #expect(ClaudeUsageSource.plan(code: "max_20x", named: "Ultra <b>") == Plan(code: "max_20x", name: nil))
        #expect(ClaudeUsageSource.plan(code: "pro", named: nil) == Plan(code: "pro", name: nil))
        #expect(ClaudeUsageSource.plan(code: nil, named: "Claude Ultra") == Plan(code: "Claude Ultra", name: "Claude Ultra"))
        #expect(ClaudeUsageSource.plan(code: nil, named: nil) == nil)
    }

    @Test("Grok unified billing without a tier names the pool and no plan")
    func grokWithoutTier() throws {
        let scope = UsageScope(id: "grok-account", kind: .account, label: "Account")
        let read = try GrokUsageSource.decode(Data(unifiedWithoutTier.utf8), scope: scope, now: Date(timeIntervalSince1970: 0))
        #expect(read.plan?.name == nil)
        #expect(read.plan?.sharedPool == "X Subscription")
    }

    @Test("A plan the read names shows after that read, not a refresh later")
    func firstRead() async throws {
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [LatePlanSource()])
        await sampler.refresh(.user, now: Date(timeIntervalSince1970: 1_795_900_000)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan?.name == "SuperGrok")
    }

    @Test("After a confirmed sign-out, a read that fails shows no plan, never the signed-out account's")
    func signOutDropsPlan() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(".grok")
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [grokFixture(Script([.billing(grokBilling), .authRequired, .timeout]), home: home)])
        let now = Date(timeIntervalSince1970: 1_795_900_000)
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan?.name == "Fixture Tier")
        await sampler.refresh(.user, now: now.addingTimeInterval(60)); await sampler.waitForIdle()
        await sampler.refresh(.user, now: now.addingTimeInterval(120)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.sources.first?.failure == .timedOut)
        #expect(try await db.snapshots().first?.connection.plan == nil)
    }

    @Test("After a restart, a read that fails keeps the plan the same account last stored")
    func restartKeepsPlan() async throws {
        let db = try UsageDatabase()
        let now = Date(timeIntervalSince1970: 1_795_900_000)
        let before = UsageSampler(database: db, sources: [try claudeFixture(reads: true)])
        await before.refresh(.user, now: now); await before.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan == Plan(code: "fixture_tier", name: "Fixture Tier"))
        // A new source and sampler over the same storage, as the app has after it relaunches
        let after = UsageSampler(database: db, sources: [try claudeFixture(reads: false)])
        await after.refresh(.user, now: now.addingTimeInterval(60)); await after.waitForIdle()
        #expect(try await db.snapshots().first?.sources.first?.failure == .timedOut)
        #expect(try await db.snapshots().first?.connection.plan == Plan(code: "fixture_tier", name: "Fixture Tier"))
    }

    @Test("A malformed usage answer fails the whole source, so every reading it left is marked old")
    func claudeMalformedUsageFails() async throws {
        let db = try UsageDatabase()
        let now = Date(timeIntervalSince1970: 1_795_900_000)
        let before = UsageSampler(database: db, sources: [try claudeFixture(reads: true)])
        await before.refresh(.user, now: now); await before.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan?.name == "Fixture Tier")
        let after = UsageSampler(database: db, sources: [try claudeFixture(reads: true, planned: false, usageAvailable: "malformed")])
        await after.refresh(.user, now: now.addingTimeInterval(60)); await after.waitForIdle()
        #expect(try await db.snapshots().first?.sources.first?.failure == .invalidResponse)
    }

    @Test("A session's collection carries its plan beside the windows it lists in full")
    func claudeCollectionKeepsComplete() async throws {
        let source = try claudeFixture(reads: true)
        let collection = try await source.collect(identity: try await source.resolveIdentity(), now: Date(timeIntervalSince1970: 1_795_900_000))
        #expect(collection.plan?.name == "Fixture Tier")
        #expect(collection.complete == ["allowance.window.", "allowance.model."])
    }

    @Test("A plan and a login belong to the account that read them, so another account never shows them")
    func scoped() {
        let connection = ProviderConnection(id: "grok-account", provider: .grok, title: "Grok")
        let mine = UsageScope(id: "mine", kind: .account, label: "Account")
        let other = UsageScope(id: "other", kind: .account, label: "Account")
        let stored = ActiveBinding(connection: connection.planned(Plan(code: "SuperGrok", name: "SuperGrok")).signedIn("login-hash"),
                                   generation: UUID(), scopes: [mine])
        let kept = UsageSampler.keepingRead(SourceIdentity(connection: connection, scopes: [mine]), of: stored, identityNamesPlan: false)
        #expect(kept.plan?.name == "SuperGrok")
        #expect(kept.login == "login-hash")
        let another = UsageSampler.keepingRead(SourceIdentity(connection: connection, scopes: [other]), of: stored, identityNamesPlan: false)
        #expect(another.plan == nil)
        #expect(another.login == nil)
    }
}
