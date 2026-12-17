import AgentTrayCore
import Foundation

/// An "Add account…", from the folder it makes to the end of that folder's first sign-in. Each tool runs one at a time
enum AccountAdd: Equatable {
    /// Making the folder and listing it. No row shows it yet
    case creating
    /// The new account's browser sign-in runs, and its row waits with Cancel, then checks who signed in
    case signingIn(AccountID)
    /// The add ended without an account, so the folder, its name, and its row are gone. A kept account leaves no state
    case discarded(Discard)

    /// Why an add kept no account
    enum Discard: Equatable {
        /// You cancelled before the CLI saved a login
        case cancelled
        case failed(UsageStore.SignInFailure)
    }

    var isRunning: Bool {
        switch self {
        case .creating, .signingIn: true
        case .discarded: false
        }
    }

    /// Whether the add ended without an account, so its notice is an error
    var isDiscarded: Bool {
        if case .discarded = self { true } else { false }
    }

    /// What the screen says when the tool's add ended without an account. A cancel says nothing, since you chose it
    func notice(for provider: MeterProvider) -> String? {
        guard case .discarded(let discard) = self else { return nil }
        let name = provider.displayName
        return switch discard {
        case .cancelled: nil
        // Only Antigravity's CLI can be too old to sign in, and it adds no accounts
        case .failed(.failed), .failed(.otherLogin), .failed(.needsUpdate): "\(name) couldn’t finish signing in, so no account was added. Try again."
        case .failed(.codeDidNotWork): "\(name) didn’t take that code, so no account was added. Try again."
        case .failed(.timedOut): "Sign-in timed out before the browser finished, so no account was added. Try again."
        case .failed(.stillSignedOut): "\(name) finished, but still reports no sign-in, so no account was added. Try again."
        case .failed(.notInstalled): "\(name) wasn’t found, so no account was added. Install it, then try again."
        }
    }

    /// Why a tool's "Add account…" is off
    enum Block: Equatable {
        /// The tool's last add still runs
        case adding
        /// Another sign-in of an exclusive tool waits, and a new one would end it
        case signInWaiting
        /// The tool's CLI isn't installed, so nothing could sign in
        case notInstalled
        /// The app started with this variable, which points every home of the tool at one login
        case sharedLogin(String)

        func reason(for provider: MeterProvider) -> String {
            let name = provider.displayName
            return switch self {
            case .adding: "An account is still being added. Finish or cancel its sign-in first."
            case .signInWaiting: AccountRecovery.heldBack(provider)
            case .notInstalled: "Install \(name) to add an account."
            case .sharedLogin(let variable): "\(variable) is set, so a new folder would use the same login. Quit Agent Meter and open it without that variable."
            }
        }

        /// What the tool's group says under its header while this holds Add back. A running add or a waiting sign-in
        /// shows its own waiting row instead
        func guidance(for provider: MeterProvider) -> String? {
            switch self {
            case .adding, .signInWaiting: nil
            case .notInstalled: "\(provider.displayName) wasn’t found. Install it, then try again."
            case .sharedLogin: reason(for: provider)
            }
        }
    }
}

/// The folders "Add account…" makes beside a tool's default one, such as `~/.claude-2`. Only a folder this app made in
/// this session is ever deleted, and the caller holds that folder's URL from `create` on. It goes only without a login
enum AccountFolder {
    /// Makes `<prefix>2`, or the next number whose path holds nothing at all, not even a dangling link, and that `listed`
    /// doesn't name, with mode 0700. A listed folder that was deleted keeps its entry, so making it again would sign in
    /// to a home that entry already describes. An exclusive `mkdir` decides, so a folder that appears meanwhile is
    /// skipped, never reused
    static func create(in home: URL, prefix: String, skipping listed: Set<AccountHome>) throws -> URL {
        for number in 2... {
            let folder = home.appendingPathComponent("\(prefix)\(number)", isDirectory: true)
            if listed.contains(try AccountHome(url: folder)) { continue }
            if mkdir(folder.path, 0o700) == 0 { return folder }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw POSIXError(.EEXIST)
    }

    /// Whether the folder holds nothing at all, so a sign-in that clears a login has none to clear
    static func isEmpty(_ folder: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true
    }

    /// Deletes a folder "Add account…" made, with whatever the CLI wrote there, such as `log/` and `tmp/`, unless its
    /// `login` file arrived meanwhile. Only a login kept in a file is caught here: the caller asks the CLI about one
    /// kept elsewhere before it calls this. A folder already gone is fine
    static func discard(_ folder: URL, login: LoginCheck) throws {
        guard !login.onDisk(in: folder) else { return }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}
