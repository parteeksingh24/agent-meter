import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private final class ShowcaseWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}

/// Renders the synthetic 4-provider overview hero images (`overview-light.png` and `overview-dark.png`)
/// into `AGENT_TRAY_SCREENSHOTS` for README documentation.
@Suite("Showcase screenshots", .serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] != nil))
@MainActor
struct ShowcaseScreenshots {
    private let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] ?? "/tmp")

    @Test("Four healthy synthetic providers in light and dark mode")
    func overview() async throws {
        Self.registerFonts()

        var claude = ScriptedAccount(.claude, plan: Plan(code: "max_20x", name: "Claude Ultra"))
        claude.windows = [("allowance.five-hour", "5 hours", 300, 38), ("allowance.weekly", "Weekly", 10_080, 24)]
        claude.resets = ["allowance.five-hour": 9_030.0, "allowance.weekly": 4.0 * 86_400 + 30.0]

        var codex = ScriptedAccount(.codex, plan: CodexUsageSource.plan("pro"))
        codex.windows = [("allowance.weekly", "Weekly", 10_080, 31)]
        codex.resets = ["allowance.weekly": 3.0 * 86_400 + 30.0]

        var grok = ScriptedAccount(.grok, plan: Plan(code: "SuperGrok", name: "SuperGrok", sharedPool: GrokUsageSource.unifiedPool))
        grok.windows = [("allowance.weekly", "Weekly", 10_080, 18)]
        grok.resets = ["allowance.weekly": 5.0 * 86_400 + 30.0]

        var antigravity = ScriptedAccount(.antigravity)
        antigravity.windows = [("allowance.five-hour", "5 hours", 300, 22), ("allowance.weekly", "Weekly", 10_080, 45)]
        antigravity.resets = ["allowance.five-hour": 10_830.0, "allowance.weekly": 3.0 * 86_400 + 30.0]

        let database = try UsageDatabase()
        let now = Date()
        let scope = UsageScope(id: "claude-scope", kind: .account, label: "Account")
        let binding = try await database.setActiveBinding(connection: claude.connection, scopes: [scope])
        let featuredKey = MetricKey(provider: .claude, scopeID: scope.id, metric: "allowance.five-hour")
        let resetsAt = now.addingTimeInterval(9_030.0)
        for step in 0..<15 {
            let fraction = Double(step) / 15.0
            let sampleTime = now.addingTimeInterval(-9_000 + Double(step) * 600)
            let used = (38.0 * pow(fraction, 1.4)).rounded()
            let allowance = try Allowance(usedPercent: used, resetsAt: resetsAt, windowMinutes: 300)
            let reading = MetricReading(key: featuredKey, label: "5 hours", value: .allowance(allowance), observedAt: sampleTime)
            let attempt = try await database.beginAttempt(binding: binding, sourceID: claude.sourceID, now: sampleTime)
            try await database.apply(attempt, updates: [.reported(reading)])
        }

        let sources: [any UsageSource] = [claude, codex, grok, antigravity]
        let terminalSuite = "showcase-terminal-\(UUID().uuidString)"
        let prefsSuite = "showcase-prefs-\(UUID().uuidString)"
        let terminal = try #require(UserDefaults(suiteName: terminalSuite))
        let defaults = try #require(UserDefaults(suiteName: prefsSuite))
        defer {
            terminal.removePersistentDomain(forName: terminalSuite)
            defaults.removePersistentDomain(forName: prefsSuite)
        }
        TerminalChoice(defaults: terminal).saved = .terminal

        let store = UsageStore(
            database: database,
            sources: sources,
            accountEnvironment: [:],
            accountProviders: [],
            serviceStatuses: WorstCaseScreenshots.statusMonitor([:]),
            export: nil,
            terminalDefaults: terminal,
            openURL: { _ in }
        )
        store.startOffline()
        do {
            for _ in 0..<500 where store.snapshots.count < sources.count || store.refreshing {
                try await Task.sleep(for: .milliseconds(20))
            }

            let preferences = Preferences(defaults: defaults)
            preferences.featured = .automatic

            try #require(store.rows.count == 4)
            try #require(store.rows.allSatisfy { ProviderModel.build($0, store: store).phase == .ready })
            try #require(preferences.featuredReading(store: store)?.provider == .claude)

            let panelShape = RoundedRectangle(cornerRadius: Theme.Radius.l, style: .continuous)
            let root = PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: .overview)
                .defaultAppStorage(defaults)
                .environment(\.accentChoice, .neon)
                .clipShape(panelShape)
                .overlay(panelShape.strokeBorder(Theme.Colors.edge, lineWidth: Theme.Border.s))
            let window = ShowcaseWindow(
                contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView = NSHostingView(rootView: root)

            window.appearance = NSAppearance(named: .aqua)
            try await capture(window, "overview-light")

            window.appearance = NSAppearance(named: .darkAqua)
            try await capture(window, "overview-dark")
        } catch {
            await store.sampler.stop()
            throw error
        }
        await store.sampler.stop()
    }

    private func capture(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(600))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }

    private static func registerFonts() {
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/AgentTray/Resources/Fonts")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: fonts.path)) ?? [] where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(name) as CFURL, .process, nil)
        }
    }
}
