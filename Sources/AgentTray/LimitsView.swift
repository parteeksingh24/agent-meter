import AgentTrayCore
import SwiftUI

// MARK: - Readouts

/// "62% left" with the reset time and countdown, or with when it runs out at this window's rate if that comes first.
/// Clicking a real 0% makes it doze for a moment
struct HeadroomReadout: View {
    let item: AllowanceItem
    let now: Date

    @State private var dozing = false
    @State private var dozes = 0
    @State private var stillDozes = 0
    @State private var wake: Task<Void, Never>?
    @Environment(\.historyCache) private var cache
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let caption = item.readoutCaption(now: now)
        // The same samples and calculation as the chart below, so the two never disagree
        let runOut = cache.quota(item.id).flatMap { QuotaHistory(item: item, samples: $0, now: now).estimate?.announcedRunOut }
        let side = Self.side(item, runOut: runOut, now: now)
        // The countdown sits on the number's baseline
        HStack(alignment: .lastTextBaseline) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.headroom.value)
                    .themeText(.display)
                    .foregroundStyle(item.isStale ? Theme.Colors.neutral7 : Theme.Colors.neutral10)
                    .keyframeAnimator(initialValue: DozeBreath(), trigger: dozes) { content, breath in
                        content.scaleEffect(x: breath.width, y: breath.height, anchor: .bottom)
                    } keyframes: { _ in
                        DozeBreath.keyframes
                    }
                    .offset(y: dozing ? Theme.Motion.Egg.dozeDrop : 0)
                    .modifier(DozeZs(drift: dozes, still: stillDozes))
                Text(caption)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .opacity(dozing ? Theme.Motion.Egg.dozeCaptionOpacity : 1)
            }
            // A child gesture under `.accessibilityElement(children: .ignore)`: no button trait, no focus stop
            .contentShape(Rectangle())
            .onTapGesture(perform: doze)
            Spacer(minLength: Theme.Spacing.s)
            if let side {
                ReadoutSide(title: side.title, until: side.until, detail: side.detail, detailIsData: side.detailIsData)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(item.windowTitle))
        .accessibilityValue(Text(item.spokenValue(side?.spoken, caption: caption)))
        .onDisappear { wake?.cancel() }
    }

    struct Side: Equatable {
        let title: String
        /// The countdown, when it shares the title's line
        var until: String?
        let detail: String
        var detailIsData = true

        /// What VoiceOver reads after the percent: "resets 17:00, in 2h, 0% around 15:45"
        var spoken: String {
            [title.lowercasedFirst, until, detail.lowercasedFirst].compactMap { $0 }.joined(separator: ", ")
        }
    }

    /// The right column: when the limit resets over how long until then, or that the window has not started. A limit
    /// that runs out first moves the countdown up beside the reset and says when on the second line. A used-up reading
    /// can arrive before its samples do, and no longer has anything to run out
    static func side(_ item: AllowanceItem, runOut: Date?, now: Date) -> Side? {
        guard let reset = item.allowance.resetsAt else {
            return item.allowance.notStarted ? Side(title: "Not started", detail: "Opens on first use", detailIsData: false) : nil
        }
        let until = Format.untilPhrase(reset, now: now, readsOnItsOwn: item.readsOnItsOwn)
        guard let runOut, reset > now, !item.isExhausted else {
            return Side(title: title(item, reset: reset, now: now), detail: until)
        }
        let moments = Format.runOutMoments(runOut: runOut, reset: reset, now: now)
        return Side(title: "\(item.resetVerb.capitalizedFirst) \(moments.reset)", until: until, detail: "0% around \(moments.runOut)")
    }

    /// "Back 17:23" or "Resets Thu 09:00", then "Reset" once the moment passed
    private static func title(_ item: AllowanceItem, reset: Date, now: Date) -> String {
        reset <= now ? "Reset" : "\(item.resetVerb.capitalizedFirst) \(Format.resetMoment(reset, now: now))"
    }

    /// Only a real 0% dozes, never missing data. A tap gesture never fires from the keyboard. Under Reduce Motion the
    /// digits only dim while one z fades in place
    private func doze() {
        guard item.isExhausted else { return }
        guard !reduceMotion else {
            stillDozes += 1
            return
        }
        dozes += 1
        withAnimation(Theme.Motion.Egg.dozeIn) { dozing = true }
        wake?.cancel()
        wake = Task { @MainActor in
            try? await Task.sleep(for: Theme.Motion.Egg.dozeHold)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.Egg.dozeOut) { dozing = false }
        }
    }
}

