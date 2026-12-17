import AgentTrayCore
import Foundation

/// One overview row: a provider, or one of its accounts when the account catalog lists them. Favorites, sign-ins,
/// and the detail screen key on it
enum RowID: Hashable {
    case provider(MeterProvider)
    case account(MeterProvider, AccountID)

    var provider: MeterProvider {
        switch self {
        case .provider(let provider), .account(let provider, _): provider
        }
    }

    /// How a saved favorite names it: `claude`, or the provider, a colon, and the account's id, as in `codex:<id>`
    var storageKey: String {
        switch self {
        case .provider(let provider): provider.rawValue
        case .account(let provider, let id): provider.rawValue + ":" + id.rawValue
        }
    }

    init?(storageKey: String) {
        if let provider = MeterProvider(rawValue: storageKey) {
            self = .provider(provider)
            return
        }
        let parts = storageKey.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let provider = MeterProvider(rawValue: String(parts[0])),
              let id = AccountID(rawValue: String(parts[1])) else { return nil }
        self = .account(provider, id)
    }
}

/// A home as the overview and the accounts screen list it. Each home keeps its own sign-in, though two homes can
/// keep the same one. API-provider homes are not accounts: Codex reads limits from the home's ChatGPT sign-in whichever
/// provider is selected
struct ProviderAccount: Identifiable, Equatable {
    let instance: Account
    /// The `HOME` the tool's CLI sees, which `path` abbreviates to `~`
    var userHome = FileManager.default.homeDirectoryForCurrentUser
    let plan: Plan?
    /// The earlier account's name, when this home proved the same sign-in. It stays hidden so the account counts once
    let sameAccountAs: String?

    var id: AccountID { instance.id }
    var isShown: Bool { instance.enabled && sameAccountAs == nil }

    /// The user's name for the home. The catalog names the selected home after the provider, which the row already
    /// shows, and other homes "Codex · <folder>"
    var name: String? {
        let name = instance.displayName, provider = instance.provider.displayName
        if name == provider { return nil }
        return name.hasPrefix(provider + " · ") ? String(name.dropFirst((provider + " · ").count)) : name
    }

    /// The name inside the provider's own context, the accounts screen and a detail's Accounts row: the user's name,
    /// or "Default" for the unnamed default home. The overview reads "Codex" and the account's name, so with the
    /// provider already said, the default home has no name left but this one
    var displayName: String { name ?? "Default" }

    /// The name to save when an edit that opened on `displayName` ends on `draft`, or nil when nothing changes.
    /// An empty name saves as empty, which restores the default
    func rename(to draft: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == displayName ? nil : trimmed
    }

    /// The show switch's tooltip. A held switch says what holds it
    func showHelp(isPinned: Bool) -> String {
        if let sameAccountAs { return "Same account as \(sameAccountAs), so it stays hidden." }
        if isPinned { return "Featured limit is pinned to this account, so it stays shown." }
        return "Show in panel"
    }

    /// Whether a switch click asking for `shown` has landed in this saved account: the catalog saved it, or the save
    /// failed and the list kept the old value. A save for an earlier click lands first and doesn't count
    func settles(_ shown: Bool, failed: Bool) -> Bool { failed || instance.enabled == shown }

    /// Under the rows while Featured limit is pinned to this account, which holds its switch on
    var pinnedNote: String {
        "Featured limit is pinned to the \(displayName) account, so it stays shown. Choose another featured limit to hide it."
    }

