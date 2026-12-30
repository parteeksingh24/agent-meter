import Foundation

public enum AccountCatalogError: Error, Equatable {
    case invalidHome, invalidPreferences, unsupportedPreferenceVersion
    case unknownAccount, unavailableSelection, invalidOrder, tooManyHomes
}

/// A folder a tool keeps one login in. Two spellings of one folder, such as a link and its target, are one home
public struct AccountHome: Hashable, Codable, Sendable {
    /// The folder itself, links resolved, which names the account
    public let url: URL
    /// The folder as you chose it, links kept. The CLI gets this path: Claude Code names its login after the exact value
    /// of `CLAUDE_CONFIG_DIR`, so the path you would type in a shell must be the one it reads
    public let chosenURL: URL
    public init(url: URL) throws {
        guard url.isFileURL, url.baseURL == nil, url.path.hasPrefix("/"), !url.path.utf8.contains(0),
              url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil else { throw AccountCatalogError.invalidHome }
        chosenURL = URL(fileURLWithPath: url.path).standardizedFileURL
        self.url = chosenURL.resolvingSymlinksInPath()
    }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.url.path == rhs.url.path }
    public func hash(into hasher: inout Hasher) { hasher.combine(url.path) }
    public init(path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw AccountCatalogError.invalidHome }
        try self.init(url: URL(fileURLWithPath: path))
    }
    public init(from decoder: Decoder) throws { try self.init(path: decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(chosenURL.path)
    }
}

public struct AccountID: Hashable, Codable, Sendable {
    public let rawValue: String
    public init(provider: MeterProvider, home: AccountHome) {
        // "home-default" outlived the Codex profiles it once told apart, and stays so saved ids keep their value
        rawValue = UsageScope.identity(["\(provider.rawValue)-instance", home.url.path, "home-default"])
    }
    /// A stored identity, such as a saved favorite. Nil unless it has the identity's shape
    public init?(rawValue: String) {
        guard rawValue.utf8.count == 64, rawValue.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.rawValue = rawValue
    }
    public init(from decoder: Decoder) throws {
        guard let id = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) else { throw AccountCatalogError.invalidPreferences }
        self = id
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(rawValue)
    }
}

/// What differs per tool that can keep more than one account. A tool without an entry has one account
public struct AccountProvider: Sendable {
    public let provider: MeterProvider
    /// The variable that points the CLI at another home
    let homeVariable: String
    /// The home under `HOME` the CLI reads while the variable is unset
    let defaultFolder: String
    /// What "Add account…" names the folders it makes beside the default one: `.claude-` makes `~/.claude-2`
    public let addedFolderPrefix: String
    /// The tool's browser sign-in ends any other of its own, so one waits at a time. Codex's login server cancels
    /// whatever already listens on its port (codex-rs `login/src/server.rs`, 0.160.1). Two of Grok's would each open a
    /// browser page, and the wrong one can be finished
    public let exclusiveSignIn: Bool
    /// The sign-in clears the home's login before the browser opens and lets a browser already signed in finish without
    /// asking, so it can add an account another home already holds: `grok login --oauth` (grok-build
    /// `xai-grok-login/src/flow.rs`). "Add account…" signs in only to the empty folder it just made, and takes away a new
    /// home that proves an account another row shows, login and all
    public let signInClearsLogin: Bool
    /// How to tell a home keeps a login, before deleting one "Add account…" made
    public let login: LoginCheck
    /// Where a home's sign-in and plan come from
    public let accountSourceID: String
    let localSourceID: String
    /// The default home's local connection, when it predates a connection per home: Grok's `grok-local`
    let defaultLocalConnection: ProviderConnection?
    /// Variables besides `homeVariable` and `HOME` that move where the CLI keeps or finds its login. Every account
    /// runs with them unset
    let otherSelectors: [String]
    /// Those of `otherSelectors` the CLI counts as set even when empty
    let selectsWhenEmpty: Set<String>
    /// Stores the CLI shares across homes unless a variable moves them, each with the folder inside the home it moves
    /// to. Only a home "Add account…" made gets them: a folder you chose keeps working as it does in your shell
    let addedHomeStores: [String: String]
    /// One home's sources, given the app's environment, the login that picks the home, and its local connection. The
    /// account source signs in, checks, and collects with that one selection
    let sources: @Sendable (_ environment: [String: String], _ selection: LoginSelection, _ executable: URL?, _ timeZoneID: String,
                            _ local: ProviderConnection, _ pricing: ModelPricingCatalog) -> (account: any UsageSource, local: any UsageSource)

    public static let all: [MeterProvider: AccountProvider] = [.claude: claude, .codex: codex, .grok: grok]

