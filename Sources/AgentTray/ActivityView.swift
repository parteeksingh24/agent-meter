import AgentTrayCore
import SwiftUI

/// Daily history for one unit: Tokens offers Daily, Calendar, and Providers; Cost offers Daily and Calendar.
/// The range Select is shared, so the two tabs compare the same window. A series Select replaces the chart
/// title only when the unit keeps several histories, such as account and this machine.
struct ActivityView: View {
    enum Unit: String {
        case tokens, cost
    }

    enum Mode: String, CaseIterable, Identifiable {
        case daily, calendar, providers
        var id: Self { self }
        var title: String {
            switch self {
            case .daily: "Daily"
            case .calendar: "Calendar"
            case .providers: "Providers"
            }
        }
    }

    let model: ProviderModel
    let unit: Unit
    @ObservedObject var store: UsageStore
    let now: Date
    /// The view picker sits 16 pt under tabs and 12 pt under a section divider
    var underTabs = true

    @AppStorage("AgentTray.activityRange") private var rangeDays = HistoryRange.thirty.rawValue
    @AppStorage("AgentTray.tokensView") private var tokensMode = Mode.daily.rawValue
    @AppStorage("AgentTray.costView") private var costMode = Mode.daily.rawValue
    @State private var selectedSeries: SeriesKey?
    @State private var lastCompletedRequest: History?
    @Environment(\.historyCache) private var cache

    private var range: HistoryRange { HistoryRange(rawValue: rangeDays) ?? .thirty }
    private var modes: [Mode] { unit == .tokens ? Mode.allCases : [.daily, .calendar] }
    private var mode: Mode {
        let stored = Mode(rawValue: unit == .tokens ? tokensMode : costMode) ?? .daily
        return modes.contains(stored) ? stored : .daily
    }

    private var modeBinding: Binding<Mode> {
        Binding(get: { mode }, set: { next in
            if unit == .tokens { tokensMode = next.rawValue } else { costMode = next.rawValue }
        })
    }

    var body: some View {
        let descriptor = unitSeries.first { $0.key == selectedSeries } ?? defaultSeries
        VStack(alignment: .leading, spacing: 0) {
            SegmentedControl(
                selection: modeBinding,
                segments: modes.map { .init(value: $0, title: $0.title) },
                accessibilityLabel: Text("Chart view")
            )
            .padding(.top, underTabs ? Theme.Spacing.m : Theme.Spacing.s)
            if let descriptor {
                readout(Self.readoutSeries(mode: mode, selected: descriptor, machine: machineSeries))
                    .padding(.top, 14)
                VStack(alignment: .leading, spacing: 6) {
                    header(descriptor)
                    // Every view stays laid out, so the stack takes the tallest one's height for this range and a
                    // switch never resizes the panel. Only the selected view draws, and a switch is a cut
                    ZStack(alignment: .topLeading) {
                        ForEach(modes) { layer in
                            content(layer, descriptor)
                                .modifier(ModeLayer(isSelected: layer == mode))
                        }
                    }
                }
                .padding(.top, 18)
            }
        }
        .task(id: LoadKey(history: history(descriptor), revision: store.revision)) {
            let history = history(descriptor)
            await cache.loadDaily(requested(descriptor), store: store, now: now)
            if !Task.isCancelled { lastCompletedRequest = history }
        }
    }

    /// Account history before this machine's transcripts, within the tab's unit
    private var defaultSeries: SeriesDescriptor? {
        unitSeries.first { $0.scope.kind != .machine } ?? unitSeries.first
    }

    private var unitSeries: [SeriesDescriptor] {
        model.series.filter { Self.matches($0.key.metric, unit: unit) }
    }

    static func matches(_ metric: SeriesMetric, unit: Unit) -> Bool {
        switch (unit, metric) {
        case (.tokens, .tokens), (.tokens, .inputTokens), (.tokens, .outputTokens): true
        case (.cost, .estimatedCost), (.cost, .actualCost): true
        default: false
        }
    }

