import Foundation

final class CodexAccountState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AccountMode = .pending
    var mode: AccountMode { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ mode: AccountMode) { lock.lock(); defer { lock.unlock() }; value = mode }
}

struct CodexSelectedAccount: Equatable, Sendable {
    let scope: UsageScope
    let accountID: String
    let email: String
}

enum CodexSelectedAuth: Equatable, Sendable {
    case chatGPT(CodexSelectedAccount), api
}

enum CodexReadSelection: Sendable {
    case chatGPT(CodexSelectedAccount), api(provider: String?)
}

struct CodexAccountConfiguration: Equatable {
    enum Backend: Equatable { case chatGPT, api(String) }
    let backend: Backend
    let workspaceIDs: Set<String>?
    private let fingerprint: Data

    static func decode(_ data: Data, home: URL) throws -> Self {
        let response = try CLIUsageSupport.object(data)
        guard let config = response["config"] as? [String: Any],
              response["origins"] is [String: Any], let layers = response["layers"] as? [[String: Any]] else {
            throw SourceFailure.invalidResponse
        }
        for layer in layers {
            guard let name = layer["name"] as? [String: Any], let type = name["type"] as? String,
                  layer["version"] is String, layer["config"] is [String: Any] else { throw SourceFailure.invalidResponse }
            if let reason = layer["disabledReason"], !(reason is NSNull) {
                guard reason is String else { throw SourceFailure.invalidResponse }
                continue
            }
            if type == "user" {
                guard let path = name["file"] as? String, path.hasPrefix("/"),
                      URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
                        == home.appendingPathComponent("config.toml").resolvingSymlinksInPath(),
                      name["profile"] == nil || name["profile"] is NSNull else { throw SourceFailure.unavailable }
            }
            guard type != "project", type != "sessionFlags" else { throw SourceFailure.unavailable }
        }
        func string(_ key: String, default fallback: String? = nil) throws -> String? {
            guard let raw = config[key], !(raw is NSNull) else { return fallback }
            guard let text = raw as? String, !text.isEmpty else { throw SourceFailure.invalidResponse }
            return text
        }
        guard try string("profile") == nil, try string("profile_v2") == nil,
              try string("cli_auth_credentials_store", default: "file") == "file",
              try string("chatgpt_base_url", default: "https://chatgpt.com/backend-api/") == "https://chatgpt.com/backend-api/" else {
            throw SourceFailure.unavailable
        }
        let provider = try string("model_provider", default: "openai") ?? "openai"
        if provider == "openai", let endpoint = try string("openai_base_url"),
           endpoint != "https://chatgpt.com/backend-api/codex" && endpoint != "https://chatgpt.com/backend-api/codex/" {
            throw SourceFailure.unavailable
        }
        let forcedLogin = try string("forced_login_method")
        guard forcedLogin == nil || forcedLogin == "chatgpt" || forcedLogin == "api" else { throw SourceFailure.invalidResponse }
        var workspaceIDs: Set<String>?
        if let raw = config["forced_chatgpt_workspace_id"], !(raw is NSNull) {
            if let id = raw as? String, !id.isEmpty { workspaceIDs = [id] }
            else if let ids = raw as? [String], !ids.isEmpty, ids.allSatisfy({ !$0.isEmpty }) { workspaceIDs = Set(ids) }
            else { throw SourceFailure.invalidResponse }
        }
        let definition: [String: Any]
        if let providers = config["model_providers"], !(providers is NSNull) {
            guard let providers = providers as? [String: Any] else { throw SourceFailure.invalidResponse }
            if let raw = providers[provider] {
                guard let selected = raw as? [String: Any] else { throw SourceFailure.invalidResponse }
                definition = selected
            } else { definition = [:] }
        } else { definition = [:] }
        if let required = definition["requires_openai_auth"] {
            guard required is Bool else { throw SourceFailure.invalidResponse }
            if provider != "openai", required as? Bool == true { throw SourceFailure.unavailable }
        }
        let backend: Backend = provider != "openai" || forcedLogin == "api" ? .api(provider) : .chatGPT
        let keys = ["profile", "profile_v2", "model_provider", "cli_auth_credentials_store", "chatgpt_base_url",
                    "forced_login_method", "forced_chatgpt_workspace_id", "openai_base_url"]
        var relevant = config.filter { keys.contains($0.key) && !($0.value is NSNull) }
        relevant["selected_provider"] = provider == "openai" ? [:] : definition
        return Self(backend: backend, workspaceIDs: workspaceIDs,
                    fingerprint: try JSONSerialization.data(withJSONObject: relevant, options: [.sortedKeys]))
    }
}