    /// Whether the catalog owns this source: one of `providers`' account or local sources, at any home
    static func owns(_ source: any UsageSource, among providers: Set<MeterProvider>) -> Bool {
        guard providers.contains(source.connection.provider), let spec = all[source.connection.provider] else { return false }
        return [spec.accountSourceID, spec.localSourceID].contains(source.sourceID)
    }

    /// Every source ID the catalog runs for `providers`, whose bindings retire with their home
    public static func sourceIDs(of providers: Set<MeterProvider>) -> Set<String> {
        Set(providers.compactMap { all[$0] }.flatMap { [$0.accountSourceID, $0.localSourceID] })
    }

    /// A home's local connection. The default home, the one the environment selects, keeps an older fixed connection
    func localConnection(home: URL, isDefault: Bool) -> ProviderConnection {
        (isDefault ? defaultLocalConnection : nil) ?? CLIUsageSupport.connection(provider: provider, home: home, local: true)
    }

    /// The variable in the app's `environment` that points every home at one login, whatever folder it names, such
    /// as `GROK_AUTH_PATH`. A new home would then be another account in Agent Meter but the same login in your shell
    public func sharedLogin(in environment: [String: String]) -> String? {
        otherSelectors.first { selects($0, in: environment) }
    }

    /// Whether `environment` sets a variable that picks this tool's login, so a bare shell without it reads another one
    public func selectsLogin(in environment: [String: String]) -> Bool {
        environment[homeVariable]?.isEmpty == false || sharedLogin(in: environment) != nil
    }

    private func selects(_ variable: String, in environment: [String: String]) -> Bool {
        environment[variable].map { !$0.isEmpty || selectsWhenEmpty.contains(variable) } ?? false
    }

    /// The home `environment` selects, with its local connection
    func defaultSources(environment: [String: String], executable: URL?, timeZoneID: String,
                        pricing: ModelPricingCatalog = .offline) -> (account: any UsageSource, local: any UsageSource) {
        let home = CLIUsageSupport.home(environment, key: homeVariable, folder: defaultFolder)
        return sources(environment, defaultSelection(environment), executable, timeZoneID, localConnection(home: home, isDefault: true), pricing)
    }

    /// The login of the home `environment` selects, which "Add account…" never makes. A home with no valid path selects
    /// nothing, and its sources fail
    func defaultSelection(_ environment: [String: String]) -> LoginSelection {
        let home = CLIUsageSupport.home(environment, key: homeVariable, folder: defaultFolder)
        return (try? AccountHome(url: home)).map { selection(of: $0, environment: environment, added: false) } ?? LoginSelection(variables: [])
    }

    /// The login `home`'s account reads, given Agent Meter's own `environment`. The home that environment names keeps
    /// the variable's exact value, because Claude Code files a login under that text: started with
    /// `CLAUDE_CONFIG_DIR=~/.claude`, the default account is the login `claude` reads in the shell that started the app,
    /// not the one it reads with the variable unset. The default folder otherwise runs with the variable unset, found
    /// from `HOME`, and any other home names its path. A home "Add account…" made also keeps `addedHomeStores` inside it.
    /// Every home runs with `otherSelectors` unset, except that the default home leaves one the app started with as it
    /// is: the shell reads that login, so the account can't stand for it, and its source reads as unavailable
    func selection(of home: AccountHome, environment: [String: String], added: Bool) -> LoginSelection {
        let userHome = CLIUsageSupport.userHome(environment)
        let named = environment[homeVariable].flatMap { $0.isEmpty ? nil : $0 }
        // Homes compare by path, as AccountID does. URL equality differs once the folder exists, which adds a trailing slash
        let launched = named.flatMap { _ in try? AccountHome(url: CLIUsageSupport.home(environment, key: homeVariable, folder: defaultFolder)) }
        let location: [LoginSelection.Variable]
        let isDefault: Bool
        if let named, home == launched {
            location = [.init(name: homeVariable, value: named)]
            isDefault = true
        } else if home == (try? AccountHome(url: userHome.appendingPathComponent(defaultFolder))) {
            location = [.init(name: homeVariable, value: nil), .init(name: "HOME", value: userHome.path)]
            isDefault = named == nil
        } else {
            location = [.init(name: homeVariable, value: home.chosenURL.path)]
            isDefault = false
        }
        let stores = added ? addedHomeStores.sorted { $0.key < $1.key }
            .map { LoginSelection.Variable(name: $0.key, value: home.chosenURL.appendingPathComponent($0.value).path) } : []
        let unset = otherSelectors.filter { !(isDefault && selects($0, in: environment)) }
        return LoginSelection(variables: location + stores + unset.map { .init(name: $0, value: nil) })
    }

