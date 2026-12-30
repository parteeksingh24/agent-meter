import AgentTrayCore
import SwiftUI

/// Seven weekday columns of numbered days with one compact scale row. Missing days are dashed outlines,
/// recorded zeros are neutral, and recorded values use the muted accent ramp. Arrow keys move by day and week
struct CalendarChart: View {
    let reader: SeriesReader
    /// The selected day by its start; see `DailyUsageChart.selectedDay`
    @State private var selectedDay: Date?
    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @Environment(\.accentChoice) private var accent

    private var days: [ChartDay] { reader.days }

    var body: some View {
        let peak = days.compactMap { $0.amount?.double }.max() ?? 0
        let leading = days.first.map { reader.labeler.weekdayIndex($0.start) } ?? 0
        let slots: [ChartDay?] = Array(repeating: nil, count: leading) + days.map { Optional($0) }
        let rows = stride(from: 0, to: slots.count, by: 7).map { Array(slots[$0..<min($0 + 7, slots.count)]) }

        VStack(alignment: .leading, spacing: Theme.Calendar.cellGap) {
            HStack(spacing: Theme.Calendar.cellGap) {
                ForEach(weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .themeText(.axis)
                        .foregroundStyle(Theme.Chart.axisLabel)
                        .padding(.horizontal, Theme.Calendar.cellPadding)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityHidden(true)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: Theme.Calendar.cellGap) {
                    ForEach(0..<7, id: \.self) { column in
                        if column < row.count, let day = row[column] {
                            cell(day, peak: peak)
                        } else {
                            Color.clear.frame(maxWidth: .infinity).frame(height: Theme.Calendar.cellHeight)
                        }
                    }
                }
            }
            CalendarScale(peak: peak, metric: reader.metric, showsMissing: days.contains { $0.amount == nil })
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, Theme.Spacing.xs)
        }
        .overlayPreferenceValue(SelectedCellKey.self) { anchor in
            GeometryReader { geometry in
                if let selected = reader.pastDay(startingAt: selectedDay), let anchor {
                    let frame = geometry[anchor]
                    let width = geometry.size.width
                    ChartTooltip(title: reader.title(selected), value: reader.valueLine(selected), detail: reader.detailLine(selected))
                        .alignmentGuide(.leading) { dimensions in
                            -min(max(0, frame.midX - dimensions.width / 2), width - dimensions.width)
                        }
                        // Above the cell, or below it when above would cross the calendar's top and cover the
                        // weekday row and the range Select
                        .alignmentGuide(.top) { dimensions in
                            let above = frame.minY - dimensions.height - Theme.Spacing.xs
                            return -(above < 0 ? frame.maxY + Theme.Spacing.xs : above)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .onContinuousHover { phase in
            if case .ended = phase {
                isHovering = false
                if !isFocused { selectedDay = nil }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            if focused, reader.pastDay(startingAt: selectedDay) == nil { selectedDay = reader.past.last?.start }
            if !focused, !isHovering { selectedDay = nil }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) { press in
            move(press.key)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(reader.series.descriptor.metricTitle) calendar"))
        .accessibilityValue(Text(reader.pastDay(startingAt: selectedDay).map(reader.spoken) ?? reader.summary))
        .accessibilityHint(Text("Adjust to move between days"))
        .accessibilityAdjustableAction { direction in
            move(direction == .increment ? .rightArrow : .leftArrow)
        }
        .accessibilityChartDescriptor(DailyChartDescriptor(reader: reader))
    }

    private var weekdaySymbols: [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = reader.labeler.timeZone
        return calendar.shortWeekdaySymbols
    }

    private func cell(_ day: ChartDay, peak: Double) -> some View {
        let isSelected = selectedDay == day.start
        let style = CellStyle(value: day.amount?.double, peak: peak, accent: accent)
        let shape = RoundedRectangle(cornerRadius: Theme.Calendar.cellRadius, style: .continuous)
        return Text(label(day))
            .themeText(day.isToday ? .axisEmphasis : .axis)
            .foregroundStyle(style.foreground)
            .lineLimit(1)
            .padding(.horizontal, Theme.Calendar.cellPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Theme.Calendar.cellHeight)
            .background {
                if let fill = style.fill {
                    shape.fill(fill)
                } else {
                    shape.inset(by: Theme.Border.s / 2)
                        .stroke(Theme.Calendar.missingOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Calendar.missingDash))
                }
            }
            .overlay {
                if isSelected {
                    // A surface-colored gap, then the neutral ring, in both appearances
                    shape.inset(by: -Theme.Calendar.ringGap / 2).stroke(Theme.Calendar.ringGapColor, lineWidth: Theme.Calendar.ringGap)
                    shape.inset(by: -Theme.Calendar.ringGap - Theme.Calendar.ringWidth / 2).stroke(Theme.Calendar.ring, lineWidth: Theme.Calendar.ringWidth)
                }
            }
            .anchorPreference(key: SelectedCellKey.self, value: .bounds) { isSelected ? $0 : nil }
            .onContinuousHover { phase in
                if case .active = phase {
                    isHovering = true
                    selectedDay = day.start
                }
            }
    }

    /// Day numbers, with the month on the first day and at month starts, and "today"
    private func label(_ day: ChartDay) -> String {
        if day.isToday { return "today" }
        let start = day.start
        if day.index == 0 || reader.labeler.dayNumber(start) == "1" { return reader.labeler.short(start) }
        return reader.labeler.dayNumber(start)
    }

    private func move(_ key: KeyEquivalent) {
        selectedDay = reader.step(from: selectedDay, key: key, columns: 7)?.start
    }
}

private struct SelectedCellKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Missing: no fill. Zero: neutral. Recorded: the accent level by quarter of the period's peak
struct CellStyle {
    let fill: ThemeColor?
    let foreground: ThemeColor

    init(value: Double?, peak: Double, accent: AccentChoice) {
        guard let value else {
            fill = nil
            foreground = Theme.Calendar.missingForeground
            return
        }
        guard value > 0, peak > 0, let level = CalendarLevel(rawValue: min(4, max(1, Int((value / peak * 4).rounded(.up))))) else {
            fill = Theme.Calendar.zeroFill
            foreground = Theme.Calendar.zeroForeground
            return
        }
        let swatch = accent.calendarSwatch(level)
        fill = swatch.fill
        foreground = swatch.foreground
    }
}

/// "◌ no data   0 ▫ ▫ ▫ ▫ ■ 2.5M": the scale row, never a separate legend per state. "no data" appears only
/// when a dashed day is on screen
private struct CalendarScale: View {
    let peak: Double
    let metric: SeriesMetric
    let showsMissing: Bool

    @Environment(\.accentChoice) private var accent

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            if showsMissing {
                HStack(spacing: Theme.Spacing.xxs) {
                    swatch(nil)
                    label("no data")
                }
            }
            HStack(spacing: Theme.Spacing.xxs) {
                label(Format.axisValue(0, metric: metric))
                swatch(Theme.Calendar.zeroFill)
                ForEach(CalendarLevel.allCases, id: \.self) { level in
                    swatch(accent.calendarSwatch(level).fill)
                }
                if peak > 0 {
                    label(peakLabel)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Scale from zero to \(peakLabel)" + (showsMissing ? ". Dashed days have no data" : "")))
    }

    private var peakLabel: String {
        let value = Decimal(peak)
        if case .estimatedCost(let currency) = metric { return Format.cost(value, currency: currency) }
        return Format.axisValue(value, metric: metric)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .themeText(.axis)
            .foregroundStyle(Theme.Chart.axisLabel)
    }

    @ViewBuilder
    private func swatch(_ fill: ThemeColor?) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
        if let fill {
            shape.fill(fill).frame(width: Theme.Calendar.swatch, height: Theme.Calendar.swatch)
        } else {
            shape.inset(by: Theme.Border.s / 2)
                .stroke(Theme.Calendar.missingOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Calendar.missingDash))
                .frame(width: Theme.Calendar.swatch, height: Theme.Calendar.swatch)
        }
    }
}