final class CodexReadContext: @unchecked Sendable {
    private let lock = NSLock()
    private let home: URL
    private let includeUsage: Bool
    private let select: @Sendable () throws -> CodexSelectedAuth
    private let state: CodexAccountState
    private var configuration: CodexAccountConfiguration?
    private var auth: CodexSelectedAuth?
    private var selected: CodexReadSelection?
    private var planType: String?

    init(home: URL, includeUsage: Bool, select: @escaping @Sendable () throws -> CodexSelectedAuth, state: CodexAccountState) {
        self.home = home; self.includeUsage = includeUsage; self.select = select; self.state = state
    }

    static func configRequest(_ id: String) -> CLIProtocolExchange.Request {
        .init(id: id, method: "config/read", parameters: ["includeLayers": true])
    }

    func selection() throws -> CodexReadSelection {
        lock.lock(); defer { lock.unlock() }
        guard let selected else { throw SourceFailure.invalidResponse }
        if let auth, auth != (try select()) { throw SourceFailure.signedOut }
        return selected
    }

    /// The wire `planType` from `account/read`, such as `plus`, when the server reported a well-formed one
    var plan: String? { lock.lock(); defer { lock.unlock() }; return planType }

    func advance(_ id: String, data: Data?) throws -> [CLIProtocolExchange.Request]? {
        lock.lock(); defer { lock.unlock() }
        switch id {
        case "init":
            guard let data, let directory = try CLIUsageSupport.object(data)["codexHome"] as? String,
                  directory.hasPrefix("/"), URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath().path == home.path else {
                throw SourceFailure.unavailable
            }
        case "config":
            guard let data else { throw SourceFailure.unavailable }
            let config: CodexAccountConfiguration
            do { config = try CodexAccountConfiguration.decode(data, home: home) }
            catch {
                if error as? SourceFailure == .unavailable { state.set(.unresolved(.unavailable)) }
                throw error
            }
            configuration = config
            switch config.backend {
            case .api(let provider):
                selected = .api(provider: provider)
                state.set(.api(provider: provider))
            case .chatGPT:
                state.set(.quota)
                let auth = try select()
                self.auth = auth
                switch auth {
                case .api:
                    selected = .api(provider: "openai")
                    state.set(.api(provider: "openai"))
                case .chatGPT(let account):
                    guard config.workspaceIDs.map({ $0.contains(account.accountID) }) ?? true else {
                        state.set(.unresolved(.unavailable))
                        throw SourceFailure.unavailable
                    }
                    selected = .chatGPT(account)
                }
            }
            if case .chatGPT? = selected {
                var requests = [CLIProtocolExchange.Request(id: "account", method: "account/read", parameters: [:])]
                if includeUsage {
                    requests += [.init(id: "limits", method: "account/rateLimits/read", parameters: [:]),
                                 .init(id: "usage", method: "account/usage/read", parameters: [:]),
                                 .init(id: "account-after", method: "account/read", parameters: [:])]
                }
                return requests + [Self.configRequest("config-after")]
            }
            return [Self.configRequest("config-after")]
        case "account", "account-after":
            guard let data, case .chatGPT(let selected)? = selected else { throw SourceFailure.unavailable }
            let response = try CLIUsageSupport.object(data)
            guard let account = response["account"] as? [String: Any] else { throw SourceFailure.signedOut }
            guard account["type"] as? String == "chatgpt", account["email"] as? String == selected.email else { throw SourceFailure.unavailable }
            if id == "account" {
                planType = Plan.wireCode(account["planType"])
            }
            if let routing = response["workspaceRouting"], !(routing is NSNull) {
                guard let routing = routing as? [String: Any], routing["chatgptAccountId"] as? String == selected.accountID else {
                    throw SourceFailure.signedOut
                }
            }
        case "config-after":
            guard let data else { throw SourceFailure.unavailable }
            let after: CodexAccountConfiguration
            do { after = try CodexAccountConfiguration.decode(data, home: home) }
            catch {
                if error as? SourceFailure == .unavailable { state.set(.unresolved(.unavailable)) }
                throw error
            }
            if case .api(let provider) = after.backend { state.set(.api(provider: provider)) }
            guard after == configuration else { throw SourceFailure.unavailable }
        default: break
        }
        return nil
    }
}
