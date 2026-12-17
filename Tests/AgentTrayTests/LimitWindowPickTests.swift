import AppKit
import os
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// Claude Code's 5-hour and weekly windows at whatever use the test sets, or neither while `listed` is false, with a day of
/// tokens so Tokens shows
private struct ChangingClaude: UsageSource {
    let connection = ProviderConnection(id: "claude-account", provider: .claude, title: "Claude Code", subtitle: "Account")
    let sourceID = "claude.scripted.v1"
    var reportsAllowances: Bool { true }
    let used: OSAllocatedUnfairLock<Use>
    static let scope = UsageScope(id: "claude-scope", kind: .account, label: "Account")

    struct Use {
        var fiveHour: Double
        var weekly: Double
        var listed = true
    }

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [Self.scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        let used = used.withLock { $0 }
        let windows = try [("allowance.five-hour", "5 hours", 300, used.fiveHour), ("allowance.weekly", "Weekly", 10_080, used.weekly)]
            .map { metric, label, minutes, percent in
                guard used.listed else { return MetricUpdate.unsupported(Self.key(metric)) }
                let allowance = try Allowance(usedPercent: percent, resetsAt: now.addingTimeInterval(Double(minutes) * 30), windowMinutes: minutes)
                return MetricUpdate.reported(MetricReading(key: Self.key(metric), label: label, value: .allowance(allowance), observedAt: now))
            }
        let tokens = SeriesDescriptor(key: SeriesKey(provider: .claude, scopeID: Self.scope.id, metric: .tokens(.inputOutputIncludingCache),
                                                     dataset: "local-transcripts", timeZoneID: "UTC"),
                                      scope: Self.scope, sourceID: sourceID, title: "Token usage")
        let midnight = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 86_400).rounded(.down) * 86_400)
        let day = try UsagePeriod(start: midnight.addingTimeInterval(-86_400), end: midnight, timeZoneID: "UTC")
        return SourceCollection(updates: windows, daily: [DailyBatch(series: tokens, records: [DailyRecord(period: day, value: 900, coverage: .partial)],
                                                                     scanComplete: true)])
    }

    static func key(_ metric: String) -> MetricKey { MetricKey(provider: .claude, scopeID: scope.id, metric: metric) }
}

private final class PanelWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// The real panel on Claude Code's detail, offscreen. A page is compared, pixel for pixel, with a reference page that the
/// featured block opened on a known window. The picker is clicked in-process, and tabs change through the probe's steps
@Suite("Limit window pick", .serialized)
@MainActor
struct LimitWindowPickTests {
    private let fiveHour = ChangingClaude.key("allowance.five-hour")
    private let weekly = ChangingClaude.key("allowance.weekly")
    /// The 5-hour segment's center, in points from the panel's top-left, on the page this fixture draws
    private let fiveHourSegment = NSPoint(x: 114, y: 108)

    @Test("A picked limit window stays picked after Tokens and back")
    func pickSurvivesTabs() async throws {
        let (store, _) = try await running(fiveHour: 30, weekly: 60)
        let page = host(store, route: .detail(.provider(.claude)))
        let onFiveHour = host(store, route: .detail(.provider(.claude), opening: .detail(scopeID: nil, metric: fiveHour)))
        let onWeekly = host(store, route: .detail(.provider(.claude), opening: .detail(scopeID: nil, metric: weekly)))
        #expect(try await shows(page, onWeekly), "the page opens on the tightest limit")

        try await click(page, at: fiveHourSegment)
        #expect(try await shows(page, onFiveHour), "the click picks 5-hour")

        ProbeDriver.steps.send(.tab(.tokens))
        _ = try await render(page)
        ProbeDriver.steps.send(.tab(.limits))
        #expect(try await shows(page, onFiveHour), "5-hour is still picked after Tokens and back")
        await store.sampler.stop()
    }

    @Test("An open page keeps its window when another window becomes the tightest")
    func openingHoldsWhenWindowsCross() async throws {
        let (store, used) = try await running(fiveHour: 30, weekly: 60)
        let page = host(store, route: .detail(.provider(.claude)))
        _ = try await render(page)

        used.withLock { $0.fiveHour = 80 }
        try await refresh(store)
        #expect(ProviderModel.build(.provider(.claude), store: store, now: Date()).leadAllowance?.id == fiveHour)

        let onWeekly = host(store, route: .detail(.provider(.claude), opening: .detail(scopeID: nil, metric: weekly)))
        #expect(try await shows(page, onWeekly), "the page stays on Weekly, the window it opened on")
        await store.sampler.stop()
    }

    @Test("A page whose windows all went away opens on the tightest limit when they return")
    func openingReturnsAfterWindowsLeave() async throws {
        let (store, used) = try await running(fiveHour: 30, weekly: 60)
        let page = host(store, route: .detail(.provider(.claude)))
        _ = try await render(page)

        used.withLock { $0.listed = false }
        try await refresh(store)
        _ = try await render(page)
        used.withLock { $0 = ChangingClaude.Use(fiveHour: 80, weekly: 60) }
        try await refresh(store)

        let onFiveHour = host(store, route: .detail(.provider(.claude), opening: .detail(scopeID: nil, metric: fiveHour)))
        #expect(try await shows(page, onFiveHour), "the page opens on 5-hour, now the tightest limit")
        await store.sampler.stop()
    }

    private func refresh(_ store: UsageStore) async throws {
        let revision = store.revision
        store.refresh()
        for _ in 0..<250 where store.revision == revision || store.refreshing { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func running(fiveHour: Double, weekly: Double) async throws
        -> (UsageStore, OSAllocatedUnfairLock<ChangingClaude.Use>) {
        let used = OSAllocatedUnfairLock(initialState: ChangingClaude.Use(fiveHour: fiveHour, weekly: weekly))
        let store = UsageStore(database: try UsageDatabase(), sources: [ChangingClaude(used: used)],
                               serviceStatuses: WorstCaseScreenshots.statusMonitor([:]), openURL: { _ in })
        store.start()
        for _ in 0..<500 where store.snapshots.isEmpty || store.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        return (store, used)
    }

    private func host(_ store: UsageStore, route: PanelView.Route) -> NSWindow {
        let preferences = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let window = PanelWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: route))
        window.appearance = NSAppearance(named: .aqua)
        return window
    }

    /// Whether the page comes to draw what the reference page draws. Both are drawn again for each look, because the
    /// countdowns on them move with the clock, and a busy machine draws late
    private func shows(_ window: NSWindow, _ reference: NSWindow) async throws -> Bool {
        for _ in 0..<10 {
            let (page, expected) = (try await render(window), try await render(reference))
            if page == expected { return true }
        }
        return false
    }

    private func render(_ window: NSWindow) async throws -> Data {
        try await Task.sleep(for: .milliseconds(300))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private func click(_ window: NSWindow, at point: NSPoint) async throws {
        let view = try #require(window.contentView)
        // The click lands only in a key window on screen, so this one goes off every display
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        let location = NSPoint(x: point.x, y: view.bounds.height - point.y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            try await Task.sleep(for: .milliseconds(100))
        }
        // The click leaves the chart focused, showing its tooltip, which the reference pages don't
        window.makeFirstResponder(nil)
        window.orderOut(nil)
    }
}