/// A large value with its caption, and optionally what it belongs to on the right: "$46.20 this cycle … Teams org balance"
struct ValueReadout: View {
    let item: ValueItem
    var side: ReadoutContext? = nil

    var body: some View {
        HStack(alignment: .bottom) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.formatted)
                    .themeText(.display)
                    .foregroundStyle(item.isStale ? Theme.Colors.neutral7 : Theme.Colors.neutral10)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(item.caption)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.s)
            if let side {
                ReadoutSide(title: side.title, detail: side.detail, detailIsData: side.detailIsData)
                    .padding(.bottom, Theme.Spacing.xxs)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The right column of a readout: a medium title over a caption. Always two lines of one height, with or without `until`
struct ReadoutSide: View {
    let title: String
    /// Follows the title on its line: "Resets 17:00 · in 2h"
    var until: String?
    let detail: String
    let detailIsData: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(title)
                    .themeText(.title)
                    .foregroundStyle(Theme.Colors.neutral10)
                if let until {
                    Text(" · \(until)")
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                }
            }
            Text(detail)
                .themeText(detailIsData ? .dataCaption : .caption)
                .foregroundStyle(Theme.Colors.neutral7)
        }
        .lineLimit(1)
    }
}

/// One allowance as a labeled meter: "Fable  ▬▬▬  61% left", with "Weekly · resets Oct 21" under the
/// title when the row isn't grouped under a shared reset
struct AllowanceRow: View {
    let item: AllowanceItem
    let now: Date
    var title: String? = nil
    var showsDetail = true

    var body: some View {
        HStack(spacing: Theme.Layout.rowGap) {
            VStack(alignment: .leading, spacing: 0) {
                // A model's name is how its limit is told apart, so a long one wraps to a second line instead of cutting off
                Text(title ?? item.reading.label)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if showsDetail, let detail {
                    Text(detail)
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            UsageMeter(percent: item.percentLeft, tone: item.meterTone, accessibilityLabel: Text(item.reading.label))
                .frame(width: 72)
                .opacity(item.isStale ? Theme.Opacity.staleMark : 1)
            PercentLeft(item: item)
        }
        .padding(.vertical, Theme.Spacing.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title ?? item.reading.label))
        .accessibilityValue(Text(item.spokenValue(detail)))
    }

    private var detail: String? {
        let parts = [item.cycleName, item.resetPhrase(now: now)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ").capitalizedFirst
    }
}

/// The featured favorite's second window: "Weekly  resets Thu 09:00  ▬▬▬▬▬▬  81% left"
struct CompactAllowanceRow: View {
    let item: AllowanceItem
    let now: Date

    var body: some View {
        HStack(spacing: Theme.Layout.rowGap) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.shortTitle)
                    .themeText(.label)
                    .foregroundStyle(Theme.Colors.neutral10)
                if let reset = item.resetPhrase(now: now) {
                    Text(reset)
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                }
            }
            .lineLimit(1)
            .fixedSize()
            UsageMeter(percent: item.percentLeft, tone: item.meterTone, accessibilityLabel: Text(item.title))
                .opacity(item.isStale ? Theme.Opacity.staleMark : 1)
            PercentLeft(item: item)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(item.title))
        .accessibilityValue(Text(item.spokenValue(item.resetPhrase(now: now))))
    }
}