    /// "~/.codex", the home as you would type it in a shell whose `HOME` the tool's CLI also sees
    var path: String {
        let path = instance.home.url.path, home = userHome.standardizedFileURL.path
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// The plan or state, then the home: "ChatGPT Plus · ~/.codex"
    struct Caption: Equatable {
        let status: String?
        let path: String
        let isError: Bool

        var text: String { [status, path].compactMap { $0 }.joined(separator: " · ") }
    }

    /// "ChatGPT Plus · ~/.codex". Never an email or an account id. A hidden home isn't collected, so its sign-in is
    /// unknown and it shows its home alone, unless its folder is gone
    var caption: Caption {
        if let sameAccountAs { return Caption(status: "Same account as \(sameAccountAs)", path: path, isError: false) }
        guard instance.enabled else {
            return instance.availability == .missing ? Caption(status: "Folder not found", path: path, isError: true)
                : Caption(status: nil, path: path, isError: false)
        }
        switch instance.kind {
        case .quota(.signedOut): return Caption(status: "Signed out", path: path, isError: true)
        case .unresolved(.homeMissing): return Caption(status: "Folder not found", path: path, isError: true)
        // A plan with no known name still tells a ChatGPT home from an API one. Other tools have no API homes
        case .quota: return Caption(status: plan?.name ?? (instance.provider == .codex ? "ChatGPT" : nil), path: path, isError: false)
        default: return Caption(status: nil, path: path, isError: false)
        }
    }

    /// The caption while the home's browser sign-in waits: the wait in place of the plan or state, then the home
    var waitingCaption: Caption { Caption(status: "Waiting for sign-in…", path: path, isError: false) }

    /// The caption of a new account once its sign-in finished, while the app reads who signed in
    var checkingCaption: Caption { Caption(status: "Checking account…", path: path, isError: false) }

    /// The caption while a cancel has not settled. Same shape as checking, so the row does not read as a check
    var cancellingCaption: Caption { Caption(status: "Cancelling…", path: path, isError: false) }

    /// The caption the row shows. A cancel in progress wins, including over checking, so it never reads as a check
    func rowCaption(cancelling: Bool, waiting: Bool, checking: Bool) -> Caption {
        if cancelling { return cancellingCaption }
        if waiting { return waitingCaption }
        if checking { return checkingCaption }
        return caption
    }

    /// Signed out as its own collection last read it. A hidden home isn't collected, so it never counts
    var isSignedOut: Bool { isShown && instance.kind == .quota(.signedOut) }
}

/// One tool's accounts as the catalog lists them, read once per catalog change. An account is a sign-in, and a home is the folder
/// that keeps it: two homes that prove the same sign-in are one account, so a duplicate is listed to be removed yet never
/// counts as an account or as hidden. The homes stay private, and `rows` counts folders for the screen, so ask
/// `customizeCount` or `detailSummary` for how many accounts there are
struct ProviderAccounts: Equatable {
    /// The catalog's homes in its order, without API-provider homes
    private let homes: [ProviderAccount]

