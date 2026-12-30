import Foundation

public struct ClaudeUsageSource: SignInSource, LoginStatusSource, AccountModeSource, LoginSelectionSource {
    public let connection: ProviderConnection
    public let sourceID = "claude.account-usage.v1"
    public var reportsAllowances: Bool { true }
    private let home: URL
    private let userHome: URL
    /// The app's environment with this account's login applied
    private let environment: [String: String]
    /// The variables that pick this account's login. Sign-in, status, and collection all run with them
    let selection: LoginSelection
    /// The home the app's environment selects, the one `claude` reads in the shell that started it
    private let isDefault: Bool
    private let executableURL: URL?
    private let runtime: CLIRuntime

    public init(executable: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(executable: executable, environment: environment, runtime: CLIRuntime(), userHome: CLIUsageSupport.userHome(environment))
    }

    /// Without a `selection`, the account is the home `environment` selects
    init(executable: URL?, environment: [String: String], selection: LoginSelection? = nil, runtime: CLIRuntime,
         userHome: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let defaultSelection = AccountProvider.claude.defaultSelection(environment)
        let selection = selection ?? defaultSelection
        self.selection = selection; self.environment = selection.applied(to: environment)
        isDefault = selection == defaultSelection
        self.executableURL = executable; self.runtime = runtime; self.userHome = userHome
        home = CLIUsageSupport.home(self.environment, key: "CLAUDE_CONFIG_DIR", folder: ".claude")
        connection = CLIUsageSupport.connection(provider: .claude, home: home, local: false)
    }

    public func resolveIdentity() async throws -> SourceIdentity {
        try await CLIUsageSupport.sanitized {
            let selected = try await selectedIdentity()
            return SourceIdentity(connection: connection, scopes: [selected.scope])
        }
    }

