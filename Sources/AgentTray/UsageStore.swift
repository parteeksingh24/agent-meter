import Foundation
import Combine
import os
import AgentTrayCore

@MainActor
final class UsageStore: ObservableObject {
    /// A sign-in the user started from Agent Meter. The provider's CLI owns it; nothing here holds a credential
    enum SignIn: Equatable {
        /// The CLI is running its browser sign-in. `page` is the sign-in page it printed, once there is one on the
        /// provider's own sign-in host. `code` is how a code you pasted is doing, for a sign-in whose page ends at one
        case waiting(page: URL? = nil, code: CodeStatus = .notSent)
        /// The CLI finished; the account's next collection decides whether it is readable
        case checking
        case cancelled
        case failed(SignInFailure)

        var isWaiting: Bool {
            if case .waiting = self { true } else { false }
        }
    }

    /// A pasted code's progress. The code itself is never kept
    enum CodeStatus: Equatable {
        case notSent
        /// Written to the CLI, which hasn't answered yet
        case sent
        /// The CLI turned it down and waits for another
        case rejected
    }

    /// Why a sign-in ended without a login
    enum SignInFailure: Equatable {
        /// The CLI exited without signing in
        case failed
        /// The CLI exited while a code you pasted awaited its answer. Claude Code does this for a well-formed code that
        /// is wrong, so a new sign-in is the way to a new code
        case codeDidNotWork
        case timedOut
        case notInstalled
        /// The CLI finished, yet the account still reads as signed out
        case stillSignedOut
        /// The home holds a login that can't read limits, such as a company sign-in. The sign-in would clear it, so
        /// none started
        case otherLogin
        /// The CLI predates its own login command, so it needs an update before it can sign in here
        case needsUpdate
    }

    @Published private(set) var snapshots: [ProviderSnapshot] = []
    @Published private(set) var refreshing = false
    @Published private(set) var storageFailed = false
    @Published private(set) var backfillingSources: Set<String> = []
    @Published private(set) var revision = 0
    @Published private(set) var signIns: [RowID: SignIn] = [:] {
        didSet { reconcileCancelling() }
    }
    /// Each tool's accounts the catalog lists. Empty without a running catalog, when each tool is one provider row
    @Published private(set) var accounts: [MeterProvider: ProviderAccounts] = [:]
    /// The last catalog change failed, so Customize can say the change didn't take
    @Published private(set) var accountChangeFailed = false
    /// Each tool's "Add account…" while it runs, then how it ended when it added nothing or an account another row shows
    @Published private(set) var adds: [MeterProvider: AccountAdd] = [:] {
        didSet { reconcileCancelling() }
    }
    /// Rows whose sign-in the user cancelled and that have not settled. A cancel still reads as waiting until the
    /// login check returns, so the row can say so at once, and an add stays here through that check
    @Published private(set) var cancellingSignIns: Set<RowID> = []
    /// Every vendor's latest public status, in provider order, apart from usage. Empty while Service status is off
    @Published private(set) var serviceStatuses: [ProviderServiceStatus] = []
    let database: UsageDatabase
    let sampler: UsageSampler
    /// Nil when its preference file can't be read. The default sources keep collecting as one row per provider
    let accountCatalog: AccountCatalog?
    private let sources: [any UsageSource]
    private var subscription: Task<Void, Never>?
    /// Each sign-in while its CLI's process runs
    private var runningSignIns: [RowID: RunningSignIn] = [:]
    /// Each home's sign-in, read from the catalog with the account list
    private var accountSignIns: [AccountID: SignInMethod] = [:]
    private var catalogStarted = false
    /// Quitting stops every sign-in, and a stop then is only a stop, never a login to check
    private var stopping = false
    /// Where "Add account…" makes its folders: the `HOME` the catalog reads
    private let userHome: URL
    /// Each tool's launch variable that points every home at one login, which holds "Add account…" back
    private let sharedLogins: [MeterProvider: String]
    /// Tools whose login Agent Meter's launch environment picks, which a bare shell elsewhere doesn't read
    private let launchSelectedLogins: Set<MeterProvider>
    /// Each tool's running "Add account…", which quitting waits out so a cancelled one cleans up first
    private var addTasks: [MeterProvider: Task<Void, Never>] = [:]
    /// The latest Service status switch on its way to the monitor, each change after the one before
    private var serviceStatusSwitch: Task<Void, Never>?
    private let terminals: TerminalChoice
    /// Opens a sign-in page or an install guide in your browser
    private let openURL: @MainActor (URL) -> Void
    private static let logger = Logger(subsystem: AgentMeterStorage.bundleIdentifier, category: "sign-in")