/// "61% left" in the 76 pt value column
private struct PercentLeft: View {
    let item: AllowanceItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xxs) {
            // Dimmed with its meter when stale or past its reset, as the overview row's value is
            Text(item.headroom.value)
                .themeText(.value)
                .foregroundStyle(item.isStale ? Theme.Colors.neutral7 : Theme.Colors.neutral10)
            Text(item.headroom.caption)
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral7)
        }
        .frame(width: 76, alignment: .trailing)
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

// MARK: - Quota history

/// Loads the app's observations for one allowance and draws them
struct QuotaSection: View {
    let item: AllowanceItem
    @ObservedObject var store: UsageStore
    let now: Date
    var detail = false

    /// This view's own load, kept with its metric so another account's samples are never drawn under this one
    @State private var loaded: (metric: MetricKey, samples: [QuotaSample])?
    @Environment(\.historyCache) private var cache
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var samples: [QuotaSample]? {
        if let cached = cache.quota(item.id) { return cached }
        return loaded?.metric == item.id ? loaded?.samples : nil
    }
    private var height: CGFloat { detail ? 152 : 106 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let samples {
                QuotaChart(item: item, samples: samples, now: now, height: height, showsYAxis: detail)
                    .transition(.firstData)
            } else {
                // The chart's own height, so nothing below moves when it arrives
                Color.clear.frame(height: height + AxisLabelRow.height)
            }
        }
        .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion), value: samples == nil)
        .task(id: QuotaKey(metric: item.id, revision: store.revision)) {
            loaded = (item.id, await cache.loadQuota(item, store: store))
        }
    }

    private struct QuotaKey: Hashable {
        let metric: MetricKey
        let revision: Int
    }
}

extension AnyTransition {
    /// A chart that arrives after a cache miss fades in where its placeholder held the space. Nothing moves, and it
    /// leaves at once, so switching to an unloaded history never fades the old one out
    static let firstData = AnyTransition.asymmetric(insertion: .opacity, removal: .identity)
}

// MARK: - Limits

/// Windowed allowances share a picker, readout, and chart. Below them, Claude Code's weekly model limits list under
/// one shared reset; without such rows, the window's observed facts fill the space, as on the Codex screen. Values
/// reported beside the allowances join the same tiles
struct LimitsView: View {
    let model: ProviderModel
    @ObservedObject var store: UsageStore
    let now: Date
    /// The picker sits 16 pt under tabs and 12 pt under the nav bar
    var underTabs = false
    /// Values reported beside the allowances, as tiles after the window's facts
    var values: [ValueItem] = []
    /// The window the overview led with, shown until the page has a window on screen, and again if the picker drops it
    var opensOn: MetricKey?
    /// The window on screen, kept by the detail so it outlasts a visit to another tab
    @Binding var window: MetricKey?

    @Environment(\.historyCache) private var cache

    /// The picker's windows and the one on screen: the window already on screen while the picker offers it, else the
    /// window the overview led with, else the first
    static func windows(_ model: ProviderModel, chosen: MetricKey?, opensOn: MetricKey?) -> (choices: [AllowanceItem], selected: AllowanceItem?) {
        let choices = model.limits.picker
        return (choices, choices.first { $0.id == chosen } ?? choices.first { $0.id == opensOn } ?? choices.first)
    }