    static let claude = AccountProvider(provider: .claude, homeVariable: "CLAUDE_CONFIG_DIR", defaultFolder: ".claude",
                                        addedFolderPrefix: ".claude-", exclusiveSignIn: false, signInClearsLogin: false, login: .status,
                                        accountSourceID: "claude.account-usage.v1", localSourceID: "claude.local-transcripts.v1",
                                        defaultLocalConnection: nil,
                                        // Claude Code 2.1.337's keychain item name and account (`VX` and `uW` in its bundle)
                                        otherSelectors: ["CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CODE_CUSTOM_OAUTH_URL"],
                                        selectsWhenEmpty: ["CLAUDE_SECURESTORAGE_CONFIG_DIR"],
                                        // Claude Code's Anthropic profiles live in `~/.config/anthropic` for every home
                                        // unless moved, and a sign-in can delete a profile's credential it finds there
                                        addedHomeStores: ["ANTHROPIC_CONFIG_DIR": "anthropic"]) { environment, selection, executable, timeZoneID, _, pricing in
        (ClaudeUsageSource(executable: executable, environment: environment, selection: selection, runtime: CLIRuntime()),
         ClaudeLocalUsageSource(environment: selection.applied(to: environment), timeZoneID: timeZoneID, pricing: pricing))
    }

    static let codex = AccountProvider(provider: .codex, homeVariable: "CODEX_HOME", defaultFolder: ".codex",
                                       addedFolderPrefix: ".codex-", exclusiveSignIn: true, signInClearsLogin: false,
                                       login: .file("auth.json"),
                                       accountSourceID: "codex.account-usage.v1", localSourceID: "codex.local-transcripts.v1",
                                       defaultLocalConnection: nil, otherSelectors: [], selectsWhenEmpty: [], addedHomeStores: [:]) { environment, selection, executable, timeZoneID, _, pricing in
        (CodexUsageSource(executable: executable, environment: environment, selection: selection, runtime: CLIRuntime()),
         CodexLocalUsageSource(environment: selection.applied(to: environment), timeZoneID: timeZoneID, pricing: pricing))
    }

    static let grok = AccountProvider(provider: .grok, homeVariable: "GROK_HOME", defaultFolder: ".grok",
                                      addedFolderPrefix: ".grok-", exclusiveSignIn: true, signInClearsLogin: true,
                                      login: .status,
                                      accountSourceID: "grok.agent-billing.v1", localSourceID: "grok.local.v1",
                                      defaultLocalConnection: GrokLocalUsageSource.defaultConnection,
                                      // grok-build `xai-grok-login/src/storage.rs`
                                      otherSelectors: ["GROK_AUTH_PATH"], selectsWhenEmpty: [], addedHomeStores: [:]) { environment, selection, executable, _, local, _ in
        let selected = selection.applied(to: environment)
        return (GrokUsageSource(executable: executable, environment: environment, selection: selection, runtime: CLIRuntime()),
                GrokLocalUsageSource(connection: local, environment: selected, homeDirectory: CLIUsageSupport.userHome(selected)))
    }
}

/// Where one account's CLI keeps and finds its login: each variable that decides it, set to a value or unset. The
/// account's sign-in, login check, and collection all come from one selection, so they pick the same login
struct LoginSelection: Equatable, Sendable {
    struct Variable: Equatable, Sendable {
        let name: String
        /// Nil for a variable that must be unset
        let value: String?
    }

    let variables: [Variable]

    /// `environment` with each variable set or removed
    func applied(to environment: [String: String]) -> [String: String] {
        var applied = environment
        for variable in variables { applied[variable.name] = variable.value }
        return applied
    }
}

public enum LoginCheck: Equatable, Sendable {
    /// The CLI saves its login in this file inside the home. Its contents are never read
    case file(String)
    /// The CLI keeps its login elsewhere, such as the keychain, so only its own status can tell
    case status

    /// Whether the home holds the login file, in any form, or might: only a file that is certainly absent counts as
    /// none. A login kept elsewhere is never on disk
    public func onDisk(in home: URL) -> Bool {
        guard case .file(let name) = self else { return false }
        var info = stat()
        return lstat(home.appendingPathComponent(name).path, &info) == 0 || errno != ENOENT
    }
}

/// An account source that reads the login `selection` picks. Two sources of one home with different selections read
/// different logins
protocol LoginSelectionSource: UsageSource {
    var selection: LoginSelection { get }
}

/// An account source whose CLI can say whether its home keeps a login without collecting
protocol LoginStatusSource: UsageSource {
    /// False only when the CLI answers that there is no login
    func holdsLogin() async -> Bool
}

/// What an account source has proven its home reads
enum AccountMode: Equatable, Sendable {
    case pending, quota, api(provider: String?), unresolved(SourceFailure)
}

/// An account source whose home can read something other than quota, such as an API provider. Any other account
/// source reads quota
protocol AccountModeSource: UsageSource {
    var accountMode: AccountMode { get }
}

