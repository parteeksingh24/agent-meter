import Foundation

public struct CodexUsageSource: SignInSource, AccountModeSource, LoginSelectionSource {
    public let connection: ProviderConnection
    public let sourceID = "codex.account-usage.v1"
    public var reportsAllowances: Bool { true }
    let home: URL
    /// The app's environment with this account's login applied
    private let environment: [String: String]
    /// The variables that pick this account's login. Sign-in and collection both run with them
    let selection: LoginSelection
    private let executableURL: URL?
    private let runtime: CLIRuntime

    public init(executable: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(executable: executable, environment: environment, runtime: CLIRuntime())
    }

    /// Without a `selection`, the account is the home `environment` selects
    init(executable: URL?, environment: [String: String], selection: LoginSelection? = nil, runtime: CLIRuntime) {
        let selection = selection ?? AccountProvider.codex.defaultSelection(environment)
        self.selection = selection; self.environment = selection.applied(to: environment)
        self.executableURL = executable; self.runtime = runtime
        home = CLIUsageSupport.home(self.environment, key: "CODEX_HOME", folder: ".codex")
        connection = CLIUsageSupport.connection(provider: .codex, home: home, local: false)
    }

    /// `codex login` opens your browser itself and prints the same auth.openai.com page, so Agent Meter only offers it
    static let signInCommand = SignInCommand(arguments: ["login"], terminal: "codex login",
                                             page: .offered(hosts: ["auth.openai.com"]))

    /// Codex's browser sign-in, with the executable and `CODEX_HOME` collection uses
    public var signInMethod: SignInMethod? {
        .browser(Self.signInCommand) { session in
            try await CLIUsageSupport.sanitized {
                let executable = try CLIUsageSupport.executable("codex", explicit: executableURL, environment: environment)
                try await CLIUsageSupport.signIn(Self.signInCommand, executable: executable,
                                                 environment: CLIUsageSupport.codexEnvironment(executable: executable, environment: environment, selection: selection),
                                                 runtime: runtime, session: session)
            }
        }
    }

    /// `account/read` names the plan, and reports `planType: null` for an account without one
    public var identityNamesPlan: Bool { true }

    private let accountState = CodexAccountState()
    var accountMode: AccountMode { accountState.mode }

    public func resolveIdentity() async throws -> SourceIdentity {
        try await CLIUsageSupport.sanitized {
            let read = try await read(includeUsage: false)
            switch read.selection {
            case .chatGPT(let selected):
                accountState.set(.quota)
                return SourceIdentity(connection: connection.planned(read.plan.map(Self.plan)), scopes: [selected.scope])
            case .api(let provider):
                accountState.set(.api(provider: provider))
                return SourceIdentity(connection: connection, scopes: [])
            }
        }
    }

