import AppKit
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

struct ScriptedHistory: UsageSource {
    let connection: ProviderConnection
    let sourceID: String
    let timeZoneID: String
    var recorded: @Sendable (Int) -> Bool = { $0 % 9 != 4 }
    private let scope = UsageScope(id: "fixture-machine", kind: .machine, label: "This machine")
    private let scale: Decimal

    init(_ provider: MeterProvider, scale: Decimal = 1, timeZoneID: String = "UTC") {
        connection = ProviderConnection(id: "\(provider.rawValue)-local", provider: provider, title: provider.displayName, subtitle: "This machine")
        sourceID = "\(provider.rawValue).history.v1"
        self.scale = scale
        self.timeZoneID = timeZoneID
    }

    func series(_ metric: SeriesMetric) -> SeriesDescriptor {
        SeriesDescriptor(key: SeriesKey(provider: connection.provider, scopeID: scope.id, metric: metric, dataset: "local-transcripts", timeZoneID: timeZoneID),
                         scope: scope, sourceID: sourceID, title: "History")
    }

    func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

    func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
        let periods = try DailyQuery(endDay: now, range: .thirty, timeZoneID: timeZoneID).periods
        let days = periods.enumerated().filter { recorded(periods.count - 1 - $0.offset) }
        let tokens = days.map { index, period in
            DailyRecord(period: period, value: index % 11 == 3 ? 0 : Decimal(200_000 + (index * 7_919 % 23) * 90_000) * scale, coverage: .complete)
        }
        let cost = tokens.map { record in
            DailyRecord(period: record.period, value: record.value / 500_000, coverage: .complete,
                        pricing: PricingCoverage(pricedTokens: record.value * 9 / 10, unpricedTokens: record.value / 10))
        }
        return SourceCollection(daily: [DailyBatch(series: series(.tokens(.inputOutputIncludingCache)), records: tokens, scanComplete: true),
                                        DailyBatch(series: series(.estimatedCost(currency: "USD")), records: cost, scanComplete: true)])
    }
}

@Suite("History screenshots", .serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] != nil))
@MainActor
struct HistoryScreenshots {
    private let defaults = UserDefaults(suiteName: UUID().uuidString)!
    private let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_TRAY_SCREENSHOTS"] ?? "/tmp")

