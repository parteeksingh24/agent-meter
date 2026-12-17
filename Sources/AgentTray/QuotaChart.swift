import AgentTrayCore
import Charts
import SwiftUI

/// Percent left over time from the app's own timestamped observations. A reset draws a rule and never connects.
/// An unsampled stretch inside one window joins its two readings with round dots; any other unsampled stretch,
/// including the one before the first sample, draws a dotted "no data" gap on the floor.
/// Without samples it draws the empty grid at full height, so the first sample doesn't move the screen
struct QuotaChart: View {
    let item: AllowanceItem
    let samples: [QuotaSample]
    let now: Date
    /// 106 pt without an axis column on the overview, 152 pt with one in detail, as Paper draws them
    var height: CGFloat = 106
    var showsYAxis = false
    /// The selected sample by its time, never by array position, so reloaded or newer samples can't be over-indexed
    @State private var selectedTime: Date?
    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @Environment(\.accentChoice) private var accent

    var body: some View {
        let history = QuotaHistory(item: item, samples: samples, now: now)
        Chart {
            dataMarks(history)
            annotationMarks(history)
            if !showsYAxis {
                // The overview's grid without an axis column: a dashed midline and the baseline
                RuleMark(y: .value("Half", 50))
                    .foregroundStyle(Theme.Chart.gridLine)
                    .lineStyle(StrokeStyle(lineWidth: Theme.Chart.gridLineWidth, dash: Theme.Chart.gridDash))
                RuleMark(y: .value("Floor", 0))
                    .foregroundStyle(Theme.Chart.baseline)
                    .lineStyle(StrokeStyle(lineWidth: Theme.Chart.gridLineWidth))
            }
        }
        .chartXScale(domain: history.domain)
        .chartYScale(domain: 0...100)
        .chartXAxis(.hidden)
        .chartYAxis(showsYAxis ? .automatic : .hidden)
        .chartYAxis { yAxis }
        .chartOverlay { proxy in overlay(proxy, history: history) }
        // Headroom above 100%: 14 pt for detail's top label, 8 pt on the overview, as Paper draws them
        .frame(height: height - (showsYAxis ? 14 : 10))
        .padding(.top, showsYAxis ? 14 : 8)
        .padding(.bottom, (showsYAxis ? 0 : 2) + AxisLabelRow.height)
        .focusable(!history.points.isEmpty)
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            if focused, history.point(at: selectedTime) == nil { selectedTime = history.points.last?.time }
            if !focused, !isHovering { selectedTime = nil }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
            selectedTime = history.step(from: selectedTime, key: press.key)?.time
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(item.windowTitle) history, percent left"))
        .accessibilityValue(Text(history.point(at: selectedTime).map { "\(history.sampleTitle($0.time)): \(Format.left($0.left)) left" }
            ?? ([history.summary] + [history.estimateDescription].compactMap { $0 }).joined(separator: ". ")))
        // A selected sample replaces the summary, which is where the unselected chart says this
        .accessibilityHint(Text(history.point(at: selectedTime) != nil && !history.bridges.isEmpty
            ? "Dotted connections were not sampled. Adjust to move between samples" : "Adjust to move between samples"))
        .accessibilityAdjustableAction { direction in
            selectedTime = history.step(from: selectedTime, key: direction == .increment ? .rightArrow : .leftArrow)?.time
        }
    }

