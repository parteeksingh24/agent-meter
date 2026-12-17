import AgentTrayCore
import AppKit
import SwiftUI

/// The menu-bar panel: overview, provider detail, and Customize. Navigation is instant;
/// it is frequent and often keyboard-driven, so it does not animate
struct PanelView: View {
    enum Route: Equatable {
        case overview
        /// The featured block opens its row's detail on the featured reading. Returning from the accounts screen restores
        /// the tab the detail was on
        case detail(RowID, opening: FeaturedReading.Opening? = nil, tab: DetailView.Tab? = nil)
        case customize
        /// One accounts screen with two doors: a detail's Accounts row and Customize. It returns to its door
        case accounts(from: AccountsDoor)
    }

    enum AccountsDoor: Equatable {
        /// The detail as it was left, so Back returns to the same reading and tab
        case detail(RowID, opening: FeaturedReading.Opening?, tab: DetailView.Tab?)
        case customize
    }

    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    let openAtLogin: OpenAtLogin
    /// Specimens and the snapshot harness open on any screen
    @State var route: Route = .overview
    /// Finds the panel's window, so a height change can resize it in the same update
    @State private var anchor = MenuAnchor()

    var body: some View {
        VStack(spacing: 0) {
            ScrollingContent {
                switch route {
                case .overview:
                    OverviewView(store: store, preferences: preferences) { route = $0 }
                case .detail(let row, let opening, let tab):
                    DetailView(row: row, opening: opening, store: store, preferences: preferences,
                               openAccounts: { route = .accounts(from: .detail(row, opening: $0, tab: $1)) },
                               back: { route = route.back(rows: store.rows) }, tab: tab)
                        // A different row is a different screen: its tab and loaded state start fresh
                        .id(row)
                case .customize:
                    CustomizeView(store: store, preferences: preferences, openAtLogin: openAtLogin,
                                  showAccounts: { route = .accounts(from: .customize) }) { route = route.back(rows: store.rows) }
                case .accounts:
                    AccountsView(store: store, preferences: preferences) { route = route.back(rows: store.rows) }
                }
            }
            if route.showsFooter {
                PanelFooter(store: store, preferences: preferences, row: route.row) { route = .customize }
            }
        }
        .frame(width: Theme.Layout.popoverWidth)
        // The root must not be flexible in height: the menu-bar window sizes itself from what this view asks for, and a
        // view that accepts any proposed height leaves the window at its first size forever (seen live at 334 pt)
        .fixedSize(horizontal: false, vertical: true)
        // The window would otherwise take the new height a frame late, and for that frame the hosting view centers a
        // shorter root in the old window, so the header drops by half the change. Resizing in the same update avoids it
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fit(anchor.view?.window, contentHeight: $0) }
        .background(MenuAnchorView(anchor: anchor).allowsHitTesting(false))
        .background(Theme.Colors.neutral1)
        // A menu-bar-only app has no Dock icon or app menu; ⌘Q quits from any screen without a visible control
        .background {
            Button("Quit Agent Meter") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
                .hidden()
        }
        .onExitCommand { route = route.back(rows: store.rows) }
        // The menu-bar window becomes key each time it opens
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = anchor.view?.window, note.object as? NSWindow === window { store.panelOpened() }
        }
        .onReceive(ProbeDriver.steps) { if case .route(let next) = $0 { route = next } }
    }
}

/// Keeps the top edge under the menu bar; AppKit's frame origin is the bottom edge
@MainActor
private func fit(_ window: NSWindow?, contentHeight: CGFloat) {
    guard let window else { return }
    let frame = window.frame
    let height = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: frame.width, height: contentHeight)).height
    guard abs(frame.height - height) > 0.5 else { return }
    window.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height), display: false)
}

extension PanelView.Route {
    var row: RowID? {
        if case .detail(let row, _, _) = self { return row }
        return nil
    }

    /// Where Back and Escape go: the accounts screen returns to the door it came from, a detail as it was left, and every
    /// other screen returns to the overview. A row hidden or removed on the accounts screen has no detail to return to,
    /// so it returns to the overview
    func back(rows: [RowID]) -> Self {
        switch self {
        case .accounts(from: .detail(let row, let opening, let tab)):
            rows.contains(row) ? .detail(row, opening: opening, tab: tab) : .overview
        case .accounts(from: .customize): .customize
        case .overview, .detail, .customize: .overview
        }
    }

