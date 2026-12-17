import Foundation
import Testing
@testable import AgentTrayCore

/// `grok agent stdio` 1.0.92's `_x.ai/billing` answer, trimmed to the fields Agent Meter reads, as captured on Nov 23, 2026
private let weekly = #"{"config":{"creditUsagePercent":75.0,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-17T20:23:34.360+00:00","end":"2026-11-24T20:23:34.360+00:00"},"isUnifiedBillingUser":true},"subscription_tier":"SuperGrok"}"#

@Suite("Grok plan limits through grok agent stdio")
struct GrokUsageSourceTests {
    private let now = Date(timeIntervalSince1970: 1_795_900_000)
    private let scope = UsageScope(id: "grok-account", kind: .account, label: "Account")

    private func reported(_ updates: [MetricUpdate]) -> [(String, String, Double, Int?, Date?)] {
        updates.compactMap { update in
            guard case .reported(let reading) = update, case .allowance(let allowance) = reading.value else { return nil }
            return (reading.key.metric, reading.label, allowance.usedPercent, allowance.windowMinutes, allowance.resetsAt)
        }
    }

    @Test("A unified weekly period is Weekly, resetting at the period's end, on the tier it names, drawn from the X Subscription pool")
    func unifiedWeekly() throws {
        let read = try GrokUsageSource.decode(Data(weekly.utf8), scope: scope, now: now)
        let windows = reported(read.updates)
        #expect(windows.map(\.0) == ["allowance.weekly"])
        #expect(windows.first?.1 == "Weekly")
        #expect(windows.first?.2 == 75)
        #expect(windows.first?.3 == 10_080)
        #expect(windows.first?.4 == CLIUsageSupport.date("2026-11-24T20:23:34.360+00:00"))
        #expect(read.plan == Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: "X Subscription"))
    }