    /// `accountPreferences` names the account catalog's `accounts.json`. Without it, each tool stays one provider row.
    /// `accountProviders` are the tools the catalog lists, and `accountExecutable` stands in for each one's CLI
    init(database: UsageDatabase, sources: [any UsageSource], accountPreferences: URL? = nil,
         accountEnvironment: [String: String] = ProcessInfo.processInfo.environment, accountExecutable: URL? = nil,
         accountProviders: [MeterProvider] = MeterProvider.allCases,
         serviceStatuses: ServiceStatusMonitor = ServiceStatusMonitor(), pricing: ModelPricingCatalog = .offline,
         export: UsageExportFile? = nil, terminalDefaults: UserDefaults = .standard,
         openURL: @escaping @MainActor (URL) -> Void = UsageStore.openURL) {
        self.database = database
        self.sources = sources
        terminals = TerminalChoice(defaults: terminalDefaults)
        self.openURL = openURL
        userHome = URL(fileURLWithPath: accountEnvironment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path)
        sharedLogins = AccountProvider.all.compactMapValues { $0.sharedLogin(in: accountEnvironment) }
        launchSelectedLogins = Set(AccountProvider.all.filter { $0.value.selectsLogin(in: accountEnvironment) }.keys)
        sampler = UsageSampler(database: database, sources: sources, serviceStatuses: serviceStatuses, pricing: pricing, export: export)
        accountCatalog = accountPreferences.flatMap { [sampler] in
            try? AccountCatalog(sampler: sampler, preferencesURL: $0, environment: accountEnvironment, executable: accountExecutable,
                                providers: accountProviders)
        }
    }

    func isBackfilling(_ descriptor: SeriesDescriptor) -> Bool {
        guard !backfillingSources.isEmpty else { return false }
        return snapshots.contains { snapshot in
            backfillingSources.contains("\(snapshot.connection.id):\(descriptor.sourceID)")
                && snapshot.series.contains { $0.key == descriptor.key }
        }
    }

    func start() {
        guard subscription == nil else { return }
        let stream = sampler.updates
        subscription = Task { [weak self] in
            for await state in stream {
                guard let self else { return }
                if state.snapshots != snapshots {
                    snapshots = state.snapshots
                    await refreshAccounts()
                    revision += 1
                    // A login from elsewhere, such as Terminal, settles a waiting sign-in. Its CLI stops, and the account
                    // reads as recovered rather than cancelled
                    for (row, attempt) in signIns where attempt.isWaiting {
                        guard let running = runningSignIns[row], accountReads(running.target) else { continue }
                        Self.logger.info("Sign-in for \(row.storageKey, privacy: .public) stopped waiting: the account reads")
                        signIns[row] = nil
                        running.cli.cancel()
                    }
                    // An outcome describes the last attempt; it no longer applies once the account reads otherwise
                    signIns = signIns.filter { row, attempt in
                        attempt.isWaiting || attempt == .checking ||
                            self.snapshots(for: row).contains { $0.sources.contains { $0.failure == .signedOut } }
                    }
                }
                refreshing = state.refreshing
                storageFailed = state.storageFailed
                if backfillingSources != state.backfillingSources {
                    backfillingSources = state.backfillingSources
                }
            }
        }
        // The monitor's stream allows one consumer, and this is it
        let statuses = sampler.serviceStatuses.updates
        Task { [weak self] in
            for await latest in statuses {
                guard let self else { return }
                if latest != serviceStatuses { serviceStatuses = latest }
            }
        }
        Task {
            // The catalog installs each enabled home's sources before the first collection, so a hidden home never
            // collects at launch
            if let accountCatalog, (try? await accountCatalog.start()) != nil {
                catalogStarted = true
                await refreshAccounts()
            }
            await serviceStatusSwitch?.value
            await sampler.start()
        }
    }

    /// Turns vendor status checks on or off. Off, the monitor publishes nothing, so nothing warns. Rapid changes apply
    /// in order and settle on the last
    func showServiceStatus(_ shows: Bool) {
        let previous = serviceStatusSwitch
        let monitor = sampler.serviceStatuses
        serviceStatusSwitch = Task {
            await previous?.value
            await monitor.setEnabled(shows)
        }
    }

