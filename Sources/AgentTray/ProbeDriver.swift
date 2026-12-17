import AgentTrayCore
import AppKit
import Combine

/// Debug only, inert unless `AGENT_TRAY_PROBE` is set at launch: no offscreen harness reproduces the live
/// menu-bar window, so this drives the real one. The value is a comma list of steps: `overview`, `customize`,
/// `accounts` (opened from Customize), a provider (`claude`) or account (`codex:<account id>`) for its
/// detail, or a tab (`limits`, `tokens`, `cost`). The driver clicks the app's own status item
/// in-process (no input events; SwiftUI may activate the app as a real click does), prints the panel's window number,
/// applies one step every 700 ms, logging CLOCK_UPTIME_RAW nanoseconds and the window height on stdout, then closes
/// the panel and quits. If the system dismisses the panel because the user is working in another app, it stops early.
/// Example: `AGENT_TRAY_PROBE=claude,tokens,cost,limits,overview "Agent Meter.app/Contents/MacOS/AgentMeter"`
enum ProbeStep {
    case route(PanelView.Route)
    case tab(DetailView.Tab)

    init?(_ token: Substring) {
        switch token {
        case "overview": self = .route(.overview)
        case "customize": self = .route(.customize)
        case "accounts": self = .route(.accounts(from: .customize))
        case "limits": self = .tab(.limits)
        case "tokens": self = .tab(.tokens)
        case "cost": self = .tab(.cost)
        default:
            guard let row = RowID(storageKey: String(token)) else { return nil }
            self = .route(.detail(row))
        }
    }
}

@MainActor
enum ProbeDriver {
    static let script: [(String, ProbeStep)]? = ProcessInfo.processInfo.environment["AGENT_TRAY_PROBE"].map {
        $0.split(separator: ",").map { token in
            guard let step = ProbeStep(token) else { fatalError("AGENT_TRAY_PROBE: unknown step \(token)") }
            return (String(token), step)
        }
    }
    /// Never emits without the variable
    static let steps = PassthroughSubject<ProbeStep, Never>()

    static func startIfRequested() {
        guard let script else { return }
        Task { @MainActor in
            // Open as soon as the status item sits in the menu bar, as early as a person could click it
            var button: NSStatusBarButton?
            for _ in 0..<100 where button == nil {
                try await Task.sleep(for: .milliseconds(20))
                button = statusButton().flatMap { ($0.window?.frame.minX ?? 0) > 0 ? $0 : nil }
            }
            guard let button else { log("error no status button"); exit(1) }
            button.performClick(nil)
            var found: NSWindow?
            for _ in 0..<20 where found == nil {
                try await Task.sleep(for: .milliseconds(100))
                found = panelWindow()
            }
            guard let panel = found else { log("error no panel window"); exit(1) }
            log("window \(panel.windowNumber) height \(panel.frame.height) active \(NSApp.isActive)")
            // The recorder starts once it reads the window number
            try await Task.sleep(for: .seconds(1.8))
            log("settled start height \(panel.frame.height)")
            for (label, step) in script {
                // When the user works in another app, the system keeps this app inactive and SwiftUI orders the panel
                // out; stop rather than steal focus back
                guard panel.isVisible else { log("dismissed"); break }
                log("step \(label) height \(panel.frame.height)")
                steps.send(step)
                try await Task.sleep(for: .milliseconds(700))
                log("settled \(label) height \(panel.frame.height)")
            }
            panel.orderOut(nil)
            log("done visible \(panel.isVisible)")
            NSApp.terminate(nil)
        }
    }

    private static func statusButton() -> NSStatusBarButton? {
        func find(_ view: NSView) -> NSStatusBarButton? {
            if let button = view as? NSStatusBarButton { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return NSApp.windows.lazy
            .filter { String(describing: type(of: $0)).contains("StatusBarWindow") }
            .compactMap { $0.contentView.flatMap(find) }
            .first
    }

    private static func panelWindow() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && !String(describing: type(of: $0)).contains("StatusBarWindow") }
    }

    private static func log(_ message: String) {
        print("probe \(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) \(message)")
        fflush(stdout)
    }
}