    var body: some View {
        let (windows, selected) = Self.windows(model, chosen: window, opensOn: opensOn), limits = model.limits
        VStack(alignment: .leading, spacing: 0) {
            if windows.count > 1 {
                SegmentedControl(
                    selection: Binding(get: { selected?.id ?? windows[0].id }, set: { window = $0 }),
                    segments: Self.segments(windows),
                    accessibilityLabel: Text("Limit window")
                )
                .padding(.top, underTabs ? Theme.Spacing.m : Theme.Spacing.s)
            } else if let selected {
                // One window has no picker to name it, so a header says what the readout measures, and whose
                WindowHeader(title: selected.windowTitle, pool: model.sharedPool)
                    .padding(.top, underTabs ? Theme.Spacing.m : Theme.Spacing.s)
            }
            if let selected {
                HeadroomReadout(item: selected, now: now)
                    .padding(.top, 14)
                QuotaSection(item: selected, store: store, now: now, detail: true)
                    .padding(.top, 18)
            }
            let weekly = limits.weekly
            if !weekly.isEmpty {
                LimitSection(title: "Weekly limits", rows: weekly, now: now) { $0.weeklyRowTitle }
                    .padding(.top, Theme.Spacing.l)
            }
            ForEach(limits.pools, id: \.name) { pool in
                LimitSection(title: pool.title, rows: pool.rows, now: now) { $0.shortTitle }
                    .padding(.top, Theme.Spacing.l)
            }
            let windowFacts = weekly.isEmpty && limits.pools.isEmpty ? selected.map(facts) ?? [] : []
            // A lone window fact would be a stray tile; reported values always show
            let facts = (windowFacts.count > 1 || !values.isEmpty ? windowFacts : []) + values.map(\.fact)
            if !facts.isEmpty {
                FactTiles(facts: facts)
                    .padding(.top, Theme.Spacing.m)
            }
        }
        // Holds the window on screen, so a new lead after a refresh never moves an open page
        .onChange(of: selected?.id, initial: true) { _, shown in window = shown }
    }

    /// One alternative to Gemini can use the overview's "Other models". Several need their own names.
    static func segments(_ windows: [AllowanceItem]) -> [SegmentedControl<MetricKey>.Segment] {
        let oneAlternative = windows.contains { $0.reach == .gating } && windows.count(where: { $0.reach == .partial }) == 1
        return windows.map { item in
            guard let pool = item.windowPool else { return .init(value: item.id, title: item.trackedName) }
            if item.reach == .gating { return .init(value: item.id, title: "\(pool) \(item.shortTitle)") }
            return .init(value: item.id, title: oneAlternative ? "Other models" : pool, detail: item.windowTitle)
        }
    }

    /// When the window opened, and what the last window left when the samples show it
    private func facts(_ item: AllowanceItem) -> [FactTiles.Fact] {
        let history = cache.quota(item.id).map { QuotaHistory(item: item, samples: $0, now: now) }
        var facts: [FactTiles.Fact] = []
        if let reset = item.allowance.resetsAt, let minutes = item.allowance.windowMinutes {
            facts.append(.init(title: "Window opened", value: Format.resetMoment(reset.addingTimeInterval(-Double(minutes) * 60), now: now)))
        }
        if let left = history?.lastWindowLeft {
            facts.append(.init(title: "Last window", value: left == 0 ? "All used" : "~\(Format.percent(left)) unused"))
        }
        return facts
    }
}

/// "Weekly limit … X Subscription" over a lone window, with the line that says who shares the pool
private struct WindowHeader: View {
    let title: String
    let pool: (name: String, note: String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .themeText(.label)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let pool {
                    Text(pool.name)
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                }
            }
            .lineLimit(1)
            if let pool {
                Text(pool.note)
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// "Weekly limits … Resets Thu 19:00" over the account row, "All models", and each model's row. A pool's section,
/// "Claude and GPT models", and "Included usage" list their rows the same way
struct LimitSection: View {
    let title: String
    let rows: [AllowanceItem]
    let now: Date
    /// The row's title in place of its label
    var rowTitle: (AllowanceItem) -> String? = { _ in nil }

    var body: some View {
        // A row without a reset disagrees, so it never reads as sharing the header's
        let resets = Set(rows.map { $0.allowance.resetsAt.map { ($0.timeIntervalSince1970 / 60).rounded() } })
        let shared = resets.count == 1 ? rows.first?.allowance.resetsAt : nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .themeText(.label)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let shared {
                    Text(AllowanceItem.sharedReset(shared, of: rows, now: now))
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                }
            }
            .lineLimit(1)
            .padding(.bottom, Theme.Spacing.xxs)
            ForEach(rows) { item in
                AllowanceRow(item: item, now: now, title: rowTitle(item), showsDetail: shared == nil)
            }
        }
    }
}