    public func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        try await CLIUsageSupport.sanitized {
            let read = try await read(includeUsage: true)
            guard case .chatGPT(let before) = read.selection else {
                if case .api(let provider) = read.selection { accountState.set(.api(provider: provider)) }
                throw SourceFailure.signedOut
            }
            guard identity.matches(SourceIdentity(connection: connection, scopes: [before.scope])) else { throw SourceFailure.signedOut }
            var updates: [MetricUpdate] = []
            var daily: [DailyBatch] = []
            do {
                let data = try read.exchange.response("limits", process: read.process)
                let object = try CLIUsageSupport.object(data)
                if let raw = object["accountId"], !(raw is NSNull) {
                    guard let accountID = CLIUsageSupport.string(raw) else { throw SourceFailure.invalidResponse }
                    guard accountID == before.accountID else { throw SourceFailure.signedOut }
                }
                updates += try Self.decodeLimits(data, scope: before.scope, now: now)
            } catch let failure as SourceFailure {
                if failure == .signedOut { throw failure }
                updates += ["allowance.five-hour", "allowance.weekly", "credits.balance", "credits.resets"].map {
                    .unavailable(CLIUsageSupport.key(.codex, before.scope, $0), failure)
                }
            }
            do { daily = [try Self.decodeDaily(read.exchange.response("usage", process: read.process), scope: before.scope, sourceID: sourceID)] }
            catch let failure as SourceFailure {
                if failure == .signedOut { throw failure }
                updates.append(.unavailable(CLIUsageSupport.key(.codex, before.scope, "tokens.provider-dates"), failure))
            }
            return SourceCollection(updates: updates, daily: daily)
        }
    }

    /// The plan behind a wire `planType`, named as Codex's own status line names it: `pro` is "Pro 200" beside `prolite`'s
    /// "Pro 100", and `business` is Enterprise (openai/codex `tui/src/subscription.rs` at `b2a81ed`, with the research
    /// plans' names from `protocol/src/auth.rs`). A code missing here has no name
    static func plan(_ code: String) -> Plan {
        Plan(code: code, name: planNames[code].map { "ChatGPT \($0)" })
    }

    private static let planNames = [
        "free": "Free", "go": "Go", "plus": "Plus", "prolite": "Pro 100", "pro": "Pro 200", "promax": "Pro 500",
        "team": "Business", "self_serve_business_usage_based": "Business", "self_serve_business_prolite": "Business Premium",
        "business": "Enterprise", "enterprise": "Enterprise", "ent26": "Enterprise", "enterprise_cbp_usage_based": "Enterprise",
        "enterprise_cbp_automation": "Enterprise (Automation)", "hc_consumption": "Enterprise", "law": "Enterprise",
        "finserv": "Enterprise", "edu": "Edu", "edu_plus": "Edu Plus", "edu_pro": "Edu Pro", "sci": "Academic Researchers",
        "sci_plus": "Academic Researchers Plus"
    ]

    private struct AccountRead {
        let exchange: CLIProtocolExchange
        let process: ProcessResult
        let selection: CodexReadSelection
        let plan: String?
    }

    private func read(includeUsage: Bool) async throws -> AccountRead {
        guard CLIUsageSupport.supportedHome(environment, key: "CODEX_HOME") else {
            accountState.set(.unresolved(.unavailable))
            throw SourceFailure.unavailable
        }
        let executable = try CLIUsageSupport.executable("codex", explicit: executableURL, environment: environment)
        let configBefore = try configFileFingerprint()
        let context = CodexReadContext(home: home, includeUsage: includeUsage, select: { try self.selectedIdentity() }, state: accountState)
        let exchange = CLIProtocolExchange(kind: .codex, requests: [CodexReadContext.configRequest("config")],
                                           nextRequests: { try context.advance($0, data: $1) })
        let process = try await runtime.exchange(executable, ["app-server"], exchange.initialInput,
            CLIUsageSupport.codexEnvironment(executable: executable, environment: environment, selection: self.selection), { exchange.receive($0) })
        _ = try exchange.response("config-after", process: process)
        guard configBefore == (try configFileFingerprint()) else { throw SourceFailure.unavailable }
        let selection = try context.selection()
        return AccountRead(exchange: exchange, process: process, selection: selection, plan: context.plan)
    }

    private func configFileFingerprint() throws -> Data? {
        do { return try runtime.read(home.appendingPathComponent("config.toml")) }
        catch CLIFileFailure.notFound { return nil }
    }

    private func selectedIdentity() throws -> CodexSelectedAuth {
        let auth: [String: Any]
        do { auth = try CLIUsageSupport.object(runtime.read(home.appendingPathComponent("auth.json"))) }
        catch CLIFileFailure.notFound { accountState.set(.quota); throw SourceFailure.signedOut }
        if let raw = auth["auth_mode"], !(raw is NSNull) {
            guard let mode = raw as? String else { throw SourceFailure.invalidResponse }
            switch mode {
            case "apikey": return .api
            case "chatgpt": break
            default:
                accountState.set(.unresolved(.unavailable))
                throw SourceFailure.unavailable
            }
        } else {
            if ["personal_access_token", "bedrock_api_key", "bedrock_access_keys"].contains(where: {
                auth[$0] != nil && !(auth[$0] is NSNull)
            }) {
                accountState.set(.unresolved(.unavailable))
                throw SourceFailure.unavailable
            }
            if CLIUsageSupport.string(auth["OPENAI_API_KEY"]) != nil { return .api }
        }
        guard let tokens = auth["tokens"] as? [String: Any], let accountID = CLIUsageSupport.string(tokens["account_id"]),
              let raw = CLIUsageSupport.string(tokens["id_token"]) else { throw SourceFailure.signedOut }
        let claims = try CLIUsageSupport.jwtClaims(raw)
        guard let selected = claims["https://api.openai.com/auth"] as? [String: Any],
              let userID = CLIUsageSupport.string(selected["chatgpt_user_id"]) ?? CLIUsageSupport.string(selected["user_id"]),
              selected["chatgpt_account_id"] as? String == accountID,
              let email = CLIUsageSupport.string(claims["email"]) else { throw SourceFailure.unavailable }
        guard let accessToken = CLIUsageSupport.string(tokens["access_token"]),
              let accessClaims = try CLIUsageSupport.jwtClaims(accessToken)["https://api.openai.com/auth"] as? [String: Any],
              accessClaims["chatgpt_account_id"] as? String == accountID,
              (CLIUsageSupport.string(accessClaims["chatgpt_user_id"]) ?? CLIUsageSupport.string(accessClaims["user_id"])) == userID else {
            throw SourceFailure.unavailable
        }
        return .chatGPT(CodexSelectedAccount(scope: UsageScope(id: UsageScope.identity(["codex", accountID, userID]),
                                                              kind: .account, label: "Account"), accountID: accountID, email: email))
    }

    static func decodeLimits(_ data: Data, scope: UsageScope, now: Date) throws -> [MetricUpdate] {
        let response = try CLIUsageSupport.object(data)
        guard let main = response["rateLimits"] as? [String: Any] else { throw SourceFailure.invalidResponse }
        var updates: [MetricUpdate] = []
        var mainDurations = Set<Int>()
        var mainHasUnknownDuration = false
        // An untouched window opens on first use. Until then Codex reports it resetting one full window after each read,
        // so the instant moves on every read and the reading has no reset yet. Two minutes covers the read itself
        func notStarted(used: Any?, reset: Date, minutes: Int?) -> Bool {
            guard CLIUsageSupport.number(used) == 0, let minutes else { return false }
            return abs(reset.timeIntervalSince(now) - TimeInterval(minutes) * 60) <= 120
        }
        func windows(_ snapshot: [String: Any], prefix: String, title: String) {
            for slot in ["primary", "secondary"] {
                guard let row = snapshot[slot] as? [String: Any] else { continue }
                let duration = CLIUsageSupport.integer(row["windowDurationMins"]).flatMap { $0 > 0 && $0 < Int64(Int.max) ? Int($0) : nil }
                let suffix: String
                let label: String
                switch duration {
                case 300: suffix = "five-hour"; label = "5 hours"
                case 10_080: suffix = "weekly"; label = "Weekly"
                case .some(let minutes): suffix = "\(minutes)-minutes"; label = "\(minutes) minutes"
                case nil: suffix = "unknown-\(slot)"; label = "Reported window"
                }
                if prefix == "allowance" {
                    if let duration { mainDurations.insert(duration) } else { mainHasUnknownDuration = true }
                }
                let reported = CLIUsageSupport.number(row["resetsAt"]).map(Date.init(timeIntervalSince1970:))
                let reset = reported.flatMap { notStarted(used: row["usedPercent"], reset: $0, minutes: duration) ? nil : $0 }
                updates.append(CLIUsageSupport.allowance(provider: .codex, scope: scope, metric: "\(prefix).\(suffix)",
                    label: title.isEmpty ? label : "\(title) · \(label)", percent: row["usedPercent"], reset: reset, minutes: duration, now: now))
            }
        }
        windows(main, prefix: "allowance", title: "")
        for (minutes, metric) in [(300, "five-hour"), (10_080, "weekly")] where !mainDurations.contains(minutes) {
            let key = CLIUsageSupport.key(.codex, scope, "allowance.\(metric)")
            updates.append(mainHasUnknownDuration ? .unavailable(key, .unavailable) : .unsupported(key))
        }
        if let additional = response["rateLimitsByLimitId"] as? [String: [String: Any]] {
            let mainID = main["limitId"] as? String ?? "codex"
            for id in additional.keys.sorted() where id != mainID {
                let snapshot = additional[id]!
                windows(snapshot, prefix: "allowance.limit.\(UsageScope.identity([id]))", title: snapshot["limitName"] as? String ?? "Additional limit")
            }
        }
        let creditsKey = CLIUsageSupport.key(.codex, scope, "credits.balance")
        if let credits = main["credits"] as? [String: Any], credits["unlimited"] as? Bool == false,
           let text = credits["balance"] as? String, text.range(of: #"^[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil,
           let balance = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
           !balance.isNaN, balance >= 0 {
            updates.append(.reported(MetricReading(key: creditsKey, label: "Credits", value: .credits(balance), observedAt: now)))
        } else if main["credits"] is NSNull || (main["credits"] as? [String: Any])?["unlimited"] as? Bool == true {
            updates.append(.unsupported(creditsKey))
        } else { updates.append(.unavailable(creditsKey, .unavailable)) }
        if let resetCredits = response["rateLimitResetCredits"] as? [String: Any] {
            let key = CLIUsageSupport.key(.codex, scope, "credits.resets")
            if let count = CLIUsageSupport.integer(resetCredits["availableCount"]) {
                updates.append(.reported(MetricReading(key: key, label: "Resets available", value: .credits(Decimal(count)), observedAt: now)))
            } else { updates.append(.unavailable(key, .invalidResponse)) }
        } else {
            // No banked resets left to report, so a redeemed one never lingers
            updates.append(.unsupported(CLIUsageSupport.key(.codex, scope, "credits.resets")))
        }
        return updates
    }

    static func decodeDaily(_ data: Data, scope: UsageScope, sourceID: String) throws -> DailyBatch {
        let response = try CLIUsageSupport.object(data)
        guard let buckets = response["dailyUsageBuckets"] as? [[String: Any]] else { throw SourceFailure.unavailable }
        var records: [Date: DailyRecord] = [:]
        for bucket in buckets {
            guard let text = bucket["startDate"] as? String, let tokens = CLIUsageSupport.integer(bucket["tokens"]) else {
                throw SourceFailure.invalidResponse
            }
            let period = try CLIUsageSupport.providerDay(text)
            let record = DailyRecord(period: period, value: Decimal(tokens), coverage: .partial)
            if let previous = records[period.start], previous.value != record.value { throw SourceFailure.invalidResponse }
            records[period.start] = record
        }
        // UTC is a mechanical encoding of the provider's date label, not its unknown reporting timezone
        return DailyBatch(series: SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scope.id, metric: .tokens(.providerReported),
            dataset: "provider-calendar-dates", timeZoneID: "UTC"), scope: scope, sourceID: sourceID, title: "Tokens · provider dates"),
            records: records.values.sorted { $0.period.start < $1.period.start }, scanComplete: true)
    }
}

