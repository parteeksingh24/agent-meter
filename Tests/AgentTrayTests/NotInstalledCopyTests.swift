import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// A CLI the app can't find is a tool you may not use, so it reads in gray and the detail says how to install it
@Suite("Not installed copy")
struct NotInstalledCopyTests {
    @Test("The row says what tracking needs, then that the CLI isn't installed, never in error red; the detail says what it looked for")
    func rowCaption() {
        #expect(ProviderRow.failureOptions(.notInstalled) == ["Install the CLI to track", "CLI not installed"])
        #expect(ProviderRow.failureOptions(.outdated) == ["CLI needs an update"])
        #expect(SourceFailure.notInstalled.status == "CLI not installed")
        #expect(SourceFailure.outdated.status == "CLI needs an update")
        #expect(!SourceFailure.notInstalled.needsUser)
        #expect(SourceFailure.notInstalled.advice(for: .claude).plain.hasPrefix("Limits come from claude, the Claude Code CLI."))
    }

    @Test("With no tabs, a missing or outdated CLI's detail still offers its step", arguments: [
        (MeterProvider.antigravity, SourceFailure.outdated), (.antigravity, .notInstalled), (.claude, .notInstalled),
    ])
    @MainActor
    func stepWithoutTabs(provider: MeterProvider, failure: SourceFailure) throws {
        let model = ProviderModel(provider: provider, phase: .failed(failure), allowances: [], values: [], series: [], sources: [], scopes: [])
        let store = UsageStore(database: try UsageDatabase(), sources: [])
        #expect(DetailView.shape(model) == nil)
        #expect(UnavailableState.shown(model) == .recovery(failure))
        let step: AccountRecovery.Copy.Action = failure == .outdated
            ? .command("agy update", terminal: store.terminal) : .installGuide(provider.installGuide)
        #expect(AccountRecovery.copy(model, failure: failure, store: store).action == step)
    }

    @Test("A missing CLI says what the limits come from and where Agent Meter looked, and links the vendor's install guide by its host, whether or not the CLI signs in here", arguments: [
        (MeterProvider.claude, "claude", "the Claude Code CLI", "https://code.claude.com/docs/en/quickstart", "Opens code.claude.com"),
        (.codex, "codex", "the Codex CLI", "https://learn.chatgpt.com/docs/codex/cli", "Opens learn.chatgpt.com"),
        (.grok, "grok", "the Grok CLI", "https://docs.grok.com/build/overview", "Opens docs.grok.com"),
        (.antigravity, "agy", "the Antigravity CLI", "https://antigravity.google/docs/getting-started/?tab=cli", "Opens antigravity.google"),
    ])
    func missingCLI(provider: MeterProvider, executable: String, cli: String, guide: String, caption: String) throws {
        let page = try #require(URL(string: guide))
        let signIn: SignInMethod? = switch provider {
        case .claude: ClaudeUsageSource().signInMethod
        case .codex: CodexUsageSource().signInMethod
        case .grok: GrokUsageSource().signInMethod
        case .antigravity: AntigravityUsageSource().signInMethod
        }
        let sentence: Prose = "Limits come from \(code: executable), \(cli). Agent Meter didn’t find it on your shell’s PATH or in the usual install folders."
        for method in [signIn, nil] {
            #expect(AccountRecovery.copy(provider: provider, failure: .notInstalled, signIn: nil, method: method, hasLocalHistory: false)
                    == .init(title: "CLI not installed", detail: sentence, isError: false, action: .installGuide(page)))
            #expect(AccountRecovery.copy(provider: provider, failure: .notInstalled, signIn: nil, method: method, hasLocalHistory: true).detail
                    == sentence + " Token history on this Mac keeps updating.")
        }
        #expect(AccountRecovery.opens(page) == caption)
    }

    @Test("An outdated Antigravity CLI names the version that reads limits and offers its update command for the terminal you use",
          arguments: [TerminalApp.terminal, .warp, .ghostty])
    func outdatedCLI(terminal: TerminalApp) {
        #expect(AccountRecovery.copy(provider: .antigravity, failure: .outdated, signIn: nil, method: nil, hasLocalHistory: false,
                                     terminal: terminal, retrying: false)
                == .init(title: "CLI needs an update", detail: "Limits need Antigravity CLI \(code: "1.5.22") or later.", isError: false,
                         action: .command("agy update", terminal: terminal)))
    }

    @Test("The command's caption and Copy's VoiceOver hint name the terminal, and Copy's label names the command")
    func commandWords() {
        #expect([TerminalApp.terminal, .warp, .ghostty].map(CommandRow.caption)
                == ["Run in Terminal, then refresh", "Run in Warp, then refresh", "Run in Ghostty, then refresh"])
        #expect([TerminalApp.terminal, .warp, .ghostty].map(CommandRow.hint)
                == ["Run it in Terminal, then refresh", "Run it in Warp, then refresh", "Run it in Ghostty, then refresh"])
        #expect(CommandRow.label("agy update") == "Copy agy update")
    }

    @Test("A CLI that was found but won't launch is unavailable, never not installed")
    func launchFailure() async {
        await #expect(throws: SourceFailure.unavailable) {
            try await CLIUsageSupport.sanitized { () async throws -> Void in throw ProcessRunnerError.couldNotLaunch("") }
        }
    }
}