    /// Overview rows in provider order, with a tool the catalog lists as one row per shown account
    var rows: [RowID] {
        MeterProvider.allCases.flatMap { provider -> [RowID] in
            accounts[provider]?.overviewRows ?? [.provider(provider)]
        }
    }

    /// The connections a row reads: one home's account and local history, or every one of a provider's. A provider-wide
    /// row of a tool the catalog lists, such as an old favorite or link, reads its default account, never a blend.
    /// Without the catalog, such a tool's row reads only the connections its default sources own, so another home's
    /// history stays stored but shows under none
    func snapshots(for row: RowID) -> [ProviderSnapshot] {
        switch row {
        case .provider(let provider):
            if let account = accounts[provider]?.defaultRow { return snapshots(for: account) }
            guard AccountProvider.all[provider] != nil else { return snapshots(for: provider) }
            let defaults = Set(sources.lazy.filter { $0.connection.provider == provider }.map(\.connection.id))
            return snapshots(for: provider).filter { defaults.contains($0.id) }
        case .account(let provider, let id):
            guard let instance = accounts[provider]?.account(id: id)?.instance else { return [] }
            let owned = Set([instance.accountConnectionID, instance.localConnectionID])
            return snapshots.filter { owned.contains($0.id) }
        }
    }

    // MARK: Accounts

    func setAccountShown(_ shown: Bool, for id: AccountID) {
        changeAccounts(collects: true) { try await $0.setEnabled(shown, for: id) }
    }

    func renameAccount(_ id: AccountID, to name: String) {
        changeAccounts { try await $0.setDisplayName(name, for: id) }
    }

    func orderAccounts(_ ids: [AccountID], for provider: MeterProvider) {
        changeAccounts { try await $0.setOrder(ids, for: provider) }
    }

    /// Registers an existing folder as one of the tool's homes. It creates nothing and signs in to nothing
    func addHome(_ folder: URL, for provider: MeterProvider) {
        changeAccounts(collects: true) { try await $0.register(home: AccountHome(url: folder), for: provider) }
    }

    /// Stops a sign-in still waiting for the home, since its row leaves with it
    func removeHome(_ home: AccountHome, for provider: MeterProvider) {
        cancelSignIn(.account(provider, AccountID(provider: provider, home: home)))
        changeAccounts { try await $0.unregister(home: home, for: provider) }
    }

    /// Whether a browser sign-in of the tool waits, from any row. `row`'s own doesn't count
    func signInWaiting(for provider: MeterProvider, besides row: RowID? = nil) -> Bool {
        signIns.contains { $0.key != row && $0.key.provider == provider && $0.value.isWaiting }
    }

    /// An exclusive tool's sign-in ends any other of its own, from any row or a terminal, so one waits at a time. Its rows
    /// can't start one while another waits, or while "Add account…" makes the folder whose sign-in starts next
    func signInHeldBack(_ row: RowID) -> Bool {
        guard AccountProvider.all[row.provider]?.exclusiveSignIn == true else { return false }
        return adds[row.provider] == .creating || signInWaiting(for: row.provider, besides: row)
    }

    /// Why the tool's "Add account…" is off, or nil when it can add. An add runs one at a time, an exclusive tool
    /// adds nothing while one of its sign-ins waits, a tool whose default account finds no CLI can't sign in at all, and
    /// a launch variable that points every home at one login would make a new home that isn't another account
    func addBlock(_ provider: MeterProvider) -> AccountAdd.Block? {
        guard let spec = AccountProvider.all[provider] else { return nil }
        if adds[provider]?.isRunning == true { return .adding }
        if spec.exclusiveSignIn, signInWaiting(for: provider) { return .signInWaiting }
        if accounts[provider]?.defaultAccount?.instance.kind.failure == .notInstalled { return .notInstalled }
        if let variable = sharedLogins[provider] { return .sharedLogin(variable) }
        return nil
    }