    /// Customize and the accounts screen are settings, so they have no freshness footer
    var showsFooter: Bool {
        switch self {
        case .overview, .detail: true
        case .customize, .accounts: false
        }
    }
}

/// Scrolls only when the panel would outgrow the screen, so type never shrinks to fit
private struct ScrollingContent<Content: View>: View {
    @ViewBuilder let content: Content

    @State private var contentHeight: CGFloat = 0

    // The menu-bar window sizes to its content, so measure the content and cap it at the screen
    var body: some View {
        let limit = (NSScreen.main?.visibleFrame.height ?? 900) - 120
        // Content that fits is laid out directly, so the window takes its height in the same pass as a route change.
        // Only content taller than the screen moves into a scroll view
        Group {
            if contentHeight > limit {
                ScrollView(.vertical) { measured }
                    .frame(height: limit)
            } else {
                measured
            }
        }
        .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
    }
}

extension ScrollingContent {
    private var measured: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                }
            }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// "Updated 1 min ago", Refresh, and Customize. On the overview, a provider retrying on its own leads in gray.
/// On a detail screen the status is that provider's freshness, including a source that is retrying or needs
/// sign-in, so no separate notice is needed
struct PanelFooter: View {
    /// What the footer draws. `spoken` is the same words, for VoiceOver. `keeps` is the gray provider name that
    /// holds its width until the age in `text` has truncated
    struct Status: Equatable {
        var failure: String? = nil
        var keeps: String? = nil
        var text: String? = nil
        var isError = false

