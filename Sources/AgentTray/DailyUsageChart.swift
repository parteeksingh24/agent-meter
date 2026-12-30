import AgentTrayCore
import Charts
import SwiftUI

/// One day on the chart's ordinal x axis: a requested day of a `DailySeries`, or a day of the current billing
/// period that hasn't happened yet. The axis is ordinal so UTC and provider-dated series never shift onto the Mac's local days
struct ChartDay: Identifiable, Equatable {
    /// Ordinal x position. Identity is the date, so a range change never pairs one date's mark with another's
    let index: Int
    let start: Date
    /// Nil for a day after today; it is drawn as empty space and has no hover target
    let value: DayValue?
    let pricing: PricingCoverage?
    let isToday: Bool

    var id: Date { start }
    var isFuture: Bool { value == nil }

    var amount: Decimal? {
        if case .recorded(let amount, _)? = value { return amount }
        return nil
    }

    var isUnpriced: Bool {
        amount == nil && pricing?.isUnpriced == true
    }

    var isPartial: Bool {
        if case .recorded(_, .partial)? = value { return true }
        return false
    }
}

/// Shared reading of a series for labels, tooltips, and VoiceOver
struct SeriesReader {
    let series: DailySeries
    let days: [ChartDay]
    let labeler: DayLabeler

    init(series: DailySeries, now: Date) {
        self.series = series
        labeler = DayLabeler(timeZoneID: series.descriptor.key.timeZoneID)
        days = series.days.enumerated().map { index, day in
            ChartDay(index: index, start: day.period.start, value: day.value, pricing: day.pricing,
                     isToday: day.period.start <= now && now < day.period.end)
        }
    }

    var metric: SeriesMetric { series.descriptor.key.metric }
    var past: [ChartDay] { days.filter { !$0.isFuture } }
    var hasFuture: Bool { days.last?.isFuture == true }

    /// Partial days are marked one by one only when the series mixes partial and complete days.
    /// A series that is partial throughout says so once, in its caption
    var isPartialThroughout: Bool {
        let recorded = days.filter { $0.amount != nil }
        return !recorded.isEmpty && recorded.allSatisfy(\.isPartial)
    }

    /// Sum and count of the shown recorded days; nil when none are recorded
    var shownTotal: (amount: Decimal, days: Int)? {
        let recorded = days.compactMap(\.amount)
        return recorded.isEmpty ? nil : (recorded.reduce(0, +), recorded.count)
    }

    /// The past day that starts at `start`, if this series still has it
    func pastDay(startingAt start: Date?) -> ChartDay? {
        guard let start else { return nil }
        return past.first { $0.start == start }
    }

    /// Keyboard movement over past days by stable identity: arrows move one step (or a row of `columns`),
    /// Home and End jump to the ends, and a selection that left the series restarts from the newest day
    func step(from start: Date?, key: KeyEquivalent, columns: Int) -> ChartDay? {
        guard let last = past.indices.last else { return nil }
        guard let current = past.firstIndex(where: { $0.start == start }) else { return past[last] }
        let target = switch key {
        case .home: 0
        case .end: last
        case .leftArrow: current - 1
        case .rightArrow: current + 1
        case .upArrow: current - columns
        case .downArrow: current + columns
        default: current
        }
        return past[min(max(target, 0), last)]
    }

    func title(_ day: ChartDay) -> String {
        day.isToday ? "Today" : labeler.full(day.start)
    }

    /// Primary value line for a tooltip: "$1,234.56", "unpriced", or "no data"
    func valueLine(_ day: ChartDay) -> String {
        guard let value = day.amount else { return day.isUnpriced ? "unpriced" : "no data" }
        return Format.seriesValue(value, metric: metric)
    }