    @Test("A Grok-only weekly period is Weekly, with the plan tier it names")
    func separateWeekly() throws {
        let body = weekly.replacingOccurrences(of: #""isUnifiedBillingUser":true"#, with: #""isUnifiedBillingUser":false"#)
        let read = try GrokUsageSource.decode(Data(body.utf8), scope: scope, now: now)
        #expect(reported(read.updates).first?.1 == "Weekly")
        #expect(read.plan == Plan(code: "SuperGrok", name: "SuperGrok"))
    }

    @Test("proto3 omits a zero percent, so a period without one is 0% used, not a missing window")
    func omittedZero() throws {
        let body = #"{"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-17T00:00:00Z","end":"2026-11-24T00:00:00Z"}}}"#
        #expect(reported(try GrokUsageSource.decode(Data(body.utf8), scope: scope, now: now).updates).map(\.2) == [0])
    }

    @Test("No current period reports no window, never a 0% one")
    func noPeriod() throws {
        for body in [#"{"config":{"monthlyLimit":{"val":5000},"used":{}}}"#, #"{"config":null}"#] {
            let updates = try GrokUsageSource.decode(Data(body.utf8), scope: scope, now: now).updates
            #expect(reported(updates).isEmpty)
            #expect(updates.allSatisfy { if case .unsupported = $0 { true } else { false } })
        }
    }

    @Test("A monthly period is its own window, never called Weekly")
    func monthlyPeriod() throws {
        let body = #"{"config":{"creditUsagePercent":12.5,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_MONTHLY","start":"2026-11-01T00:00:00Z","end":"2026-12-01T00:00:00Z"}}}"#
        let windows = reported(try GrokUsageSource.decode(Data(body.utf8), scope: scope, now: now).updates)
        #expect(windows.map(\.0) == ["allowance.period"])
        #expect(windows.first?.1 == "Monthly")
        #expect(windows.first?.3 == nil)
    }

    @Test("A malformed percent or period fails as an unsupported response")
    func malformed() {
        for body in ["not json", #"{"config":{"creditUsagePercent":"75","currentPeriod":{"start":"2026-11-17T00:00:00Z","end":"2026-11-24T00:00:00Z"}}}"#,
                     #"{"config":{"creditUsagePercent":75,"currentPeriod":{"start":"yesterday","end":"2026-11-24T00:00:00Z"}}}"#] {
            #expect(throws: SourceFailure.invalidResponse) { try GrokUsageSource.decode(Data(body.utf8), scope: scope, now: now) }
        }
    }

    /// The `credits.balance` update for `weekly` with this `prepaidBalance` and top-level `on_demand_enabled` spliced in
    private func balance(_ prepaid: String?, onDemand: String? = nil) throws -> MetricUpdate {
        var body = weekly
        if let prepaid { body = body.replacingOccurrences(of: #""isUnifiedBillingUser":true"#, with: #""isUnifiedBillingUser":true,"prepaidBalance":"# + prepaid) }
        if let onDemand { body = body.replacingOccurrences(of: #""subscription_tier""#, with: #""on_demand_enabled":"# + onDemand + #","subscription_tier""#) }
        let updates = try GrokUsageSource.decode(Data(body.utf8), scope: scope, now: now).updates
        #expect(reported(updates).map(\.0) == ["allowance.weekly"])
        return try #require(updates.first { $0.key.metric == "credits.balance" })
    }

    @Test("A prepaid balance in cents reads as USD prepaid credits, and proto3's empty {} as $0", arguments: [
        (#"{"val":1250}"#, Decimal(string: "12.5")!), ("{}", 0),
    ])
    func prepaidBalance(prepaid: String, dollars: Decimal) throws {
        for onDemand in [nil, "true"] {
            guard case .reported(let reading) = try balance(prepaid, onDemand: onDemand) else { Issue.record("not reported"); continue }
            #expect(reading.label == "Prepaid balance")
            #expect(reading.value == .money(try Money(amount: dollars, currency: "USD"), role: .balance, period: nil))
        }
    }

    @Test("No balance in the answer, or on-demand usage off, reports no prepaid credits")
    func noPrepaidBalance() throws {
        for update in [try balance(nil), try balance(#"{"val":1250}"#, onDemand: "false")] {
            guard case .unsupported = update else { Issue.record("expected unsupported, got \(update)"); continue }
        }
        let legacy = try GrokUsageSource.decode(Data(#"{"config":{"monthlyLimit":{"val":5000},"used":{}}}"#.utf8), scope: scope, now: now)
        #expect(legacy.updates.contains { if case .unsupported(let key) = $0 { key.metric == "credits.balance" } else { false } })
    }

    @Test("A malformed balance fails alone; the weekly window still reports", arguments: [
        #""1250""#, #"{"val":-5}"#, #"{"val":12.5}"#, #"{"val":"1250"}"#, "[]",
    ])
    func malformedPrepaidBalance(prepaid: String) throws {
        guard case .unavailable(_, let failure) = try balance(prepaid) else { Issue.record("expected unavailable"); return }
        #expect(failure == .invalidResponse)
    }

    /// A runtime whose agent answers each ACP request by its method: `answers` maps a method to its JSON-RPC `result`
    /// or `error` member. Every request's method is kept in order, and nothing is read from disk. A browser sign-in is
    /// counted and finishes at once
    private final class Agent: @unchecked Sendable {
        var answers: [String: String]
        private(set) var methods: [String] = []
        private(set) var runs = 0
        private(set) var signIns: [[String]] = []

        init(_ answers: [String: String]) { self.answers = answers }

        var runtime: CLIRuntime {
            var runtime = CLIRuntime()
            runtime.read = { url in Issue.record("Read \(url.lastPathComponent)"); throw SourceFailure.unavailable }
            runtime.run = { url, _, _ in Issue.record("Ran \(url.lastPathComponent)"); throw SourceFailure.unavailable }
            runtime.exchange = { [self] _, arguments, initial, _, handler in
                runs += 1
                #expect(arguments == ["agent", "--no-leader", "stdio"])
                #expect(try CLIUsageSupport.object(initial)["method"] as? String == "initialize")
                var step = handler(Data(#"{"jsonrpc":"2.0","id":"init","result":{"protocolVersion":1}}"#.utf8))
                while !step.finished, let line = step.input.first {
                    let request = try CLIUsageSupport.object(line)
                    let method = try #require(request["method"] as? String), id = try #require(request["id"] as? String)
                    methods.append(method)
                    let answer = answers[method] ?? #""error":{"code":-32601,"message":"Method not found"}"#
                    step = handler(Data(#"{"jsonrpc":"2.0","id":"\#(id)",\#(answer)}"#.utf8))
                }
                return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
            }
            runtime.signIn = { [self] _, arguments, _, _, _ in
                signIns.append(arguments)
                return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
            }
            return runtime
        }
    }

    private static func principal(_ id: String, team: String? = nil) -> String {
        #""result":{"methodId":"oauth","email":"fixture@example.invalid","principalType":"user","principalId":"\#(id)""#
            + (team.map { #","teamId":"\#($0)""# } ?? "") + "}"
    }

    private func source(_ agent: Agent, home: String = "/tmp/fixture/.grok", extra: [String: String] = [:]) -> GrokUsageSource {
        GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: ["GROK_HOME": home].merging(extra) { $1 },
                        runtime: agent.runtime)
    }

    @Test("Collection asks grok's own agent over ACP for _x.ai/billing, then who is signed in, in one run, and never reads the login")
    func exchange() async throws {
        let agent = Agent(["_x.ai/auth/info": Self.principal("principal-a"), "_x.ai/billing": #""result":\#(weekly)"#])
        var runtime = agent.runtime
        let exchange = runtime.exchange
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(".grok")
        runtime.exchange = { url, arguments, initial, child, handler in
            #expect(child["GROK_HOME"] == home.path)
            #expect(child["XAI_API_KEY"] == nil)
            return try await exchange(url, arguments, initial, child, handler)
        }
        let source = GrokUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                     environment: ["GROK_HOME": home.path, "XAI_API_KEY": "leak"], runtime: runtime)
        let identity = try await source.resolveIdentity()
        #expect(agent.methods == [])
        let collection = try await source.collect(identity: identity, now: now)
        #expect(agent.methods == ["_x.ai/billing", "_x.ai/auth/info"])
        #expect(agent.runs == 1)
        #expect(reported(collection.updates).map(\.2) == [75])
        #expect(collection.updates.allSatisfy { $0.key.scopeID == identity.scopes.first?.id })
        #expect(collection.plan?.name == "SuperGrok")
        #expect(collection.plan?.sharedPool == "X Subscription")
        #expect(collection.login == GrokUsageSource.login(principal: "principal-a", team: nil))
    }

    @Test("Grok's auth_required answer is a confirmed sign-out, though the agent still names the expired login's principal")
    func signedOut() async throws {
        let source = source(Agent(["_x.ai/auth/info": Self.principal("principal-a"),
                                   "_x.ai/billing": #""error":{"code":-32000,"message":"Authentication required","data":"Authentication required to fetch billing data"}"#]))
        let identity = try await source.resolveIdentity()
        await #expect(throws: SourceFailure.signedOut) { try await source.collect(identity: identity, now: now) }
    }

    /// The login a collection names when the agent answers `info` to who is signed in and `billing` to billing
    private func login(_ info: String, billing: String = #""result":\#(weekly)"#) async throws -> String? {
        let source = source(Agent(["_x.ai/auth/info": info, "_x.ai/billing": billing]))
        return try await source.collect(identity: try await source.resolveIdentity(), now: now).login
    }

    @Test("A read names who is signed in, as a hash of the principal and team, only when billing answers with limits in the same run")
    func login() async throws {
        let first = try #require(try await login(Self.principal("principal-a")))
        #expect(try await login(Self.principal("principal-a")) == first)
        #expect(try await login(Self.principal("principal-b")) != first)
        #expect(try await login(Self.principal("principal-a", team: "team-1")) != first)
        #expect(!first.contains("principal") && !first.contains("team") && !first.contains("fixture"))
        // The email is never read, so another one on the same principal is the same login
        #expect(try await login(Self.principal("principal-a").replacingOccurrences(of: "fixture@", with: "other@")) == first)
        #expect(try await login(Self.principal("principal-a"), billing: #""result":{}"#) == nil)
        #expect(try await login(#""result":{}"#) == nil)
        #expect(try await login(#""result":{"principalId":""}"#) == nil)
    }

    @Test("An agent whose auth/info errors still reports its limits and plan, and names no login")
    func authInfoFails() async throws {
        let agent = Agent(["_x.ai/auth/info": #""error":{"code":-32601,"message":"Method not found"}"#, "_x.ai/billing": #""result":\#(weekly)"#])
        let source = source(agent)
        let collection = try await source.collect(identity: try await source.resolveIdentity(), now: now)
        #expect(reported(collection.updates).map(\.2) == [75])
        #expect(collection.plan?.name == "SuperGrok")
        #expect(collection.login == nil)
    }

    @Test("Sign in starts grok login only when billing says no login is stored, and never clears one it holds")
    func signInKeepsALogin() async throws {
        func required(_ data: String?) -> String {
            #""error":{"code":-32000,"message":"Authentication required""# + (data.map { #","data":"\#($0)""# } ?? "") + "}"
        }
        // auth_gate.rs's two answers: no login stored, and a login that isn't xAI's own
        let missing = required("Authentication required to fetch billing data")
        let notXAI = required("Billing data requires auth with grok.com. Run `grok login` to authenticate.")
        let noLogin = #""result":{"methodId":null,"email":null,"principalType":null,"principalId":null,"teamId":null,"teamBlockedReasons":[],"codingDataRetentionOptOut":true}"#
        let company = #""result":{"methodId":null,"email":"fixture@example.invalid","principalType":null,"principalId":null,"teamId":null,"teamBlockedReasons":[],"codingDataRetentionOptOut":true}"#
        func signIn(_ info: String, _ billing: String) async -> (Agent, Error?) {
            let agent = Agent(["_x.ai/auth/info": info, "_x.ai/billing": billing])
            guard case .browser(_, let run)? = source(agent).signInMethod else { return (agent, nil) }
            do { try await run(SignInSession { _ in }); return (agent, nil) } catch { return (agent, error) }
        }

        let (signedOut, none) = await signIn(noLogin, missing)
        #expect(signedOut.signIns == [["login", "--oauth"]])
        #expect(none == nil)

        // An external auth provider's login names no profile field (external_auth.rs)
        for (info, billing) in [(noLogin, notXAI), (company, notXAI), (noLogin, required(nil)), (noLogin, required("Something else"))] {
            let (other, refused) = await signIn(info, billing)
            #expect(other.signIns.isEmpty)
            #expect(refused is GrokUsageSource.OtherLogin)
        }

        let (back, _) = await signIn(Self.principal("principal-a"), #""result":\#(weekly)"#)
        #expect(back.signIns.isEmpty)
    }

    @Test("Without the grok CLI, Grok's limits read as not installed")
    func notInstalled() async {
        let source = GrokUsageSource(environment: ["PATH": "/nonexistent", "HOME": "/nonexistent"])
        await #expect(throws: SourceFailure.notInstalled) { try await source.resolveIdentity() }
    }
}