        var spoken: String {
            if let keeps {
                return [keeps, text].compactMap { $0 }.joined(separator: " · ")
            }
            return [failure, text].compactMap { $0 }.joined(separator: ". ")
        }
    }

    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    var row: RowID? = nil
    let openCustomize: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.xxs) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let status = status(now: context.date)
                HStack(spacing: status.keeps == nil ? Theme.Spacing.xxs : 0) {
                    if let failure = status.failure {
                        Text(failure)
                            .foregroundStyle(Theme.Colors.errorText)
                            .fixedSize()
                    }
                    if let keeps = status.keeps {
                        // The age beside this truncates first. The name truncates only once that age is gone
                        Text(keeps)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                    }
                    if let text = status.text {
                        Text(status.keeps != nil ? " · \(text)" : (status.failure != nil ? "· \(text)" : text))
                            .foregroundStyle(status.isError ? Theme.Colors.errorText : Theme.Colors.neutral7)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .themeText(.caption)
                .lineLimit(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(status.spoken)
                .accessibilityAddTraits(.isStaticText)
            }
            Spacer(minLength: 0)
            Button { store.refresh() } label: {
                RefreshGlyph(spinning: store.refreshing)
            }
            .buttonStyle(.themeIcon)
            .help("Refresh")
            .accessibilityLabel("Refresh")
            .keyboardShortcut("r", modifiers: .command)
            .disabled(store.refreshing)
            IconButton(icon: .customize, label: "Customize", size: 15, action: openCustomize)
                .keyboardShortcut(",", modifiers: .command)
        }
        .padding(.vertical, Theme.Spacing.xs)
        .padding(.leading, Theme.Spacing.m)
        .padding(.trailing, 10)
        .background(Theme.Colors.neutral2)
        .themeDivider(.top)
    }

    private func status(now: Date) -> Status {
        if store.storageFailed { return Status(text: "History isn't being saved", isError: true) }
        if let row {
            return Self.detailStatus(preferences.model(row, store: store, now: now), refreshing: store.refreshing, now: now)
        }
        let latest = store.snapshots.flatMap(\.sources).compactMap(\.lastSuccess).max()
        let shown = store.rows.map { preferences.model($0, store: store, now: now) }
        return Self.overviewStatus(shown: shown, latestSuccess: latest, refreshing: store.refreshing, now: now)
    }

    /// A refresh keeps the last age, as Paper draws it; "Updating…" only stands in for a first success
    private static func never(refreshing: Bool) -> String { refreshing ? "Updating…" : "Not updated yet" }

    /// The overview's age, led by a shown provider that retries a transient failure on its own.
    /// One reads "Codex retrying · Updated just now". Two or more read "2 providers retrying · Updated just now"
    static func overviewStatus(shown: [ProviderModel], latestSuccess: Date?, refreshing: Bool, now: Date) -> Status {
        let latest = ([latestSuccess] + shown.map(\.headlineReadAt)).compactMap { $0 }.max()
        let age = latest.map { "Updated \(Format.age(of: $0, now: now))" } ?? never(refreshing: refreshing)
        let retrying = shown.filter(retriesOnItsOwn).map(\.name)
        let keeps: String? = switch retrying.count {
        case 0: nil
        case 1: "\(retrying[0]) retrying"
        default: "\(retrying.count) providers retrying"
        }
        return Status(keeps: keeps, text: age)
    }

    /// A transient failure this provider retries with no ask, the same gate as `detailStatus`'s "retrying" branch.
    /// Signed out, a missing or outdated CLI, and an on-demand source do not
    private static func retriesOnItsOwn(_ model: ProviderModel) -> Bool {
        guard let failing = model.freshness.failing else { return false }
        return failing.isTransient && model.readsOnItsOwn
    }

    /// One provider's status. While a source fails, the age comes from sources that are not failing, named "This
    /// machine" when only local scans succeeded, else from the readings on screen. A detail with no tabs is the state
    /// block alone, which names the failure, so its footer gives only that age. With tabs, a failure that needs the user
    /// leads in the error color. A retrying account beside a working local scan names the account readings and their
    /// age, since those are what is old. Signing back in clears `lastSuccess` until a read lands, so with no source
    /// succeeding the readings on screen date the footer meanwhile. A working local scan still gives its own age
    static func detailStatus(_ model: ProviderModel, refreshing: Bool, now: Date) -> Status {
        let freshness = model.freshness
        guard let failing = freshness.failing else {
            let updated = freshness.lastSuccess ?? model.headlineReadAt
            return Status(text: updated.map { "Updated \(Format.age(of: $0, now: now))" } ?? never(refreshing: refreshing))
        }
        let updated = (model.headlineReadAt ?? freshness.lastSuccess).map { "Updated \(Format.age(of: $0, now: now))" }
        let machineOnly = model.healthyFreshness?.machineOnly == true
        let healthy = model.healthyFreshness.map { (machineOnly ? "This machine updated " : "Updated ") + Format.age(of: $0.lastSuccess, now: now) }
        if DetailView.shape(model) == nil { return Status(text: healthy ?? updated ?? never(refreshing: refreshing)) }
        // Tokens and Cost don't show the block, so the footer keeps naming a failure that needs you
        if failing.needsUser { return Status(failure: failing.status, text: healthy ?? updated) }
        // A missing or outdated CLI isn't retrying anything worth saying, and an on-demand source retries only when you
        // ask. Either names itself in gray, as its row does
        if failing == .notInstalled || failing == .outdated || !model.readsOnItsOwn {
            return Status(text: [failing.status(retrying: false), healthy ?? updated].compactMap { $0 }.joined(separator: " · "))
        }
        if machineOnly {
            let readings = model.provider.signInReadings.capitalizedFirst
            let age = model.headlineReadAt.map { "updated \(Format.age(of: $0, now: now))" } ?? "not updated yet"
            return Status(text: "\(readings) \(age) · retrying")
        }
        return Status(text: [healthy ?? updated, "retrying"].compactMap { $0 }.joined(separator: " · "))
    }
}

/// `IconButton`'s refresh glyph, turning while a refresh runs. Collectors can take 20 s, so it shows the work even
/// after ⌘R. Reduce Motion keeps only the disabled dim
private struct RefreshGlyph: View {
    let spinning: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?

    var body: some View {
        TimelineView(.animation(paused: start == nil)) { context in
            let turns = start.map { context.date.timeIntervalSince($0) / Theme.Motion.spinPeriod } ?? 0
            PaperIconView(icon: .refresh, color: isEnabled ? Theme.Colors.neutral8 : Theme.Colors.neutral6)
                .frame(width: 15, height: 15)
                .rotationEffect(.degrees(turns * 360))
        }
        .onChange(of: spinning && !reduceMotion, initial: true) { _, turning in start = turning ? .now : nil }
    }
}

// MARK: - Overview

struct OverviewView: View {
    private struct HistoryLoad: Equatable {
        let revision: Int
        let days: Set<Date>
    }

    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    let open: (PanelView.Route) -> Void