    /// Optional secondary tooltip line carrying partial-pricing coverage and/or partial-day status
    func detailLine(_ day: ChartDay) -> String? {
        let parts = detailParts(day)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Spoken value for VoiceOver and audio-graph data points, joining qualifiers with commas rather than middle dots
    func valueText(_ day: ChartDay) -> String {
        let primary = valueLine(day)
        let parts = detailParts(day)
        return parts.isEmpty ? primary : ([primary] + parts).joined(separator: ", ")
    }

    private func detailParts(_ day: ChartDay) -> [String] {
        guard day.amount != nil else { return [] }
        var parts: [String] = []
        if case .estimatedCost = metric, let coverage = Format.pricingCoverage(day.pricing) {
            parts.append(coverage)
        }
        if day.isPartial && !isPartialThroughout {
            parts.append("partial")
        }
        return parts
    }

    func spoken(_ day: ChartDay) -> String {
        "\(day.isToday ? "Today, " : "")\(labeler.spoken(day.start)): \(valueText(day))"
    }

    var summary: String {
        let unpricedCount = past.filter(\.isUnpriced).count
        let unpricedSuffix = unpricedCount > 0 ? ", \(unpricedCount) \(unpricedCount == 1 ? "day" : "days") unpriced" : ""
        guard let total = shownTotal else {
            return unpricedCount > 0 ? "No priced days\(unpricedSuffix)" : "No recorded days"
        }
        return "\(Format.seriesValue(total.amount, metric: metric)) over \(total.days) of \(past.count) days with records\(unpricedSuffix)"
    }

    func axisLabel(_ day: ChartDay) -> String {
        day.isToday ? "today" : labeler.short(day.start)
    }

    var labeledIndices: [Int] {
        Self.labeledIndices(count: days.count, today: days.first(where: \.isToday)?.index, hasFuture: hasFuture)
    }

    /// Every day for a week. Otherwise today, then the period's last day, then weekly ticks from the first day, each
    /// kept only 5 or more days from every label already kept. The end labels are pinned inside the plot, which shifts
    /// them up to half a label inward, so on a month-long axis 4 days apart still touch
    static func labeledIndices(count: Int, today: Int?, hasFuture: Bool) -> [Int] {
        guard count > 7 else { return Array(0..<count) }
        let last = count - 1
        let candidates = [today, hasFuture || today == nil ? last : nil].compactMap { $0 } + stride(from: 0, through: last, by: 7)
        var kept: [Int] = []
        for index in candidates where kept.allSatisfy({ abs($0 - index) >= 5 }) {
            kept.append(index)
        }
        return kept.sorted()
    }
}

/// Bars per day. Missing days and recorded zeros stay empty at rest; every past day keeps an invisible hover and
/// keyboard target that names the date and "no data" or the value. A partial day in an otherwise complete series
/// is a dashed outline
struct DailyUsageChart: View {
    let reader: SeriesReader
    var height: CGFloat = 136
    /// Space above the top gridline
    var topInset: CGFloat = 14
    /// The selected day by its start, never by array position: a range change or reload swaps `reader` before any
    /// handler runs, and a day that left the series simply resolves to no selection. Specimens can start with one
    @State var selectedDay: Date? = nil

    /// The dates and gridlines last drawn. Data animates only when the next update keeps both: a new scale moves the
    /// in-chart gridlines while the overlay's labels and tooltip snap, so one chart would move on two clocks
    @State private var shownAxis: DrawnAxis?
    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var days: [ChartDay] { reader.days }