// MARK: - Featured reading

/// The featured reading with its provider's own units and detail visual. Without history it shows its summary, and a
/// pin that is not reporting shows why. The mark and name open the detail screen
struct FeaturedView: View {
    let reading: FeaturedReading
    /// The vendor's disruption, named after the provider in the header
    let serviceStatus: ProviderServiceStatus?
    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    let open: (PanelView.Route) -> Void

    private var model: ProviderModel { reading.model }

    /// What the block draws under its header
    enum Content {
        /// The lead's readout, its quota chart when it has a window, and the other window's compact row
        case allowance(AllowanceItem, chartsQuota: Bool, other: AllowanceItem?)
        case value(ValueItem, history: SeriesDescriptor?)
        /// Automatic's provider that only keeps history
        case history(SeriesDescriptor?)
        case notReporting
    }

    static func content(_ reading: FeaturedReading) -> Content {
        if reading.freshness == .notReporting { return .notReporting }
        switch reading.lead {
        // An included allowance without a window has nothing to chart
        case .allowance(let item): return .allowance(item, chartsQuota: item.allowance.windowMinutes != nil, other: reading.otherWindow)
        case .value(let item): return .value(item, history: reading.model.primarySeries)
        case nil: return .history(reading.model.primarySeries)
        }
    }

    var body: some View {
        block(Self.content(reading))
    }

    private func block(_ content: Content) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 0) {
                header
                switch content {
                case .allowance(let item, let chartsQuota, let other):
                    HeadroomReadout(item: item, now: now)
                        .padding(.top, 10)
                    if chartsQuota {
                        QuotaSection(item: item, store: store, now: now)
                            .padding(.top, 14)
                    }
                    if let other {
                        CompactAllowanceRow(item: other, now: now)
                            .padding(.top, Theme.Spacing.s)
                    }
                case .value(let item, let history):
                    ValueReadout(item: item)
                        .padding(.top, 10)
                    if let history {
                        FeaturedHistory(descriptor: history, now: now)
                            .padding(.top, 14)
                    }
                case .history(let series):
                    if let series {
                        FeaturedHistory(descriptor: series, now: now)
                            .padding(.top, 10)
                    }
                case .notReporting:
                    PinNotReporting(model: model, store: store)
                }
            }
            .padding(.horizontal, Theme.Spacing.m)
            .padding(.top, 14)
            .padding(.bottom, Theme.Spacing.m)
        }
    }

    private func openDetail() {
        if case .detail(let scopeID?, _) = reading.opening { preferences.selectScope(scopeID, for: model.provider) }
        open(.detail(model.row, opening: reading.opening))
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Button(action: openDetail) {
                HStack(spacing: Theme.Spacing.xs) {
                    ProviderMark(provider: model.provider, dimmed: reading.freshness != .live)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        AccountName(model: model)
                            .lineLimit(1)
                        if let serviceStatus {
                            ServiceStatePill(status: serviceStatus)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(featuredHeaderLabel(model, serviceStatus))
            .help(featuredHeaderHelp(serviceStatus))
            // The name and pill take their width before the spacer does, so the name truncates only when it must
            .layoutPriority(1)
            Spacer(minLength: 0)
            let captions = reading.captions
            if !captions.isEmpty {
                // A used-up part gives up the window's name before the name truncates for it
                ViewThatFits(in: .horizontal) {
                    ForEach(captions, id: \.self) { caption in
                        Text(caption)
                            .themeText(.caption)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .fixedSize()
                    }
                }
                .padding(.trailing, Theme.Spacing.xxs)
            }
            // Paper draws the bare 14 pt star at the edge; the hit area stays 28 pt
            FavoriteButton(row: model.row, preferences: preferences)
                .padding(-7)
        }
    }
}

/// The header's own help hides the pill's, so it carries the vendor's summary: "Show details · Outage: Partial System Outage"
private func featuredHeaderHelp(_ status: ProviderServiceStatus?) -> String {
    status.map { "Show details · \($0.state.label): \($0.summary)" } ?? "Show details"
}

/// "Codex details", then the vendor's disruption: "Codex details, Outage, Partial System Outage"
private func featuredHeaderLabel(_ model: ProviderModel, _ status: ProviderServiceStatus?) -> String {
    (["\(model.fullName) details"] + (status.map { [$0.state.label, $0.summary] } ?? [])).joined(separator: ", ")
}

/// A pin that is not reporting, in the featured block and the detail it opens
struct PinNotReporting: View {
    enum Shown: Equatable {
        case loading
        /// The provider's own recovery, when its account needs sign-in or is failing
        case recovery(SourceFailure)
        case notReporting
    }

    let model: ProviderModel
    @ObservedObject var store: UsageStore

    static func shown(_ model: ProviderModel) -> Shown {
        if model.phase == .loading { return .loading }
        if let failure = model.limitsRecovery ?? model.failure { return .recovery(failure) }
        return .notReporting
    }

    var body: some View {
        switch Self.shown(model) {
        case .loading:
            SkeletonBar(width: 140, height: 40)
                .padding(.top, 10)
        case .recovery(let failure):
            AccountRecovery(model: model, failure: failure, store: store)
        case .notReporting:
            StateBlock<EmptyView>(title: "Not reporting", detail: "\(model.name) no longer reports this reading. Choose another in Customize.",
                                  isError: false)
        }
    }
}

private struct FeaturedHistory: View {
    let descriptor: SeriesDescriptor
    let now: Date

    @Environment(\.historyCache) private var cache

    var body: some View {
        if let series = cache.daily(descriptor, range: .seven, now: now), series.recordedTotal != nil {
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle(title: descriptor.metricTitle, caption: [descriptor.scopeLabel, descriptor.dayBasis].compactMap { $0 }.joined(separator: " · "))
                DailyUsageChart(reader: SeriesReader(series: series, now: now), height: 106)
            }
        }
    }
}