public enum AccountOrigin: String, Hashable, Sendable {
    case defaultHome, environmentHome, registeredHome
}

public enum AccountAvailability: Equatable, Sendable {
    case present, missing, unavailable(SourceFailure)

    /// Whether the read settled the home's presence. An unavailable read leaves it unknown
    var complete: Bool { self == .present || self == .missing }

    static func read(_ home: AccountHome) -> Self {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: home.url.path)
            return attributes[.type] as? FileAttributeType == .typeDirectory ? .present : .unavailable(.unavailable)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch { return .unavailable(.unavailable) }
    }
}

public enum AccountKind: Equatable, Sendable {
    case quota(QuotaState), api(provider: String?), unresolved(UnresolvedReason)

    public enum QuotaState: Equatable, Sendable {
        case pending, signedOut, readings(ProviderSnapshot), failure(SourceFailure, lastGood: ProviderSnapshot?)
    }

    public enum UnresolvedReason: Equatable, Sendable {
        case notCollected, disabled, homeMissing, configuration(SourceFailure)
    }
}

public struct Account: Identifiable, Equatable, Sendable {
    public let id: AccountID
    public let provider: MeterProvider
    public let home: AccountHome
    public let displayName: String
    public let enabled: Bool
    public let order: Int
    public let origins: Set<AccountOrigin>
    public let availability: AccountAvailability
    public let kind: AccountKind
    public let accountConnectionID: String
    public let localConnectionID: String
    public let localSnapshot: ProviderSnapshot?
    /// The home the app's own environment selects, which the tool reads without being pointed elsewhere
    public let isDefault: Bool
}

struct AccountPreference: Codable, Equatable {
    var enabled: Bool?
    var displayName: String?
    /// "Add account…" made the folder. Nil for one you chose, which the app never treats as its own
    var added: Bool?
}

/// `accounts.json`: every tool's saved homes, names, shown state, and order, keyed by `MeterProvider.rawValue`
struct AccountDocument: Codable, Equatable {
    var version = 1
    var providers: [String: ProviderSection] = [:]

    struct ProviderSection: Codable, Equatable {
        var registrations: [AccountHome] = []
        var instances: [String: AccountPreference] = [:]
        var order: [AccountID] = []

        func validate() throws {
            guard registrations.count <= 128, Set(order).count == order.count,
                  instances.keys.allSatisfy({ AccountID(rawValue: $0) != nil }) else { throw AccountCatalogError.invalidPreferences }
        }
    }

    subscript(provider: MeterProvider) -> ProviderSection {
        get { providers[provider.rawValue] ?? ProviderSection() }
        set { providers[provider.rawValue] = newValue }
    }

    /// The document at `url`. Without one, the Codex homes come from `codex-instances.json` beside it, once: the new
    /// file is written then, and the old one is left for an earlier build to keep reading
    static func read(_ url: URL) throws -> Self {
        let data: Data
        do { data = try CLIUsageSupport.read(url) }
        catch CLIFileFailure.notFound {
            let codexURL = url.deletingLastPathComponent().appendingPathComponent(AgentMeterStorage.codexCatalogName)
            guard let codex = try CodexPreferenceDocument.read(codexURL) else { return Self() }
            var seeded = Self()
            seeded[.codex] = codex.section
            try seeded.write(url)
            return seeded
        }
        // A later version can change everything but its version, so that is read first
        struct Version: Decodable { let version: Int }
        guard try JSONDecoder().decode(Version.self, from: data).version == 1 else {
            throw AccountCatalogError.unsupportedPreferenceVersion
        }
        let document = try JSONDecoder().decode(Self.self, from: data)
        for section in document.providers.values { try section.validate() }
        return document
    }

    func write(_ url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 1_024 * 1_024 else { throw AccountCatalogError.invalidPreferences }
        let folder = url.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = folder.appendingPathComponent(".accounts-\(UUID().uuidString).json")
        guard files.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

/// `codex-instances.json`, where earlier builds kept the Codex homes. Only read, to fill `accounts.json` the first time
struct CodexPreferenceDocument: Codable, Equatable {
    var version = 1
    var registrations: [AccountHome] = []
    var instances: [String: AccountPreference] = [:]
    var order: [AccountID] = []

    var section: AccountDocument.ProviderSection {
        AccountDocument.ProviderSection(registrations: registrations, instances: instances, order: order)
    }

    /// Nil when there is no file
    static func read(_ url: URL) throws -> Self? {
        let data: Data
        do { data = try CLIUsageSupport.read(url) }
        catch CLIFileFailure.notFound { return nil }
        let document = try JSONDecoder().decode(Self.self, from: data)
        guard document.version == 1 else { throw AccountCatalogError.unsupportedPreferenceVersion }
        try document.section.validate()
        return document
    }
}
