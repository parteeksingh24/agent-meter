import Foundation
import Testing
@testable import AgentTrayCore

/// The page the fixture's `codex login` prints, as Codex prints its auth.openai.com authorize URL
let codexLoginPage = URL(string: "https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture")!

final class CodexAccountFixture: @unchecked Sendable {
    let home: URL
    private let lock = NSLock()
    var config: [String: Any] = ["model_provider": "openai", "cli_auth_credentials_store": "file"]
    var afterConfig: [String: Any]?
    var layers: [[String: Any]] = []
    var initializedHome: String?
    var accountID = "workspace"
    var email = "fixture@example.invalid"
    var afterEmail: String?
    var planType: Any = "plus"
    var onLimits: (@Sendable () throws -> Void)?
    var limitsResult: [String: Any]?
    private var requests: [String] = []
    private var loginEnvironment: [String: String]?

    init(directory: URL? = nil) throws {
        home = (directory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try writeAuth()
    }

    func writeAuth(account: String = "workspace", user: String = "user") throws {
        let claims: [String: Any] = ["email": "fixture@example.invalid", "https://api.openai.com/auth": [
            "chatgpt_account_id": account, "chatgpt_user_id": user]]
        let payload = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
        try JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "tokens": [
            "account_id": account, "id_token": "fixture.\(payload).fixture", "access_token": "fixture.\(payload).fixture"]])
            .write(to: home.appendingPathComponent("auth.json"))
    }

    var signedInEnvironment: [String: String]? { lock.lock(); defer { lock.unlock() }; return loginEnvironment }
    private func recordLogin(_ environment: [String: String]) { lock.lock(); defer { lock.unlock() }; loginEnvironment = environment }
    var methods: [String] { lock.lock(); defer { lock.unlock() }; return requests }
    private func record(_ method: String) { lock.lock(); defer { lock.unlock() }; requests.append(method) }
    func resetRequests() { lock.lock(); defer { lock.unlock() }; requests = [] }
    func remove() { try? FileManager.default.removeItem(at: home) }

    func source(environment extra: [String: String] = [:]) -> CodexUsageSource {
        var environment = extra; environment["CODEX_HOME"] = home.path
        return makeSource(environment: environment)
    }

    func defaultSource(userHome: URL) -> CodexUsageSource { makeSource(environment: ["HOME": userHome.path]) }

    private func makeSource(environment original: [String: String]) -> CodexUsageSource {
        var runtime = CLIRuntime()
        runtime.signIn = { _, arguments, environment, _, line in
            guard arguments == ["login"] else { throw SourceFailure.invalidResponse }
            self.recordLogin(environment)
            line(Data("If your browser did not open, navigate to this URL to authenticate:".utf8))
            line(Data(codexLoginPage.absoluteString.utf8))
            try FileManager.default.createDirectory(at: self.home, withIntermediateDirectories: true)
            try self.writeAuth()
            return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
        }
        runtime.exchange = { _, arguments, initial, environment, receive in
            guard arguments == ["app-server"],
                  CLIUsageSupport.home(environment, key: "CODEX_HOME", folder: ".codex").path == self.home.path else {
                throw SourceFailure.invalidResponse
            }
            for key in original.keys where !CLIUsageSupport.baseChildKeys.contains(key) && key != "CODEX_HOME" {
                #expect(environment[key] == nil)
            }
            var pending = [initial]
            while !pending.isEmpty {
                let request = try CLIUsageSupport.object(pending.removeFirst())
                let method = request["method"] as? String ?? ""
                if method == "initialized" { continue }
                self.record(method)
                let id = request["id"] as? String ?? ""
                let result: [String: Any]
                switch method {
                case "initialize": result = ["codexHome": self.initializedHome ?? self.home.path]
                case "config/read":
                    guard let params = request["params"] as? [String: Any], params["includeLayers"] as? Bool == true,
                          params["cwd"] == nil else { throw SourceFailure.invalidResponse }
                    result = ["config": id == "config-after" ? self.afterConfig ?? self.config : self.config,
                              "origins": [:], "layers": self.layers]
                case "account/read":
                    result = ["account": ["type": "chatgpt", "email": id == "account-after" ? self.afterEmail ?? self.email : self.email,
                                          "planType": self.planType],
                              "workspaceRouting": ["chatgptAccountId": "workspace"]]
                case "account/rateLimits/read":
                    try self.onLimits?()
                    result = self.limitsResult ?? ["accountId": self.accountID, "rateLimits": ["primary": ["usedPercent": 25, "windowDurationMins": 10_080],
                               "credits": ["unlimited": false, "balance": "2"]]]
                case "account/usage/read": result = ["dailyUsageBuckets": [["startDate": "2026-10-01", "tokens": 123]]]
                default: throw SourceFailure.invalidResponse
                }
                let step = receive(try JSONSerialization.data(withJSONObject: ["id": id, "result": result]))
                if step.finished { break }
                pending += step.input
            }
            return ProcessResult(standardOutput: Data(), standardError: Data(), exitCode: 0, timedOut: false)
        }
        return CodexUsageSource(executable: URL(fileURLWithPath: "/usr/bin/true"), environment: original, runtime: runtime)
    }
}