/// Outline when not a favorite, filled when it is. Toggling changes the overview order immediately. With the mouse,
/// the star shrinks while held and lifts past full size when it becomes a favorite; Space and Return only toggle
struct FavoriteButton: View {
    let row: RowID
    @ObservedObject var preferences: Preferences

    @State private var starScale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isFavorite = preferences.isFavorite(row)
        IconButton(icon: isFavorite ? .starFilled : .star, label: isFavorite ? "Remove from favorites" : "Add to favorites",
                   tint: isFavorite ? Theme.Colors.neutral10 : Theme.Colors.neutral8, iconScale: starScale, onPointerPress: press) {
            preferences.toggleFavorite(row)
            release(lifting: !isFavorite && PointerEvent.isCurrent)
        }
        .accessibilityAddTraits(isFavorite ? .isSelected : [])
    }

    private func press(_ pressed: Bool) {
        guard !reduceMotion else { return }
        if pressed {
            withAnimation(Theme.Motion.Egg.starPress) { starScale = Theme.Motion.Egg.starPressScale }
        } else if starScale == Theme.Motion.Egg.starPressScale {
            // A drag off the star, or a release seen before the action. A following action retargets the spring
            withAnimation(Theme.Motion.Egg.starRelease) { starScale = 1 }
        }
    }

    private func release(lifting: Bool) {
        guard lifting, !reduceMotion else {
            if starScale != 1 { withAnimation(reduceMotion ? nil : Theme.Motion.Egg.starRelease) { starScale = 1 } }
            return
        }
        withAnimation(Theme.Motion.Egg.starLift) {
            starScale = Theme.Motion.Egg.starLiftScale
        } completion: {
            withAnimation(Theme.Motion.Egg.starSettle) { starScale = 1 }
        }
    }
}
