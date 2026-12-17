import Foundation
import ServiceManagement
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private let now = Date(timeIntervalSince1970: 1_791_400_000)

/// One Codex home's account source: signed out, or reporting a weekly window at the given use
private struct HomeAccount: UsageSource {
    let connection: ProviderConnection
    let sourceID = "codex.account-usage.v1"
    var reportsAllowances: Bool { true }
    let scope: UsageScope?

    init(_ home: URL, account: String?) {
        connection = CLIUsageSupport.connection(provider: .codex, home: home, local: false)
        scope = account.map { UsageScope(id: $0, kind: .account, label: "Account") }
    }

    func resolveIdentity() async throws -> SourceIdentity {
        guard let scope else { throw SourceFailure.signedOut }
        return SourceIdentity(connection: connection, scopes: [scope])
    }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        guard let scope else { throw SourceFailure.signedOut }
        let key = MetricKey(provider: .codex, scopeID: scope.id, metric: "allowance.weekly")
        let reading = MetricReading(key: key, label: "Weekly", value: .allowance(try Allowance(usedPercent: 40, windowMinutes: 10_080)), observedAt: now)
        return SourceCollection(updates: [.reported(reading)])
    }
}

/// One Codex home's transcripts on this Mac, which keep reporting whatever its account does
private struct HomeLocal: UsageSource {
    let connection: ProviderConnection
    let sourceID = "codex.local-transcripts.v1"
    let scope: UsageScope

    init(_ home: URL) {
        connection = CLIUsageSupport.connection(provider: .codex, home: home, local: true)
        scope = UsageScope(id: "\(home.lastPathComponent)-machine", kind: .machine, label: "This machine")
    }

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        let descriptor = SeriesDescriptor(key: SeriesKey(provider: .codex, scopeID: scope.id, metric: .tokens(.inputOutputIncludingCache),
                                                         dataset: "local-transcripts", timeZoneID: "UTC"),
                                          scope: scope, sourceID: sourceID, title: "Token usage")
        let day = try UsagePeriod(start: Date(timeIntervalSince1970: 1_791_331_200), end: Date(timeIntervalSince1970: 1_791_417_600), timeZoneID: "UTC")
        return SourceCollection(daily: [DailyBatch(series: descriptor, records: [DailyRecord(period: day, value: 900, coverage: .partial)],
                                                   scanComplete: true)])
    }
}

@Suite("Codex accounts")
@MainActor
struct CodexAccountsTests {
    @Test("A signed-out home marks only its own row: the other account keeps its limits and reads healthy")
    func healthStaysWithItsHome() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let clientHome = try AccountHome(url: root.appendingPathComponent("client"))
        let workHome = try AccountHome(url: root.appendingPathComponent("work"))
        for home in [clientHome, workHome] {
            try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
        }
        let preferences = root.appendingPathComponent("instances.json")
        let clientID = AccountID(provider: .codex, home: clientHome)
        let workID = AccountID(provider: .codex, home: workHome)
        try AccountDocument(providers: ["codex": .init(registrations: [clientHome], instances: [clientID.rawValue: .init(enabled: true)])])
            .write(preferences)
        let sources: [any UsageSource] = [HomeAccount(clientHome.url, account: nil), HomeLocal(clientHome.url),
                                          HomeAccount(workHome.url, account: "work-account"), HomeLocal(workHome.url)]
        let store = UsageStore(database: try UsageDatabase(), sources: sources, accountPreferences: preferences,
                               accountEnvironment: ["HOME": root.path, "CODEX_HOME": workHome.url.path],
                               accountExecutable: URL(fileURLWithPath: "/usr/bin/true"), accountProviders: [.codex])
        store.startOffline()
        for _ in 0..<250 where store.snapshots.flatMap(\.sources).count < 4 || store.refreshing || store.accounts[.codex] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        await store.sampler.stop()