@Suite("Codex effective account selection")
struct CodexAccountConfigurationTests {
    private let now = Date(timeIntervalSince1970: 1_791_360_000)

    @Test("Effective API providers never inherit quota from residual ChatGPT auth")
    func apiProvider() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let source = fixture.source()
        let identity = try await source.resolveIdentity()
        let original = try await source.collect(identity: identity, now: now)
        #expect(original.daily.first?.records.map(\.value) == [123])
        fixture.config["model_provider"] = "azure"
        fixture.config["model_providers"] = ["azure": ["requires_openai_auth": false, "env_key": "SYNTHETIC_KEY"]]
        fixture.resetRequests()
        let api = try await source.resolveIdentity()
        #expect(api.scopes == [])
        #expect(source.accountMode == .api(provider: "azure"))
        #expect(fixture.methods == ["initialize", "config/read", "config/read"])
    }

    @Test("The account's plan from account/read rides on its connection, and a malformed plan is left out")
    func plan() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let source = fixture.source()
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan == Plan(code: "plus", name: "ChatGPT Plus"))
        fixture.planType = "Plus <b>"
        await sampler.refresh(.user, now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan == nil)
    }

    @Test("An account/read that reports no plan clears the stored one, and a failed limits read never brings it back")
    func planClearedBeforeFailedLimits() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [fixture.source()])
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.connection.plan == Plan(code: "plus", name: "ChatGPT Plus"))
        fixture.planType = NSNull()
        fixture.onLimits = { throw SourceFailure.timedOut }
        await sampler.refresh(.user, now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        #expect(try await db.snapshots().first?.sources.first?.failure == .timedOut)
        #expect(try await db.snapshots().first?.connection.plan == nil)
    }

    @Test("A malformed limits answer marks banked resets unavailable too, so an old count never stands in for credits")
    func limitsFailureCoversResets() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        fixture.limitsResult = ["accountId": "workspace", "rateLimits": "malformed"]
        let source = fixture.source()
        let collection = try await source.collect(identity: try await source.resolveIdentity(), now: now)
        let failed = collection.updates.compactMap { update -> String? in
            if case .unavailable(let key, .invalidResponse) = update { return key.metric }; return nil
        }
        #expect(Set(failed) == ["allowance.five-hour", "allowance.weekly", "credits.balance", "credits.resets"])
    }

    @Test("API-key auth releases a proven ChatGPT binding and retains its history")
    func apiKeySwitch() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let source = fixture.source()
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let metric = try #require(await db.snapshots().first?.metrics.first { $0.key.metric == "allowance.weekly" })
        #expect(metric.lastGood?.value == .allowance(try Allowance(usedPercent: 25, windowMinutes: 10_080)))
        try JSONSerialization.data(withJSONObject: ["auth_mode": "apikey"])
            .write(to: fixture.home.appendingPathComponent("auth.json"))
        fixture.resetRequests()
        await sampler.refresh(.user, now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        let snapshot = try #require(await db.snapshots().first)
        #expect(snapshot.scopes == [])
        #expect(source.accountMode == .api(provider: "openai"))
        #expect(fixture.methods == ["initialize", "config/read", "config/read"])
        let history = try await db.quotaHistory(metric.key, from: now, through: now.addingTimeInterval(2), staleAfter: 900)
        #expect(history.map(\.reading?.observedAt) == [now])
    }

    @Test("A symlinked root config retains the selected home account")
    func symlinkedConfiguration() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let target = fixture.home.appendingPathComponent("shared.toml")
        try Data("model_provider='openai'".utf8).write(to: target)
        let config = fixture.home.appendingPathComponent("config.toml")
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        fixture.layers = [["name": ["type": "user", "file": config.path, "profile": NSNull()],
                           "version": "1", "config": [:], "disabledReason": NSNull()]]
        let source = fixture.source()
        let identity = try await source.resolveIdentity()
        #expect(identity.scopes.count == 1)
        #expect(try await source.collect(identity: identity, now: now).daily.first?.records.map(\.value) == [123])
    }

    @Test("Explicit ChatGPT auth takes precedence over its exchanged API key")
    func chatGPTWithExchangedKey() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let file = fixture.home.appendingPathComponent("auth.json")
        var auth = try CLIUsageSupport.object(Data(contentsOf: file))
        auth["OPENAI_API_KEY"] = "synthetic-exchanged-key"
        try JSONSerialization.data(withJSONObject: auth).write(to: file)
        let source = fixture.source()
        let identity = try await source.resolveIdentity()
        #expect(identity.scopes.count == 1)
        #expect(source.accountMode == .quota)
        #expect(try await source.collect(identity: identity, now: now).daily.first?.records.map(\.value) == [123])
    }

    @Test("Ambient credentials stay outside the child process and do not suppress home quota",
          arguments: ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN"])
    func ambientCredentials(_ key: String) async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        for value in ["", "synthetic-ambient-credential"] {
            let source = fixture.source(environment: [key: value])
            let identity = try await source.resolveIdentity()
            #expect(identity.scopes.count == 1)
            #expect(source.accountMode == .quota)
            #expect(try await source.collect(identity: identity, now: now).daily.first?.records.map(\.value) == [123])
        }
    }

    @Test("Legacy API-key auth without an explicit mode has no quota")
    func implicitAPIKey() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        try JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": "synthetic-key"])
            .write(to: fixture.home.appendingPathComponent("auth.json"))
        let source = fixture.source()
        #expect(try await source.resolveIdentity().scopes == [])
        #expect(source.accountMode == .api(provider: "openai"))
        #expect(fixture.methods == ["initialize", "config/read", "config/read"])
    }

    @Test("Unattributable programmatic credentials are unavailable rather than signed out",
          arguments: ["personal_access_token", "bedrock_api_key", "bedrock_access_keys"])
    func programmaticAuth(_ field: String) async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let credential: Any
        switch field {
        case "personal_access_token": credential = "synthetic-credential"
        case "bedrock_api_key": credential = ["api_key": "synthetic-key", "region": "us-east-1"]
        default: credential = ["access_key_id": "synthetic-access", "secret_access_key": "synthetic-secret"]
        }
        try JSONSerialization.data(withJSONObject: [field: credential, "OPENAI_API_KEY": "synthetic-key"])
            .write(to: fixture.home.appendingPathComponent("auth.json"))
        let source = fixture.source()
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
        #expect(source.accountMode == .unresolved(.unavailable))
    }

    @Test("Managed effective policy and selected user profiles are validated before account reads")
    func inheritedPolicy() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        fixture.layers = [["name": ["type": "system", "file": "/synthetic/managed.toml"], "version": "1",
                           "config": ["cli_auth_credentials_store": "keyring"], "disabledReason": NSNull()]]
        fixture.config["cli_auth_credentials_store"] = "keyring"
        let source = fixture.source()
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
        #expect(source.accountMode == .unresolved(.unavailable))
        #expect(fixture.methods == ["initialize", "config/read"])
        fixture.config["cli_auth_credentials_store"] = "file"
        let valid = try await source.resolveIdentity()
        #expect(valid.scopes.count == 1)
        fixture.config["profile"] = "legacy"
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
        fixture.config["profile"] = NSNull()
        fixture.layers = [["name": ["type": "user", "file": fixture.home.appendingPathComponent("config.toml").path, "profile": "work"],
                           "version": "1", "config": [:], "disabledReason": NSNull()]]
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
    }

    @Test("Unused provider tables and model changes keep the account identity")
    func modelOnlyChange() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        fixture.config["model_providers"] = ["azure": ["requires_openai_auth": true, "base_url": "https://unused.invalid"]]
        fixture.config["profiles"] = ["legacy": ["cli_auth_credentials_store": "keyring"]]
        let source = fixture.source()
        let before = try await source.resolveIdentity()
        fixture.config["model"] = "synthetic-model"
        let after = try await source.resolveIdentity()
        #expect(before.scopes.count == 1)
        #expect(before == after)
        #expect(try await source.collect(identity: after, now: now).daily.first?.records.map(\.value) == [123])
    }

    @Test("Quota-relevant config, credentials, and server account switches discard an exchange")
    func switches() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let source = fixture.source()
        let identity = try await source.resolveIdentity()
        #expect(try await source.collect(identity: identity, now: now).daily.first?.records.map(\.value) == [123])
        fixture.afterConfig = ["model_provider": "azure", "cli_auth_credentials_store": "file"]
        await #expect(throws: SourceFailure.unavailable) { try await source.collect(identity: identity, now: now) }
        #expect(source.accountMode == .api(provider: "azure"))
        fixture.afterConfig = nil
        fixture.onLimits = { try fixture.writeAuth(account: "changed") }
        await #expect(throws: SourceFailure.signedOut) { try await source.collect(identity: identity, now: now) }
        fixture.onLimits = nil; try fixture.writeAuth()
        fixture.afterEmail = "other@example.invalid"
        await #expect(throws: SourceFailure.unavailable) { try await source.collect(identity: identity, now: now) }
        fixture.afterEmail = nil; fixture.accountID = "wrong-workspace"
        await #expect(throws: SourceFailure.signedOut) { try await source.collect(identity: identity, now: now) }
        fixture.initializedHome = "/synthetic/wrong-home"
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
    }

    @Test("Transient config failure retains the original quota timestamp and root-file switches discard readings")
    func lastGoodConfiguration() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let source = fixture.source()
        let db = try UsageDatabase()
        let sampler = UsageSampler(database: db, sources: [source])
        await sampler.refresh(.user, now: now); await sampler.waitForIdle()
        let before = try #require(await db.snapshots().first?.metrics.first { $0.key.metric == "allowance.weekly" })
        fixture.config["cli_auth_credentials_store"] = 42
        await sampler.refresh(.user, now: now.addingTimeInterval(1)); await sampler.waitForIdle()
        let failed = try #require(await db.snapshots().first?.metrics.first { $0.key.metric == "allowance.weekly" })
        #expect(source.accountMode == .quota)
        #expect(failed.outcome == .unavailable(.invalidResponse))
        #expect(failed.lastGood?.observedAt == before.lastGood?.observedAt)
        #expect(failed.lastGood?.value == .allowance(try Allowance(usedPercent: 25, windowMinutes: 10_080)))
        fixture.config["cli_auth_credentials_store"] = "file"
        fixture.onLimits = { try Data("model_provider='azure'".utf8).write(to: fixture.home.appendingPathComponent("config.toml")) }
        let identity = try await source.resolveIdentity()
        await #expect(throws: SourceFailure.unavailable) { try await source.collect(identity: identity, now: now) }
    }

    @Test("Inherited ChatGPT endpoint and workspace restrictions cannot attribute another backend's quota")
    func backendPolicy() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        let source = fixture.source()
        #expect(try await source.resolveIdentity().scopes.count == 1)
        for key in ["chatgpt_base_url", "openai_base_url"] {
            fixture.config[key] = "https://synthetic.invalid/backend-api/codex"
            await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
            #expect(source.accountMode == .unresolved(.unavailable))
            fixture.config[key] = NSNull()
        }
        fixture.config["forced_chatgpt_workspace_id"] = ["other"]
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
        fixture.config["forced_chatgpt_workspace_id"] = ["workspace"]
        #expect(try await source.resolveIdentity().scopes.count == 1)
    }

    @Test("Unattributable OpenAI-auth custom providers are unresolved and forced API selection suppresses quota")
    func customAuthPolicy() async throws {
        let fixture = try CodexAccountFixture(); defer { fixture.remove() }
        fixture.config["model_provider"] = "custom"
        fixture.config["model_providers"] = ["custom": ["requires_openai_auth": true]]
        let source = fixture.source()
        await #expect(throws: SourceFailure.unavailable) { try await source.resolveIdentity() }
        #expect(source.accountMode == .unresolved(.unavailable))
        fixture.config = ["model_provider": "openai", "forced_login_method": "api", "cli_auth_credentials_store": "file"]
        let identity = try await source.resolveIdentity()
        #expect(identity.scopes == [])
        #expect(source.accountMode == .api(provider: "openai"))
    }
}