    /// The readout's words. Tokens count tokens. An estimate with a rate basis is "at API rates"; Grok's own
    /// estimate, which has none, is "estimated". A bill is not labeled as an estimate.
    static func readoutCaption(metric: SeriesMetric, rateBasis: String?) -> String {
        switch metric {
        case .tokens, .inputTokens, .outputTokens: "tokens"
        case .requests: "requests"
        case .estimatedCost: rateBasis == nil ? "estimated" : "at API rates"
        case .actualCost, .includedCost: "actual"
        }
    }

    /// Providers shows the series the donut uses. Daily and Calendar keep the selected series.
    static func readoutSeries(mode: Mode, selected: SeriesDescriptor, machine: SeriesDescriptor?) -> SeriesDescriptor {
        mode == .providers ? (machine ?? selected) : selected
    }

    struct HistoryHeading: Equatable {
        var title: String
        var caption: String
    }

    /// Providers always names the anchor series, including when the unit has only one. Other modes keep "Tokens per day".
    static func historyHeading(mode: Mode, descriptor: SeriesDescriptor, machine: SeriesDescriptor?) -> HistoryHeading {
        if mode == .providers {
            let anchor = machine ?? descriptor
            return HistoryHeading(title: anchor.metricTitle, caption: anchor.scopeLabel)
        }
        return HistoryHeading(title: "\(descriptor.unitTitle) per day", caption: descriptor.scopeLabel)
    }

    /// How an estimated-cost figure is read. A missing amount is not unpriced: the cost series may have failed to load.
    /// Explicit coverage with priced tokens at 0 and unpriced tokens above 0 is unpriced, including when quiet days recorded $0.
    /// A recorded zero with no pricing metadata stays an older reading when a comparable token series is positive.
    enum EstimateKind: Equatable { case amount, unpriced, missing }

    struct EstimateEvidence: Equatable {
        var amount: Decimal?
        var pricing: PricingCoverage?
        var hasUnmeasuredRecordedDays: Bool = false
    }

    /// Sum of recorded amounts, plus pricing from every day that carries it, including a missing day.
    static func estimateEvidence(days: [UsageDay]) -> EstimateEvidence {
        var amount: Decimal = 0
        var recorded = false
        var pricing: PricingCoverage?
        var hasUnmeasuredRecordedDays = false
        for day in days {
            if case let .recorded(value, _) = day.value {
                amount += value
                recorded = true
                if day.pricing == nil { hasUnmeasuredRecordedDays = true }
            }
            if let dayPricing = day.pricing {
                pricing = pricing.map { $0 + dayPricing } ?? dayPricing
            }
        }
        return EstimateEvidence(amount: recorded ? amount : nil, pricing: pricing,
                                hasUnmeasuredRecordedDays: hasUnmeasuredRecordedDays)
    }

    static func estimateKind(amount: Decimal?, tokenAmount: Decimal?, pricing: PricingCoverage?) -> EstimateKind {
        if let amount, amount != 0 { return .amount }
        if pricing?.isUnpriced == true { return .unpriced }
        guard amount != nil else { return .missing }
        if let pricing, pricing.pricedTokens > 0 { return .amount }
        if (tokenAmount ?? 0) > 0 { return pricing == nil ? .unpriced : .missing }
        return .amount
    }

    static func coverageLabel(pricing: PricingCoverage?, kind: EstimateKind, hasUnmeasuredRecordedDays: Bool = false) -> String? {
        guard kind == .amount, !hasUnmeasuredRecordedDays else { return nil }
        return Format.pricingCoverage(pricing)
    }

    /// Tokens beside an estimate only when scope, dataset, and day basis match. A different dataset is not evidence.
    static func tokenCompanion(candidates: [SeriesDescriptor], of descriptor: SeriesDescriptor) -> SeriesDescriptor? {
        guard case .estimatedCost = descriptor.key.metric else { return nil }
        return candidates.first { candidate in
            matches(candidate.key.metric, unit: .tokens)
                && candidate.key.scopeID == descriptor.key.scopeID
                && candidate.key.dataset == descriptor.key.dataset
                && candidate.key.timeZoneID == descriptor.key.timeZoneID
        }
    }

    struct ReadoutPresentation: Equatable {
        var text: String
        var caption: String
        var hidden: Bool
    }