    public func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        try await CLIUsageSupport.sanitized {
            let before = try await selectedIdentity()
            guard identity.matches(SourceIdentity(connection: connection, scopes: [before.scope])) else { throw SourceFailure.signedOut }
            let executable = try CLIUsageSupport.executable("claude", explicit: executableURL, environment: environment)
            let exchange = CLIProtocolExchange(kind: .claude, requests: [
                .init(id: "usage", method: "get_usage", parameters: ["skip_behaviors": true])
            ])
            let process = try await runtime.exchange(executable, Self.arguments, exchange.initialInput, childEnvironment, { exchange.receive($0) })
            let initialized = try CLIUsageSupport.object(exchange.response("init", process: process))
            guard let account = initialized["account"] as? [String: Any],
                  account["email"] as? String == before.email,
                  account["apiProvider"] as? String == "firstParty" else {
                throw SourceFailure.unavailable
            }
            let after = try await selectedIdentity()
            guard before.scope.id == after.scope.id, before.email == after.email else { throw SourceFailure.signedOut }
            let plan = Self.plan(code: before.planCode, named: account["subscriptionType"])
            let answer: Data
            do { answer = try exchange.response("usage", process: process) }
            catch let failure as SourceFailure {
                if failure == .signedOut { throw failure }
                return SourceCollection(updates: Self.unavailable(scope: before.scope, failure: failure).updates, plan: plan)
            }
            // A malformed answer fails the source, which marks every reading old. Caught above, it would mark only some
            let usage = try Self.decode(answer, scope: before.scope, now: now)
            return SourceCollection(updates: usage.updates, complete: usage.complete, plan: plan)
        }
    }

    /// Claude Code opens your browser itself. The page it prints is the manual flow, which ends at a code you paste
    /// back, so Agent Meter offers it only behind "use a code". Claude Code 2.1.299 prints it on claude.com. 2.1.337
    /// shortens it onto claude.ai (`Jkt` in its bundle) unless `CLAUDE_CODE_FULL_SIGN_IN_LINK` is set
    static let signInCommand = SignInCommand(arguments: ["auth", "login", "--claudeai"], terminal: "claude auth login",
                                             page: .code(hosts: ["claude.com", "claude.ai"]))

    /// Claude Code 2.1.299 turns down a pasted line without a `#` on stderr with "Invalid code. Please make sure the full
    /// code was copied." and keeps waiting. A well-formed but wrong code makes it exit 1 instead
    static let codeRejection = "Invalid code"

    /// None while the app's environment picks another login, which a sign-in here wouldn't change
    public var signInMethod: SignInMethod? {
        readsAnotherLogin ? nil : .browser(Self.signInCommand) { try await signIn(session: $0) }
    }

    /// Unavailable while the app's environment picks another login, so the account shows no readings of this one
    var accountMode: AccountMode { readsAnotherLogin ? .unresolved(.unavailable) : .quota }

    /// The app's environment points `claude` in its shell at another credential, account, endpoint, or provider than the
    /// claude.ai login this source verifies. Only the default account stands for that shell's login. Every other home's
    /// CLI runs without those variables, which `childEnvironment` drops
    private var readsAnotherLogin: Bool {
        isDefault && !Self.credentialOverrides.isDisjoint(with: environment.keys)
    }

    /// Claude Code's own browser sign-in, with the executable, configuration, and login user collection uses. A CLI that
    /// already reports a login is left alone, so the next collection reads it; only a confirmed sign-out starts one
    func signIn(session: SignInSession) async throws {
        try await CLIUsageSupport.sanitized {
            let executable = try CLIUsageSupport.executable("claude", explicit: executableURL, environment: environment)
            do {
                _ = try await authStatus(executable: executable)
                return
            } catch SourceFailure.signedOut {}
            try await CLIUsageSupport.signIn(Self.signInCommand, executable: executable, environment: childEnvironment,
                                             runtime: runtime, session: session, codeRejection: Self.codeRejection)
        }
    }

    /// Claude Code keeps its login in the keychain, so only `auth status` tells whether this folder has one. Only its
    /// answer that there is none counts as none. A CLI gone by now may already have saved one
    func holdsLogin() async -> Bool {
        do {
            let executable = try CLIUsageSupport.executable("claude", explicit: executableURL, environment: environment)
            _ = try await authStatus(executable: executable)
            return true
        } catch SourceFailure.signedOut {
            return false
        } catch { return true }
    }

    private var childEnvironment: [String: String] { CLIUsageSupport.childEnvironment(environment, selection: selection) }

    static let arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                            "--no-session-persistence", "--safe-mode", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}"]

    private struct SelectedIdentity { let scope: UsageScope; let email: String; let planCode: String? }

    /// `auth status` reports the plan as a code, `max_20x`, and the session's `initialize` answer names it, "Claude Ultra".
    /// The two can disagree across a rename: Max 20x became Ultra on October 30, 2026 and the code stayed. A name that is
    /// only a code again is no name
    static func plan(code: String?, named: Any?) -> Plan? {
        let name = Plan.displayName(named).flatMap { Plan.wireCode($0) == nil ? $0 : nil }
        guard let code = code ?? name else { return nil }
        return Plan(code: code, name: name)
    }

    /// Variables that point the CLI at another credential, account, endpoint, or provider than the default claude.ai login
    /// this collector verifies. The documented ones come from https://code.claude.com/docs/en/env-vars and the
    /// authentication precedence list; the rest are credential and account overrides Claude Code 2.1.295 reads without
    /// documenting. Session variables Claude Code exports to its own children, such as `CLAUDE_CODE_MESSAGING_TOKEN` and
    /// `CLAUDE_CODE_SESSION_ID`, select nothing and must not make an app launched from a Claude Code shell unavailable
    static let credentialOverrides: Set<String> = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_PROFILE", "ANTHROPIC_CONFIG_DIR",
        "ANTHROPIC_FEDERATION_RULE_ID", "ANTHROPIC_ORGANIZATION_ID",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_USE_MANTLE",
        "CLAUDE_CODE_USE_ANTHROPIC_AWS", "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST",
        "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
        "USE_LOCAL_OAUTH", "USE_STAGING_OAUTH", "CLAUDE_CONFIG_FILE", "CLAUDE_SECURESTORAGE_CONFIG_DIR",
        // Undocumented in 2.1.295
        "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR", "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR", "CLAUDE_CODE_SESSION_ACCESS_TOKEN",
        "CLAUDE_CODE_CUSTOM_OAUTH_URL", "CLAUDE_CODE_API_BASE_URL", "CLAUDE_CODE_HOST_CREDS_FILE", "CLAUDE_CODE_HOST_AUTH_ENV_VAR",
        "CLAUDE_CODE_USE_GATEWAY", "CLAUDE_CODE_GATEWAY_TOKEN", "CLAUDE_CODE_GATEWAY_TOKEN_FILE_DESCRIPTOR",
        "CLAUDE_CODE_ACCOUNT_UUID", "CLAUDE_CODE_ORGANIZATION_UUID"
    ]

    /// The account the CLI reports as signed in, matched against the account Claude Code records in its global config.
    /// Agent Meter never reads the login token: the CLI refreshes and uses it itself, and `collect` checks that its own
    /// session runs as this account. A set `CLAUDE_CONFIG_DIR` selects its own login: Claude Code 2.1.337 names its
    /// keychain item after a hash of the variable's exact value, and keeps that folder's account in its `.claude.json`
    private func selectedIdentity() async throws -> SelectedIdentity {
        guard environment["CLAUDE_CONFIG_DIR"].map({ $0.isEmpty || $0.hasPrefix("/") }) ?? true,
              !readsAnotherLogin else { throw SourceFailure.unavailable }
        let executable = try CLIUsageSupport.executable("claude", explicit: executableURL, environment: environment)
        let status = try await authStatus(executable: executable)
        guard status["authMethod"] as? String == "claude.ai", status["apiProvider"] as? String == "firstParty",
              let email = CLIUsageSupport.string(status["email"]), let organization = CLIUsageSupport.string(status["orgId"]),
              let directory = status["configDirectory"] as? String,
              URL(fileURLWithPath: directory).resolvingSymlinksInPath().path == home.path else { throw SourceFailure.unavailable }
        let config = try CLIUsageSupport.object(runtime.read(globalConfig))
        guard let account = config["oauthAccount"] as? [String: Any],
              let accountID = CLIUsageSupport.string(account["accountUuid"]), account["organizationUuid"] as? String == organization,
              account["emailAddress"] as? String == email else { throw SourceFailure.unavailable }
        return SelectedIdentity(scope: UsageScope(id: UsageScope.identity(["claude", accountID, organization]), kind: .account, label: "Account"),
                                email: email, planCode: Plan.wireCode(status["planTier"]) ?? Plan.wireCode(status["subscriptionType"]))
    }

    /// Claude Code 2.1.337 joins `.claude.json` to `CLAUDE_CONFIG_DIR`, or else to the home directory, without resolving
    /// either, so a symlinked `~/.claude` still keeps its account beside the link
    private var globalConfig: URL {
        let folder = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        return (folder ?? userHome).appendingPathComponent(".claude.json")
    }

    private func authStatus(executable: URL) async throws -> [String: Any] {
        let result = try await runtime.run(executable, ["auth", "status", "--json"], childEnvironment)
        guard !result.timedOut else { throw SourceFailure.timedOut }
        let status = try CLIUsageSupport.object(result.standardOutput)
        guard let loggedIn = status["loggedIn"] as? NSNumber,
              CFGetTypeID(loggedIn) == CFBooleanGetTypeID() else { throw SourceFailure.invalidResponse }
        guard loggedIn.boolValue else { throw SourceFailure.signedOut }
        guard result.exitCode == 0 else { throw SourceFailure.unavailable }
        return status
    }

    static func decode(_ data: Data, scope: UsageScope, now: Date) throws -> SourceCollection {
        let usage = try CLIUsageSupport.object(data)
        let available = usage["rate_limits_available"] as? Bool
        guard let available else { throw SourceFailure.invalidResponse }
        guard available else { return unavailable(scope: scope, failure: .unavailable) }
        let listing = usage["rate_limits"] as? [String: Any]
        let limits = listing ?? [:]
        var updates = extraUsage(limits["extra_usage"], scope: scope, now: now)
        if let normalized = limits["limits"] as? [[String: Any]], !normalized.isEmpty {
            var present = Set<MetricKey>()
            for row in normalized {
                guard let kind = CLIUsageSupport.string(row["kind"]) else { throw SourceFailure.invalidResponse }
                let windowScope = row["scope"] as? [String: Any]
                let model = (windowScope?["model"] as? [String: Any])?["display_name"] as? String
                let metric: String
                let label: String
                let minutes: Int?
                switch kind {
                case "session": metric = "allowance.five-hour"; label = "5 hours"; minutes = 300
                case "weekly_all": metric = "allowance.weekly"; label = "Weekly"; minutes = 10_080
                case "weekly_scoped":
                    guard let model, !model.isEmpty else { throw SourceFailure.invalidResponse }
                    metric = "allowance.model.\(UsageScope.identity([model]))"; label = model; minutes = 10_080
                default:
                    metric = "allowance.window.\(UsageScope.identity([kind, model ?? ""]))"
                    label = model ?? kind.replacingOccurrences(of: "_", with: " ")
                    minutes = row["group"] as? String == "weekly" ? 10_080 : nil
                }
                let key = CLIUsageSupport.key(.claude, scope, metric)
                guard present.insert(key).inserted else { throw SourceFailure.invalidResponse }
                updates.append(CLIUsageSupport.allowance(provider: .claude, scope: scope, metric: metric, label: label,
                    percent: row["percent"], reset: CLIUsageSupport.date(row["resets_at"]), minutes: minutes, now: now))
            }
            for metric in ["allowance.five-hour", "allowance.weekly"] {
                let key = CLIUsageSupport.key(.claude, scope, metric)
                if !present.contains(key) { updates.append(.unsupported(key)) }
            }
            return SourceCollection(updates: updates, complete: dynamicWindows)
        }
        let fixed = [("five_hour", "five-hour", "5 hours", 300), ("seven_day", "weekly", "Weekly", 10_080)]
        for (field, metric, label, minutes) in fixed {
            let key = CLIUsageSupport.key(.claude, scope, "allowance.\(metric)")
            if let row = limits[field] as? [String: Any] {
                updates.append(CLIUsageSupport.allowance(provider: .claude, scope: scope, metric: key.metric, label: label,
                    percent: row["utilization"], reset: CLIUsageSupport.date(row["resets_at"]), minutes: minutes, now: now))
            } else if limits[field] is NSNull { updates.append(.unsupported(key)) }
            else { updates.append(.unavailable(key, .invalidResponse)) }
        }
        for field in limits.keys.sorted() where !["five_hour", "seven_day", "extra_usage"].contains(field) {
            guard let row = limits[field] as? [String: Any], row.keys.contains("utilization") else { continue }
            updates.append(CLIUsageSupport.allowance(provider: .claude, scope: scope,
                metric: "allowance.window.\(UsageScope.identity([field]))", label: field.replacingOccurrences(of: "_", with: " "),
                percent: row["utilization"], reset: CLIUsageSupport.date(row["resets_at"]),
                minutes: field.hasPrefix("seven_day") ? 10_080 : nil, now: now))
        }
        for row in limits["model_scoped"] as? [[String: Any]] ?? [] {
            guard let name = CLIUsageSupport.string(row["display_name"]) else { throw SourceFailure.invalidResponse }
            let metric = "allowance.model.\(UsageScope.identity([name]))"
            if row["utilization"] is NSNull { updates.append(.unavailable(CLIUsageSupport.key(.claude, scope, metric), .unavailable)) }
            else {
                updates.append(CLIUsageSupport.allowance(provider: .claude, scope: scope, metric: metric, label: name,
                    percent: row["utilization"], reset: CLIUsageSupport.date(row["resets_at"]), minutes: 10_080, now: now))
            }
        }
        // An answer without its limits lists nothing, so it ends no window
        return SourceCollection(updates: updates, complete: listing == nil ? [] : dynamicWindows)
    }

    /// Claude Code names these windows itself and lists all of them in each answer, so one it stops listing has ended
    private static let dynamicWindows = ["allowance.window.", "allowance.model."]

    private static func unavailable(scope: UsageScope, failure: SourceFailure) -> SourceCollection {
        SourceCollection(updates: ["allowance.five-hour", "allowance.weekly", "spend.monthly", "credits.extra-usage"].map {
            .unavailable(CLIUsageSupport.key(.claude, scope, $0), failure)
        })
    }

    private static func extraUsage(_ raw: Any?, scope: UsageScope, now: Date) -> [MetricUpdate] {
        let spend = CLIUsageSupport.key(.claude, scope, "spend.monthly")
        let budget = CLIUsageSupport.key(.claude, scope, "credits.extra-usage")
        guard let raw, !(raw is NSNull) else { return [.unsupported(spend), .unsupported(budget)] }
        guard let extra = raw as? [String: Any] else {
            return [.unavailable(spend, .invalidResponse), .unavailable(budget, .invalidResponse)]
        }

        func amount(_ field: String) throws -> Decimal? {
            guard let raw = extra[field], !(raw is NSNull) else { return nil }
            guard let number = raw as? NSNumber, CLIUsageSupport.number(number) != nil,
                  let amount = Decimal(string: number.stringValue) else { throw SourceFailure.invalidResponse }
            return amount
        }

        func reading(_ key: MetricKey, _ label: String, _ role: MoneyRole, minorUnits: () throws -> Decimal?) -> MetricUpdate {
            do {
                guard let units = try minorUnits(), let rawCurrency = extra["currency"], !(rawCurrency is NSNull) else {
                    return .unsupported(key)
                }
                guard let currency = rawCurrency as? String else { throw SourceFailure.invalidResponse }
                let money = try money(minorUnits: units, currency: currency, decimalPlaces: extra["decimal_places"])
                return .reported(MetricReading(key: key, label: label, value: .money(money, role: role, period: nil), observedAt: now))
            } catch {
                return .unavailable(key, .invalidResponse)
            }
        }

        let spent = reading(spend, "Extra spent", .actualSpend) { try amount("used_credits") }
        let remaining = reading(budget, "Extra left", .budget) {
            guard let rawEnabled = extra["is_enabled"] else { return nil }
            guard let enabled = rawEnabled as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
                throw SourceFailure.invalidResponse
            }
            guard enabled.boolValue, let limit = try amount("monthly_limit") else { return nil }
            return max(0, limit - (try amount("used_credits") ?? 0))
        }
        return [spent, remaining]
    }

    private static func money(minorUnits: Decimal, currency: String, decimalPlaces: Any?) throws -> Money {
        let digits: Int64
        if let places = CLIUsageSupport.integer(decimalPlaces) {
            digits = places
        } else {
            let formatter = NumberFormatter()
            formatter.numberStyle = .currency
            formatter.currencyCode = currency
            digits = Int64(formatter.maximumFractionDigits)
        }
        var units = minorUnits
        var amount = Decimal()
        guard let exponent = Int16(exactly: -digits),
              NSDecimalMultiplyByPowerOf10(&amount, &units, exponent, .plain) == .noError else { throw SourceFailure.invalidResponse }
        return try Money(amount: amount, currency: currency)
    }
}