    var body: some View {
        // Paper draws money over two intervals ($100 $50 $0) and counts over three
        let scale = AxisScale(minimum: minimum, maximum: maximum, tickCount: reader.metric.isCount ? 3 : 2)
        let selected = reader.pastDay(startingAt: selectedDay)
        let barWidth = Theme.Chart.barWidth(days: days.count)
        let axis = DrawnAxis(days: days.map(\.start), ticks: scale.ticks)
        let sameAxis = shownAxis == axis
        Chart {
            ForEach(days) { day in
                if let value = day.amount, value != 0, !dashed(day) {
                    BarMark(x: .value("Day", day.index), y: .value("Value", value.double), width: .fixed(barWidth))
                        .cornerRadius(Theme.Chart.barCornerRadius)
                        .foregroundStyle(day.isToday ? Theme.Chart.barToday : Theme.Chart.bar)
                }
            }
            // Paper's rule stops at the bar's top and runs full height on a day without a bar
            if let selected, let value = selected.amount, value != 0 {
                RuleMark(x: .value("Day", selected.index), yStart: .value("Value", max(0, value.double)), yEnd: .value("Value", scale.top))
                    .foregroundStyle(Theme.Chart.selectionRule)
                    .lineStyle(StrokeStyle(lineWidth: Theme.Chart.selectionRuleWidth))
            } else if let selected {
                RuleMark(x: .value("Day", selected.index))
                    .foregroundStyle(Theme.Chart.selectionRule)
                    .lineStyle(StrokeStyle(lineWidth: Theme.Chart.selectionRuleWidth))
            }
        }
        // A range, day, or scale change replaces the axis, so it cuts. Only a new value on the same axis animates
        .animation(sameAxis ? Theme.Motion.small.animation(reduceMotion: reduceMotion) : nil, value: days.map(\.amount))
        .chartXScale(domain: -0.5...(Double(days.count) - 0.5))
        .chartYScale(domain: scale.bottom...scale.top)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: scale.ticks) { value in
                let tick = value.as(Double.self) ?? 0
                AxisGridLine(stroke: gridStroke(for: tick, scale: scale))
                    .foregroundStyle(tick == scale.top ? Theme.Chart.gridTop : Theme.Chart.gridLine)
                AxisValueLabel {
                    Text(Format.axisValue(Decimal(tick), metric: reader.metric))
                        .themeText(.axis)
                        .foregroundStyle(Theme.Chart.axisLabel)
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let plot = proxy.plotFrame.map { geometry[$0] } ?? .zero
                let width = geometry.size.width
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            isHovering = true
                            selectedDay = day(at: location.x - plot.minX, proxy: proxy)?.start
                        case .ended:
                            isHovering = false
                            if !isFocused { selectedDay = nil }
                        }
                    }
                ForEach(days.filter(dashed)) { day in
                    if let x = proxy.position(forX: day.index), let end = proxy.position(forY: day.amount?.double ?? 0),
                       let zero = proxy.position(forY: 0.0) {
                        // Signed: a negative adjustment hangs below the baseline
                        let length = max(barWidth, abs(zero - end))
                        RoundedRectangle(cornerRadius: Theme.Chart.barCornerRadius, style: .continuous)
                            .inset(by: Theme.Border.s / 2)
                            .stroke(Theme.Chart.bar, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.unknownMeterDash))
                            .frame(width: barWidth, height: length)
                            .position(x: plot.minX + x, y: plot.minY + (end < zero ? zero - length / 2 : zero + length / 2))
                            .allowsHitTesting(false)
                    }
                }
                AxisLabelRow(labels: reader.labeledIndices.compactMap { index in
                    proxy.position(forX: index).map {
                        AxisLabelRow.Label(x: plot.minX + $0, text: reader.axisLabel(days[index]), emphasized: days[index].isToday)
                    }
                }, plot: plot, width: width)
                if let selected, let x = proxy.position(forX: selected.index) {
                    ChartTooltip(title: reader.title(selected), value: reader.valueLine(selected), detail: reader.detailLine(selected))
                        .fixedSize()
                        .modifier(TooltipPlacement(anchorX: plot.minX + x, plot: plot))
                }
            }
            // The tooltip, dashed bars, and labels are read in place; they never move with the data
            .transaction { $0.animation = nil }
        }
        // Paper keeps `topInset` above the top gridline and 2 pt under the baseline
        .frame(height: height - topInset - 2)
        .padding(.top, topInset)
        .padding(.bottom, 2 + AxisLabelRow.height)
        .onChange(of: axis, initial: true) { shownAxis = $1 }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            if focused, reader.pastDay(startingAt: selectedDay) == nil { selectedDay = reader.past.last?.start }
            if !focused, !isHovering { selectedDay = nil }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
            move(press.key)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Daily \(reader.series.descriptor.metricTitle.lowercased())"))
        .accessibilityValue(Text(selected.map(reader.spoken) ?? reader.summary))
        .accessibilityHint(Text("Adjust to move between days"))
        .accessibilityAdjustableAction { direction in
            move(direction == .increment ? .rightArrow : .leftArrow)
        }
        .accessibilityChartDescriptor(DailyChartDescriptor(reader: reader))
    }

    private struct DrawnAxis: Equatable {
        let days: [Date]
        let ticks: [Double]
    }

    /// A partial day that can still revise is outlined, not filled
    private func dashed(_ day: ChartDay) -> Bool {
        day.isPartial && !reader.isPartialThroughout && (day.amount ?? 0) != 0
    }

    private var maximum: Double {
        days.compactMap { $0.amount?.double }.max() ?? 0
    }

    /// Below zero only when a day is: cost adjustments and refunds can be negative; counts never are
    private var minimum: Double {
        min(0, days.compactMap { $0.amount?.double }.min() ?? 0)
    }

    /// The past day under the pointer; days after today have no hover target
    private func day(at x: CGFloat, proxy: ChartProxy) -> ChartDay? {
        guard let value = proxy.value(atX: x, as: Double.self) else { return nil }
        let index = Int(value.rounded())
        return reader.past.indices.contains(index) ? reader.past[index] : nil
    }

    private func move(_ key: KeyEquivalent) {
        selectedDay = reader.step(from: selectedDay, key: key, columns: 1)?.start
    }

    /// Solid at zero and the top, dashed between, as Paper draws the grid
    private func gridStroke(for tick: Double, scale: AxisScale) -> StrokeStyle {
        tick == 0 || tick == scale.top
            ? StrokeStyle(lineWidth: Theme.Chart.gridLineWidth)
            : StrokeStyle(lineWidth: Theme.Chart.gridLineWidth, dash: Theme.Chart.gridDash)
    }
}

