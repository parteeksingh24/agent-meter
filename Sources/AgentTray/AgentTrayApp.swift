import AgentTrayCore
import AppKit
import Combine
import SwiftUI

@main
struct AgentTrayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            RootView(app: delegate.app)
        } label: {
            MenuBarLabel(app: delegate.app)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Owns the app lifecycle so sampling starts at launch, not when the panel first opens
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor lazy var app = AppModel()

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        app.start()
        ProbeDriver.startIfRequested()
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        app.store?.replyToTermination(of: sender) ?? .terminateNow
    }
}

/// The one runtime for the process: the usage store, or the reason it could not open
@MainActor
final class AppModel: ObservableObject {
    enum Launch {
        case running(UsageStore)
        case failed(String)
    }

    let launch: Launch
    let preferences: Preferences
    let openAtLogin = OpenAtLogin()
    /// Charts' last-loaded history for this process; see `HistoryCache`
    let historyCache = HistoryCache()
    private var wakeObserver: NSObjectProtocol?
    private var favoriteSeeding: AnyCancellable?
    private var accountFavorites: AnyCancellable?
    private var serviceStatus: AnyCancellable?

    init() {
        do {
            launch = .running(try UsageStore.production())
        } catch {
            launch = .failed(error.localizedDescription)
        }
        preferences = Preferences()
    }

    var store: UsageStore? {
        if case .running(let store) = launch { return store }
        return nil
    }

    func start() {
        preferences.applyAppearance()
        guard let store else { return }
        serviceStatus = preferences.applyServiceStatus(to: store)
        store.start()
        favoriteSeeding = preferences.seedFavorite(after: store)
        accountFavorites = preferences.adoptAccounts(from: store)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak store] _ in
            MainActor.assumeIsolated { store?.refreshAfterWake() }
        }
    }
}

/// Picks the panel or the honest failure screen. No mock providers stand in for a missing database
struct RootView: View {
    @ObservedObject var app: AppModel

    var body: some View {
        Group {
            switch app.launch {
            case .running(let store):
                PanelView(store: store, preferences: app.preferences, openAtLogin: app.openAtLogin)
            case .failed(let reason):
                LaunchFailureView(reason: reason)
            }
        }
        .modifier(ThemeEnvironment(preferences: app.preferences))
        .environment(\.historyCache, app.historyCache)
    }
}

/// Applies accent and appearance at the app boundary, once
struct ThemeEnvironment: ViewModifier {
    @ObservedObject var preferences: Preferences

    func body(content: Content) -> some View {
        content
            .environment(\.accentChoice, preferences.accent)
            .preferredColorScheme(preferences.appearance.colorScheme)
    }
}

struct LaunchFailureView: View {
    let reason: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text("Usage history can't open")
                .themeText(.heading)
                .foregroundStyle(Theme.Colors.neutral10)
                .accessibilityAddTraits(.isHeader)
            Text("Agent Meter stores readings in a local database and won't show providers without it. Nothing was collected.")
                .themeText(.body)
                .foregroundStyle(Theme.Colors.neutral8)
                .fixedSize(horizontal: false, vertical: true)
            Text(reason)
                .themeText(.dataCaption)
                .foregroundStyle(Theme.Colors.errorText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Quit Agent Meter") { NSApp.terminate(nil) }
                    .buttonStyle(.themeSecondary)
                    .keyboardShortcut("q")
            }
        }
        .padding(Theme.Spacing.m)
        .frame(width: Theme.Layout.popoverWidth, alignment: .leading)
        .background(Theme.Colors.neutral1)
    }
}