    /// Hover target, in-plot labels, the date axis, and the tooltip, placed through the chart proxy
    private func overlay(_ proxy: ChartProxy, history: QuotaHistory) -> some View {
        GeometryReader { geometry in
            let plot = proxy.plotFrame.map { geometry[$0] } ?? .zero
            let labels = PlotLabels(history: history, proxy: proxy, plot: plot)
            // Drawn here rather than as RuleMarks, which stop at the plot's top
            Path { path in
                for x in labels.rules {
                    path.move(to: CGPoint(x: x, y: plot.minY - 6))
                    path.addLine(to: CGPoint(x: x, y: plot.maxY))
                }
            }
            .stroke(Theme.Chart.resetRule, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.resetDash))
            .allowsHitTesting(false)
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onContinuousHover { phase in hover(phase, proxy: proxy, plot: plot, history: history) }
            ForEach(labels.resets, id: \.self) { x in
                PlotLabel(text: "reset", color: Theme.Chart.resetLabel, x: x, bottom: plot.maxY - 2, anchor: .leading)
            }
            ForEach(labels.gaps, id: \.self) { x in
                PlotLabel(text: "no data", color: Theme.Chart.axisLabel, x: x, bottom: plot.maxY - Theme.Spacing.xxs, anchor: .center)
            }
            // A ray that ends on or rounds to the floor carries no label. The readout says when, if announced
            if let estimate = history.estimate, estimate.showsPlotLabel, let point = labels.estimate {
                // Knocked out of the gridlines and dashes it crosses. Placed through a Layout so an unplaceable label
                // collapses synchronously on the first pass instead of clamping onto ink
                EstimateLabelLayout(point: point, ink: labels.ink, plot: plot) {
                    Text("~\(Format.percent(estimate.left))")
                        .themeText(.axis)
                        .foregroundStyle(Theme.Chart.axisLabel)
                        .lineLimit(1)
                        .padding(.horizontal, Theme.Chart.labelKnockoutInset)
                        .background(Theme.Colors.neutral1)
                        .clipped()
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            AxisLabelRow(labels: labels.axis, plot: plot, width: geometry.size.width)
            if history.points.isEmpty {
                // Knocked out of the dashed midline it sits on
                Text("History starts when Agent Meter records this limit")
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .padding(.horizontal, Theme.Spacing.xs)
                    .background(Theme.Colors.neutral1)
                    .position(x: plot.midX, y: plot.midY)
                    .allowsHitTesting(false)
            }
            if let tooltip = labels.tooltip(history.point(at: selectedTime)) {
                ChartTooltip(title: tooltip.title, value: tooltip.value)
                    .modifier(QuotaTooltipPlacement(point: tooltip.point, plot: plot))
            }
        }
    }

    private func hover(_ phase: HoverPhase, proxy: ChartProxy, plot: CGRect, history: QuotaHistory) {
        switch phase {
        case .active(let location):
            isHovering = true
            // 12 pt of reach, so empty stretches such as the time before the first sample select nothing
            let reach = 12 * history.domain.upperBound.timeIntervalSince(history.domain.lowerBound) / plot.width
            selectedTime = proxy.value(atX: location.x - plot.minX, as: Date.self).flatMap { history.nearest(to: $0, within: reach) }?.time
        case .ended:
            isHovering = false
            if !isFocused { selectedTime = nil }
        }
    }

    @ChartContentBuilder
    private func dataMarks(_ history: QuotaHistory) -> some ChartContent {
        // Drawn before the runs, so a bridge's end dots sit under the lines it joins
        ForEach(history.bridges) { bridge in
            bridgeMark(bridge.from, bridge: bridge)
            bridgeMark(bridge.to, bridge: bridge)
        }
        ForEach(history.drawn) { point in
            LineMark(x: .value("Time", point.time), y: .value("Left", point.left), series: .value("Segment", "s\(point.segment)"))
                .foregroundStyle(accent.ink)
                .lineStyle(StrokeStyle(lineWidth: Theme.Chart.lineWidth, lineCap: .round, lineJoin: .round))
        }
        ForEach(history.isolated) { point in
            PointMark(x: .value("Time", point.time), y: .value("Left", point.left))
                .foregroundStyle(accent.ink)
                .symbolSize(16)
        }
    }

    /// The line's own ink and width as round dots: one series with the runs it joins, without claiming a path between them
    private func bridgeMark(_ point: QuotaHistory.Point, bridge: QuotaHistory.Bridge) -> some ChartContent {
        LineMark(x: .value("Time", point.time), y: .value("Left", point.left), series: .value("Segment", "b\(bridge.id)"))
            .foregroundStyle(accent.ink)
            .lineStyle(StrokeStyle(lineWidth: Theme.Chart.lineWidth, lineCap: .round, dash: Theme.Chart.bridgeDash))
    }

    @ChartContentBuilder
    private func annotationMarks(_ history: QuotaHistory) -> some ChartContent {
        ForEach(history.gaps, id: \.start) { GapMark(gap: $0) }
        if let estimate = history.estimate, let current = history.current {
            LineMark(x: .value("Time", current.time), y: .value("Left", current.left), series: .value("Segment", "estimate"))
                .foregroundStyle(Theme.Chart.projection)
                .lineStyle(StrokeStyle(lineWidth: Theme.Border.s, lineCap: .round, dash: Theme.Chart.projectionDash))
            LineMark(x: .value("Time", estimate.time), y: .value("Left", estimate.left), series: .value("Segment", "estimate"))
                .foregroundStyle(Theme.Chart.projection)
                .lineStyle(StrokeStyle(lineWidth: Theme.Border.s, lineCap: .round, dash: Theme.Chart.projectionDash))
            PointMark(x: .value("Time", estimate.time), y: .value("Left", estimate.left))
                .symbol { ringedPoint(fill: Theme.Colors.neutral1, ring: Theme.Colors.neutral6, radius: Theme.Chart.projectionPointRadius, ringWidth: Theme.Border.s) }
        }
        if let current = history.current {
            PointMark(x: .value("Time", current.time), y: .value("Left", current.left))
                .symbol { ringedPoint(fill: accent.ink, ring: Theme.Colors.neutral1, radius: Theme.Chart.currentPointRadius, ringWidth: Theme.Chart.currentPointRing) }
        }
        if let point = history.point(at: selectedTime) {
            RuleMark(x: .value("Selected", point.time))
                .foregroundStyle(Theme.Chart.selectionRule)
                .lineStyle(StrokeStyle(lineWidth: Theme.Chart.selectionRuleWidth))
            PointMark(x: .value("Time", point.time), y: .value("Left", point.left))
                .symbol {
                    ZStack {
                        Circle()
                            .fill(accent.fill.transparent(0.35))
                            .frame(width: 21, height: 21)
                        ringedPoint(fill: accent.fill, ring: accent.ink, radius: 6, ringWidth: Theme.Chart.lineWidth)
                    }
                }
        }
    }

    /// Detail's grid and labels: the top line, a dashed midline, the baseline, and 100, 50, 0%
    @AxisContentBuilder
    private var yAxis: some AxisContent {
        AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
            let tick = value.as(Int.self) ?? 0
            AxisGridLine(stroke: tick == 50
                ? StrokeStyle(lineWidth: Theme.Chart.gridLineWidth, dash: Theme.Chart.gridDash)
                : StrokeStyle(lineWidth: Theme.Chart.gridLineWidth))
                .foregroundStyle(tick == 100 ? Theme.Chart.gridTop : Theme.Chart.gridLine)
            AxisValueLabel {
                Text(tick == 0 ? "0%" : "\(tick)")
                    .themeText(.axis)
                    .foregroundStyle(Theme.Chart.axisLabel)
            }
        }
    }