        let work = ProviderModel.build(.account(.codex, workID), store: store, now: now)
        #expect(work.failure == nil)
        #expect(work.limitsRecovery == nil)
        #expect(work.allowances.map(\.percentLeft) == [60])
        #expect(Set(work.sources.map(\.connectionID)) == Set(sources.suffix(2).map { $0.connection.id }))

        let client = ProviderModel.build(.account(.codex, clientID), store: store, now: now)
        #expect(client.failure == .signedOut)
        #expect(client.limitsRecovery == .signedOut)
        #expect(client.phase == .ready)
        #expect(client.series.map(\.scope.id) == ["client-machine"])

        // A provider-wide row, such as an old favorite, reads the default account, never a blend with the signed-out home
        let providerWide = ProviderModel.build(.codex, store: store, now: now)
        #expect(providerWide.failure == nil)
        #expect(Set(providerWide.sources.map(\.connectionID)) == Set(sources.suffix(2).map { $0.connection.id }))
    }

    @Test("The screen lists homes in catalog order without API homes, keeps enabled state, holds a same-account twin hidden, and keeps a hidden home's missing folder")
    func accountList() throws {
        let work = try instance("/codex-work", name: "Work", kind: .quota(.pending))
        let personal = try instance("/codex-personal", name: "Personal", kind: .quota(.pending))
        let api = try instance("/codex-api", name: "API", kind: .api(provider: "azure"))
        let twin = try instance("/codex-twin", name: "Twin", kind: .quota(.pending))
        let hidden = try instance("/codex-client", name: "Client", enabled: false, kind: .unresolved(.disabled))
        let signedOut = try instance("/codex-old", name: "Old", kind: .quota(.signedOut))
        let gone = try instance("/codex-gone", name: "Gone", enabled: false, availability: .missing, kind: .unresolved(.disabled))
        let snapshots = [account(personal, scope: "shared", plan: "plus"), account(work, scope: "work", plan: "business"),
                         account(twin, scope: "shared", plan: "plus")]

        let accounts = ProviderAccounts([personal, api, work, twin, hidden, signedOut, gone], snapshots: snapshots)
        let rows = accounts.rows.map(\.account)
        #expect(rows.map(\.name) == ["Personal", "Work", "Twin", "Client", "Old", "Gone"])
        #expect(rows.map(\.isShown) == [true, true, false, false, true, false])
        #expect(rows.map(\.caption.text) == ["ChatGPT Plus · /codex-personal", "ChatGPT Enterprise · /codex-work",
                                             "Same account as Personal · /codex-twin", "/codex-client", "Signed out · /codex-old",
                                             "Folder not found · /codex-gone"])
        // A cancel reads "Cancelling…" and the home, in the checking caption's shape, and never "Checking account…"
        #expect(rows[0].rowCaption(cancelling: true, waiting: false, checking: true).text == "Cancelling… · /codex-personal")
        #expect(rows[0].rowCaption(cancelling: false, waiting: false, checking: true).text == "Checking account… · /codex-personal")
        #expect(rows[0].cancellingCaption.text == "Cancelling… · /codex-personal")
        #expect(rows.map(\.caption.isError) == [false, false, false, false, true, true])
        // Only a shown home is collected, so only a shown home offers its sign-in
        #expect(rows.map(\.isSignedOut) == [false, false, false, false, true, false])
        #expect(accounts.overviewRows == [.account(.codex, personal.id), .account(.codex, work.id), .account(.codex, signedOut.id)])
        #expect(accounts.customizeCount == "3 of 5 shown")
        #expect(accounts.account(id: api.id) == nil)

        // The first in order keeps the account, whichever home that is
        let reordered = ProviderAccounts([twin, personal], snapshots: snapshots)
        #expect(reordered.rows.map(\.account.sameAccountAs) == [nil, "Twin"])
        #expect(reordered.overviewRows == [.account(.codex, twin.id)])
    }

    @Test("Two homes on one sign-in are one account: the doors count it once, and the screen lists both so the duplicate can be removed")
    func duplicateCountsOnce() throws {
        let main = try instance("/codex", kind: .quota(.pending))
        let work = try instance("/codex-work", name: "Codex · codex-work", kind: .quota(.pending))
        let accounts = ProviderAccounts([main, work], snapshots: [account(main, scope: "shared", plan: "plus"),
                                                              account(work, scope: "shared", plan: "plus")])

        #expect(accounts.customizeCount == "1 account")
        #expect(accounts.detailSummary == "Default")
        #expect(accounts.overviewRows == [.account(.codex, main.id)])
        #expect(accounts.rows.map(\.account.displayName) == ["Default", "codex-work"])
        #expect(accounts.rows.map(\.account.caption.text) == ["ChatGPT Plus · /codex", "Same account as Default · /codex-work"])
        #expect(accounts.rows.map(\.account.isShown) == [true, false])
        #expect(accounts.rows.map(\.position?.isFirst) == [true, false])
        #expect(accounts.rows.map(\.position?.isLast) == [false, true])
    }

    @Test("Moving a duplicate Claude Code home first shows it with the plan its account's read named, which only the other home stored")
    func movedDuplicateKeepsPlan() throws {
        let claude = { (path: String, name: String) throws -> Account in
            let home = try AccountHome(path: path)
            return Account(id: AccountID(provider: .claude, home: home), provider: .claude, home: home, displayName: name, enabled: true,
                           order: 0, origins: [.registeredHome], availability: .present, kind: .quota(.pending),
                           accountConnectionID: CLIUsageSupport.connection(provider: .claude, home: home.url, local: false).id,
                           localConnectionID: CLIUsageSupport.connection(provider: .claude, home: home.url, local: true).id,
                           localSnapshot: nil, isDefault: name == "Claude Code")
        }
        let main = try claude("/claude", "Claude Code"), twin = try claude("/claude-2", "Twin")
        let shared = [UsageScope(id: "shared", kind: .account, label: "Account")]
        // An alias never collects, so only the home that owns the account stores the plan its read names
        let snapshots = [
            ProviderSnapshot(connection: ProviderConnection(id: main.accountConnectionID, provider: .claude, title: "Claude Code",
                                                            plan: Plan(code: "max_20x", name: "Claude Ultra")),
                             scopes: shared, metrics: [], series: [], sources: []),
            ProviderSnapshot(connection: ProviderConnection(id: twin.accountConnectionID, provider: .claude, title: "Claude Code"),
                             scopes: shared, metrics: [], series: [], sources: [])
        ]
        let moved = ProviderAccounts([twin, main], snapshots: snapshots)
        #expect(moved.rows.map(\.account.caption.text) == ["Claude Ultra · /claude-2", "Same account as Twin · /claude"])
        #expect(moved.overviewRows == [.account(.claude, twin.id)])
    }

    @Test("Grok homes, each its own account scope, are one account when their reads name one login, and each its own without one")
    func grokLoginDecides() throws {
        let grok = { (path: String, name: String) throws -> Account in
            let home = try AccountHome(path: path)
            return Account(id: AccountID(provider: .grok, home: home), provider: .grok, home: home, displayName: name, enabled: true,
                           order: 0, origins: [.registeredHome], availability: .present, kind: .quota(.pending),
                           accountConnectionID: CLIUsageSupport.connection(provider: .grok, home: home.url, local: false).id,
                           localConnectionID: CLIUsageSupport.connection(provider: .grok, home: home.url, local: true).id,
                           localSnapshot: nil, isDefault: name == "Grok")
        }
        let main = try grok("/grok", "Grok"), work = try grok("/grok-work", "Work"), other = try grok("/grok-other", "Other")
        func read(_ account: Account, login: String?) -> ProviderSnapshot {
            ProviderSnapshot(connection: ProviderConnection(id: account.accountConnectionID, provider: .grok, title: "Grok", login: login),
                             scopes: [UsageScope(id: account.home.url.path, kind: .account, label: "Account")], metrics: [], series: [], sources: [])
        }
        let shared = ProviderAccounts([main, work, other], snapshots: [read(main, login: "a"), read(work, login: "a"), read(other, login: "b")])
        #expect(shared.rows.map(\.account.sameAccountAs) == [nil, "Default", nil])
        #expect(shared.overviewRows == [.account(.grok, main.id), .account(.grok, other.id)])

        let unnamed = ProviderAccounts([main, work], snapshots: [read(main, login: nil), read(work, login: nil)])
        #expect(unnamed.rows.map(\.account.sameAccountAs) == [nil, nil])
    }

    @Test("A switched-off home is never a duplicate, even when its last-read sign-in matches a shown one")
    func hiddenHomeIsNeverADuplicate() throws {
        let personal = try instance("/codex-personal", name: "Personal", kind: .quota(.pending))
        let hidden = try instance("/codex-client", name: "Client", enabled: false, kind: .quota(.pending))
        let accounts = ProviderAccounts([personal, hidden], snapshots: [account(personal, scope: "shared", plan: "plus"),
                                                                    account(hidden, scope: "shared", plan: "plus")])

        #expect(accounts.customizeCount == "1 of 2 shown")
        #expect(accounts.detailSummary == "Personal · 1 hidden")
        #expect(accounts.account(id: hidden.id)?.sameAccountAs == nil)
    }

    @Test("The detail's Accounts row offers another account to one home, and otherwise names the shown accounts and counts the hidden")
    func detailSummary() throws {
        let personal = try instance("/codex-personal", name: "Personal", kind: .quota(.pending))
        let client = try instance("/codex-client", name: "Client Work", kind: .quota(.pending))
        let hidden = try instance("/codex-old", name: "Old", enabled: false, kind: .unresolved(.disabled))
        let unnamed = try instance("/codex", kind: .quota(.pending))
        let twin = try instance("/codex-twin", name: "Twin", kind: .quota(.pending))
        let shared = [account(personal, scope: "shared", plan: "plus"), account(twin, scope: "shared", plan: "plus")]
        func summary(_ instances: [Account], snapshots: [ProviderSnapshot] = []) -> String {
            ProviderAccounts(instances, snapshots: snapshots).detailSummary
        }

        #expect(summary([]) == "Add another")
        #expect(summary([personal]) == "Add another")
        #expect(summary([unnamed]) == "Add another")
        #expect(summary([hidden]) == "Add another")
        #expect(summary([personal, client]) == "Personal, Client Work")
        #expect(summary([personal, hidden, client]) == "Personal, Client Work · 1 hidden")
        // A duplicate is its owner's account, not a hidden one
        #expect(summary([personal, client, twin, hidden], snapshots: shared) == "Personal, Client Work · 1 hidden")
        // Inside Codex's own detail, the unnamed default home reads "Default", as the accounts screen names it
        #expect(summary([unnamed, client, hidden]) == "Default, Client Work · 1 hidden")
        #expect(summary([hidden, try instance("/codex-gone", name: "Gone", enabled: false, kind: .unresolved(.disabled))]) == "2 hidden")
    }

    @Test("Customize's card reads None with no row to list, Hidden for a lone switched-off home, and counts accounts, not homes")
    func customizeCount() throws {
        let personal = try instance("/codex-personal", name: "Personal", kind: .quota(.pending))
        let work = try instance("/codex-work", name: "Work", kind: .quota(.signedOut))
        let hidden = try instance("/codex-client", name: "Client", enabled: false, kind: .unresolved(.disabled))
        let twin = try instance("/codex-twin", name: "Twin", kind: .quota(.pending))
        let shared = [account(personal, scope: "shared", plan: "plus"), account(twin, scope: "shared", plan: "plus")]
        func count(_ instances: [Account], snapshots: [ProviderSnapshot] = []) -> String {
            ProviderAccounts(instances, snapshots: snapshots).customizeCount
        }

        #expect(count([]) == "None")
        #expect(count([personal]) == "None")
        #expect(count([hidden]) == "Hidden")
        #expect(count([personal, hidden]) == "1 of 2 shown")
        #expect(count([personal, work, hidden]) == "2 of 3 shown")
        #expect(count([personal, work]) == "2 accounts")
        #expect(count([personal, work, try instance("/codex-x", name: "X", kind: .quota(.pending))]) == "3 accounts")
        // A duplicate is neither another account nor a hidden one
        #expect(count([personal, twin], snapshots: shared) == "1 account")
        #expect(count([personal, twin, hidden], snapshots: shared) == "1 of 2 shown")
        #expect(count([personal, work, twin, hidden], snapshots: shared) == "2 of 3 shown")
    }

    @Test("The main account alone lists no row; a lone hidden home and a duplicate still list so they can be switched on or removed")
    func rows() throws {
        let personal = try instance("/codex-personal", name: "Personal", kind: .quota(.pending))
        let signedOut = try instance("/codex", kind: .quota(.signedOut))
        let hidden = try instance("/codex-client", name: "Client", enabled: false, kind: .unresolved(.disabled))
        let gone = try instance("/codex-gone", name: "Gone", enabled: false, availability: .missing, kind: .unresolved(.disabled))
        let twin = try instance("/codex-twin", name: "Twin", kind: .quota(.pending))
        let api = try instance("/codex-api", name: "API", kind: .api(provider: "azure"))
        let missing = try instance("/codex-missing", name: "Missing", availability: .missing, kind: .unresolved(.homeMissing))
        func rows(_ instances: [Account], snapshots: [ProviderSnapshot] = []) -> [String] {
            ProviderAccounts(instances, snapshots: snapshots).rows.map(\.account.displayName)
        }

        #expect(rows([]) == [])
        #expect(rows([personal]) == [])
        #expect(rows([signedOut]) == [])
        #expect(rows([missing]) == [])
        #expect(rows([hidden]) == ["Client"])
        #expect(rows([personal, hidden]) == ["Personal", "Client"])
        #expect(rows([hidden, gone]) == ["Client", "Gone"])
        #expect(rows([personal, twin], snapshots: [account(personal, scope: "shared", plan: "plus"),
                                                   account(twin, scope: "shared", plan: "plus")]) == ["Personal", "Twin"])
        // API homes are not accounts, so the main account stays alone
        #expect(rows([personal, api]) == [])
        // A lone row neither drags nor offers moves
        #expect(ProviderAccounts([hidden], snapshots: []).rows.map { $0.position == nil } == [true])
    }

    @Test("Moving a home stops at the ends, and a drop lands it in the target's place from either side")
    func reorder() throws {
        let a = try instance("/codex-a", name: "A", kind: .quota(.pending))
        let b = try instance("/codex-b", name: "B", kind: .quota(.pending))
        let c = try instance("/codex-c", name: "C", kind: .quota(.pending))
        let accounts = ProviderAccounts([a, b, c], snapshots: [])

        #expect(accounts.order(moving: a.id, by: 1) == [b.id, a.id, c.id])
        #expect(accounts.order(moving: b.id, by: 5) == [a.id, c.id, b.id])
        #expect(accounts.order(moving: a.id, by: -1) == nil)
        #expect(accounts.order(moving: c.id, by: 1) == nil)
        #expect(accounts.order(dropping: a.id, on: c.id) == [b.id, c.id, a.id])
        #expect(accounts.order(dropping: c.id, on: a.id) == [c.id, a.id, b.id])
        #expect(accounts.order(dropping: b.id, on: b.id) == nil)
    }

    @Test("A new account is named for where it lists, skipping a name already taken, and never for its folder")
    func newAccountName() throws {
        let main = try instance("/codex", kind: .quota(.pending))
        #expect(ProviderAccounts([main], snapshots: []).newAccountName == "Account 2")
        let named = try instance("/codex-work", name: "account 3", kind: .quota(.pending))
        #expect(ProviderAccounts([main, named], snapshots: []).newAccountName == "Account 4")
    }

    @Test("A folder shows from ~ under the HOME the CLIs see, and in full outside it")
    func folderPath() throws {
        let instances = [try instance("/Users/fixture/.codex", kind: .quota(.pending)),
                         try instance("/Users/fixture/.codex-work", name: "Work", kind: .quota(.pending)),
                         try instance("/Users/fixture-two/.codex", name: "Elsewhere", kind: .quota(.pending)),
                         try instance("/Volumes/Work/.codex", name: "Volume", kind: .quota(.pending))]
        let accounts = ProviderAccounts(instances, snapshots: [], home: URL(fileURLWithPath: "/Users/fixture/"))
        #expect(instances.compactMap { accounts.account(id: $0.id)?.path }
                == ["~/.codex", "~/.codex-work", "/Users/fixture-two/.codex", "/Volumes/Work/.codex"])
    }

    @Test("Rename opens on the shown name and saves only a change; an empty name restores the default")
    func renameDraft() throws {
        let unnamed = try home(try instance("/codex", kind: .quota(.pending)))
        let folder = try home(try instance("/codex-work", name: "Codex · codex-work", kind: .quota(.pending)))

        #expect(unnamed.displayName == "Default")
        #expect(folder.displayName == "codex-work")
        // Leaving the prefilled name as it was writes nothing, for the default home too
        #expect(unnamed.rename(to: "Default") == nil)
        #expect(folder.rename(to: " codex-work ") == nil)
        #expect(unnamed.rename(to: "  Personal ") == "Personal")
        #expect(folder.rename(to: "") == "")
    }

    @Test("The show switch's tooltip says what it does, or what holds it")
    func showHelp() throws {
        let personal = try instance("/codex-personal", name: "Personal", kind: .quota(.pending))
        let twin = try instance("/codex-twin", name: "Twin", kind: .quota(.pending))
        let snapshots = [account(personal, scope: "shared", plan: "plus"), account(twin, scope: "shared", plan: "plus")]
        let accounts = ProviderAccounts([personal, twin], snapshots: snapshots).rows.map(\.account)

        #expect(accounts[0].showHelp(isPinned: false) == "Show in panel")
        #expect(accounts[0].showHelp(isPinned: true) == "Featured limit is pinned to this account, so it stays shown.")
        #expect(accounts[1].showHelp(isPinned: false) == "Same account as Personal, so it stays hidden.")
    }

    @Test("A switch click settles when its own save lands or a save fails, not when an earlier click's save lands")
    func switchSettles() throws {
        let on = try home(try instance("/codex-work", name: "Work", kind: .quota(.pending)))
        let off = try home(try instance("/codex-work", name: "Work", enabled: false, kind: .unresolved(.disabled)))

        // Off, on, off in quick succession: the list from the "on" save arrives while the last click asks for off
        #expect(on.settles(false, failed: false) == false)
        #expect(off.settles(false, failed: false) == true)
        #expect(on.settles(true, failed: false) == true)
        // A failed save keeps the old value, and that list settles the click
        #expect(on.settles(false, failed: true) == true)
    }

    @Test("The pinned note names the held account as the screen does, the default home included")
    func pinnedNote() throws {
        let accounts = ProviderAccounts([try instance("/codex", kind: .quota(.pending)),
                                      try instance("/codex-work", name: "Work", kind: .quota(.pending))], snapshots: []).rows

        #expect(accounts[0].account.pinnedNote
                == "Featured limit is pinned to the Default account, so it stays shown. Choose another featured limit to hide it.")
        #expect(accounts[1].account.pinnedNote
                == "Featured limit is pinned to the Work account, so it stays shown. Choose another featured limit to hide it.")
    }

    @Test("Back and Escape from the accounts screen return to the door it came from")
    func accountsRouteBack() throws {
        let work = RowID.account(.codex, AccountID(provider: .codex, home: try AccountHome(path: "/codex-work")))
        let rows: [RowID] = [.provider(.claude), work]
        let weekly = FeaturedReading.Opening.detail(scopeID: "work-account",
                                                    metric: MetricKey(provider: .codex, scopeID: "work-account", metric: "allowance.weekly"))
        // The detail comes back as it was left: the featured block's opening and the chosen tab
        #expect(PanelView.Route.accounts(from: .detail(work, opening: weekly, tab: .tokens)).back(rows: rows)
                == .detail(work, opening: weekly, tab: .tokens))
        #expect(PanelView.Route.accounts(from: .detail(work, opening: nil, tab: nil)).back(rows: rows) == .detail(work))
        #expect(PanelView.Route.accounts(from: .customize).back(rows: rows) == .customize)
        #expect(PanelView.Route.detail(work).back(rows: rows) == .overview)
        #expect(PanelView.Route.customize.back(rows: rows) == .overview)
        // Hidden or removed while the accounts screen was open: its detail is gone, so Back lands on the overview
        #expect(PanelView.Route.accounts(from: .detail(work, opening: weekly, tab: .tokens)).back(rows: [.provider(.claude)]) == .overview)
        #expect(PanelView.Route.accounts(from: .customize).showsFooter == false)
        #expect(PanelView.Route.detail(work).showsFooter == true)
    }

    @Test("Favorites name rows by provider or by Codex instance, and reject anything else")
    func rowKeys() throws {
        let id = AccountID(provider: .codex, home: try AccountHome(path: "/codex-work"))
        #expect(RowID(storageKey: "codex:" + id.rawValue) == .account(.codex, id))
        #expect(RowID(storageKey: RowID.account(.codex, id).storageKey) == .account(.codex, id))
        #expect(RowID(storageKey: "codex") == .provider(.codex))
        #expect(RowID(storageKey: "codex:not-an-id") == nil)
    }

    @Test("A Featured reading pin names one Codex account: it features that account's row, and a hidden account's pin is not reporting")
    func pinPerAccount() throws {
        let personal = AccountID(provider: .codex, home: try AccountHome(path: "/codex-personal"))
        let work = AccountID(provider: .codex, home: try AccountHome(path: "/codex-work"))
        let models: [RowID: ProviderModel] = [.account(.codex, personal): try weekly("personal", used: 30), .account(.codex, work): try weekly("work", used: 80)]
        let model: (RowID) -> ProviderModel = { models[$0]! }
        let pin = FeaturedChoice.pinned(MetricKey(provider: .codex, scopeID: "work", metric: "allowance.weekly"))

        let shown = try #require(FeaturedReading.resolve(pin, favorites: [.account(.codex, personal)], rows: [.account(.codex, personal), .account(.codex, work)],
                                                         scopeSelection: [:], model: model))
        #expect(shown.model.scopes.map(\.id) == ["work"])
        #expect(shown.percentLeft == 20)

        let hidden = try #require(FeaturedReading.resolve(pin, favorites: [.account(.codex, personal)], rows: [.account(.codex, personal)],
                                                          scopeSelection: [:], model: model))
        #expect(hidden.percentLeft == nil)
        #expect(hidden.freshness == .notReporting)
    }

    @Test("Reordering Codex account favorites returns Featured reading to Automatic, as any reorder does")
    func reorderAccountsUnpins() throws {
        let suite = "AgentTrayTests.codexFavorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        let personal = RowID.account(.codex, AccountID(provider: .codex, home: try AccountHome(path: "/codex-personal")))
        let work = RowID.account(.codex, AccountID(provider: .codex, home: try AccountHome(path: "/codex-work")))
        [personal, work].forEach(preferences.toggleFavorite)
        preferences.featured = .pinned(MetricKey(provider: .codex, scopeID: "work", metric: "allowance.weekly"))
        preferences.moveFavorite(work, before: personal)
        #expect(preferences.favorites == [work, personal])
        #expect(preferences.featured == .automatic)
        #expect(Preferences(defaults: defaults).favorites == [work, personal])
    }

    @Test("Open at login reads macOS's login item: approval waiting keeps the switch on, and a refused change says so")
    func openAtLogin() {
        #expect(OpenAtLogin.state(.enabled) == .on)
        #expect(OpenAtLogin.state(.requiresApproval) == .needsApproval)
        #expect(OpenAtLogin.state(.notRegistered) == .off)
        #expect(OpenAtLogin.state(.notFound) == .off)

        let service = FakeLoginItems(afterRegister: .requiresApproval)
        let login = OpenAtLogin(service: service)
        #expect(!login.isOn)
        login.set(true)
        #expect(login.state == .needsApproval)
        #expect(login.isOn)
        login.set(false)
        #expect(login.state == .off)

        let refusing = FakeLoginItems(afterRegister: .enabled, refuses: true)
        let refused = OpenAtLogin(service: refusing)
        refused.set(true)
        #expect(refused.state == .off)
        #expect(refused.changeFailed)
    }
}