    /// Hidden while the series has not loaded, so the line keeps its height. A loaded gap does not become zero.
    static func readoutPresentation(metric: SeriesMetric, rateBasis: String?, loaded: Bool, amount: Decimal?, pricing: PricingCoverage?, tokenAmount: Decimal?) -> ReadoutPresentation {
        let caption = readoutCaption(metric: metric, rateBasis: rateBasis)
        if !loaded { return ReadoutPresentation(text: "0", caption: caption, hidden: true) }
        if case .estimatedCost(let currency) = metric {
            switch estimateKind(amount: amount, tokenAmount: tokenAmount, pricing: pricing) {
            case .amount:
                return ReadoutPresentation(text: Format.cost(amount ?? 0, currency: currency), caption: caption, hidden: false)
            case .unpriced:
                return ReadoutPresentation(text: "Unpriced", caption: "", hidden: false)
            case .missing:
                return ReadoutPresentation(text: "0", caption: caption, hidden: true)
            }
        }
        guard let amount else { return ReadoutPresentation(text: "0", caption: caption, hidden: true) }
        return ReadoutPresentation(text: readoutText(amount: amount, metric: metric), caption: caption, hidden: false)
    }

    static func readoutText(amount: Decimal, metric: SeriesMetric) -> String {
        switch metric {
        case .tokens, .inputTokens, .outputTokens, .requests:
            Format.compact(amount)
        case .estimatedCost(let currency):
            // The caption carries "at API rates" or "estimated". Format.estimate would repeat it in the figure.
            Format.cost(amount, currency: currency)
        case .actualCost(let currency), .includedCost(let currency):
            Format.money(amount, currency: currency)
        }
    }

    /// Providers compares this machine's transcripts across providers, whatever Daily and Calendar show
    private var machineSeries: SeriesDescriptor? {
        guard unit == .tokens else { return nil }
        return unitSeries.first { $0.scope.kind == .machine && { if case .tokens = $0.key.metric { true } else { false } }($0) }
    }

    private struct History: Hashable {
        let series: [SeriesKey]
        let days: [Date]
    }

    private struct LoadKey: Hashable {
        let history: History
        let revision: Int
    }

    private func history(_ descriptor: SeriesDescriptor?) -> History {
        let requested = requested(descriptor)
        return History(series: requested.map(\.key), days: requested.map { $0.dayStamp(now) })
    }

    /// Providers is always laid out on Tokens, even under another view, so its peers load with the shown series
    private func requested(_ descriptor: SeriesDescriptor?) -> [SeriesDescriptor] {
        guard let descriptor else { return [] }
        guard unit == .tokens else { return [descriptor] + (tokenCompanion(of: descriptor).map { [$0] } ?? []) }
        let anchor = machineSeries.flatMap { $0.key == descriptor.key ? nil : $0 }
        return [descriptor] + (anchor.map { [$0] } ?? []) + peers
    }

    /// The token series with the same scope, dataset, and day basis as an estimate.
    private func tokenCompanion(of descriptor: SeriesDescriptor) -> SeriesDescriptor? {
        Self.tokenCompanion(candidates: model.series, of: descriptor)
    }

    /// Every other provider's token series, account history first, as `ProviderShares` takes the first per provider
    private var peers: [SeriesDescriptor] {
        guard unit == .tokens else { return [] }
        return MeterProvider.allCases.filter { $0 != model.provider }.flatMap { provider in
            store.series(for: provider)
                .filter { if case .tokens = $0.key.metric { true } else { false } }
                .sorted { ($0.scope.kind == .machine ? 1 : 0) < ($1.scope.kind == .machine ? 1 : 0) }
        }
    }

    /// Header caption options, longest first, so the chart header shortens instead of truncating at the panel width.
    /// Drops lower-priority qualifiers in order: day basis, pricing coverage, then scope (preserving active backfill status).
    static func headerCaptions(scope: String?, backfilling: Bool, coverage: String?, dayBasis: String?) -> [String] {
        let status = backfilling ? "updating history…" : nil
        let candidates: [[String?]] = [
            [scope, status, coverage, dayBasis],
            [scope, status, coverage],
            [scope, status],
            backfilling ? [status] : [],
        ]
        var result: [String] = []
        for parts in candidates {
            let filtered = parts.compactMap { $0 }.filter { !$0.isEmpty }
            guard let first = filtered.first else { continue }
            let joined = ([first.capitalizedFirst] + filtered.dropFirst()).joined(separator: " · ")
            if !result.contains(joined) { result.append(joined) }
        }
        return result
    }