    @Test("Every range and view of Tokens and Cost, and the overview's bars")
    func ranges() async throws {
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/AgentTray/Resources/Fonts")
        for name in try FileManager.default.contentsOfDirectory(atPath: fonts.path) where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(name) as CFURL, .process, nil)
        }
        var grok = ScriptedHistory(.grok, scale: 0.1)
        grok.recorded = { $0 > 8 }
        let sources: [any UsageSource] = [ScriptedHistory(.claude), ScriptedHistory(.codex, scale: 2, timeZoneID: "America/Los_Angeles"), grok]
        let store = UsageStore(database: try UsageDatabase(), sources: sources, openURL: { _ in })
        store.showServiceStatus(false)
        store.start()
        for _ in 0..<300 where store.snapshots.count < sources.count || store.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        try #require(store.snapshots.flatMap(\.series).count == sources.count * 2)
        await store.sampler.stop()
        let cache = HistoryCache()
        try await capture(host(store, cache, route: .overview), "history-overview")
        defaults.set(30, forKey: "AgentTray.activityRange")
        let cents = host(store, cache, route: .detail(.provider(.grok), tab: .cost))
        for view in ["daily", "calendar"] {
            defaults.set(view, forKey: "AgentTray.costView")
            try await capture(cents, "history-cents-\(view)")
        }
        for dark in [false, true] {
            for (tab, key, views) in [(DetailView.Tab.tokens, "AgentTray.tokensView", ["daily", "calendar", "providers"]),
                                      (.cost, "AgentTray.costView", ["daily", "calendar"])] {
                defaults.set(30, forKey: "AgentTray.activityRange")
                let window = host(store, cache, route: .detail(.provider(.claude), tab: tab))
                if dark { window.appearance = NSAppearance(named: .darkAqua) }
                for view in views {
                    defaults.set(view, forKey: key)
                    for range in HistoryRange.allCases.reversed() where !dark || range == .fourteen {
                        defaults.set(range.rawValue, forKey: "AgentTray.activityRange")
                        try await capture(window, "history-\(tab)-\(view)-\(range.rawValue)\(dark ? "-dark" : "")")
                    }
                }
            }
        }
    }

    @Test("Activity header states: backfill caption, local Grok, Unpriced headline, and long-caption fallback")
    func headerStates() async throws {
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/AgentTray/Resources/Fonts")
        for name in try FileManager.default.contentsOfDirectory(atPath: fonts.path) where name.hasSuffix(".ttf") {
            CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(name) as CFURL, .process, nil)
        }
        let localZone = TimeZone.current.identifier
        let distantZone = TimeZone.current.secondsFromGMT() == 0 ? "America/Los_Angeles" : "UTC"

        struct CustomCostSource: UsageSource {
            let connection: ProviderConnection
            let sourceID: String
            let timeZoneID: String
            let unpricedOnly: Bool
            let partialCoverage: Bool
            let hasMoreBackfill: Bool
            private let scope = UsageScope(id: "fixture-machine", kind: .machine, label: "This machine")

            func resolveIdentity() async throws -> SourceIdentity { SourceIdentity(connection: connection, scopes: [scope]) }

            func collect(identity: SourceIdentity, now: Date) async throws -> SourceCollection {
                let periods = try DailyQuery(endDay: now, range: .seven, timeZoneID: timeZoneID).periods
                let dataset = connection.provider == .grok ? "grok.local.completed-turns" : "local-transcripts"
                let tokenDesc = SeriesDescriptor(key: SeriesKey(provider: connection.provider, scopeID: scope.id, metric: .tokens(.inputOutputIncludingCache), dataset: dataset, timeZoneID: timeZoneID), scope: scope, sourceID: sourceID, title: "Token usage")
                let costDesc = SeriesDescriptor(key: SeriesKey(provider: connection.provider, scopeID: scope.id, metric: .estimatedCost(currency: "USD"), dataset: dataset, timeZoneID: timeZoneID), scope: scope, sourceID: sourceID, title: "Estimated cost")
                let tokenRecords = periods.enumerated().map { idx, period in
                    DailyRecord(period: period, value: Decimal(300_000 + idx * 80_000), coverage: .complete)
                }
                let costRecords: [DailyRecord] = unpricedOnly
                    ? periods.map { DailyRecord(period: $0, value: 0, coverage: .complete, pricing: PricingCoverage(pricedTokens: 0, unpricedTokens: 300_000)) }
                    : periods.enumerated().map { idx, period in
                        let priced: Decimal = partialCoverage ? 920 : 1_000
                        let unpriced: Decimal = partialCoverage ? 80 : 0
                        return DailyRecord(period: period, value: Decimal(45 + idx * 18), coverage: .complete,
                                           pricing: PricingCoverage(pricedTokens: priced, unpricedTokens: unpriced))
                    }
                let batches = [
                    DailyBatch(series: tokenDesc, records: tokenRecords, scanComplete: true),
                    DailyBatch(series: costDesc, records: unpricedOnly ? [] : costRecords, scanComplete: true),
                ]
                return SourceCollection(daily: unpricedOnly ? [
                    DailyBatch(series: tokenDesc, records: tokenRecords, scanComplete: true),
                    DailyBatch(series: costDesc, records: periods.map { DailyRecord(period: $0, value: 0, coverage: .complete) }, scanComplete: true),
                ] : batches, hasMoreBackfill: hasMoreBackfill)
            }
        }

        // 1. Claude Code backfilling ("This machine · updating history…") + partial pricing ("92% of tokens priced") + overflow fallback
        let claudeBackfill = CustomCostSource(
            connection: ProviderConnection(id: "claude-local", provider: .claude, title: "Claude Code", subtitle: "This machine"),
            sourceID: "claude.local-transcripts.v1", timeZoneID: localZone, unpricedOnly: false, partialCoverage: false, hasMoreBackfill: true
        )
        let codexPartial = CustomCostSource(
            connection: ProviderConnection(id: "codex-local", provider: .codex, title: "Codex", subtitle: "This machine"),
            sourceID: "codex.local-transcripts.v1", timeZoneID: localZone, unpricedOnly: false, partialCoverage: true, hasMoreBackfill: false
        )
        let grokLocal = CustomCostSource(
            connection: ProviderConnection(id: "grok-local", provider: .grok, title: "Grok", subtitle: "This machine"),
            sourceID: "grok.local.v1", timeZoneID: localZone, unpricedOnly: false, partialCoverage: false, hasMoreBackfill: false
        )
        let store = UsageStore(database: try UsageDatabase(), sources: [claudeBackfill, codexPartial, grokLocal], openURL: { _ in })
        store.showServiceStatus(false)
        store.start()
        for _ in 0..<300 where store.snapshots.count < 3 || store.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        let cache = HistoryCache()
        defaults.set(7, forKey: "AgentTray.activityRange")
        defaults.set("daily", forKey: "AgentTray.costView")
        try await capture(host(store, cache, route: .detail(.provider(.claude), tab: .cost)), "header-backfill-light")
        let darkBackfill = host(store, cache, route: .detail(.provider(.claude), tab: .cost))
        darkBackfill.appearance = NSAppearance(named: .darkAqua)
        try await capture(darkBackfill, "header-backfill-dark")
        try await capture(host(store, cache, route: .detail(.provider(.codex), tab: .cost)), "header-partial-pricing")
        try await capture(host(store, cache, route: .detail(.provider(.grok), tab: .cost)), "header-grok-local")
        await store.sampler.stop()

        // 2. Overflow fallback (backfill + partial pricing + long non-local timezone shortens cleanly)
        let overflowSource = CustomCostSource(
            connection: ProviderConnection(id: "codex-overflow", provider: .codex, title: "Codex", subtitle: "This machine"),
            sourceID: "codex.local-transcripts.v1", timeZoneID: "America/Argentina/Buenos_Aires", unpricedOnly: false, partialCoverage: true, hasMoreBackfill: true
        )
        let overflowStore = UsageStore(database: try UsageDatabase(), sources: [overflowSource], openURL: { _ in })
        overflowStore.showServiceStatus(false)
        overflowStore.start()
        for _ in 0..<300 where overflowStore.snapshots.isEmpty || overflowStore.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        try await capture(host(overflowStore, HistoryCache(), route: .detail(.provider(.codex), tab: .cost)), "header-overflow-fallback")
        await overflowStore.sampler.stop()

        // 3. Standalone "Unpriced" headline + non-local "UTC" (not "UTC days")
        let unpricedSource = CustomCostSource(
            connection: ProviderConnection(id: "claude-unpriced", provider: .claude, title: "Claude Code", subtitle: "This machine"),
            sourceID: "claude.local-transcripts.v1", timeZoneID: distantZone, unpricedOnly: true, partialCoverage: false, hasMoreBackfill: false
        )
        let unpricedStore = UsageStore(database: try UsageDatabase(), sources: [unpricedSource], openURL: { _ in })
        unpricedStore.showServiceStatus(false)
        unpricedStore.start()
        for _ in 0..<300 where unpricedStore.snapshots.isEmpty || unpricedStore.refreshing { try await Task.sleep(for: .milliseconds(20)) }
        await unpricedStore.sampler.stop()
        try await capture(host(unpricedStore, HistoryCache(), route: .detail(.provider(.claude), tab: .cost)), "header-unpriced-utc")
    }

    private func host(_ store: UsageStore, _ cache: HistoryCache, route: PanelView.Route) -> NSWindow {
        let preferences = Preferences(defaults: defaults)
        let root = PanelView(store: store, preferences: preferences, openAtLogin: OpenAtLogin(), route: route)
            .defaultAppStorage(defaults)
            .environment(\.accentChoice, .neon)
            .environment(\.historyCache, cache)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Theme.Layout.popoverWidth, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: root)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        return window
    }

    private func capture(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(500))
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
    }
}