    private func ringedPoint(fill: ThemeColor, ring: ThemeColor, radius: CGFloat, ringWidth: CGFloat) -> some View {
        Circle()
            .fill(fill)
            .overlay { Circle().strokeBorder(ring, lineWidth: ringWidth) }
            .frame(width: radius * 2 + ringWidth, height: radius * 2 + ringWidth)
    }
}

/// Plot-space positions for the quota chart's labels. A gap label is dropped when it would sit on a "reset"
/// label, which starts 4 pt right of its rule and is about 30 pt wide; the dotted line still marks the gap
private struct PlotLabels {
    let resets: [CGFloat]
    /// Observed resets and the next one
    let rules: [CGFloat]
    let gaps: [CGFloat]
    let estimate: CGPoint?
    let ink: PlotInk
    let axis: [AxisLabelRow.Label]
    private let history: QuotaHistory
    private let proxy: ChartProxy
    private let plot: CGRect

    init(history: QuotaHistory, proxy: ChartProxy, plot: CGRect) {
        self.history = history
        self.proxy = proxy
        self.plot = plot
        let position: (Date, Double) -> CGPoint? = { time, left in
            guard let x = proxy.position(forX: time), let y = proxy.position(forY: left) else { return nil }
            return CGPoint(x: plot.minX + x, y: plot.minY + y)
        }
        let resetXs: [CGFloat] = history.resets.compactMap { proxy.position(forX: $0) }
        resets = resetXs.map { plot.minX + $0 + Theme.Spacing.xxs }
        rules = (resetXs + [history.upcomingReset.flatMap { proxy.position(forX: $0) }].compactMap { $0 }).map { plot.minX + $0 }
        var gaps: [CGFloat] = []
        for gap in history.gaps where gap.isLabeled {
            guard let start = proxy.position(forX: gap.start), let end = proxy.position(forX: gap.end) else { continue }
            let center = (start + end) / 2
            if resetXs.allSatisfy({ abs($0 + 19 - center) > 42 }) { gaps.append(plot.minX + center) }
        }
        self.gaps = gaps
        let estimatePoint = history.estimate.flatMap { position($0.time, $0.left) }
        let currentPoint = history.current.flatMap { position($0.time, $0.left) }
        estimate = estimatePoint

        // All plotted ink the estimate label must clear: recorded runs, bridges, the forecast ray, and point marks
        var segments: [PlotInk.Segment] = []
        let lineHalf = Theme.Chart.lineWidth / 2
        let drawn = history.drawn.compactMap { point in position(point.time, point.left).map { (point.segment, $0) } }
        for (a, b) in zip(drawn, drawn.dropFirst()) where a.0 == b.0 {
            segments.append(.init(from: a.1, to: b.1, halfWidth: lineHalf))
        }
        for bridge in history.bridges {
            if let from = position(bridge.from.time, bridge.from.left), let to = position(bridge.to.time, bridge.to.left) {
                segments.append(.init(from: from, to: to, halfWidth: lineHalf))
            }
        }
        if let currentPoint, let estimatePoint {
            segments.append(.init(from: currentPoint, to: estimatePoint, halfWidth: Theme.Border.s / 2))
        }
        var discs: [PlotInk.Disc] = []
        if let currentPoint {
            // `ringedPoint` frames at `radius * 2 + ringWidth` with `strokeBorder` inward, so outer radius is 5 pt
            discs.append(.init(center: currentPoint, radius: Theme.Chart.currentPointRadius + Theme.Chart.currentPointRing / 2))
        }
        let isolatedRadius = sqrt(16.0 / .pi)
        for isolated in history.isolated {
            if let center = position(isolated.time, isolated.left) {
                discs.append(.init(center: center, radius: isolatedRadius))
            }
        }
        ink = PlotInk(segments: segments, discs: discs)

        var axis: [AxisLabelRow.Label] = []
        for date in history.axisTicks {
            guard let x = proxy.position(forX: date) else { continue }
            axis.append(AxisLabelRow.Label(x: plot.minX + x, text: history.axisLabel(date), emphasized: history.isEmphasized(date)))
        }
        self.axis = axis
    }

