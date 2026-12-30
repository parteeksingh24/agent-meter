import Foundation

public actor AccountCatalog {
    /// A tool's homes before any is registered: the one its CLI reads without an override, and the one the app's own
    /// environment selects
    private struct Tool: Sendable {
        let spec: AccountProvider
        let conventional: AccountHome
        let selected: AccountHome
        var provider: MeterProvider { spec.provider }

        func localConnection(_ home: AccountHome) -> ProviderConnection {
            spec.localConnection(home: home.url, isDefault: home == selected)
        }
    }
    private struct Entry {
        let tool: Tool
        let home: AccountHome
        let origins: Set<AccountOrigin>
        let availability: AccountAvailability
        let lastPresent: Bool
        var id: AccountID { AccountID(provider: tool.provider, home: home) }
    }
    private enum Command: Sendable {
        case start, discover, register(MeterProvider, AccountHome, added: Bool), unregister(MeterProvider, AccountHome)
        case enabled(AccountID, Bool), name(AccountID, String?), order(MeterProvider, [AccountID])
    }
    private let sampler: UsageSampler
    private let preferencesURL: URL
    private let environment: [String: String]
    private let executable: URL?
    private let timeZoneID: String
    private let tools: [Tool]
    private let providers: Set<MeterProvider>
    private let inventory: @Sendable (AccountHome) async -> AccountAvailability
    private var document: AccountDocument
    private var entries: [AccountID: Entry] = [:]
    private var accounts: [AccountID: any UsageSource] = [:]
    private var locals: [AccountID: any UsageSource] = [:]
    private var commands: Task<Void, Error>?

    /// `providers` are the tools whose homes it lists and whose sources it owns. `executable` stands in for each one's CLI
    public init(sampler: UsageSampler,
                preferencesURL: URL = AgentMeterStorage(applicationSupport: .applicationSupportDirectory).accountsURL,
                environment: [String: String] = ProcessInfo.processInfo.environment, executable: URL? = nil,
                timeZoneID: String = TimeZone.current.identifier, providers: [MeterProvider] = MeterProvider.allCases) throws {
        try self.init(sampler: sampler, preferencesURL: preferencesURL, environment: environment, executable: executable,
                      timeZoneID: timeZoneID, providers: providers, inventory: { home in
            await Task.detached(priority: .utility) { AccountAvailability.read(home) }.value
        })
    }

    init(sampler: UsageSampler, preferencesURL: URL, environment: [String: String], executable: URL? = nil,
         timeZoneID: String = TimeZone.current.identifier, providers: [MeterProvider] = MeterProvider.allCases,
         inventory: @escaping @Sendable (AccountHome) async -> AccountAvailability) throws {
        self.sampler = sampler; self.preferencesURL = preferencesURL; self.environment = environment
        self.executable = executable; self.timeZoneID = timeZoneID; self.inventory = inventory
        let userHome = try AccountHome(path: environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path)
        tools = try MeterProvider.allCases.filter(providers.contains).compactMap { AccountProvider.all[$0] }.map { spec in
            let conventional = try AccountHome(url: userHome.url.appendingPathComponent(spec.defaultFolder))
            let explicit = environment[spec.homeVariable].flatMap { $0.isEmpty ? nil : $0 }
            return Tool(spec: spec, conventional: conventional, selected: try explicit.map { try AccountHome(path: $0) } ?? conventional)
        }
        self.providers = Set(tools.map(\.provider))
        document = try AccountDocument.read(preferencesURL)
    }

    public func start() async throws { try await execute(.start) }
    public func refreshDiscovery() async throws { try await execute(.discover) }
    /// Lists `home`. `added` says "Add account…" made it, which a folder you chose never is
    public func register(home: AccountHome, for provider: MeterProvider, added: Bool = false) async throws {
        try await execute(.register(provider, home, added: added))
    }
    public func unregister(home: AccountHome, for provider: MeterProvider) async throws { try await execute(.unregister(provider, home)) }
    public func setEnabled(_ enabled: Bool, for id: AccountID) async throws { try await execute(.enabled(id, enabled)) }
    public func setDisplayName(_ name: String?, for id: AccountID) async throws { try await execute(.name(id, name)) }
    public func setOrder(_ ids: [AccountID], for provider: MeterProvider) async throws { try await execute(.order(provider, ids)) }

    public func signInMethod(for id: AccountID) -> SignInMethod? {
        guard let entry = entries[id], enabled(entry), collectible(entry),
              let account = accounts[id] as? any SignInSource else { return nil }
        return account.signInMethod
    }

    /// Whether `home` keeps a login, so "Add account…" never deletes one. A check that can't tell counts as a login
    public func holdsLogin(_ home: AccountHome, for provider: MeterProvider) async -> Bool {
        guard let tool = tools.first(where: { $0.provider == provider }) else { return true }
        switch tool.spec.login {
        case .file: return tool.spec.login.onDisk(in: home.url)
        case .status:
            let selection = self.selection(of: home, tool)
            guard let source = tool.spec.sources(environment, selection, executable, timeZoneID, tool.localConnection(home), sampler.pricing).account as? any LoginStatusSource else {
                return true
            }
            return await source.holdsLogin()
        }
    }

    /// Every home the catalog lists for the tool, whether or not its folder is still there
    public func homes(of provider: MeterProvider) -> Set<AccountHome> {
        guard let tool = tools.first(where: { $0.provider == provider }) else { return [] }
        return Set(roots(tool).keys)
    }

    public func recollect(_ id: AccountID) async throws {
        guard let entry = entries[id], enabled(entry), collectible(entry), let account = accounts[id] else {
            throw AccountCatalogError.unavailableSelection
        }
        await sampler.recollect(connectionID: account.connection.id)
    }

    /// Each tool's accounts in its saved order. A tool with no home listed has no key
    public func state(in snapshots: [ProviderSnapshot]) -> [MeterProvider: [Account]] {
        var state: [MeterProvider: [Account]] = [:]
        for tool in tools {
            let ordered = sortedEntries(tool)
            guard !ordered.isEmpty else { continue }
            state[tool.provider] = ordered.enumerated().map { order, entry in
                let connections = connectionIDs(entry)
                let account = snapshots.first { $0.id == connections.account }
                let local = snapshots.first { $0.id == connections.local }
                let name = document[tool.provider].instances[entry.id.rawValue]?.displayName ?? displayName(entry)
                return Account(id: entry.id, provider: tool.provider, home: entry.home, displayName: name, enabled: enabled(entry),
                    order: order, origins: entry.origins, availability: entry.availability, kind: kind(entry, snapshot: account),
                    accountConnectionID: connections.account, localConnectionID: connections.local, localSnapshot: local,
                    isDefault: entry.home == tool.selected)
            }
        }
        return state
    }

    private func execute(_ command: Command) async throws {
        let previous = commands
        let work = Task {
            if let previous { _ = try? await previous.value }
            try await self.apply(command)
        }
        commands = work
        try await work.value
    }

    private func apply(_ command: Command) async throws {
        var updated = document
        switch command {
        case .start, .discover: break
        case .register(let provider, let home, let added):
            guard let tool = tools.first(where: { $0.provider == provider }) else { throw AccountCatalogError.unknownAccount }
            // The default folder is always listed, so listing it again would only leave an entry nothing can remove.
            // Picking it still switches it on
            if home == tool.conventional {
                updated[provider].instances[AccountID(provider: provider, home: home).rawValue, default: AccountPreference()].enabled = true
            } else if !updated[provider].registrations.contains(home) {
                guard updated[provider].registrations.count < 128 else { throw AccountCatalogError.tooManyHomes }
                updated[provider].registrations.append(home)
                let id = AccountID(provider: provider, home: home)
                updated[provider].instances[id.rawValue, default: AccountPreference()].enabled = true
                // A folder you choose at a path "Add account…" once used is yours now
                updated[provider].instances[id.rawValue]?.added = added ? true : nil
                // A home that wasn't listed lists last, so a second sign-in to an account already here is the one that
                // reads as its duplicate, wherever its path sorts
                if entries[id] == nil { updated[provider].order = sortedEntries(tool).map(\.id) + [id] }
            }
        case .unregister(let provider, let home): updated[provider].registrations.removeAll { $0 == home }
        case .enabled(let id, let enabled):
            guard let entry = entries[id] else { throw AccountCatalogError.unknownAccount }
            updated[entry.tool.provider].instances[id.rawValue, default: AccountPreference()].enabled = enabled
        case .name(let id, let name):
            guard let entry = entries[id] else { throw AccountCatalogError.unknownAccount }
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            updated[entry.tool.provider].instances[id.rawValue, default: AccountPreference()].displayName = trimmed?.isEmpty == false ? trimmed : nil
        case .order(let provider, let ids):
            guard Set(ids).count == ids.count, ids.allSatisfy({ entries[$0]?.tool.provider == provider }) else {
                throw AccountCatalogError.invalidOrder
            }
            updated[provider].order = ids + updated[provider].order.filter { !ids.contains($0) }
        }
        if updated != document { try updated.write(preferencesURL); document = updated }
        switch command {
        case .start, .discover, .register, .unregister: try await discover()
        case .enabled: try await reconcile()
        case .name, .order: break
        }
    }

    private func selection(of home: AccountHome, _ tool: Tool) -> LoginSelection {
        let added = document[tool.provider].instances[AccountID(provider: tool.provider, home: home).rawValue]?.added == true
        return tool.spec.selection(of: home, environment: environment, added: added)
    }

    private func roots(_ tool: Tool) -> [AccountHome: Set<AccountOrigin>] {
        var roots: [AccountHome: Set<AccountOrigin>] = [tool.conventional: [.defaultHome]]
        if environment[tool.spec.homeVariable]?.isEmpty == false { roots[tool.selected, default: []].insert(.environmentHome) }
        for home in document[tool.provider].registrations { roots[home, default: []].insert(.registeredHome) }
        return roots
    }

    private func discover() async throws {
        var discovered: [AccountID: Entry] = [:]
        for tool in tools {
            for (home, origins) in roots(tool).sorted(by: { $0.key.url.path < $1.key.url.path }) {
                let availability = await inventory(home)
                let id = AccountID(provider: tool.provider, home: home)
                let present = availability.complete ? availability == .present : entries[id]?.lastPresent ?? true
                discovered[id] = Entry(tool: tool, home: home, origins: origins, availability: availability, lastPresent: present)
            }
        }
        entries = discovered
        try await reconcile()
    }

    private func reconcile() async throws {
        var wanted: [any UsageSource] = []
        for tool in tools {
            for home in roots(tool).keys.sorted(by: { $0.url.path < $1.url.path }) {
                let id = AccountID(provider: tool.provider, home: home)
                guard let entry = entries[id], collectible(entry), enabled(entry) else { continue }
                if accounts[id] == nil || locals[id] == nil {
                    let selection = self.selection(of: home, tool)
                    let built = tool.spec.sources(environment, selection, executable, timeZoneID, tool.localConnection(home), sampler.pricing)
                    if accounts[id] == nil { accounts[id] = built.account }
                    if locals[id] == nil { locals[id] = built.local }
                }
                wanted += [accounts[id], locals[id]].compactMap { $0 }
            }
        }
        try await sampler.replaceAccountSources(wanted, of: providers)
        // The sampler keeps a source it already ran, with its caches and schedule, so the catalog adopts that one
        let installed = Dictionary(await sampler.accountSources(of: providers).map { ($0.connection.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries.values {
            let connections = connectionIDs(entry)
            if let account = installed[connections.account] { accounts[entry.id] = account }
            if let local = installed[connections.local] { locals[entry.id] = local }
        }
        accounts = accounts.filter { entries[$0.key] != nil }
        locals = locals.filter { entries[$0.key] != nil }
    }

    private func connectionIDs(_ entry: Entry) -> (account: String, local: String) {
        (CLIUsageSupport.connection(provider: entry.tool.provider, home: entry.home.url, local: false).id,
         entry.tool.localConnection(entry.home).id)
    }

    private func enabled(_ entry: Entry) -> Bool {
        document[entry.tool.provider].instances[entry.id.rawValue]?.enabled ?? (entry.home == entry.tool.selected)
    }

    private func implicitDefault(_ entry: Entry) -> Bool {
        entry.home == entry.tool.conventional && environment[entry.tool.spec.homeVariable]?.isEmpty != false
    }

    private func collectible(_ entry: Entry) -> Bool {
        entry.lastPresent || (implicitDefault(entry) && entry.availability == .missing)
    }

    private func displayName(_ entry: Entry) -> String {
        let name = entry.tool.provider.displayName
        return entry.home == entry.tool.selected ? name : "\(name) · \(entry.home.url.lastPathComponent)"
    }

    private func sortedEntries(_ tool: Tool) -> [Entry] {
        let order = document[tool.provider].order
        return entries.values.filter { $0.tool.provider == tool.provider }.sorted {
            let first = order.firstIndex(of: $0.id) ?? Int.max
            let second = order.firstIndex(of: $1.id) ?? Int.max
            if first != second { return first < second }
            if $0.home == tool.selected, $1.home != tool.selected { return true }
            if $1.home == tool.selected, $0.home != tool.selected { return false }
            return $0.home.url.path < $1.home.url.path
        }
    }

    private func kind(_ entry: Entry, snapshot: ProviderSnapshot?) -> AccountKind {
        guard enabled(entry) else { return .unresolved(.disabled) }
        guard collectible(entry) else { return .unresolved(.homeMissing) }
        let mode: AccountMode = switch accounts[entry.id] {
        case let source as any AccountModeSource: source.accountMode
        case .some: .quota
        case nil: .pending
        }
        switch mode {
        case .api(let provider): return .api(provider: provider)
        case .unresolved(let failure): return .unresolved(.configuration(failure))
        case .pending, .quota:
            if let failure = snapshot?.sources.first(where: { $0.sourceID == entry.tool.spec.accountSourceID })?.failure {
                if failure == .signedOut { return .quota(.signedOut) }
                if mode == .pending, snapshot?.scopes.isEmpty != false { return .unresolved(.configuration(failure)) }
                return .quota(.failure(failure, lastGood: snapshot?.metrics.contains(where: { $0.visibleReading != nil }) == true ? snapshot : nil))
            }
            if let snapshot, !snapshot.scopes.isEmpty {
                for metric in snapshot.metrics {
                    if case .unavailable(let failure) = metric.outcome { return .quota(.failure(failure, lastGood: snapshot)) }
                }
                return .quota(.readings(snapshot))
            }
            return mode == .quota ? .quota(.pending) : .unresolved(.notCollected)
        }
    }
}