    /// Full header caption text (for hover tooltips, VoiceOver, and single-string callers)
    static func headerCaption(scope: String?, backfilling: Bool, coverage: String?, dayBasis: String?) -> String {
        headerCaptions(scope: scope, backfilling: backfilling, coverage: coverage, dayBasis: dayBasis).first ?? ""
    }

    /// Hover help for the chart header: explains partial pricing whenever shown, and preserves full text when shortened
    static func headerHelp(captions: [String], hasCoverage: Bool) -> String? {
        guard let full = captions.first else { return nil }
        if hasCoverage {
            return "\(full). Cost counts only tokens with a listed API rate."
        }
        return captions.count > 1 ? full : nil
    }

    /// VoiceOver text for the range readout, appending active backfill status and partial pricing coverage
    static func readoutAccessibilityText(presentation: ReadoutPresentation, backfilling: Bool, coverage: String? = nil) -> String {
        let base = presentation.caption.isEmpty ? presentation.text : "\(presentation.text) \(presentation.caption)"
        let extras = [backfilling ? "updating history" : nil, coverage].compactMap { $0 }
        return extras.isEmpty ? base : ([base] + extras).joined(separator: ", ")
    }

    /// The range total, with the range Select beside it. A miss keeps the line's height.
    /// The figure groups its own words. The Select stays its own control.
    private func readout(_ descriptor: SeriesDescriptor) -> some View {
        let series = shown(descriptor)
        let evidence = series.map { Self.estimateEvidence(days: $0.days) }
        let tokenTotal = tokenAmount(matching: descriptor)
        let presentation = Self.readoutPresentation(metric: descriptor.key.metric, rateBasis: descriptor.rateBasis,
                                                     loaded: series != nil, amount: evidence?.amount, pricing: evidence?.pricing,
                                                     tokenAmount: tokenTotal)
        let coverage: String? = {
            guard case .estimatedCost = descriptor.key.metric, let evidence else { return nil }
            let kind = Self.estimateKind(amount: evidence.amount, tokenAmount: tokenTotal, pricing: evidence.pricing)
            return Self.coverageLabel(pricing: evidence.pricing, kind: kind,
                                      hasUnmeasuredRecordedDays: evidence.hasUnmeasuredRecordedDays)
        }()
        let backfilling = store.isBackfilling(descriptor)
        return HStack(alignment: .bottom) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(presentation.text)
                    .themeText(.display)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if !presentation.caption.isEmpty {
                    Text(presentation.caption)
                        .themeText(.body)
                        .foregroundStyle(Theme.Colors.neutral7)
                        .lineLimit(1)
                }
            }
            .opacity(presentation.hidden ? 0 : 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(Self.readoutAccessibilityText(presentation: presentation, backfilling: backfilling, coverage: coverage)))
            .accessibilityHidden(presentation.hidden)
            Spacer(minLength: Theme.Spacing.s)
            SelectField(
                selection: Binding(get: { range }, set: { rangeDays = $0.rawValue }),
                options: HistoryRange.allCases.map { .init(value: $0, title: "Last \($0.rawValue) days") },
                accessibilityLabel: Text("Date range"),
                width: 108,
                reservesWidestOption: true
            )
        }
    }

    private func tokenAmount(matching descriptor: SeriesDescriptor) -> Decimal? {
        tokenCompanion(of: descriptor).flatMap { shown($0)?.recordedTotal?.amount }
    }

    private func header(_ descriptor: SeriesDescriptor) -> some View {
        let backfilling = store.isBackfilling(descriptor)
        return HStack(spacing: Theme.Spacing.xs) {
            if mode == .providers {
                let heading = Self.historyHeading(mode: mode, descriptor: descriptor, machine: machineSeries)
                let anyBackfilling = ([machineSeries].compactMap { $0 } + peers).contains { store.isBackfilling($0) }
                let captions = Self.headerCaptions(scope: heading.caption, backfilling: anyBackfilling, coverage: nil, dayBasis: nil)
                SectionTitle(title: heading.title, captions: captions)
            } else if unitSeries.count > 1 {
                let sharedScope = Set(unitSeries.map(\.scopeLabel)).count == 1
                let coverage = coverageNote(descriptor)
                let captions = Self.headerCaptions(scope: sharedScope ? descriptor.scopeLabel : nil,
                                                   backfilling: backfilling,
                                                   coverage: coverage,
                                                   dayBasis: descriptor.dayBasis)
                SelectField(
                    selection: Binding(get: { descriptor.key }, set: { selectedSeries = $0 }),
                    options: unitSeries.map { .init(value: $0.key, title: sharedScope ? $0.metricTitle : "\($0.metricTitle) · \($0.scopeLabel)") },
                    accessibilityLabel: Text("History")
                )
                caption(captions, help: Self.headerHelp(captions: captions, hasCoverage: coverage != nil))
            } else {
                let coverage = coverageNote(descriptor)
                let captions = Self.headerCaptions(scope: descriptor.scopeLabel,
                                                   backfilling: backfilling,
                                                   coverage: coverage,
                                                   dayBasis: descriptor.dayBasis)
                SectionTitle(title: "\(descriptor.unitTitle) per day",
                             captions: captions,
                             help: Self.headerHelp(captions: captions, hasCoverage: coverage != nil))
            }
            Spacer(minLength: 0)
        }
    }

    /// "92% of tokens priced" when the shown estimate is a number and some known tokens had no listed price
    private func coverageNote(_ descriptor: SeriesDescriptor) -> String? {
        guard case .estimatedCost = descriptor.key.metric, let series = shown(descriptor) else { return nil }
        let evidence = Self.estimateEvidence(days: series.days)
        let kind = Self.estimateKind(amount: evidence.amount, tokenAmount: tokenAmount(matching: descriptor), pricing: evidence.pricing)
        return Self.coverageLabel(pricing: evidence.pricing, kind: kind,
                                  hasUnmeasuredRecordedDays: evidence.hasUnmeasuredRecordedDays)
    }

    @ViewBuilder
    private func caption(_ options: [String], help: String?) -> some View {
        if let full = options.first {
            let view = Group {
                if options.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        ForEach(options, id: \.self) { text in
                            Text(text)
                                .themeText(.caption)
                                .foregroundStyle(Theme.Colors.neutral7)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Text(options.last ?? full)
                            .themeText(.caption)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .lineLimit(1)
                    }
                    .accessibilityLabel(Text(full))
                } else {
                    Text(full)
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                        .lineLimit(1)
                }
            }
            if let help {
                view.help(help)
            } else {
                view
            }
        }
    }

    private func shown(_ descriptor: SeriesDescriptor) -> DailySeries? {
        cache.daily(descriptor, range: range, now: now)
    }

    @ViewBuilder
    private func content(_ layer: Mode, _ descriptor: SeriesDescriptor) -> some View {
        if layer == .providers {
            providers(descriptor)
                .padding(.top, Theme.Spacing.xs)
        } else if let series = shown(descriptor) {
            let reader = SeriesReader(series: series, now: now)
            switch layer {
            case .calendar:
                CalendarChart(reader: reader)
                    .padding(.top, Theme.Spacing.xs)
            default:
                DailyUsageChart(reader: reader)
            }
        } else {
            Color.clear.frame(height: 136 + AxisLabelRow.height)
        }
    }

    @ViewBuilder
    private func providers(_ descriptor: SeriesDescriptor) -> some View {
        let anchor = shown(machineSeries ?? descriptor)
        let others = peers.compactMap(shown)
        if let anchor, others.count == peers.count || lastCompletedRequest == history(descriptor) {
            if let shares = ProviderShares(anchor: anchor, others: others) {
                ShareDonut(shares: shares)
            } else {
                SharesUnavailable()
            }
        } else {
            Color.clear.frame(height: ShareDonut.side)
        }
    }
}

/// An unselected view keeps its size in the Activity stack but draws nothing and takes no pointer, focus, or VoiceOver.
/// `.hidden()` can't toggle without a new identity, which would rebuild every chart on each switch
struct ModeLayer: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .disabled(!isSelected)
            .accessibilityHidden(!isSelected)
    }
}