    func tooltip(_ point: QuotaHistory.Point?) -> (title: String, value: String, point: CGPoint)? {
        guard let point, let x = proxy.position(forX: point.time), let y = proxy.position(forY: point.left) else { return nil }
        return (history.sampleTitle(point.time), "\(Format.left(point.left)) left", CGPoint(x: plot.minX + x, y: plot.minY + y))
    }
}

/// Paper's quota tooltip: below the selected point, its trailing edge 8 pt before the rule. Near the leading edge it
/// flips to the right. It is then clamped inside the plot; a tooltip larger than the plot keeps its top-leading corner in
private struct QuotaTooltipPlacement: ViewModifier {
    let point: CGPoint
    let plot: CGRect

    func body(content: Content) -> some View {
        content
            .alignmentGuide(.leading) { -Self.origin(size: CGSize(width: $0.width, height: $0.height), point: point, plot: plot).x }
            .alignmentGuide(.top) { -Self.origin(size: CGSize(width: $0.width, height: $0.height), point: point, plot: plot).y }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static func origin(size: CGSize, point: CGPoint, plot: CGRect) -> CGPoint {
        let before = point.x - Theme.Spacing.xs - size.width
        let x = before < plot.minX ? point.x + Theme.Spacing.xs : before
        return CGPoint(x: max(plot.minX, min(x, plot.maxX - size.width)),
                       y: max(plot.minY, min(point.y + Theme.Spacing.s, plot.maxY - size.height)))
    }
}

/// Plotted marks in plot-space coordinates whose vertical envelope a direct label must clear
struct PlotInk {
    struct Segment {
        let from: CGPoint
        let to: CGPoint
        let halfWidth: CGFloat

        func yBounds(minX: CGFloat, maxX: CGFloat) -> (top: CGFloat, bottom: CGFloat)? {
            let lo = max(min(from.x, to.x), minX - halfWidth)
            let hi = min(max(from.x, to.x), maxX + halfWidth)
            guard lo <= hi else { return nil }
            let dx = to.x - from.x
            if dx == 0 {
                return (min(from.y, to.y) - halfWidth, max(from.y, to.y) + halfWidth)
            }
            let yLo = from.y + (to.y - from.y) * (lo - from.x) / dx
            let yHi = from.y + (to.y - from.y) * (hi - from.x) / dx
            return (min(yLo, yHi) - halfWidth, max(yLo, yHi) + halfWidth)
        }
    }

    struct Disc {
        let center: CGPoint
        let radius: CGFloat
    }

    let segments: [Segment]
    let discs: [Disc]

    static let empty = PlotInk(segments: [], discs: [])

    /// Vertical extent of all marks overlapping `[minX, maxX]`, in screen coordinates (smaller Y is higher)
    func yBounds(minX: CGFloat, maxX: CGFloat) -> (top: CGFloat, bottom: CGFloat)? {
        var top = CGFloat.infinity
        var bottom = -CGFloat.infinity
        for segment in segments {
            if let bounds = segment.yBounds(minX: minX, maxX: maxX) {
                top = min(top, bounds.top)
                bottom = max(bottom, bounds.bottom)
            }
        }
        for disc in discs where disc.center.x + disc.radius > minX && disc.center.x - disc.radius < maxX {
            top = min(top, disc.center.y - disc.radius)
            bottom = max(bottom, disc.center.y + disc.radius)
        }
        return top <= bottom ? (top, bottom) : nil
    }
}

/// The estimate's "~77%" sits 8 pt before its end point and 4 pt clear of every mark under its width: the dash, the
/// current point's ring, and the recorded line. Below is preferred; where that passes the plot's bottom, it lifts
/// above every mark instead, and returns nil only when lifting would pass the plot's top
enum EstimateLabelPlacement {
    static func origin(size: CGSize, point: CGPoint, ink: PlotInk, plot: CGRect) -> CGPoint? {
        let x = point.x - Theme.Spacing.xs - size.width
        let bounds = ink.yBounds(minX: x, maxX: x + size.width)
        let below = max(point.y, bounds?.bottom ?? -.infinity) + Theme.Spacing.xxs
        if below + size.height <= plot.maxY {
            return CGPoint(x: x, y: below)
        }
        let y = min(point.y, bounds?.top ?? .infinity) - Theme.Spacing.xxs - size.height
        return y >= plot.minY ? CGPoint(x: x, y: y) : nil
    }
}

/// Places the estimate label synchronously in one layout pass, collapsing it to zero size when `origin` returns nil
private struct EstimateLabelLayout: Layout {
    let point: CGPoint
    let ink: PlotInk
    let plot: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if let origin = EstimateLabelPlacement.origin(size: size, point: point, ink: ink, plot: plot) {
                subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: ProposedViewSize(size))
            } else {
                subview.place(at: bounds.origin, proposal: .zero)
            }
        }
    }
}