    /// Makes the tool's next free folder, such as `~/.claude-2`, and lists it last under a default name. It starts that
    /// folder's sign-in at once, so its row arrives waiting, and a sign-in that ends without a login takes the folder
    /// and the row away again. A tool whose sign-in clears the folder's login signs in only while the folder is still
    /// empty
    func addAccount(_ provider: MeterProvider) {
        guard addBlock(provider) == nil, let accountCatalog, catalogStarted, accounts[provider] != nil,
              let spec = AccountProvider.all[provider] else { return }
        let previous = addTasks[provider]
        adds[provider] = .creating
        addTasks[provider] = Task {
            // Each add names its account after the one before it lands
            await previous?.value
            guard let home = await createAccount(spec, in: accountCatalog) else {
                adds[provider] = nil
                return
            }
            let id = AccountID(provider: provider, home: home)
            let row = RowID.account(provider, id)
            adds[provider] = .signingIn(id)
            guard !spec.signInClearsLogin || AccountFolder.isEmpty(home.url), let attempt = signIn(row) else {
                adds[provider] = await discardAdd(home, for: provider, .failed(.failed))
                return
            }
            switch await attempt.value {
            case .cancelled: adds[provider] = await discardAdd(home, for: provider, .cancelled)
            case .failed(let failure): adds[provider] = await discardAdd(home, for: provider, .failed(failure))
            case .waiting, .checking, nil: adds[provider] = nil
            }
        }
    }

    /// Takes away the account an add made and says why, or keeps it when its folder can't go
    private func discardAdd(_ home: AccountHome, for provider: MeterProvider, _ reason: AccountAdd.Discard) async -> AccountAdd? {
        await discardHome(home, for: provider) ? .discarded(reason) : nil
    }

    /// Makes and lists the folder, or returns nil with the change marked failed. A folder listed but left unnamed goes
    private func createAccount(_ spec: AccountProvider, in accountCatalog: AccountCatalog) async -> AccountHome? {
        let home: AccountHome
        do {
            let listed = await accountCatalog.homes(of: spec.provider)
            home = try AccountHome(url: AccountFolder.create(in: userHome, prefix: spec.addedFolderPrefix, skipping: listed))
        } catch {
            accountChangeFailed = true
            return nil
        }
        do {
            let name = accounts[spec.provider]?.newAccountName
            try await accountCatalog.register(home: home, for: spec.provider, added: true)
            try await accountCatalog.setDisplayName(name, for: AccountID(provider: spec.provider, home: home))
            accountChangeFailed = false
        } catch {
            accountChangeFailed = true
            _ = await discardHome(home, for: spec.provider)
            return nil
        }
        await refreshAccounts()
        return home
    }

    /// Unlists a folder "Add account…" made and deletes it, unless it holds a login, and says whether it went. Safe
    /// to repeat, and after you removed the account yourself. A folder that stays listed is never deleted, so its row
    /// never reads "Folder not found". Its default name goes too, so a folder later made at that path starts unnamed
    func discardHome(_ home: AccountHome, for provider: MeterProvider) async -> Bool {
        guard let accountCatalog, let spec = AccountProvider.all[provider] else { return false }
        if await accountCatalog.holdsLogin(home, for: provider) { return false }
        let discarded: Bool
        do {
            // Already unlisted when you removed it yourself, so there is no name left to clear
            try? await accountCatalog.setDisplayName(nil, for: AccountID(provider: provider, home: home))
            try await accountCatalog.unregister(home: home, for: provider)
            try AccountFolder.discard(home.url, login: spec.login)
            discarded = true
        } catch {
            accountChangeFailed = true
            discarded = false
        }
        await refreshAccounts()
        return discarded
    }

    /// Applies one catalog change, then rereads the list. A change that starts collection runs the due sources at
    /// once rather than at the next 15-second tick
    private func changeAccounts(collects: Bool = false, _ change: @escaping (AccountCatalog) async throws -> Void) {
        guard let accountCatalog, catalogStarted else { return }
        Task {
            do {
                try await change(accountCatalog)
                accountChangeFailed = false
            } catch {
                accountChangeFailed = true
            }
            await refreshAccounts()
            if collects { await sampler.refresh() }
        }
    }

    private func refreshAccounts() async {
        guard let accountCatalog, catalogStarted else { return }
        let state = await accountCatalog.state(in: snapshots)
        var methods: [AccountID: SignInMethod] = [:]
        for account in state.values.joined() { methods[account.id] = await accountCatalog.signInMethod(for: account.id) }
        accountSignIns = methods
        let listed = state.mapValues { ProviderAccounts($0, snapshots: snapshots, home: userHome) }
        if listed != accounts { accounts = listed }
    }

