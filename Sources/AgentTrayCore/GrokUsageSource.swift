import Foundation

/// Grok's plan limits and prepaid credits, from the Grok CLI's own agent: `grok agent --no-leader stdio` speaks the Agent
/// Client Protocol, and its `x.ai/billing` extension is what the Grok TUI's `/usage` reads. The CLI uses its own login;
/// Agent Meter never opens `~/.grok/auth.json` or calls xAI itself. Each read starts the agent, asks billing and then
/// `x.ai/auth/info` who is signed in, and lets it exit.
///
/// Both extensions are first-party but not in the public CLI reference, so a changed billing answer fails as unsupported
/// rather than guessed at. Source: xai-org/grok-build `crates/codegen/xai-grok-shell/src/extensions/billing.rs` and
/// `auth.rs`
public struct GrokUsageSource: SignInSource, LoginStatusSource, LoginSelectionSource {
    public let connection: ProviderConnection
    public let sourceID = "grok.agent-billing.v1"
    public var reportsAllowances: Bool { true }
    private let home: URL
    /// The app's environment with this account's login applied
    private let environment: [String: String]
    /// The variables that pick this account's login. Collection runs with them
    let selection: LoginSelection
    private let executableURL: URL?
    private let runtime: CLIRuntime

    public init(executable: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(executable: executable, environment: environment, runtime: CLIRuntime())
    }

    /// Without a `selection`, the account is the home `environment` selects
    init(executable: URL?, environment: [String: String], selection: LoginSelection? = nil, runtime: CLIRuntime) {
        let selection = selection ?? AccountProvider.grok.defaultSelection(environment)
        self.selection = selection; self.environment = selection.applied(to: environment)
        self.executableURL = executable; self.runtime = runtime
        home = CLIUsageSupport.home(self.environment, key: "GROK_HOME", folder: ".grok")
        connection = CLIUsageSupport.connection(provider: .grok, home: home, local: false)
    }

    /// The account is this Grok home's login, and the login file stays closed. A switch to another account in the same
    /// home continues the same history
    public func resolveIdentity() async throws -> SourceIdentity {
        try await CLIUsageSupport.sanitized {
            guard CLIUsageSupport.supportedHome(environment, key: "GROK_HOME") else { throw SourceFailure.unavailable }
            _ = try CLIUsageSupport.executable("grok", explicit: executableURL, environment: environment)
            return SourceIdentity(connection: connection, scopes: [scope])
        }
    }