    /// A home proving the same account as an earlier enabled one is marked and hidden. Only an enabled home is
    /// collected, so only it can prove its account, and a hidden home always counts as its own. A home proves its
    /// account by the login its read names, else by its account scope
    init(_ instances: [Account], snapshots: [ProviderSnapshot], home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let accounts = Dictionary(snapshots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let proven = { (instance: Account) -> String? in
            guard instance.enabled, let snapshot = accounts[instance.accountConnectionID] else { return nil }
            return snapshot.connection.login ?? snapshot.scopes.first(where: { $0.kind == .account })?.id
        }
        // Only the home that owns an account collects it, so only that home's binding keeps the plan its read names
        var plans: [String: Plan] = [:]
        for instance in instances {
            if let scope = proven(instance), plans[scope] == nil { plans[scope] = accounts[instance.accountConnectionID]?.connection.plan }
        }
        var owners: [String: String] = [:]
        homes = instances.compactMap { instance in
            if case .api = instance.kind { return nil }
            let first = ProviderAccount(instance: instance, userHome: home, plan: accounts[instance.accountConnectionID]?.connection.plan,
                                        sameAccountAs: nil)
            guard let scope = proven(instance) else { return first }
            let plan = first.plan ?? plans[scope]
            if let owner = owners[scope] { return ProviderAccount(instance: instance, userHome: home, plan: plan, sameAccountAs: owner) }
            owners[scope] = first.displayName
            return ProviderAccount(instance: instance, userHome: home, plan: plan, sameAccountAs: nil)
        }
    }

    /// The overview's rows: each shown account once, in catalog order
    var overviewRows: [RowID] { homes.filter(\.isShown).map { .account($0.instance.provider, $0.id) } }

    func account(id: AccountID) -> ProviderAccount? { homes.first { $0.id == id } }

    /// The home the tool reads without being pointed elsewhere
    var defaultAccount: ProviderAccount? { homes.first { $0.instance.isDefault } }

    /// The row a provider-wide key, such as a favorite saved before the tool had accounts, stands for: the default
    /// account's while it shows, else the first shown. Nil with nothing shown
    var defaultRow: RowID? {
        guard let account = defaultAccount, account.isShown else { return overviewRows.first }
        return .account(account.instance.provider, account.id)
    }

    /// One home on the accounts screen, with its place among the others
    struct Row: Identifiable {
        let account: ProviderAccount
        /// Nil for a lone row, which neither drags nor offers moves
        let position: Position?

        var id: AccountID { account.id }
    }

    struct Position {
        let isFirst: Bool
        let isLast: Bool
    }

    /// The accounts screen's rows, every home including duplicates, which stay listed so they can be removed. Empty with
    /// no home or one shown home, since the main account is not an additional one
    var rows: [Row] {
        guard extent != .none else { return [] }
        return homes.indices.map { index in
            Row(account: homes[index], position: homes.count > 1
                ? Position(isFirst: index == 0, isLast: index == homes.count - 1) : nil)
        }
    }

    /// Customize's card: "None" with no row to manage, "Hidden" for a lone switched-off home, "3 accounts" when every
    /// account shows, or "2 of 3 shown"
    var customizeCount: String {
        switch extent {
        case .none: return "None"
        case .hiddenOne: return "Hidden"
        case .several:
            let shown = accounts.count(where: \.isShown)
            if shown < accounts.count { return "\(shown) of \(accounts.count) shown" }
            return shown == 1 ? "1 account" : "\(shown) accounts"
        }
    }

    /// The detail's Accounts row: "Add another" with one home, else the shown accounts and how many are hidden,
    /// "Personal, Client Work · 1 hidden". The unnamed default home reads "Default", as the accounts screen names it
    var detailSummary: String {
        guard extent == .several else { return "Add another" }
        let shown = accounts.filter(\.isShown).map(\.displayName).joined(separator: ", ")
        let hidden = accounts.count(where: { !$0.isShown })
        guard hidden > 0 else { return shown }
        return shown.isEmpty ? "\(hidden) hidden" : "\(shown) · \(hidden) hidden"
    }

    /// The name "Add account…" gives the account it makes, never its folder's: "Account" and the number it lists at,
    /// "Account 2" beside the main account, or the next number no listed account is already named
    var newAccountName: String {
        let taken = Set(homes.map { $0.displayName.lowercased() })
        var number = homes.count + 1
        while taken.contains("account \(number)") { number += 1 }
        return "Account \(number)"
    }

    /// The order after moving a home by an offset, held at the ends, or nil when nothing moves
    func order(moving id: AccountID, by offset: Int) -> [AccountID]? {
        guard let from = homes.firstIndex(where: { $0.id == id }) else { return nil }
        return order(from: from, to: min(max(from + offset, 0), homes.count - 1))
    }

    /// The order after dropping a home on another: it lands in the target's place, or nil when nothing moves
    func order(dropping id: AccountID, on target: AccountID) -> [AccountID]? {
        guard let from = homes.firstIndex(where: { $0.id == id }), let to = homes.firstIndex(where: { $0.id == target }) else {
            return nil
        }
        return order(from: from, to: to)
    }

    private func order(from: Int, to: Int) -> [AccountID]? {
        guard from != to else { return nil }
        var ids = homes.map(\.id)
        ids.insert(ids.remove(at: from), at: to)
        return ids
    }

    /// Each account once: a duplicate home is its owner's
    private var accounts: [ProviderAccount] { homes.filter { $0.sameAccountAs == nil } }

    /// What the homes add to the main account, which the screen and Customize's card show
    private enum Extent {
        /// No row to manage: no home, or one home that shows. The main account is not an additional one
        case none
        /// One home, switched off. It stays listed so it can be switched back on
        case hiddenOne
        case several
    }

    private var extent: Extent {
        switch homes.count {
        case 0: .none
        case 1: homes[0].isShown ? .none : .hiddenOne
        default: .several
        }
    }
}

extension AccountKind {
    /// The failure the home's account source last reported, if it has one
    var failure: SourceFailure? {
        switch self {
        case .quota(.failure(let failure, _)), .unresolved(.configuration(let failure)): failure
        case .quota(.signedOut): .signedOut
        default: nil
        }
    }
}