public struct ClaudeLocalUsageSource: UsageSource {
    public let connection: ProviderConnection
    public let sourceID = "claude.local-transcripts.v1"
    public var refreshPolicy: RefreshPolicy { .scheduled(every: 900) }
    private let home: URL
    private let timeZoneID: String
    private let configurationSupported: Bool
    private let pricing: ModelPricingCatalog
    private let cache = LocalTranscriptCache<Void>()
    var scanBudget = LocalTranscriptReader.passBudget

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, timeZoneID: String = TimeZone.current.identifier,
                pricing: ModelPricingCatalog = .offline) {
        home = CLIUsageSupport.home(environment, key: "CLAUDE_CONFIG_DIR", folder: ".claude")
        connection = CLIUsageSupport.connection(provider: .claude, home: home, local: true)
        self.timeZoneID = timeZoneID
        configurationSupported = CLIUsageSupport.supportedHome(environment, key: "CLAUDE_CONFIG_DIR")
        self.pricing = pricing
    }

    public func resolveIdentity() async throws -> SourceIdentity {
        guard configurationSupported else { throw SourceFailure.unavailable }
        return LocalTranscriptReader.identity(connection: connection, home: home)
    }

    private static let usageNeedle = Data("\"usage\"".utf8)

    public func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        guard identity.matches(try await resolveIdentity()), let scope = identity.scopes.first else { throw SourceFailure.unavailable }
        let root = home.appendingPathComponent("projects")
        let since = try LocalTranscriptReader.window(now: now, timeZoneID: timeZoneID)
        let (cache, budget) = (cache, scanBudget)
        let scan = try await CLIUsageSupport.utilityScan {
            try LocalTranscriptReader.scan(roots: [root], since: since, budget: budget, cache: cache, initial: (),
                                           couldCarryUsage: Self.couldCarryUsage) { line, _ in
                line.range(of: Self.usageNeedle) != nil ? Self.event(line) : nil
            }
        }
        return SourceCollection(daily: try scan.batches(provider: .claude, scope: scope, sourceID: sourceID, timeZoneID: timeZoneID, now: now,
                                                        pricedAs: "anthropic", pricing: pricing.current) { models in
            pricing.noteUnpricedModels(models, now: now)
        }, hasMoreBackfill: scan.budgetExhausted)
    }

    /// Oversized Claude lines in practice are `api-request-blob` and `user` payloads carrying images or file dumps.
    /// Only an oversized `assistant` line (or an unrecognized prefix) can drop usage data
    static func couldCarryUsage(_ prefix: Data) -> Bool {
        guard let type = LocalTranscriptReader.jsonLineTypes(in: prefix).topLevel else { return true }
        return type == "assistant"
    }

    static func event(_ data: Data) -> LocalTokenEvent? {
        guard let record = try? CLIUsageSupport.object(data), record["type"] as? String == "assistant",
              let message = record["message"] as? [String: Any], let reason = message["stop_reason"] as? String, !reason.isEmpty,
              let usage = message["usage"] as? [String: Any], let timestamp = CLIUsageSupport.date(record["timestamp"]),
              let messageID = CLIUsageSupport.string(message["id"]),
              let input = CLIUsageSupport.integer(usage["input_tokens"]), let output = CLIUsageSupport.integer(usage["output_tokens"]) else { return nil }
        // Anthropic reports cache reads and writes beside `input_tokens`, which is uncached input alone
        var cache: [Int64] = []
        for field in ["cache_read_input_tokens", "cache_creation_input_tokens"] {
            guard let value = usage[field], !(value is NSNull) else { cache.append(0); continue }
            guard let count = CLIUsageSupport.integer(value) else { return nil }
            cache.append(count)
        }
        // `cache_creation_input_tokens` is the sum of `cache_creation`'s 5-minute and 1-hour writes, which bill differently
        let hour = min(cache[1], CLIUsageSupport.integer((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"]) ?? 0)
        guard let tokens = TokenBreakdown(input: input, output: output, cacheRead: cache[0], cacheWrite: cache[1] - hour,
                                          cacheWriteHour: hour) else { return nil }
        return LocalTokenEvent(id: UsageScope.identity(["claude", messageID, record["requestId"] as? String ?? ""]),
                               timestamp: timestamp, tokens: tokens, model: CLIUsageSupport.string(message["model"]))
    }
}