/// Places a tooltip at the plot's top edge beside its anchor, kept inside the plot
struct TooltipPlacement: ViewModifier {
    let anchorX: CGFloat
    let plot: CGRect

    func body(content: Content) -> some View {
        content
            .alignmentGuide(.leading) { dimensions in
                let gap = Theme.Spacing.xs
                let preferred = anchorX + gap
                let left = preferred + dimensions.width > plot.maxX ? anchorX - gap - dimensions.width : preferred
                return -max(plot.minX, left)
            }
            .alignmentGuide(.top) { _ in -plot.minY }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Date labels under a plot, drawn in the overlay so edge labels stay whole and inside the chart's width
struct AxisLabelRow: View {
    struct Label {
        let x: CGFloat
        let text: String
        let emphasized: Bool
    }

    /// Gap plus the `axis` line height
    static let height: CGFloat = 6 + Theme.TextStep.xxs.lineHeight

    let labels: [Label]
    let plot: CGRect
    let width: CGFloat

    var body: some View {
        ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
            Text(label.text)
                .themeText(label.emphasized ? .axisEmphasis : .axis)
                .foregroundStyle(label.emphasized ? Theme.Chart.axisLabelToday : Theme.Chart.axisLabel)
                .fixedSize()
                .alignmentGuide(.leading) { dimensions in
                    -min(max(0, label.x - dimensions.width / 2), width - dimensions.width)
                }
                .alignmentGuide(.top) { _ in -(plot.maxY + 6) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Rounded ends and three to four ticks: 0, 1M, 2M, 3M. A negative minimum extends the axis below zero by whole steps
struct AxisScale {
    let bottom: Double
    let top: Double
    let ticks: [Double]

    init(minimum: Double = 0, maximum: Double, tickCount: Int = 3) {
        let span = max(0, maximum) - min(0, minimum)
        guard span > 0 else {
            bottom = 0
            top = 1
            ticks = [0, 1]
            return
        }
        let rough = span / Double(tickCount)
        let magnitude = pow(10, floor(log10(rough)))
        let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= rough } ?? rough
        top = max(0, step * ceil(max(0, maximum) / step))
        bottom = -step * ceil(-min(0, minimum) / step)
        ticks = stride(from: bottom, through: top + step / 2, by: step).map { $0 }
    }
}

extension Decimal {
    var double: Double { NSDecimalNumber(decimal: self).doubleValue }
}

/// VoiceOver audio graph for the daily chart. Missing and future days are omitted from the data, never plotted as zero
struct DailyChartDescriptor: AXChartDescriptorRepresentable {
    let reader: SeriesReader

    func makeChartDescriptor() -> AXChartDescriptor {
        var maximum = 1.0
        var minimum = 0.0
        let points: [AXDataPoint] = reader.past.compactMap { day in
            guard let value = day.amount else { return nil }
            maximum = max(maximum, value.double)
            minimum = min(minimum, value.double)
            return AXDataPoint(x: reader.labeler.short(day.start), y: value.double, label: reader.valueText(day))
        }
        return AXChartDescriptor(
            title: reader.series.descriptor.metricTitle,
            summary: reader.summary,
            xAxis: AXCategoricalDataAxisDescriptor(title: "Day", categoryOrder: reader.past.map { reader.labeler.short($0.start) }),
            yAxis: AXNumericDataAxisDescriptor(title: reader.series.descriptor.metricTitle, range: minimum...maximum, gridlinePositions: []) {
                Format.axisValue(Decimal($0), metric: reader.metric)
            },
            series: [AXDataSeriesDescriptor(name: reader.series.descriptor.metricTitle, isContinuous: false, dataPoints: points)]
        )
    }
}