/// A small in-plot label placed by the chart proxy, since chart annotations on rules don't render reliably here
struct PlotLabel: View {
    let text: String
    let color: ThemeColor
    let x: CGFloat
    let bottom: CGFloat
    /// Which edge of the label sits at `x`
    let anchor: HorizontalAlignment

    var body: some View {
        Text(text)
            .themeText(.axis)
            .foregroundStyle(color)
            .fixedSize()
            .alignmentGuide(.leading) { dimensions in -(x - dimensions[anchor]) }
            .alignmentGuide(.top) { dimensions in -(bottom - dimensions.height) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// An unsampled stretch of a history chart that no bridge joins, drawn as Paper's dotted "no data" baseline
struct HistoryGap {
    let start: Date
    let end: Date
    /// Narrow gaps keep the dotted line but not the label, so labels never pile up
    let isLabeled: Bool

    init(start: Date, end: Date, span: TimeInterval) {
        self.start = start
        self.end = end
        isLabeled = end.timeIntervalSince(start) >= span * 0.1
    }
}

struct GapMark: ChartContent {
    let gap: HistoryGap

    var body: some ChartContent {
        RuleMark(xStart: .value("Gap start", gap.start), xEnd: .value("Gap end", gap.end), y: .value("Floor", 0))
            .foregroundStyle(Theme.Chart.gapLine)
            .lineStyle(StrokeStyle(lineWidth: Theme.Chart.gapLineWidth, lineCap: .round, dash: Theme.Chart.gapDash))
    }
}

/// The observed quota history, split into segments at resets and unsampled stretches, with resets, gaps, bridges,
/// and an optional estimate to the reset, or to where the allowance runs out before it
struct QuotaHistory {
    struct Point: Identifiable {
        let id: Int
        let time: Date
        let left: Double
        let segment: Int
    }

    /// Joins the last reading before an unsampled stretch to the first one after it. It is drawing only:
    /// it carries no values, and hover, keyboard, and VoiceOver never stop on it
    struct Bridge: Identifiable {
        let from: Point
        let to: Point
        var id: Int { from.id }
    }

    /// Where the window's average rate so far leads: what is left at the reset, or the moment it runs out before then
    struct Estimate {
        let time: Date
        let left: Double
        /// The rate hits 0% at or before the reset, so `time` is that moment and `left` is 0
        let hitsFloor: Bool
        /// When to say it runs out, rounded down. Nil while the overshoot is too small, or the moment too near, to say
        let announcedRunOut: Date?

        /// True when the in-plot "~XX%" label draws: never on the floor, and never when rounding would print "~0%"
        var showsPlotLabel: Bool {
            !hitsFloor && left.rounded(.toNearestOrEven) >= 1
        }
    }

    /// Every recorded sample in the domain, for hover and keyboard
    let points: [Point]
    /// The samples each run's line is drawn through. A lone sample is `isolated` instead
    let drawn: [Point]
    let isolated: [Point]
    let resets: [Date]
    /// Unsampled stretches no bridge can join: before the first reading, after the last, and across a possible reset
    let gaps: [HistoryGap]
    /// Unsampled stretches inside one window, between two recorded readings
    let bridges: [Bridge]
    let domain: ClosedRange<Date>
    let upcomingReset: Date?
    let current: Point?
    let estimate: Estimate?
    /// The last reading of the window before the current one
    let lastWindowLeft: Double?
    private let now: Date
    /// The domain's length
    private let span: TimeInterval

    /// The window's length, capped at a week. An unknown duration spans a week
    static func span(for allowance: Allowance) -> TimeInterval {
        min(TimeInterval(allowance.windowMinutes ?? 10_080) * 60, 7 * 86_400)
    }

    init(item: AllowanceItem, samples: [QuotaSample], now: Date) {
        self.now = now
        // The current window is its own domain, from when it opened to its reset, while the reset falls within one window
        // of now. A stale reading keeps it, since the dimmed headline already says the reading is old. Otherwise the
        // chart looks back from now over one window
        let reset = item.allowance.resetsAt.flatMap { $0 > now ? $0 : nil }
        let window = item.allowance.windowMinutes.map { TimeInterval($0) * 60 }
        let currentWindow: TimeInterval?
        if let window, window <= 7 * 86_400, let reset, reset.timeIntervalSince(now) <= window {
            domain = reset.addingTimeInterval(-window)...reset
            upcomingReset = reset
            span = window
            currentWindow = window
        } else {
            span = Self.span(for: item.allowance)
            currentWindow = nil
            domain = now.addingTimeInterval(-span)...now
            upcomingReset = nil
        }
        let start = domain.lowerBound
        let readings: [Reading] = samples.compactMap { sample in
            guard case .allowance(let allowance)? = sample.reading?.value else { return nil }
            return (sample.attemptedAt, allowance.usedPercent, allowance.percentLeft, allowance.resetsAt, allowance.windowMinutes)
        }
        // A stretch counts as unsampled only past three polling intervals, so one failed poll between two readings
        // at the usual cadence does not break the line. The cadence is the median spacing of the readings themselves
        let spacings = zip(readings, readings.dropFirst()).map { $1.time.timeIntervalSince($0.time) }.sorted()
        let breakAfter = 3 * (spacings.isEmpty ? 300 : spacings[spacings.count / 2])

        var points: [Point] = []
        var resets: [Date] = []
        var gaps: [HistoryGap] = []
        var bridges: [Bridge] = []
        var segment = 0
        if let first = readings.first(where: { $0.time >= start }), !readings.contains(where: { $0.time < start }) {
            gaps.append(HistoryGap(start: start, end: first.time, span: span))
        }
        // Readings before the domain still find the resets and gaps that cross into it; only those inside are points
        for (index, reading) in readings.enumerated() {
            var bridged = false
            if index > 0 {
                let previous = readings[index - 1]
                // The same rule as `UsageDatabase.quotaHistory`: readings are whole points, so a one-point drop in use is
                // rounding, and Claude's reset instant drifts by fractions of a second. A window that opens (no reset
                // time before, one after) is not a reset
                let moved = previous.resetsAt.flatMap { old in reading.resetsAt.map { abs($0.timeIntervalSince(old)) > 60 } } ?? false
                let isReset = reading.used < previous.used - 1 || moved
                let isGap = reading.time.timeIntervalSince(previous.time) > breakAfter
                if isReset || isGap { segment += 1 }
                if isReset {
                    // Draw the reset where the provider said it would happen, when that falls between the two readings
                    let reported = previous.resetsAt.flatMap { $0 > previous.time && $0 <= reading.time ? $0 : nil }
                    let time = reported ?? reading.time
                    if time >= start { resets.append(time) }
                }
                if isGap, reading.time > start {
                    // Both readings must be points, so a stretch that begins before the domain stays a gap
                    bridged = !isReset && previous.time >= start && Self.sameWindow(previous, reading)
                    if !bridged { gaps.append(HistoryGap(start: max(start, previous.time), end: reading.time, span: span)) }
                }
            }
            if reading.time >= start {
                let point = Point(id: points.count, time: reading.time, left: reading.left, segment: segment)
                if bridged, let from = points.last { bridges.append(Bridge(from: from, to: point)) }
                points.append(point)
            }
        }
        if let last = points.last, now.timeIntervalSince(last.time) > breakAfter {
            gaps.append(HistoryGap(start: last.time, end: now, span: span))
        }
        self.points = points
        self.resets = resets
        self.gaps = gaps
        self.bridges = bridges
        let segments = Dictionary(grouping: points, by: \.segment)
        let runs = segments.keys.sorted().compactMap { segments[$0] }
        isolated = runs.filter { $0.count == 1 }.flatMap { $0 }
        drawn = runs.filter { $0.count > 1 }.flatMap { Self.simplified($0, tolerance: Self.drawTolerance) }

        let fresh = points.last.map { now.timeIntervalSince($0.time) < 3600 && !item.isStale } ?? false
        current = fresh ? points.last : nil
        lastWindowLeft = current == nil ? nil : Self.lastWindowLeft(readings)
        // After a reset inside the domain, only readings since it speak for the current window.
        // Require the latest cached sample to match the current headline reading so a refreshed headline
        // never shows or announces a forecast computed from an older observation
        let latestReading = samples.last(where: {
            if case .allowance? = $0.reading?.value { return true }
            return false
        })?.reading
        let matchesHeadline = latestReading == item.reading
        let active = matchesHeadline && item.allowance.usedPercent > 0 && item.allowance.usedPercent < 100
        let windowPoints = points.filter { $0.time >= resets.last ?? start }
        estimate = active ? Self.estimate(current: current, points: windowPoints, reset: upcomingReset, window: currentWindow, now: now) : nil
    }

    private typealias Reading = (time: Date, used: Double, left: Double, resetsAt: Date?, window: Int?)

    /// What the window before the newest reading's left. A reading dated to the current window's opening, within the
    /// reset's 60-second drift and taken before it, belongs to that window; one taken after the close is expired. A
    /// window that waits for first use, or one a banked reset ended early, has no such reading, so the reading just
    /// before the newest drop in use stands in. It counts only while the next reading came within one window of it, so
    /// no unrecorded window fits between them
    private static func lastWindowLeft(_ readings: [Reading]) -> Double? {
        guard let newest = readings.last, let minutes = newest.window else { return nil }
        let window = TimeInterval(minutes) * 60
        if let closes = newest.resetsAt {
            let opened = closes.addingTimeInterval(-window)
            let dated = readings.last { reading in
                reading.resetsAt.map { abs($0.timeIntervalSince(opened)) <= 60 && reading.time < $0 } ?? false
            }
            if let dated { return dated.left }
        }
        guard let drop = readings.indices.dropFirst().last(where: { readings[$0].used < readings[$0 - 1].used - 1 }) else { return nil }
        let (before, after) = (readings[drop - 1], readings[drop])
        return after.time.timeIntervalSince(before.time) < window ? before.left : nil
    }

    /// Whether a bridge may join two readings around an unsampled stretch: the provider reported the same window for
    /// both, by the same reset instant within its 60-second drift and the same duration, and neither reading had reached
    /// that reset. A missing instant or a changed duration is uncertain, so it stays a gap. The caller rules out a
    /// detected reset, a drop of more than one point. The matching instant is evidence of one reported window, and says
    /// nothing about use between the readings
    private static func sameWindow(_ previous: Reading, _ reading: Reading) -> Bool {
        guard let old = previous.resetsAt, let new = reading.resetsAt, abs(new.timeIntervalSince(old)) <= 60,
              previous.window == reading.window else { return false }
        return reading.time < min(old, new)
    }

    /// Percent left is reported in whole points, so samples five minutes apart draw a staircase of one-point steps.
    /// The line keeps only the samples it needs to pass within one reported point of every sample (Douglas-Peucker on
    /// the value axis). Every drawn vertex is a real sample; hover and keyboard still step through all of them.
    /// The line stays linear, as Paper draws it: a monotone curve through these vertices bends each flat run into an S
    static let drawTolerance = 1.0

    static func simplified(_ points: [Point], tolerance: Double) -> [Point] {
        guard points.count > 2, let first = points.first, let last = points.last else { return points }
        let duration = last.time.timeIntervalSince(first.time)
        var worst = 0, worstDistance = 0.0
        for index in 1..<(points.count - 1) {
            let fraction = duration > 0 ? points[index].time.timeIntervalSince(first.time) / duration : 0
            let distance = abs(points[index].left - (first.left + (last.left - first.left) * fraction))
            if distance > worstDistance { worst = index; worstDistance = distance }
        }
        guard worstDistance > tolerance else { return [first, last] }
        return Array(simplified(Array(points[...worst]), tolerance: tolerance).dropLast()) + simplified(Array(points[worst...]), tolerance: tolerance)
    }

    /// The estimate waits a tenth of the window and at least half an hour, since early use says little about the rest
    /// of it. A week's first hour would otherwise project 168 hours from one
    static func estimateDelay(window: TimeInterval) -> TimeInterval {
        max(1800, window / 10)
    }

    /// The window's average rate as of one reading. Every window opens at 0% used, so the rate is the use so far over
    /// the time since the window opened, which stays steady where a recent slope would swing. Nil before
    /// `estimateDelay`, and for an unused or used-up window, whose line would only be flat
    private struct Pace {
        /// Percent used at the reset at this rate. Past 100 the window runs out first
        let usedAtReset: Double
        let runsOut: Date

        init?(_ point: Point, reset: Date, window: TimeInterval) {
            let elapsed = point.time.timeIntervalSince(reset.addingTimeInterval(-window))
            let used = 100 - point.left
            guard elapsed >= QuotaHistory.estimateDelay(window: window), used > 0, used < 100 else { return nil }
            usedAtReset = used * window / elapsed
            runsOut = point.time.addingTimeInterval(point.left * elapsed / used)
        }

        var overshoot: Double { usedAtReset - 100 }
    }

    /// The current pace carried to the reset, or to the floor when it gets there first. `points` are the current
    /// window's, since its latest reset
    private static func estimate(current: Point?, points: [Point], reset: Date?, window: TimeInterval?, now: Date) -> Estimate? {
        guard let current, let reset, let window, let pace = Pace(current, reset: reset, window: window) else { return nil }
        guard pace.overshoot >= -1e-9 else {
            return Estimate(time: reset, left: 100 - pace.usedAtReset, hitsFloor: false, announcedRunOut: nil)
        }
        let runsOut = min(pace.runsOut, reset)
        return Estimate(time: runsOut, left: 0, hitsFloor: true,
                        announcedRunOut: isAnnounced(runsOut: runsOut, current: current, points: points, reset: reset, window: window, now: now)
                            ? roundedDown(runsOut, window: window) : nil)
    }

    /// A run-out time is said in 5-minute steps, or whole hours for a window longer than a day
    private static func runOutStep(window: TimeInterval) -> TimeInterval {
        window <= 86_400 ? 300 : 3_600
    }

    /// Two-state hysteresis replayed over this window's readings in order, with no stored state: an overshoot of 5
    /// points turns the announcement on, and falling below 2 turns it off again until a reading reaches 5 again. Two
    /// steps of lead keep the rounded time ahead of now
    private static func isAnnounced(runsOut: Date, current: Point, points: [Point], reset: Date, window: TimeInterval, now: Date) -> Bool {
        let lead = 2 * runOutStep(window: window)
        let epsilon = 1e-9
        guard runsOut.timeIntervalSince(max(current.time, now)) >= lead else { return false }
        var announced = false
        for point in points {
            guard let sample = Pace(point, reset: reset, window: window) else {
                announced = false
                continue
            }
            if sample.overshoot < 2 - epsilon {
                announced = false
            } else if sample.overshoot >= 5 - epsilon, sample.runsOut.timeIntervalSince(point.time) >= lead {
                announced = true
            }
        }
        return announced
    }

    /// Always down, so the time never promises minutes the rate doesn't have. Hours are the calendar's own, which start
    /// at :00 in a half-hour time zone too
    static func roundedDown(_ runsOut: Date, window: TimeInterval, calendar: Calendar = .current) -> Date {
        let step = runOutStep(window: window)
        let floored = Date(timeIntervalSince1970: (runsOut.timeIntervalSince1970 / step).rounded(.down) * step)
        return window <= 86_400 ? floored : calendar.dateInterval(of: .hour, for: runsOut)?.start ?? floored
    }

    var estimateDescription: String? {
        guard let estimate else { return nil }
        if let runOut = estimate.announcedRunOut, let reset = upcomingReset {
            let moments = Format.runOutMoments(runOut: runOut, reset: reset, now: now)
            return "At this window's rate, runs out around \(moments.runOut), before the \(moments.reset) reset"
        }
        return "About \(Format.percent(estimate.left)) left at reset at this window's rate"
    }

    var summary: String {
        guard let last = points.last else { return "No samples yet. History starts when Agent Meter records this limit." }
        let latest = "\(points.count) samples. Latest \(sampleTitle(last.time)): \(Format.left(last.left)) left"
        return bridges.isEmpty ? latest : latest + ". Dotted connections were not sampled"
    }

    func nearest(to time: Date, within reach: TimeInterval) -> Point? {
        let distance = { (point: Point) in abs(point.time.timeIntervalSince(time)) }
        return points.min { distance($0) < distance($1) }.flatMap { distance($0) <= reach ? $0 : nil }
    }

    func point(at time: Date?) -> Point? {
        guard let time else { return nil }
        return points.first { $0.time == time }
    }

    /// Keyboard movement by sample time; a sample that left the window restarts from the newest
    func step(from time: Date?, key: KeyEquivalent) -> Point? {
        guard let last = points.indices.last else { return nil }
        guard let current = points.firstIndex(where: { $0.time == time }) else { return points[last] }
        let target = switch key {
        case .home: 0
        case .end: last
        case .leftArrow: current - 1
        default: current + 1
        }
        return points[min(max(target, 0), last)]
    }

    func sampleTitle(_ time: Date) -> String {
        let clock = Format.clock(time)
        if Calendar.current.isDateInToday(time) { return "Today \(clock)" }
        return time.formatted(.dateTime.weekday(.abbreviated)) + " " + clock
    }

    /// Even ticks, hourly up to six hours, then "now" and the next reset, dropping ticks that would crowd them
    var axisTicks: [Date] {
        // A nearby reset label replaces "now"; the current point already marks the present
        let resetIsNear = upcomingReset.map { $0.timeIntervalSince(now) < span * 0.15 } ?? false
        let fixed = (resetIsNear ? [] : [now]) + (upcomingReset.map { [$0] } ?? [])
        let hourly = span <= 6 * 3600
        let step = hourly ? 3600.0 : span <= 86_400 ? 6 * 3600.0 : 86_400.0
        let calendar = Calendar.current
        var tick = calendar.dateInterval(of: span <= 86_400 ? .hour : .day, for: domain.lowerBound)?.end ?? domain.lowerBound
        if span <= 86_400, !hourly {
            while calendar.component(.hour, from: tick) % 6 != 0 { tick.addTimeInterval(3600) }
        }
        var ticks: [Date] = []
        while tick < domain.upperBound {
            if fixed.allSatisfy({ abs($0.timeIntervalSince(tick)) > span * 0.12 }) { ticks.append(tick) }
            tick.addTimeInterval(step)
        }
        return ticks + fixed
    }

    func isEmphasized(_ date: Date) -> Bool {
        date == now || date == upcomingReset
    }

    func axisLabel(_ date: Date) -> String {
        if date == now { return "now" }
        if date == upcomingReset || span <= 86_400 { return Format.clock(date) }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }
}