    public func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        try await CLIUsageSupport.sanitized {
            guard identity.matches(SourceIdentity(connection: connection, scopes: [scope])) else { throw UsageError.invalidOwnership }
            // Billing goes first, so an auth/info that errors or never answers still leaves its limits
            let read = try await ask([Self.billing, Self.authInfo])
            let billing = try Self.decode(read.exchange.response(Self.billing.id, process: read.process), scope: scope, now: now)
            return SourceCollection(updates: billing.updates, plan: billing.plan, login: Self.login(read, billing: billing.updates))
        }
    }

    /// Who the read found signed in, so two homes on one account count once. Nil unless the agent names a principal and
    /// billing answered with limits in the same run, since an expired login still names its principal (`auth.rs`
    /// answers from `current_or_expired`). Only the hash is kept, and the email the answer carries is never read
    private static func login(_ read: (exchange: CLIProtocolExchange, process: ProcessResult), billing: [MetricUpdate]) -> String? {
        guard billing.contains(where: { if case .reported = $0 { true } else { false } }),
              let answer = try? read.exchange.response(Self.authInfo.id, process: read.process),
              let info = try? CLIUsageSupport.object(answer), let principal = CLIUsageSupport.string(info["principalId"]) else {
            return nil
        }
        return login(principal: principal, team: CLIUsageSupport.string(info["teamId"]))
    }

    static func login(principal: String, team: String?) -> String {
        UsageScope.identity(["grok", "principal", principal, team ?? ""])
    }

    private static let authInfo = CLIProtocolExchange.Request(id: "auth", method: "_x.ai/auth/info", parameters: [:])
    private static let billing = CLIProtocolExchange.Request(id: "billing", method: "_x.ai/billing", parameters: [:])

    private func ask(_ requests: [CLIProtocolExchange.Request]) async throws -> (exchange: CLIProtocolExchange, process: ProcessResult) {
        guard CLIUsageSupport.supportedHome(environment, key: "GROK_HOME") else { throw SourceFailure.unavailable }
        let executable = try CLIUsageSupport.executable("grok", explicit: executableURL, environment: environment)
        let exchange = CLIProtocolExchange(kind: .acp, requests: requests)
        let process = try await runtime.exchange(executable, Self.arguments, exchange.initialInput,
                                                 CLIUsageSupport.childEnvironment(environment, selection: selection),
                                                 { exchange.receive($0) })
        return (exchange, process)
    }

    /// `grok login --oauth` signs in through the browser without asking which way, and clears the home's login before
    /// the browser opens (grok-build `xai-grok-login/src/flow.rs`). It opens the browser itself and prints the page to
    /// stderr under "Open this URL to sign in:" whether or not that worked, so Agent Meter only offers it. The page's
    /// host is the issuer's authorize endpoint, `auth.x.ai`, or the accounts app on `accounts.x.ai`
    static let signInCommand = SignInCommand(arguments: ["login", "--oauth"], terminal: "grok login --oauth",
                                             page: .offered(hosts: ["auth.x.ai", "accounts.x.ai"]))

    /// Grok's browser sign-in, with the executable and login selection collection uses. Stdin is closed: with no terminal
    /// there, the CLI skips its paste prompt and waits for the browser alone (`oidc/login.rs`), for up to 10 minutes.
    /// The sign-in clears the folder's login, so it starts only when billing's `auth_required` says no login is stored.
    /// Billing answers `auth_required` with another message for a login that isn't xAI's own, such as a company sign-in
    /// (`extensions/auth_gate.rs`, messages in `extensions/billing.rs`), and an external provider's login names no
    /// profile field to `x.ai/auth/info` (`xai-grok-login/src/external_auth.rs`). Any other message keeps the login,
    /// since a wrong start destroys it. A login that came back since the last read is left for the next collection
    public var signInMethod: SignInMethod? {
        .browser(Self.signInCommand) { session in
            let read = try await CLIUsageSupport.sanitized { try await ask([Self.billing]) }
            do {
                _ = try read.exchange.response(Self.billing.id, process: read.process)
                return
            } catch SourceFailure.signedOut {}
            guard read.exchange.errorData(Self.billing.id) == Self.noLogin else { throw OtherLogin() }
            try await CLIUsageSupport.sanitized {
                let executable = try CLIUsageSupport.executable("grok", explicit: executableURL, environment: environment)
                try await CLIUsageSupport.signIn(Self.signInCommand, executable: executable,
                                                 environment: CLIUsageSupport.childEnvironment(environment, selection: selection),
                                                 runtime: runtime, session: session, closesInput: true)
            }
        }
    }

    /// Billing's `auth_required` message when the home holds no login
    static let noLogin = "Authentication required to fetch billing data"

    /// Grok's sign-in leaves an `auth.json` behind as soon as it starts (2 bytes from Grok 1.0.106 in a folder that was
    /// empty), so the file says nothing. Only billing's answer that the home holds no login counts as none. Any other
    /// answer, or none at all, may be a login
    func holdsLogin() async -> Bool {
        guard let read = try? await CLIUsageSupport.sanitized({ try await ask([Self.billing]) }) else { return true }
        do {
            _ = try read.exchange.response(Self.billing.id, process: read.process)
            return true
        } catch SourceFailure.signedOut {
            return read.exchange.errorData(Self.billing.id) != Self.noLogin
        } catch { return true }
    }

    /// Why a sign-in started nothing: the home holds a login that can't read limits, such as a company sign-in, and the
    /// browser sign-in would clear it
    public struct OtherLogin: Error, Equatable, Sendable {}

    /// The pool unified billing draws from: X Subscription shares one across the Grok apps, Grok on X, and Grok Build,
    /// whatever tier the answer names
    public static let unifiedPool = "X Subscription"

    /// A fresh agent for this one question, never the shared leader process
    static let arguments = ["agent", "--no-leader", "stdio"]

    private var scope: UsageScope {
        UsageScope(id: UsageScope.identity(["grok", home.path, "account"]), kind: .account, label: "Account")
    }

    static func decode(_ data: Data, scope: UsageScope, now: Date) throws -> (updates: [MetricUpdate], plan: Plan?) {
        let response = try CLIUsageSupport.object(data)
        // The tier is the plan's own name, such as SuperGrok. Unified billing says whose pool the window meters, and can
        // arrive without a tier
        let unified = (response["config"] as? [String: Any])?["isUnifiedBillingUser"] as? Bool == true
        let tier = Plan.displayName(response["subscription_tier"])
        let plan = tier.map { Plan(code: $0, name: $0, sharedPool: unified ? unifiedPool : nil) }
            ?? (unified ? Plan(code: unifiedPool, name: nil, sharedPool: unifiedPool) : nil)
        let weekly = CLIUsageSupport.key(.grok, scope, "allowance.weekly")
        let period = CLIUsageSupport.key(.grok, scope, "allowance.period")
        let balance = prepaidBalance(response, key: CLIUsageSupport.key(.grok, scope, "credits.balance"), now: now)
        // The legacy billing shape has no current period, so it reports no window
        guard let config = response["config"] as? [String: Any], let current = config["currentPeriod"] as? [String: Any] else {
            return ([.unsupported(weekly), .unsupported(period), balance], plan)
        }
        guard let start = CLIUsageSupport.date(current["start"]), let end = CLIUsageSupport.date(current["end"]),
              let cycle = try? UsagePeriod(start: start, end: end, timeZoneID: "UTC") else { throw SourceFailure.invalidResponse }
        // proto3 JSON omits a zero-valued field, so a period without a percent has used nothing yet
        let used: Double
        if let raw = config["creditUsagePercent"] {
            guard let percent = CLIUsageSupport.number(raw) else { throw SourceFailure.invalidResponse }
            used = percent
        } else { used = 0 }
        let days = end.timeIntervalSince(start) / 86_400
        let isWeekly = current["type"] as? String == "USAGE_PERIOD_TYPE_WEEKLY" || abs(days - 7) < 0.5
        let key = isWeekly ? weekly : period
        let label = isWeekly ? "Weekly" : (27...32).contains(days) ? "Monthly" : "Plan period"
        let allowance = try Allowance(usedPercent: used, resetsAt: end, windowMinutes: isWeekly ? 10_080 : nil, period: cycle)
        return ([.reported(MetricReading(key: key, label: label, value: .allowance(allowance), observedAt: now)),
                 .unsupported(isWeekly ? period : weekly), balance], plan)
    }

    /// Purchased credit left in USD, which pays for usage past the plan's pool while on-demand usage is on. The legacy
    /// billing shape has none. A malformed balance fails alone, so the window still reports
    private static func prepaidBalance(_ response: [String: Any], key: MetricKey, now: Date) -> MetricUpdate {
        guard let raw = (response["config"] as? [String: Any])?["prepaidBalance"],
              response["on_demand_enabled"] as? Bool != false else { return .unsupported(key) }
        // proto3 JSON omits a zero value, so `{}` is a $0 balance
        guard let cent = raw as? [String: Any], let cents = cent["val"] == nil ? 0 : CLIUsageSupport.integer(cent["val"]),
              let money = try? Money(amount: Decimal(cents) / 100, currency: "USD") else {
            return .unavailable(key, .invalidResponse)
        }
        let value = MetricValue.money(money, role: .balance, period: nil)
        return .reported(MetricReading(key: key, label: "Prepaid balance", value: value, observedAt: now))
    }
}