struct CodexTranscriptState {
    var sessionID: String?
    /// The model of the turn in progress, from its `turn_context`
    var model: String?
    var total = TokenBreakdown()
    var completed = TokenBreakdown()
    var forkAnchor: Date?
    var inherited = TokenBreakdown()
    /// True during a turn that has already emitted per-response `token_usage_record` events, so that turn's closing
    /// `task_complete` syncs the cumulative watermark without double-counting while any later turn lacking response
    /// records still falls back cleanly to cumulative deltas
    var sawResponseRecordThisTurn = false
    /// Response IDs already counted in this file, so duplicate lines do not advance `completed` twice
    var seenResponseIDs = Set<String>()

    mutating func consume(_ data: Data) -> LocalTokenEvent? {
        guard let record = try? CLIUsageSupport.object(data), let payload = record["payload"] as? [String: Any],
              let timestamp = CLIUsageSupport.date(record["timestamp"]) else { return nil }
        let type = record["type"] as? String
        if type == "session_meta" {
            guard sessionID == nil else { return nil }
            sessionID = CLIUsageSupport.string(payload["id"]) ?? CLIUsageSupport.string(payload["session_id"])
            let source = payload["source"] as? [String: Any]
            if payload["forked_from_id"] is String || source?["subagent"] != nil { forkAnchor = timestamp }
            return nil
        }
        if type == "turn_context" {
            model = CLIUsageSupport.string(payload["model"])
            if sawResponseRecordThisTurn {
                completed = completed.union(total)
                inherited = inherited.union(completed)
                sawResponseRecordThisTurn = false
            }
            return nil
        }
        if type == "token_usage_record",
           let responseID = CLIUsageSupport.string(payload["response_id"]),
           let usage = payload["usage"] as? [String: Any],
           let tokens = Self.breakdown(from: usage) {
            sawResponseRecordThisTurn = true
            let thread = (payload["thread_token_usage"] as? [String: Any]).flatMap(Self.breakdown(from:))
            if seenResponseIDs.insert(responseID).inserted {
                completed = completed.adding(tokens).union(thread ?? TokenBreakdown())
            } else if let thread {
                completed = completed.union(thread)
            }
            inherited = inherited.union(completed)
            let recordModel = CLIUsageSupport.string(payload["model"]) ?? model
            return LocalTokenEvent(id: UsageScope.identity(["codex-response", responseID]), timestamp: timestamp,
                                   tokens: tokens, model: recordModel, perRequest: true)
        }
        guard let sessionID else { return nil }
        if payload["type"] as? String == "token_count",
           let info = payload["info"] as? [String: Any], let usage = info["total_token_usage"] as? [String: Any],
           let running = Self.breakdown(from: usage), running.total >= total.total {
            total = running
            if let anchor = forkAnchor {
                if timestamp.timeIntervalSince(anchor) < 1 {
                    inherited = inherited.union(total)
                    completed = completed.union(total)
                    forkAnchor = timestamp
                } else {
                    forkAnchor = nil
                }
            }
            return nil
        }
        let payloadType = payload["type"] as? String
        guard payloadType == "task_complete" || payloadType == "turn_aborted" else { return nil }
        if sawResponseRecordThisTurn {
            completed = completed.union(total)
            inherited = inherited.union(completed)
            sawResponseRecordThisTurn = false
            return nil
        }
        guard forkAnchor == nil, total.total > completed.total else { return nil }
        let prior = completed
        let delta = total.since(prior)
        completed = total
        return LocalTokenEvent(id: UsageScope.identity(["codex", sessionID, String(total.total)]), timestamp: timestamp, tokens: delta,
                               model: model, sessionID: UsageScope.identity(["codex", sessionID]), cumulative: total,
                               baseline: prior.union(inherited), perRequest: false)
    }