    @Environment(\.historyCache) private var cache
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let models = store.rows.map { preferences.model($0, store: store) }
        let featured = preferences.featuredReading(store: store)
        let (otherFavorites, providers) = Self.rows(models, favorites: preferences.favorites, featured: featured?.row)
        // A signed-out or missing CLI is still a row with its own action, as Paper's row states draw it
        let isEmpty = models.allSatisfy { $0.phase == .noSource }
        let disruptions = ServiceDisruptions(store: store)

        VStack(alignment: .leading, spacing: 0) {
            if isEmpty {
                EmptyOverview { open(.detail(.provider(MeterProvider.allCases[0]))) }
            } else {
                // A new featured provider cross-fades in place, opacity only
                ZStack(alignment: .top) {
                    if let featured {
                        FeaturedView(reading: featured, serviceStatus: disruptions.status(for: featured.provider), store: store,
                                     preferences: preferences, open: open)
                            .id(featured.row)
                            .transition(reduceMotion ? .identity : .opacity.animation(Theme.Motion.small.animation))
                    }
                }
                if !otherFavorites.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(otherFavorites) { model in
                            ProviderRow(model: model, isFavorite: true, serviceStatus: disruptions.status(for: model.provider)) {
                                open(.detail(model.row))
                            }
                        }
                    }
                    .padding(.vertical, Theme.Spacing.xxs)
                    .themeDivider(.top)
                }
                if !providers.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        // Under a featured favorite the list is the rest; with none, it is every provider
                        Text(featured == nil ? "Providers" : "Other providers")
                            .themeText(.label)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, Theme.Spacing.m)
                            .padding(.top, Theme.Spacing.s)
                            .padding(.bottom, Theme.Spacing.xxs)
                        ForEach(providers) { model in
                            ProviderRow(model: model, isFavorite: false, serviceStatus: disruptions.status(for: model.provider)) {
                                open(.detail(model.row))
                            }
                        }
                    }
                    // With the row's own 8 pt, the last row ends 10 pt above the footer
                    .padding(.bottom, 2)
                    .themeDivider(.top, color: featured == nil && otherFavorites.isEmpty ? Theme.Colors.clear : Theme.Colors.neutral3)
                }
            }
        }
        .background {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let series = store.snapshots.flatMap(\.series)
                let days = Set(series.map { $0.dayStamp(context.date) })
                Color.clear.task(id: HistoryLoad(revision: store.revision, days: days)) {
                    await cache.prefetch(store.rows.map { ProviderModel.build($0, store: store) }, store: store)
                }
            }
        }
    }

    /// The rows under the featured block: the other favorites in order, then every row that is not a favorite.
    /// The featured row is in neither, whether it is a favorite or a pin
    static func rows(_ models: [ProviderModel], favorites: [RowID],
                     featured: RowID?) -> (favorites: [ProviderModel], providers: [ProviderModel]) {
        let byRow = Dictionary(uniqueKeysWithValues: models.map { ($0.row, $0) })
        let listed = models.filter { $0.row != featured }
        return (favorites.filter { $0 != featured }.compactMap { byRow[$0] }, listed.filter { !favorites.contains($0.row) })
    }
}