    func refresh() { Task { await sampler.refresh(.user) } }

    /// A sleeping Mac missed its deadlines, so wake catches up through the same deduplicated refresh
    func refreshAfterWake() { Task { await sampler.refresh(.afterWake) } }

    /// Limits change on the provider's page, so opening the panel re-reads any older than two minutes, the cadence
    /// CodexBar's adaptive refresh keeps right after its menu opens
    func panelOpened() {
        Task { await sampler.refreshLimits(olderThan: 120) }
    }

    /// How the row's CLI signs in from here, if it can
    func signInMethod(_ row: RowID) -> SignInMethod? { signInTarget(row)?.method }

    /// Whether the row reads the login its CLI finds bare in a shell: a provider row, or the tool's default home, while
    /// the app started with none of the tool's login variables. Only then does recovery copy name a command to run
    /// yourself
    func readsDefaultLogin(_ row: RowID) -> Bool {
        guard !launchSelectedLogins.contains(row.provider) else { return false }
        guard case .account(let provider, let id) = row else { return true }
        return accounts[provider]?.account(id: id)?.instance.isDefault ?? true
    }

    /// Whether the row's CLI can sign in from here
    func canSignIn(_ row: RowID) -> Bool { signInTarget(row) != nil }

    /// The terminal recovery copy names: your saved choice, else the one known terminal running, else Terminal
    var terminal: TerminalApp { terminals.resolved }

    /// Runs the CLI's browser sign-in once; a repeated request while one runs, one held back, or one after quitting
    /// began does nothing, so an add that resumes then cleans up instead of opening the browser. The sign-in page the
    /// CLI prints joins the waiting state and opens only when you ask. A finished sign-in counts only after the
    /// account's next collection reads it. Returns the sign-in's work, which ends in its outcome. `signIns` holds that
    /// outcome too, but only while the account still reads signed out, and a folder that has never collected doesn't yet
    @discardableResult
    func signIn(_ row: RowID) -> Task<SignIn?, Never>? {
        guard !stopping, runningSignIns[row] == nil, signIns[row] != .checking, !signInHeldBack(row), let target = signInTarget(row),
              case .browser(_, let run) = target.method else { return nil }
        signIns[row] = .waiting()
        let (events, reporter) = AsyncStream.makeStream(of: SignInEvent.self)
        let session = SignInSession { reporter.yield($0) }
        let cli = Task {
            defer { reporter.finish() }
            try await run(session)
            // A stop that lands as the CLI exits still counts as stopped
            try Task.checkCancellation()
        }
        runningSignIns[row] = RunningSignIn(cli: cli, target: target, input: session.input)
        Self.logger.info("Sign-in for \(row.storageKey, privacy: .public) is waiting")
        return Task {
            // The stream ends with the CLI, so a page never outlives its own attempt
            for await event in events {
                guard case .waiting(let printed, let code) = signIns[row] else { continue }
                switch event {
                case .page(let url) where printed == nil:
                    signIns[row] = .waiting(page: url, code: code)
                    Self.logger.info("Sign-in for \(row.storageKey, privacy: .public) printed a page on \(url.host ?? "", privacy: .public)")
                case .codeRejected where code == .sent:
                    signIns[row] = .waiting(page: printed, code: .rejected)
                    Self.logger.info("Sign-in for \(row.storageKey, privacy: .public) had its code turned down")
                case .page, .codeRejected:
                    continue
                }
            }
            let result = await cli.result
            runningSignIns[row] = nil
            // A login from elsewhere already settled it
            guard case .waiting(_, let code) = signIns[row] else { return nil }
            // The browser says "Signed in" a moment before the CLI saves the login, so a Cancel can land after it did
            let landed = if case .failure(is CancellationError) = result, !stopping { await target.holdsLogin?() ?? false } else { false }
            guard signIns[row]?.isWaiting == true else { return nil }
            let outcome: SignIn = switch result {
            case .failure(is CancellationError): landed ? .checking : .cancelled
            case .failure(let error): .failed(SignInFailure(error, codeSent: code == .sent))
            case .success: .checking
            }
            signIns[row] = outcome
            Self.logger.info("Sign-in for \(row.storageKey, privacy: .public) stopped waiting: \(String(describing: outcome), privacy: .public)")
            guard outcome == .checking else {
                // Without a home to ask, only a read can tell whether the login landed before the Cancel
                if outcome == .cancelled, target.holdsLogin == nil, !stopping { await target.recollect() }
                return outcome
            }
            await target.recollect()
            let stillSignedOut = (try? await database.snapshots())?
                .first { $0.connection.id == target.connectionID }?
                .sources.contains { $0.sourceID == target.sourceID && $0.failure == .signedOut } ?? false
            let settled: SignIn? = stillSignedOut ? .failed(.stillSignedOut) : nil
            signIns[row] = settled
            return settled
        }
    }