    private static func breakdown(from usage: [String: Any]) -> TokenBreakdown? {
        guard let input = CLIUsageSupport.integer(usage["input_tokens"]),
              let output = CLIUsageSupport.integer(usage["output_tokens"]) else { return nil }
        // `input_tokens` includes `cached_input_tokens`, and `output_tokens` includes reasoning (Codex 0.160.1
        // `TokenUsage::non_cached_input`). Both cache counts come from the Responses API's `input_tokens_details`,
        // so cache writes are inside `input_tokens` too
        let cached = min(input, CLIUsageSupport.integer(usage["cached_input_tokens"]) ?? 0)
        let written = min(input - cached, CLIUsageSupport.integer(usage["cache_write_input_tokens"]) ?? 0)
        return TokenBreakdown(input: input - cached - written, output: output, cacheRead: cached, cacheWrite: written)
    }
}

public struct CodexLocalUsageSource: UsageSource {
    public let connection: ProviderConnection
    public let sourceID = "codex.local-transcripts.v1"
    public var refreshPolicy: RefreshPolicy { .scheduled(every: 900) }
    let home: URL
    private let timeZoneID: String
    private let configurationSupported: Bool
    private let pricing: ModelPricingCatalog
    private let cache = LocalTranscriptCache<CodexTranscriptState>()
    var scanBudget = LocalTranscriptReader.passBudget

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, timeZoneID: String = TimeZone.current.identifier,
                pricing: ModelPricingCatalog = .offline) {
        home = CLIUsageSupport.home(environment, key: "CODEX_HOME", folder: ".codex")
        connection = CLIUsageSupport.connection(provider: .codex, home: home, local: true)
        self.timeZoneID = timeZoneID
        configurationSupported = CLIUsageSupport.supportedHome(environment, key: "CODEX_HOME")
        self.pricing = pricing
    }

    public func resolveIdentity() async throws -> SourceIdentity {
        guard configurationSupported else { throw SourceFailure.unavailable }
        return LocalTranscriptReader.identity(connection: connection, home: home)
    }

    public func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        guard identity.matches(try await resolveIdentity()), let scope = identity.scopes.first else { throw SourceFailure.unavailable }
        let roots = [home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")]
        guard try roots.contains(where: { root in
            do {
                _ = try FileManager.default.attributesOfItem(atPath: root.path)
                return true
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return false
            }
        }) else { return SourceCollection() }
        let since = try LocalTranscriptReader.window(now: now, timeZoneID: timeZoneID)
        let (cache, budget) = (cache, scanBudget)
        let scan = try await CLIUsageSupport.utilityScan {
            try LocalTranscriptReader.scan(roots: roots, since: since, budget: budget, cache: cache, initial: CodexTranscriptState(),
                                           couldCarryUsage: Self.couldCarryUsage) { line, state in
                guard line.range(of: Data("\"token_usage_record\"".utf8)) != nil ||
                      line.range(of: Data("\"token_count\"".utf8)) != nil ||
                      line.range(of: Data("\"task_complete\"".utf8)) != nil ||
                      line.range(of: Data("\"turn_aborted\"".utf8)) != nil ||
                      line.range(of: Data("\"session_meta\"".utf8)) != nil ||
                      line.range(of: Data("\"turn_context\"".utf8)) != nil
                else { return nil }
                return state.consume(line)
            }
        }
        return SourceCollection(daily: try scan.batches(provider: .codex, scope: scope, sourceID: sourceID, timeZoneID: timeZoneID, now: now,
                                                        pricedAs: "openai", pricing: pricing.current) { models in
            pricing.noteUnpricedModels(models, now: now)
        })
    }

    /// Oversized Codex lines are tool outputs (`response_item`), compaction blobs (`compacted`), and `event_msg`
    /// `item_completed` payloads. Only session, turn, response-usage, or token/completion event records carry accounting
    static func couldCarryUsage(_ prefix: Data) -> Bool {
        let types = LocalTranscriptReader.jsonLineTypes(in: prefix)
        guard let type = types.topLevel else { return true }
        switch type {
        case "session_meta", "turn_context", "token_usage_record":
            return true
        case "event_msg":
            guard let payloadType = types.payload else { return true }
            return payloadType == "token_count" || payloadType == "task_complete" || payloadType == "turn_aborted"
        default:
            return false
        }
    }
}
