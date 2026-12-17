import AppKit

/// A terminal app a sign-in command goes to. The app copies the command and opens the terminal, and you paste and run
/// it yourself: typing it in would need Automation or Accessibility permission, and a `.command` file would run it
enum TerminalApp: String, CaseIterable, Sendable {
    case terminal = "com.apple.Terminal"
    case iTerm = "com.googlecode.iterm2"
    case ghostty = "com.mitchellh.ghostty"
    case warp = "dev.warp.Warp-Stable"

    var bundleIdentifier: String { rawValue }

    var displayName: String {
        switch self {
        case .terminal: "Terminal"
        case .iTerm: "iTerm"
        case .ghostty: "Ghostty"
        case .warp: "Warp"
        }
    }

    /// Your choice while it is installed, else the one known terminal running, else Terminal, which every Mac has. Two
    /// running terminals leave nothing to go on, so Terminal it is
    static func resolve(saved: TerminalApp?, installed: Set<TerminalApp>, running: Set<TerminalApp>) -> TerminalApp {
        if let saved, installed.contains(saved) { return saved }
        if running.count == 1, let only = running.first { return only }
        return .terminal
    }
}

/// The terminal you chose, kept in the app's defaults, and the known terminals on this Mac
struct TerminalChoice {
    private static let key = "AgentTray.terminal"
    let defaults: UserDefaults

    var saved: TerminalApp? {
        get { defaults.string(forKey: Self.key).flatMap(TerminalApp.init) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: Self.key) }
    }

    /// The known terminals this Mac has, in the order a menu lists them. Terminal ships with macOS
    var installed: [TerminalApp] {
        TerminalApp.allCases.filter { $0 == .terminal || NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleIdentifier) != nil }
    }

    var running: Set<TerminalApp> {
        Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier.flatMap(TerminalApp.init) })
    }

    var resolved: TerminalApp { .resolve(saved: saved, installed: Set(installed), running: running) }
}