    /// Stops a sign-in that is still waiting for the browser. The CLI process ends with it. A second press does nothing
    func cancelSignIn(_ row: RowID) {
        let waiting = signIns[row]?.isWaiting == true
        Self.logger.info("Cancel sign-in for \(row.storageKey, privacy: .public): waiting \(waiting, privacy: .public), CLI running \(self.runningSignIns[row] != nil, privacy: .public)")
        guard waiting, !cancellingSignIns.contains(row) else { return }
        cancellingSignIns.insert(row)
        runningSignIns[row]?.cli.cancel()
    }

    /// Drops cancels that have settled. Landing is `.checking`, so the row reads as a check. An add stays cancelling
    /// until `adds` leaves `.signingIn`, which is after the login check that would otherwise read as checking. Any
    /// other row stays only while its sign-in is still waiting
    private func reconcileCancelling() {
        let pending = cancellingSignIns.filter { row in
            if signIns[row] == .checking { return false }
            if case .account(let provider, let id) = row, adds[provider] == .signingIn(id) { return true }
            return signIns[row]?.isWaiting == true
        }
        if pending != cancellingSignIns { cancellingSignIns = pending }
    }

    /// Sends a code you pasted to a waiting sign-in whose page ends at one, and says whether it went. Only a well-formed
    /// code goes, and none while the last one awaits the CLI's answer. The code is never logged or kept
    func submitSignInCode(_ row: RowID, _ pasted: String) -> Bool {
        guard case .waiting(let page, let status) = signIns[row], status != .sent, let running = runningSignIns[row],
              let code = running.target.method.command.page.code(in: pasted) else { return false }
        running.input.send(Data((code + "\n").utf8))
        signIns[row] = .waiting(page: page, code: .sent)
        Self.logger.info("Sign-in for \(row.storageKey, privacy: .public) sent a code")
        return true
    }

    /// Opens the waiting sign-in's page again, for a browser that didn't open or a tab you closed
    func openSignInPage(_ row: RowID) {
        guard case .waiting(let page?, _) = signIns[row] else { return }
        openURL(page)
    }

    /// Opens a CLI's install guide in your browser
    func openInstallGuide(_ page: URL) { openURL(page) }

    /// Stops every sign-in's CLI and returns once each process is reaped. Quitting waits for it, so no CLI outlives the
    /// app still listening for a browser login
    func stopSignIns() async {
        stopping = true
        let clis = runningSignIns.values.map(\.cli)
        clis.forEach { $0.cancel() }
        for cli in clis { _ = await cli.result }
        for add in addTasks.values { await add.value }
    }

    /// A sign-in whose CLI runs: its work, the account it waits for, so a login from elsewhere can settle it, and the
    /// CLI's stdin
    private struct RunningSignIn {
        let cli: Task<Void, Error>
        let target: SignInTarget
        let input: ProcessInput
    }

    /// What a sign-in runs, and the account source whose next read decides it
    private struct SignInTarget {
        let method: SignInMethod
        let connectionID: String
        let sourceID: String
        let recollect: () async -> Void
        /// Whether the account's home keeps a login, however its sign-in ended. A provider row has no home to ask
        var holdsLogin: (() async -> Bool)?
    }