/// Paper's empty overview, shown only when no provider has a collector. Sign-in happens in each provider's CLI, so the
/// action opens a detail screen that names the step
private struct EmptyOverview: View {
    let connect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text("Nothing connected yet")
                .themeText(.heading)
                .foregroundStyle(Theme.Colors.neutral10)
                .accessibilityAddTraits(.isHeader)
            Button("Connect a provider…", action: connect)
                .buttonStyle(.themePrimary)
        }
        .padding(.top, Theme.Layout.stateBlockTop)
        .padding([.horizontal, .bottom], Theme.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Provider row

/// One provider: mark, name and status, a 72 pt visual, and a 76 pt value. The whole row opens the detail
struct ProviderRow: View {
    let model: ProviderModel
    let isFavorite: Bool
    /// The vendor's disruption, named after the star
    let serviceStatus: ProviderServiceStatus?
    let open: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.historyCache) private var cache

    private var recent: DailySeries? {
        visualSeries.flatMap { cache.daily($0, range: .seven) }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: open) {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    content(now: context.date)
                }
                .padding(.vertical, Theme.Spacing.xs)
                .padding(.horizontal, Theme.Spacing.m)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens details")
            // A sibling over the empty visual and value slots; nested in the row's button it would never get the click
            if model.phase == .failed(.signedOut) {
                Button("Reconnect", action: open)
                    .buttonStyle(.themeOutline(vertical: Theme.Spacing.xxs, horizontal: 10, edge: .outside))
                    .accessibilityHint("Opens sign-in steps")
                    .padding(.trailing, Theme.Spacing.m)
            }
        }
        // Hover eases the fill alone, as the buttons do; a sweep across rows then reads as a wash, not a flash
        .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion)) {
            $0.background(isHovered ? Theme.Colors.neutral2 : Theme.Colors.clear)
        }
        .onHover { isHovered = $0 }
    }

    /// Mini bars only for value and history rows; allowances use their meter
    private var visualSeries: SeriesDescriptor? {
        if case .allowance = model.headline { return nil }
        return model.primarySeries
    }

    private func content(now: Date) -> some View {
        HStack(spacing: Theme.Layout.rowGap) {
            ProviderMark(provider: model.provider, dimmed: model.isStale)
            text(now: now)
                .frame(maxWidth: .infinity, alignment: .leading)
            visual
                .frame(width: 72, alignment: .leading)
            value
                .frame(width: 76, alignment: .trailing)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilitySummary(now: now)))
    }

    /// The name line, then the caption. A disrupted vendor's pill follows the name and star while the whole name still
    /// fits beside it; otherwise it leads the caption line, so the name never truncates for it
    @ViewBuilder
    private func text(now: Date) -> some View {
        if let serviceStatus {
            ViewThatFits(in: .horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    nameLine { ServiceStatePill(status: serviceStatus) }
                    subtitle(now: now)
                        .ignoringIdealWidth()
                }
                VStack(alignment: .leading, spacing: 0) {
                    nameLine { EmptyView() }
                    // The 18 pt pill overhangs the caption's 16 pt line by a point each way, so the row keeps its height
                    HStack(spacing: 6) {
                        ServiceStatePill(status: serviceStatus)
                        subtitle(now: now)
                    }
                    .frame(height: Theme.TextStep.xs.lineHeight)
                    .ignoringIdealWidth()
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                nameLine { EmptyView() }
                subtitle(now: now)
            }
        }
    }

    private func nameLine<Trailing: View>(@ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            AccountName(model: model, color: nameColor)
            if isFavorite {
                PaperIconView(icon: .starFilled, color: Theme.Colors.neutral10)
                    .frame(width: 11, height: 11)
            }
            trailing()
        }
    }

    /// A row with nothing to report dims its name, whether no source exists or its CLI is missing or outdated
    private var nameColor: ThemeColor {
        if model.isStale { return Theme.Colors.neutral7 }
        return switch model.phase {
        case .noSource, .unsupported, .failed(.notInstalled), .failed(.outdated): Theme.Colors.neutral8
        default: Theme.Colors.neutral10
        }
    }

    @ViewBuilder
    private func subtitle(now: Date) -> some View {
        switch model.phase {
        case .loading:
            SkeletonBar(width: 120)
                .padding(.vertical, 4)
        case .noSource:
            caption("No usage source")
        case .unsupported:
            caption(model.provider.firstStep)
        case .failed(let failure):
            ViewThatFits(in: .horizontal) {
                ForEach(Self.failureOptions(failure, retrying: model.readsOnItsOwn), id: \.self) {
                    caption($0, color: failure.needsUser ? Theme.Colors.errorText : Theme.Colors.neutral7)
                }
            }
        case .ready:
            ViewThatFits(in: .horizontal) {
                ForEach(Self.statusOptions(model, now: now), id: \.self) { caption($0) }
            }
        }
    }

    private func caption(_ text: String, color: ThemeColor = Theme.Colors.neutral7) -> some View {
        Text(text)
            .themeText(.caption)
            .foregroundStyle(color)
            .truncationMode(.tail)
    }

    /// A missing CLI says what tracking needs. Detail keeps "CLI not installed" as its heading, over the same advice
    static func failureOptions(_ failure: SourceFailure, retrying: Bool = true) -> [String] {
        failure == .notInstalled ? ["Install the CLI to track", failure.status] : [failure.status(retrying: retrying)]
    }

    /// Longest first. The row shows the first that fits, so a caption is shortened, never truncated.
    /// Exhausted rows name only the day the limit is back
    static func statusOptions(_ model: ProviderModel, now: Date) -> [String] {
        // A reset that passed since the last read makes the number last window's; the sampler re-reads just after it
        if case .allowance(let item) = model.headline, item.updatingAfterReset, !model.isStaleBeyondReset {
            return ["\(item.title) reset · updating", "Reset · updating"]
        }
        // An on-demand source waits for the user, so its row says when the limit reset, as its Limits rows do
        if case .allowance(let item) = model.headline, !item.readsOnItsOwn, let reset = item.allowance.resetsAt, reset <= now {
            let phrase = Format.resetPhrase(reset, now: now, readsOnItsOwn: false)
            return ["\(item.title) \(phrase)", phrase.capitalizedFirst]
        }
        // Nothing retries an on-demand source until you ask, so its row names the failed read, as its footer does
        if !model.readsOnItsOwn, let failing = model.freshness.failing, failing.isTransient, let read = model.headlineReadAt {
            let status = failing.status(retrying: false)
            return ["\(status) · updated \(Format.age(of: read, now: now))", status]
        }
        if model.isStale, let read = model.headlineReadAt {
            let updated = "updated \(Format.age(of: read, now: now))" + (model.failure == nil || !model.readsOnItsOwn ? "" : " · retrying")
            return ["\(model.provider.signInReadings.capitalizedFirst) \(updated)", updated.capitalizedFirst]
        }
        switch model.headline {
        case .allowance(let item):
            let state: LeadState = item.isExhausted ? .usedUp(stillWorks: model.stillWorks) : .open(reached: model.reached)
            return allowanceCaptions(title: item.title, resetsAt: item.allowance.resetsAt, state: state, now: now,
                                     readsOnItsOwn: item.readsOnItsOwn, notStarted: item.allowance.notStarted)
        case .value(let item):
            // Tokens lead; today's estimate rides in the caption
            return [item.reading.label]
        case nil:
            return [model.primarySeries.map { "\($0.metricTitle) · \($0.scopeLabel)" } ?? "No readings yet"]
        }
    }

    /// An allowance's captions, longest first. The limit's name gives way before the reset, and the last option is the
    /// reset alone, so a reset never truncates, even with a service pill leading the line. A reset that starts the line
    /// is capitalized. A phrase after " · " stays lowercase. A used-up partial limit is the news instead. Its return
    /// day gives way before the limit's name, which says what the meter beside it measures, and the news alone is the
    /// last option. A used-up limit says when it's back rather than "reached", which its 0% already says. With no
    /// reset, the name alone. One that has not started reads "not started". One that `stillWorks` puts the day first,
    /// so the day reads as the limit's return
    static func allowanceCaptions(title: String, resetsAt: Date?, state: LeadState, now: Date, readsOnItsOwn: Bool = true,
                                  notStarted: Bool = false) -> [String] {
        switch state {
        case .open(let reached?):
            let news = reached.phrase.capitalizedFirst, shortened = reached.shortened.map(\.capitalizedFirst)
            // "Weekly · Fable at 0%" keeps the meter's subject when "Weekly limit · …" won't fit, so the percent beside it
            // never reads as the used-up limit's
            let named = ["\(title) · \(reached.phrase)"] + (title.hasSuffix(" limit") ? ["\(title.dropLast(6)) · \(reached.phrase)"] : [])
            guard let reset = reached.resetsAt else { return named + [news] + shortened }
            let back = Format.resetPhrase(reset, now: now, dayOnly: true, verb: "back", readsOnItsOwn: reached.readsOnItsOwn)
            return ["\(title) · \(reached.phrase) · \(back)"] + named + ["\(news) · \(back)", news] + shortened
        case .usedUp(let stillWorks):
            let back = resetsAt.map { Format.resetPhrase($0, now: now, dayOnly: true, verb: "back", readsOnItsOwn: readsOnItsOwn) }
            if let still = stillWorks?.phrase {
                // The time gives way to a shorter form of itself before it drops
                let backs = resetsAt.map { Format.backPhrases($0, now: now, readsOnItsOwn: readsOnItsOwn) } ?? []
                return backs.map { "\($0.capitalizedFirst) · \(still)" } + [still.capitalizedFirst]
            }
            guard let back else { return [title] }
            return ["\(title) · \(back)", back.capitalizedFirst]
        case .open(nil):
            guard let reset = resetsAt else {
                return notStarted ? ["\(title) · not started", "Not started"] : [title]
            }
            let day = Format.resetPhrase(reset, now: now, dayOnly: true, readsOnItsOwn: readsOnItsOwn)
            let full = Format.resetPhrase(reset, now: now, readsOnItsOwn: readsOnItsOwn)
            // `full` starts the line on its own, so its first letter is a capital. `day` only follows " · "
            let options = ["\(title) · \(full)", "\(title) · \(day)", full.capitalizedFirst]
            // Within a day the full and day-only phrases match, and ViewThatFits traps on duplicate IDs
            return options.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        }
    }

    @ViewBuilder
    private var visual: some View {
        switch model.phase {
        case .loading:
            SkeletonBar(width: 72, height: Theme.Layout.meterHeight)
        case .noSource:
            UnknownTrack()
        case .unsupported:
            unknown
        case .failed(let failure):
            // Signed out: the red status carries the row, as Paper's disconnected state does. The slot stays, empty, so the
            // name truncates before the Reconnect button laid over it instead of running under it
            if !failure.needsUser { unknown } else { Color.clear.frame(height: 1) }
        case .ready:
            switch model.headline {
            case .allowance(let item):
                UsageMeter(percent: item.percentLeft, tone: item.meterTone, accessibilityLabel: Text(item.title))
                    .opacity(item.isStale ? Theme.Opacity.staleMark : 1)
            default:
                if let recent {
                    MiniBars(days: recent.days.map { day in
                        if case .recorded(let value, _) = day.value { return .value(value.double) }
                        return .missing
                    }, dimmed: model.isStale)
                } else {
                    // No daily series yet. Unknown is not zero
                    UnknownTrack()
                }
            }
        }
    }

    /// Unknown, never zero: a dashed meter
    private var unknown: some View { UnknownTrack() }

    @ViewBuilder
    private var value: some View {
        switch model.phase {
        case .loading:
            SkeletonBar(width: 36, height: 12)
        case .noSource, .unsupported:
            dash
        case .failed(let failure):
            if !failure.needsUser { dash } else { Color.clear.frame(height: 1) }
        case .ready:
            switch model.headline {
            case .allowance(let item):
                valueStack(item.headroom.value, caption: item.headroom.caption, stale: item.isStale)
            case .value(let item):
                valueStack(item.compactFormatted, caption: item.caption, stale: item.isStale)
            case nil:
                if let total = recent?.recordedTotal, let series = model.primarySeries {
                    valueStack(Format.rowValue(total.amount, metric: series.key.metric), caption: "7 days", stale: false)
                } else {
                    dash
                }
            }
        }
    }

    /// Unknown, never zero; top-aligned like Paper's
    private var dash: some View {
        Text("—")
            .themeText(.value)
            .foregroundStyle(Theme.Colors.neutral7)
            .frame(maxHeight: .infinity, alignment: .top)
    }

    private func valueStack(_ value: String, caption: String, stale: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(value)
                .themeText(.value)
                .foregroundStyle(stale ? Theme.Colors.neutral7 : Theme.Colors.neutral10)
            Text(caption)
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral7)
        }
    }

    private func accessibilitySummary(now: Date) -> String {
        var parts = [model.fullName + (isFavorite ? ", favorite" : "")]
        if let serviceStatus { parts += [serviceStatus.state.label, serviceStatus.summary] }
        switch model.phase {
        case .loading: parts.append("loading")
        case .noSource: parts.append("no usage source")
        case .unsupported: parts.append(model.provider.firstStep)
        case .failed(let failure): parts.append(Self.failureOptions(failure, retrying: model.readsOnItsOwn)[0])
        case .ready:
            switch model.headline {
            case .allowance(let item):
                parts.append("\(item.headroom.value) \(item.headroom.caption)")
            case .value(let item): parts.append("\(item.formatted) \(item.caption)")
            case nil: break
            }
            parts.append(Self.statusOptions(model, now: now)[0])
        }
        return parts.joined(separator: ", ")
    }
}