/// One Codex account's model with a weekly window at the given use
private func weekly(_ scope: String, used: Double) throws -> ProviderModel {
    let key = MetricKey(provider: .codex, scopeID: scope, metric: "allowance.weekly")
    let allowance = try Allowance(usedPercent: used, windowMinutes: 10_080)
    let reading = MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: now)
    let item = AllowanceItem(state: MetricState(key: key, sourceID: "codex.account-usage.v1", lastGood: reading, outcome: .reported, attemptedAt: now),
                             reading: reading, allowance: allowance, isStale: false)
    return ProviderModel(provider: .codex, phase: .ready, allowances: [item], values: [], series: [], sources: [],
                         scopes: [UsageScope(id: scope, kind: .account, label: "Account")])
}

private final class FakeLoginItems: LoginItemService {
    var status: SMAppService.Status = .notRegistered
    let afterRegister: SMAppService.Status
    let refuses: Bool

    init(afterRegister: SMAppService.Status, refuses: Bool = false) { self.afterRegister = afterRegister; self.refuses = refuses }

    func register() throws {
        if refuses { throw CocoaError(.featureUnsupported) }
        status = afterRegister
    }

    func unregister() throws { status = .notRegistered }
}

private func instance(_ path: String, name: String = "Codex", enabled: Bool = true,
                      availability: AccountAvailability = .present, kind: AccountKind) throws -> Account {
    let home = try AccountHome(path: path)
    return Account(id: AccountID(provider: .codex, home: home), provider: .codex, home: home, displayName: name,
                   enabled: enabled, order: 0, origins: [.registeredHome], availability: availability, kind: kind,
                   accountConnectionID: CLIUsageSupport.connection(provider: .codex, home: home.url, local: false).id,
                   localConnectionID: CLIUsageSupport.connection(provider: .codex, home: home.url, local: true).id, localSnapshot: nil,
                   isDefault: name == "Codex")
}

/// The one home's row, as the overview and the screen read it
private func home(_ instance: Account) throws -> ProviderAccount {
    try #require(ProviderAccounts([instance], snapshots: []).account(id: instance.id))
}

private func account(_ instance: Account, scope: String, plan: String) -> ProviderSnapshot {
    ProviderSnapshot(connection: ProviderConnection(id: instance.accountConnectionID, provider: .codex, title: "Codex", plan: CodexUsageSource.plan(plan)),
                     scopes: [UsageScope(id: scope, kind: .account, label: "Account")], metrics: [], series: [], sources: [])
}