    /// A provider row signs in with its account source. A home signs in with the variable that selects it, such as
    /// `CODEX_HOME`, and afterwards rereads the home before collecting it, so a folder the CLI just created counts. Only a
    /// home can say whether it keeps a login
    private func signInTarget(_ row: RowID) -> SignInTarget? {
        switch row {
        case .provider(let provider):
            guard let source = sources.lazy.compactMap({ $0 as? any SignInSource }).first(where: { $0.connection.provider == provider }),
                  let method = source.signInMethod else { return nil }
            return SignInTarget(method: method, connectionID: source.connection.id, sourceID: source.sourceID) { [sampler] in
                await sampler.recollect(connectionID: source.connection.id)
            }
        case .account(let provider, let id):
            guard let accountCatalog, let method = accountSignIns[id], let sourceID = AccountProvider.all[provider]?.accountSourceID,
                  let instance = accounts[provider]?.account(id: id)?.instance else { return nil }
            return SignInTarget(method: method, connectionID: instance.accountConnectionID, sourceID: sourceID, recollect: {
                try? await accountCatalog.refreshDiscovery()
                try? await accountCatalog.recollect(id)
            }, holdsLogin: { await accountCatalog.holdsLogin(instance.home, for: provider) })
        }
    }

    /// The sign-in's own account source last collected, so the account is readable however its login arrived
    private func accountReads(_ target: SignInTarget) -> Bool {
        snapshots.contains { $0.connection.id == target.connectionID && $0.sources.contains { $0.sourceID == target.sourceID && $0.failure == nil } }
    }

    /// Whether this source is where the provider's account limits come from
    func reportsAllowances(_ provider: MeterProvider, sourceID: String) -> Bool {
        sources.contains { $0.connection.provider == provider && $0.sourceID == sourceID && $0.reportsAllowances }
    }

    func snapshots(for provider: MeterProvider) -> [ProviderSnapshot] {
        snapshots.filter { $0.connection.provider == provider }
    }

    func metrics(for provider: MeterProvider) -> [MetricState] {
        var seen = Set<MetricKey>()
        return snapshots(for: provider).flatMap(\.metrics).filter { seen.insert($0.key).inserted }
    }

    func series(for provider: MeterProvider) -> [SeriesDescriptor] {
        var seen = Set<SeriesKey>()
        return snapshots(for: provider).flatMap(\.series).filter { seen.insert($0.key).inserted }
    }

    func isStale(_ metric: MetricState, now: Date = Date()) -> Bool {
        guard case .reported = metric.outcome, let reading = metric.visibleReading else { return true }
        return now.timeIntervalSince(reading.observedAt) > staleAfter(metric)
    }

    func dailySeries(_ descriptor: SeriesDescriptor, query: @autoclosure () throws -> DailyQuery) async -> DailySeries? {
        let result: DailySeries?
        do {
            result = try await database.dailySeries(descriptor, query: query())
        } catch {
            result = nil
        }
        await updateStorageFailed()
        return result
    }

    func quotaHistory(_ metric: MetricState, from: Date, now: Date = Date()) async -> [QuotaSample]? {
        let result: [QuotaSample]?
        do {
            result = try await database.quotaHistory(metric.key, from: from, through: now, staleAfter: staleAfter(metric))
        } catch {
            result = nil
        }
        await updateStorageFailed()
        return result
    }

    private func updateStorageFailed() async {
        let failed = await database.storageFailed
        if failed != storageFailed { storageFailed = failed }
    }

    func sourceReads(of descriptor: SeriesDescriptor) -> [Date?] {
        snapshots.filter { $0.series.contains { $0.key == descriptor.key } }
            .map { $0.sources.first { $0.sourceID == descriptor.sourceID }?.lastSuccess }
    }

    /// Whether the sampler reads this source without the user: on its schedule, just after a reset, and to retry a
    /// failure. An on-demand source waits for the user, so its copy never promises an update or a retry
    func readsOnItsOwn(_ provider: MeterProvider, sourceID: String) -> Bool {
        switch sources.first(where: { $0.connection.provider == provider && $0.sourceID == sourceID })?.refreshPolicy {
        case .scheduled, nil: true
        case .onDemand: false
        }
    }

    private func staleAfter(_ metric: MetricState) -> TimeInterval {
        source(of: metric)?.staleAfter ?? 900
    }

    private func source(of metric: MetricState) -> (any UsageSource)? {
        sources.first { $0.connection.provider == metric.key.provider && $0.sourceID == metric.sourceID }
    }
}

extension UsageStore.SignInFailure {
    init(_ error: Error, codeSent: Bool) {
        switch error {
        case SourceFailure.timedOut: self = .timedOut
        case SourceFailure.notInstalled: self = .notInstalled
        case SourceFailure.outdated: self = .needsUpdate
        case is GrokUsageSource.OtherLogin: self = .otherLogin
        default: self = codeSent ? .codeDidNotWork : .failed
        }
    }
}