/// Paper's name line: the provider in the title role, then a Codex account's own name in regular `neutral-7`. The
/// account tells two Codex rows apart, so when both don't fit, "Codex" drops out whole and the account name stands
/// alone, truncating at its tail. The mark beside it still says Codex, and VoiceOver always reads the full name
struct AccountName: View {
    let model: ProviderModel
    var color: ThemeColor = Theme.Colors.neutral10
    /// Customize's favorites use regular weight for the provider too
    var style: Theme.TextStyle = .title

    var body: some View {
        if let account = model.account?.name {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    provider
                    accountText(account)
                }
                accountText(account)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.fullName)
        } else {
            provider
        }
    }

    private var provider: some View {
        Text(model.name)
            .themeText(style)
            .foregroundStyle(color)
    }

    private func accountText(_ account: String) -> some View {
        Text(account)
            .themeText(.body)
            .foregroundStyle(Theme.Colors.neutral7)
            .truncationMode(.tail)
    }
}

/// A disrupted vendor's state beside the provider's name. Degraded is the warning ink on a warning wash, since degraded
/// never tints the icon. Outage is the solid warning fill, the icon's own color. The pill uses the `label` role and never
/// truncates; the name beside it gives way first. Hovering shows the vendor's summary
struct ServiceStatePill: View {
    let status: ProviderServiceStatus

