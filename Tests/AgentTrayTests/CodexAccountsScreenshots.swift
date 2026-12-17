import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// Renders the real panel on Additional accounts over a temporary HOME and the fixture `codex`, into PNGs in
/// `AGENT_TRAY_SCREENSHOTS`
@Suite("Add account screenshots", .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] != nil))
@MainActor
struct CodexAccountsScreenshots {
    private let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] ?? "/tmp")

    @Test("Before adding, waiting for the browser, and after cancelling")
    func cancelFlow() async throws {
        let (fixture, store) = try await signedInMain(login: EmptyCodexHome.printsPageThenWaits)
        defer { fixture.remove() }
        let window = host(store)
        try await wait { store.accounts[.codex]?.rows.isEmpty == true }
        try await capture(window, "1-before-adding")
        store.addAccount(.codex)
        try await wait {
            guard case .signingIn(let id) = store.adds[.codex], case .waiting(_?, _) = store.signIns[.account(.codex, id)] else { return false }
            return true
        }
        try await capture(window, "2-waiting-for-sign-in")
        window.appearance = NSAppearance(named: .darkAqua)
        try await capture(window, "2-waiting-for-sign-in-dark")
        window.appearance = NSAppearance(named: .aqua)
        if case .signingIn(let id) = store.adds[.codex] { store.cancelSignIn(.account(.codex, id)) }
        try await wait { store.adds[.codex] == .discarded(.cancelled) }
        try await capture(window, "3-after-cancelling")
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(".codex-2").path))
        await store.sampler.stop()
    }

    @Test("A sign-in to the account already shown lists as its duplicate")
    func duplicateFlow() async throws {
        let (fixture, store) = try await signedInMain(login: EmptyCodexHome.signsIn)
        defer { fixture.remove() }
        let window = host(store)
        store.addAccount(.codex)
        try await wait { store.adds[.codex] == nil && store.accounts[.codex]?.rows.last?.account.sameAccountAs != nil }
        try await capture(window, "4-same-account")
        await store.sampler.stop()
    }

    @Test("A failed sign-in says no account was added")
    func failureFlow() async throws {
        let (fixture, store) = try await signedInMain(login: EmptyCodexHome.fails)
        defer { fixture.remove() }
        let window = host(store)
        store.addAccount(.codex)
        try await wait { store.adds[.codex] == .discarded(.failed(.failed)) }
        try await capture(window, "5-sign-in-failed")
        await store.sampler.stop()
    }

    /// The fixture with its default `~/.codex` shown and signed in, so the screen starts with no additional account
    private func signedInMain(login: String) async throws -> (EmptyCodexHome, UsageStore) {
        Self.registerFonts()
        let fixture = try EmptyCodexHome(login: login)
        let main = try AccountHome(url: fixture.root.appendingPathComponent(".codex"))
        try FileManager.default.createDirectory(at: main.url, withIntermediateDirectories: true)
        let signer = try EmptyCodexHome(); defer { signer.remove() }
        let process = Process()
        process.executableURL = signer.executable
        process.arguments = ["login"]
        process.environment = ["HOME": fixture.root.path, "CODEX_HOME": main.url.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        try AccountDocument().write(fixture.preferences)
        let store = try fixture.store()
        store.startOffline()
        let id = AccountID(provider: .codex, home: main)
        try await wait { store.accounts[.codex]?.account(id: id)?.plan != nil }
        return (fixture, store)
    }

    private func host(_ store: UsageStore) -> NSWindow {
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let root = PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: .accounts(from: .customize))
            .environment(\.accentChoice, .neon)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        return window
    }

    private func capture(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(600))
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appendingPathComponent("\(name).png"))
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    private static func registerFonts() {
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/AgentTray/Resources/Fonts")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: fonts.path)) ?? [] where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(name) as CFURL, .process, nil)
        }
    }
}
