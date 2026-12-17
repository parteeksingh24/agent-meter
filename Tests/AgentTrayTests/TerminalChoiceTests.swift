import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

@Suite("Terminal choice")
@MainActor
struct TerminalChoiceTests {
    @Test("Your installed choice wins, else the one known terminal running, else Terminal",
          arguments: [
            (nil, [], [], TerminalApp.terminal),
            (nil, [.ghostty], [.ghostty], .ghostty),
            (nil, [.ghostty, .warp], [.ghostty], .ghostty),
            (nil, [.ghostty, .iTerm], [.ghostty, .iTerm], .terminal),
            (.iTerm, [.iTerm, .ghostty], [.ghostty], .iTerm),
            (.terminal, [.ghostty], [.ghostty], .terminal),
            (.warp, [.ghostty], [.ghostty], .ghostty),
            (.warp, [], [], .terminal),
          ] as [(TerminalApp?, Set<TerminalApp>, Set<TerminalApp>, TerminalApp)])
    func resolution(saved: TerminalApp?, installed: Set<TerminalApp>, running: Set<TerminalApp>, expected: TerminalApp) {
        #expect(TerminalApp.resolve(saved: saved, installed: installed.union([.terminal]), running: running) == expected)
    }

    @Test("The known terminals go by their bundle identifiers and names")
    func knownTerminals() {
        #expect(TerminalApp.allCases.map(\.bundleIdentifier)
                == ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable"])
        #expect(TerminalApp.allCases.map(\.displayName) == ["Terminal", "iTerm", "Ghostty", "Warp"])
    }

    @Test("A saved terminal is read by the next launch, and recovery copy names it")
    func savedChoiceIsNamed() throws {
        let domain = "terminal-choice-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        TerminalChoice(defaults: defaults).saved = .terminal
        let store = UsageStore(database: try UsageDatabase(), sources: [], terminalDefaults: defaults)
        #expect(store.terminal == .terminal)
        let cancelled = AccountRecovery.copy(provider: .codex, failure: .signedOut, signIn: .cancelled, method: CodexUsageSource().signInMethod,
                                             hasLocalHistory: false, terminal: .warp)
        #expect(cancelled.detail == "Sign-in was cancelled. To sign in from Warp, run \(code: "codex login"), then refresh.")
    }
}