    var body: some View {
        ServiceStatePillLabel(state: status.state)
            .help(status.summary)
    }
}

/// The detail's pill, which opens the vendor's status page. It adds the small open-page glyph. Hover rings the pill in its
/// own ink and a press washes the ink over its fill. Hover eases with the small curve, a press changes at once, and
/// Reduce Motion keeps both instant
struct ServiceStatusButton: View {
    let name: String
    let status: ProviderServiceStatus

    var body: some View {
        Button { NSWorkspace.shared.open(status.statusPageURL) } label: {
            EmptyView()
        }
        .buttonStyle(PillButtonStyle(state: status.state))
        .help(status.summary)
        .accessibilityLabel("Open \(name) status page")
        .accessibilityValue("\(status.state.label), \(status.summary)")
        .accessibilityHint("Opens in your browser")
    }
}

private struct PillButtonStyle: ButtonStyle {
    let state: ServiceAvailability

    func makeBody(configuration: Configuration) -> some View {
        PillButton(state: state, isPressed: configuration.isPressed)
    }
}

private struct PillButton: View {
    let state: ServiceAvailability
    let isPressed: Bool

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ServiceStatePillLabel(state: state, opensPage: true, interaction: isPressed ? .pressed : isHovered ? .hovered : .rest,
                              interactionAnimation: isPressed ? nil : Theme.Motion.small.animation(reduceMotion: reduceMotion))
            .contentShape(Capsule())
            .contentShape(.focusEffect, Capsule())
            .onHover { isHovered = $0 }
    }
}

/// The pill itself, in its rest, hovered, or pressed look. Its own fixed size keeps it whole beside a truncating name
struct ServiceStatePillLabel: View {
    enum Interaction {
        case rest, hovered, pressed
    }

    let state: ServiceAvailability
    var opensPage = false
    var interaction = Interaction.rest
    var interactionAnimation: Animation? = nil

    private var fill: ThemeColor { state == .outage ? Theme.Status.outagePillFill : Theme.Status.degradedPillFill }
    private var ink: ThemeColor { state == .outage ? Theme.Status.outagePillInk : Theme.Status.degradedPillInk }

    var body: some View {
        HStack(spacing: Theme.Spacing.xxs) {
            Text(state.label)
                .themeText(.label)
            if opensPage {
                PaperIconView(icon: .openPage, color: ink)
                    .frame(width: Theme.Layout.pillGlyph, height: Theme.Layout.pillGlyph)
            }
        }
        .foregroundStyle(ink)
        .padding(Theme.Layout.pillInsets)
        .animation(interactionAnimation) { content in
            content.background {
                Capsule().fill(fill)
                    .overlay { Capsule().fill(ink.transparent(interaction == .pressed ? Theme.Opacity.pillPressTint : 0)) }
                    .overlay {
                        Capsule().strokeBorder(ink.transparent(interaction == .rest ? 0 : Theme.Opacity.pillHoverEdge),
                                               lineWidth: Theme.Border.s)
                    }
            }
        }
        .fixedSize()
    }
}

extension View {
    /// Keeps a view out of its stack's ideal width, so `ViewThatFits` chooses by the other lines alone. Laid out, it
    /// still takes the full width it is offered
    func ignoringIdealWidth() -> some View {
        frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}
