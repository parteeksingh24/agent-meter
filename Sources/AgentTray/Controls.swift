import AgentTrayCore
import AppKit
import SwiftUI

// Shared controls composed from Theme roles. Equivalent controls look and behave the same on every screen

// MARK: - Segmented control

/// Graphical segmented control: a `Theme.Segmented` track with a raised thumb. Selection changes instantly,
/// arrow keys move it, and each segment is a native button with the selected trait
struct SegmentedControl<Value: Hashable>: View {
    struct Segment: Identifiable {
        let value: Value
        let title: String
        /// The full window behind a compact title, available on hover and to VoiceOver.
        var detail: String? = nil
        var accessibilityLabel: String {
            guard let detail else { return title }
            return detail.hasPrefix(title) ? detail : "\(title), \(detail)"
        }
        var id: Value { value }
    }

    @Binding var selection: Value
    let segments: [Segment]
    let accessibilityLabel: Text
    /// Paper's Customize control is 26 pt tall; the detail pickers are 28 pt
    var verticalPadding: CGFloat = Theme.Spacing.xxs

    @FocusState private var focused: Value?
    @State private var hovered: Value?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(segments) { segment in
                let isSelected = segment.value == selection
                Button { selection = segment.value } label: {
                    let content = Text(segment.title)
                        .themeText(isSelected ? .label : .caption)
                        .foregroundStyle(label(isSelected: isSelected))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, verticalPadding)
                        .background {
                            if isSelected {
                                thumb
                            } else if isEnabled, hovered == segment.value {
                                RoundedRectangle(cornerRadius: Theme.Radius.m - 2, style: .continuous).fill(hoverFill)
                            }
                        }
                        .contentShape(Rectangle())
                    if let detail = segment.detail { content.help(detail) } else { content }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(segment.accessibilityLabel))
                .focused($focused, equals: segment.value)
                .onHover { inside in
                    if inside { hovered = segment.value } else if hovered == segment.value { hovered = nil }
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        // Keyed to hover alone, so a selection change, by click or arrow key, stays instant
        .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion), value: hovered)
        .padding(2)
        .background(Theme.Segmented.track, in: RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous))
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard let index = segments.firstIndex(where: { $0.value == selection }) else { return .ignored }
            let next = segments[min(max(index + (press.key == .leftArrow ? -1 : 1), 0), segments.count - 1)].value
            selection = next
            // Without keyboard navigation, buttons can't take focus, and SwiftUI answers a request for one by focusing
            // another focusable view, such as the chart below. Focus then stays on the segment it was on
            if NSApp.isFullKeyboardAccessEnabled { focused = next }
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func label(isSelected: Bool) -> ThemeColor {
        guard isEnabled else { return Theme.Colors.neutral6 }
        return isSelected ? Theme.Segmented.selectedLabel : Theme.Segmented.label
    }

    /// Graphical's `neutral-3` hover. Dark tracks are already `neutral-3`, so dark hover steps up to `neutral-4`
    private var hoverFill: ThemeColor {
        ThemeColor(light: Theme.Colors.neutral3.light, dark: Theme.Colors.neutral4.dark)
    }

    /// Concentric with the track: its radius minus the 2 pt inset
    private var thumb: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.m - 2, style: .continuous)
        return ZStack {
            ForEach(Theme.Shadows.segmentThumb, id: \.self) { shadow in
                shape.fill(Theme.Segmented.thumb)
                    .shadow(color: Color(shadow.color.color(for: colorScheme)), radius: shadow.radius, x: shadow.x, y: shadow.y)
            }
            shape.fill(Theme.Segmented.thumb)
            shape.inset(by: -Theme.Border.s / 2).stroke(Theme.Colors.edge, lineWidth: Theme.Border.s)
        }
    }
}

// MARK: - Compact select

/// Graphical compact Select. The trigger uses the `field` surface and `label` text. Options open Paper's menu
/// in a `MenuPanel` below the trigger, with the current option checked
struct SelectField<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        /// The name inside its section: "5-hour left"
        let title: String
        /// The menu groups consecutive options under this header. The trigger and VoiceOver prefix it: "Codex · 5-hour left"
        var section: String? = nil
        /// Trailing context the trigger draws in `neutral-7`: "Automatic · Grok". Menu rows and VoiceOver read it as plain text
        var detail: String? = nil
        var id: Value { value }
        var sectionTitle: String { section.map { "\($0) · \(title)" } ?? title }
        var menuTitle: String { title + suffix }
        var fullTitle: String { sectionTitle + suffix }
        private var suffix: String { detail.map { " · \($0)" } ?? "" }
    }

    @Binding var selection: Value
    let options: [Option]
    let accessibilityLabel: Text
    /// Paper's range Select is 108 pt; wider fallback fonts may grow it rather than truncate
    var width: CGFloat? = nil
    /// Short, fixed option sets such as the range menu reserve their widest title so the header never shifts.
    /// Open-ended lists leave this off: the trigger hugs the current title, truncates past `maxWidth`, and the
    /// menu and VoiceOver value keep the full text
    var reservesWidestOption = false
    var maxWidth: CGFloat = 200

    @State private var anchor = MenuAnchor()
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        WidthCap(maxWidth: maxWidth) { trigger }
    }

    private var trigger: some View {
        Button(action: openMenu) {
            HStack(spacing: Theme.Spacing.xs) {
                ZStack(alignment: .leading) {
                    if reservesWidestOption {
                        ForEach(options) { option in
                            Text(option.fullTitle).themeText(.label).hidden()
                        }
                    }
                    triggerTitle
                        .themeText(.label)
                        .foregroundStyle(isEnabled ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
                        .truncationMode(.tail)
                }
                .lineLimit(1)
                // Only a reserved minimum width leaves room to fill; elsewhere the trigger hugs its title
                if reservesWidestOption { Spacer(minLength: 0) }
                SelectChevron()
            }
            .padding(.vertical, Theme.Spacing.xxs)
            .padding(.leading, Theme.Layout.controlInset)
            .padding(.trailing, Theme.Spacing.xs)
            .frame(minWidth: width)
            .fixedSize(horizontal: reservesWidestOption, vertical: true)
            // Hover eases the edge alone; `withAnimation` would also ease a layout shift in the same update
            .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion)) {
                $0.themeSurface(.field, fill: isEnabled ? nil : Theme.Colors.neutral3, edge: edge)
            }
            .background(MenuAnchorView(anchor: anchor))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(Text(options.first { $0.value == selection }?.fullTitle ?? ""))
        .accessibilityAddTraits(.isButton)
    }

    /// One `Text` so the muted detail shares the title's baseline and truncates with it
    private var triggerTitle: Text {
        guard let option = options.first(where: { $0.value == selection }) else { return Text("") }
        let title = Text(option.sectionTitle)
        guard let detail = option.detail else { return title }
        return title + Text(" · \(detail)").foregroundStyle(isEnabled ? Theme.Colors.neutral7 : Theme.Colors.neutral6)
    }

    /// Graphical's `neutral-5` hover edge and `neutral-4-transparent` disabled edge; rest keeps the field's own
    private var edge: ThemeColor? {
        guard isEnabled else { return Theme.Colors.neutral4.transparent() }
        return isHovered ? Theme.Colors.neutral5 : nil
    }

    private func openMenu() {
        MenuPanel.open(
            options: options.map { MenuOption(title: $0.menuTitle, section: $0.section) }, selected: options.firstIndex { $0.value == selection },
            label: accessibilityLabel, below: anchor.view
        ) { index in
            selection = options[index].value
        }
    }
}

/// Offers the child at most `maxWidth`, or its ideal width up to `maxWidth` when unconstrained, and takes the
/// child's own size. `.frame(maxWidth:)` would instead grow to the offer, stretching a short trigger
struct WidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(capped(proposal, child))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: bounds.origin, proposal: capped(proposal, child))
    }

    private func capped(_ proposal: ProposedViewSize, _ child: LayoutSubview) -> ProposedViewSize {
        let width = proposal.width ?? child.sizeThatFits(.unspecified).width
        return ProposedViewSize(width: min(width, maxWidth), height: proposal.height)
    }
}

/// Paper's 8 × 12 up-and-down chevron for Select triggers
struct SelectChevron: View {
    var body: some View {
        Canvas { context, _ in
            var path = Path()
            path.move(to: CGPoint(x: 1.5, y: 4.5)); path.addLine(to: CGPoint(x: 4, y: 2)); path.addLine(to: CGPoint(x: 6.5, y: 4.5))
            path.move(to: CGPoint(x: 1.5, y: 7.5)); path.addLine(to: CGPoint(x: 4, y: 10)); path.addLine(to: CGPoint(x: 6.5, y: 7.5))
            context.stroke(path, with: .style(Theme.Colors.neutral8), style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 8, height: 12)
        .accessibilityHidden(true)
    }
}

@MainActor
final class MenuAnchor {
    weak var view: NSView?
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}

// MARK: - Icon button

/// A 28 pt icon button drawing one of Paper's line icons, with an accessible name and help text
struct IconButton: View {
    let icon: PaperIcon
    let label: String
    /// Paper draws nav icons at 14 pt and footer icons at 15 pt
    var size: CGFloat = 14
    /// Overrides the icon role, as the filled favorite star does
    var tint: ThemeColor? = nil
    /// Scales the glyph alone, inside a fixed 28 pt target and fill
    var iconScale: CGFloat = 1
    var onPointerPress: ((Bool) -> Void)? = nil
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            PaperIconView(icon: icon, color: isEnabled ? tint ?? Theme.Colors.neutral8 : Theme.Colors.neutral6)
                .frame(width: size, height: size)
                .scaleEffect(iconScale)
        }
        .buttonStyle(ThemeButtonStyle(variant: .icon, onPointerPress: onPointerPress))
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Paper's own 16-unit line icons, so nav and footer glyphs match the accepted screens instead of SF Symbols
enum PaperIcon {
    case back, chevronRight, chevronDown, plus, star, starFilled, openPage, refresh, customize, dragHandle

    fileprivate var lineWidth: CGFloat {
        switch self {
        case .back, .plus: 1.6
        // Paper's 10 pt menu arrow is drawn 1.5 wide, which is 2.4 in this 16-unit box
        case .chevronDown: 2.4
        case .star, .starFilled: 1.2
        case .chevronRight, .openPage, .refresh, .customize, .dragHandle: 1.5
        }
    }

    fileprivate var path: Path {
        var path = Path()
        switch self {
        case .back:
            path.move(to: CGPoint(x: 10, y: 3)); path.addLine(to: CGPoint(x: 5, y: 8)); path.addLine(to: CGPoint(x: 10, y: 13))
        case .chevronRight:
            path.move(to: CGPoint(x: 6, y: 3.5)); path.addLine(to: CGPoint(x: 10.5, y: 8)); path.addLine(to: CGPoint(x: 6, y: 12.5))
        case .chevronDown:
            path.move(to: CGPoint(x: 3.2, y: 5.6)); path.addLine(to: CGPoint(x: 8, y: 10.4)); path.addLine(to: CGPoint(x: 12.8, y: 5.6))
        case .plus:
            path.move(to: CGPoint(x: 8, y: 3)); path.addLine(to: CGPoint(x: 8, y: 13))
            path.move(to: CGPoint(x: 3, y: 8)); path.addLine(to: CGPoint(x: 13, y: 8))
        case .star, .starFilled:
            let points: [(CGFloat, CGFloat)] = [(8, 1.6), (9.9, 5.6), (14.3, 6.1), (11, 9.1), (11.9, 13.4), (8, 11.2), (4.1, 13.4), (5, 9.1), (1.7, 6.1), (6.1, 5.6)]
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
        case .openPage:
            path.move(to: CGPoint(x: 9.5, y: 2.5)); path.addLine(to: CGPoint(x: 13.5, y: 2.5)); path.addLine(to: CGPoint(x: 13.5, y: 6.5))
            path.move(to: CGPoint(x: 13.5, y: 2.5)); path.addLine(to: CGPoint(x: 7.5, y: 8.5))
            path.move(to: CGPoint(x: 12, y: 9.5))
            path.addArc(tangent1End: CGPoint(x: 12, y: 13.5), tangent2End: CGPoint(x: 2.5, y: 13.5), radius: 1)
            path.addArc(tangent1End: CGPoint(x: 2.5, y: 13.5), tangent2End: CGPoint(x: 2.5, y: 4), radius: 1)
            path.addArc(tangent1End: CGPoint(x: 2.5, y: 4), tangent2End: CGPoint(x: 6.5, y: 4), radius: 1)
            path.addLine(to: CGPoint(x: 6.5, y: 4))
        case .refresh:
            // From (13.5, 8) around the long way to (11.8, 4), then the arrowhead
            path.addArc(center: CGPoint(x: 8, y: 8), radius: 5.5, startAngle: .degrees(0), endAngle: .degrees(313.5), clockwise: false)
            path.move(to: CGPoint(x: 13.5, y: 2.5)); path.addLine(to: CGPoint(x: 13.5, y: 5.5)); path.addLine(to: CGPoint(x: 10.5, y: 5.5))
        case .customize:
            for (from, to) in [(2.5, 9.0), (12.0, 13.5)] {
                path.move(to: CGPoint(x: from, y: 4.5)); path.addLine(to: CGPoint(x: to, y: 4.5))
            }
            for (from, to) in [(2.5, 4.0), (7.0, 13.5)] {
                path.move(to: CGPoint(x: from, y: 11.5)); path.addLine(to: CGPoint(x: to, y: 11.5))
            }
            path.addEllipse(in: CGRect(x: 10.5 - 1.6, y: 4.5 - 1.6, width: 3.2, height: 3.2))
            path.addEllipse(in: CGRect(x: 5.5 - 1.6, y: 11.5 - 1.6, width: 3.2, height: 3.2))
        case .dragHandle:
            for y in [4.5, 8.0, 11.5] {
                path.move(to: CGPoint(x: 3, y: y)); path.addLine(to: CGPoint(x: 13, y: y))
            }
        }
        return path
    }
}

struct PaperIconView: View {
    let icon: PaperIcon
    let color: ThemeColor

    var body: some View {
        Canvas { context, size in
            let scale = size.width / 16
            let path = icon.path.applying(CGAffineTransform(scaleX: scale, y: scale))
            if icon == .starFilled { context.fill(path, with: .style(color)) }
            context.stroke(path, with: .style(color), style: StrokeStyle(lineWidth: icon.lineWidth * scale, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Tooltip

/// Chart tooltip: secondary date over a data value on the `tooltip` surface
struct ChartTooltip: View {
    let title: String
    let value: String
    var detail: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .themeText(.dataCaption)
                .foregroundStyle(Theme.Chart.tooltipSecondary)
            Text(value)
                .themeText(.value)
                .foregroundStyle(Theme.Chart.tooltipValue)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .themeText(.dataCaption)
                    .foregroundStyle(Theme.Chart.tooltipSecondary)
            }
        }
        .fixedSize()
        .padding(Theme.Chart.tooltipInsets)
        .themeSurface(.tooltip)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Chips and headings

/// Code-style chip for a resource name or region: `neutral-2` ground, `xs` radius, data `xs` text.
/// The first chip of a pair is `neutral-9`; the qualifier after it is `neutral-8`. A missing one takes the dashed
/// unknown outline in place of the ground, since it has nothing to report
struct CodeChip: View {
    let text: String
    var secondary = false
    var missing = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
        Text(text)
            .themeText(.dataCaption)
            .foregroundStyle(missing ? Theme.Colors.neutral7 : secondary ? Theme.Colors.neutral8 : Theme.Colors.neutral9)
            .lineLimit(1)
            .padding(.horizontal, Theme.Spacing.xs)
            .padding(.vertical, Theme.Spacing.xxs)
            .background {
                if missing {
                    shape.inset(by: Theme.Border.s / 2)
                        .stroke(Theme.Chart.unknownMeterOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.unknownMeterDash))
                } else {
                    shape.fill(Theme.Colors.neutral2)
                }
            }
    }
}

/// The resource as Paper's chips, "prod-openai" then "eastus". With several resources the chip row is the
/// Select trigger: the Select menu lists them and everything on the screen follows the choice. A featured pin's gone
/// account or resource is `missing`, drawn dashed
struct ScopeChips: View {
    let selected: UsageScope
    let choices: [UsageScope]
    var missing: String? = nil
    let choose: (String) -> Void

    @State private var anchor = MenuAnchor()

    private var label: Text { Text(selected.kind == .resource ? "Resource" : "Account") }
    private var isMissing: Bool { selected.id == missing }

    var body: some View {
        let parts = selected.label.components(separatedBy: " · ")
        let chips = HStack(spacing: Theme.Spacing.xs) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                CodeChip(text: part, secondary: index > 0, missing: isMissing)
            }
            if choices.count > 1 { SelectChevron() }
        }
        if choices.count > 1 {
            Button {
                MenuPanel.open(
                    options: choices.map { MenuOption(title: $0.label) }, selected: choices.firstIndex { $0.id == selected.id },
                    label: label, below: anchor.view
                ) {
                    choose(choices[$0].id)
                }
            } label: {
                chips
                    .background(MenuAnchorView(anchor: anchor))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            // A comma, so VoiceOver pauses where the missing chip splits
            .accessibilityValue(Text(isMissing ? selected.label.replacingOccurrences(of: " · ", with: ", ") : selected.label))
            .help(selected.kind == .resource ? "Choose a resource" : "Choose an account")
        } else {
            chips
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(selected.label))
        }
    }
}

/// Facts on `neutral-2` tiles separated by 1 pt gaps, rounded at the block's outer corners: "Window opened  17:50".
/// Up to three share a row; more wrap into rows of even length, so no tile sits alone under a full row
struct FactTiles: View {
    struct Fact: Identifiable {
        let title: String
        let value: String
        var stale = false
        var id: String { title }
    }

    let facts: [Fact]

    var body: some View {
        let rows = max(1, (facts.count + 2) / 3)
        let perRow = max(1, (facts.count + rows - 1) / rows)
        VStack(spacing: 1) {
            ForEach(Array(stride(from: 0, to: facts.count, by: perRow)), id: \.self) { start in
                HStack(spacing: 1) {
                    ForEach(facts[start..<min(start + perRow, facts.count)]) { fact in
                        tile(fact)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous))
    }

    private func tile(_ fact: Fact) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(fact.title)
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral7)
            Text(fact.value)
                .themeText(.value)
                .foregroundStyle(fact.stale ? Theme.Colors.neutral7 : Theme.Colors.neutral10)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .padding(.horizontal, Theme.Spacing.s)
        .background(Theme.Colors.neutral2)
        .accessibilityElement(children: .combine)
    }
}

/// "Token usage  This machine": a section title with its scope caption, shortened rather than truncated
struct SectionTitle: View {
    let title: String
    let captions: [String]
    let help: String?

    init(title: String, caption: String? = nil, help: String? = nil) {
        self.title = title
        captions = caption.flatMap { $0.isEmpty ? nil : [$0] } ?? []
        self.help = help
    }

    init(title: String, captions: [String], help: String? = nil) {
        self.title = title
        self.captions = captions.filter { !$0.isEmpty }
        self.help = help
    }

    var body: some View {
        let tooltip = help ?? (captions.count > 1 ? captions.first : nil)
        if let tooltip {
            content.help(tooltip)
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        if captions.count > 1, let full = captions.first {
            ViewThatFits(in: .horizontal) {
                ForEach(captions, id: \.self) { caption in
                    row(caption: caption, fixed: true)
                }
                row(caption: captions.last, fixed: false)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(title), \(full)"))
            .accessibilityAddTraits(.isHeader)
        } else {
            row(caption: captions.first, fixed: false)
        }
    }

    private func row(caption: String?, fixed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
            Text(title)
                .themeText(.label)
                .foregroundStyle(Theme.Colors.neutral10)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityAddTraits(.isHeader)
            if let caption {
                Text(caption)
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .fixedSize(horizontal: fixed, vertical: false)
            }
        }
        .lineLimit(1)
    }
}

// MARK: - Mini bars

/// Seven-day row visual on the meter's geometry: bars stand on a floor level with the meter's bottom edge, rise at
/// most twice the meter's height, and today takes the meter's accent fill. Recorded days stand on a solid floor,
/// missing days on the quota chart's dotted gap line, so a small day and a missing day never look alike. A recorded
/// zero is floor alone. A negative day, such as a cost refund, hangs below the floor
struct MiniBars: View {
    enum Day: Equatable {
        case missing
        case value(Double)
    }

    let days: [Day]
    var dimmed = false

    @Environment(\.accentChoice) private var accent

    private static let width: CGFloat = 72, height: CGFloat = 20
    /// The meter's bottom edge in the 20 pt lane
    private static let floor: CGFloat = 13
    private static let rise: CGFloat = 12
    private static let barWidth: CGFloat = 6, pitch: CGFloat = 11

    var body: some View {
        let values = days.compactMap { if case .value(let value) = $0 { value } else { nil } }
        let extent = max(values.max() ?? 0, -(values.min() ?? 0), 0)
        let scale = extent > 0 ? Self.rise / extent : 0
        ZStack(alignment: .topLeading) {
            floorRuns
            ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                if case .value(let value) = day, value != 0 {
                    let length = max(2, abs(value) * scale)
                    let shape = UnevenRoundedRectangle(topLeadingRadius: value > 0 ? 3 : 0, bottomLeadingRadius: value < 0 ? 3 : 0,
                                                       bottomTrailingRadius: value < 0 ? 3 : 0, topTrailingRadius: value > 0 ? 3 : 0,
                                                       style: .continuous)
                    let isToday = index == days.count - 1
                    shape
                        .fill(isToday ? accent.fill : Theme.Chart.bar)
                        .overlay { if isToday { shape.strokeBorder(accent.fillEdge, lineWidth: Theme.Border.s) } }
                        .frame(width: Self.barWidth, height: length)
                        .offset(x: CGFloat(index) * Self.pitch, y: value > 0 ? Self.floor - length : Self.floor)
                }
            }
        }
        .frame(width: Self.width, height: Self.height, alignment: .topLeading)
        .opacity(dimmed ? Theme.Opacity.staleMark : 1)
        .accessibilityHidden(true)
    }

    /// One stroke per run of recorded or missing days, so a dotted run reads as one gap rather than seven stubs
    private var floorRuns: some View {
        Canvas { context, _ in
            var start = 0
            while start < days.count {
                let missing = days[start] == .missing
                var end = start
                while end + 1 < days.count, (days[end + 1] == .missing) == missing { end += 1 }
                var path = Path()
                path.move(to: CGPoint(x: CGFloat(start) * Self.pitch, y: Self.floor + Theme.Border.s / 2))
                path.addLine(to: CGPoint(x: CGFloat(end) * Self.pitch + Self.barWidth, y: Self.floor + Theme.Border.s / 2))
                if missing {
                    context.stroke(path, with: .style(Theme.Chart.gapLine),
                                   style: StrokeStyle(lineWidth: Theme.Chart.gapLineWidth, lineCap: .round, dash: Theme.Chart.gapDash))
                } else {
                    context.stroke(path, with: .style(Theme.Chart.baseline), lineWidth: Theme.Border.s)
                }
                start = end + 1
            }
        }
    }
}

/// Dashed track for a provider with no usage data. Never drawn as zero
struct UnknownTrack: View {
    var width: CGFloat = 72

    var body: some View {
        Capsule()
            .inset(by: Theme.Border.s / 2)
            .stroke(Theme.Chart.unknownMeterOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.unknownMeterDash))
            .frame(width: width, height: Theme.Layout.meterHeight)
            .accessibilityHidden(true)
    }
}

/// A static placeholder bar for the first fetch. It does not shimmer. It narrows below `width` when its line is short,
/// such as a row caption led by a service pill
struct SkeletonBar: View {
    let width: CGFloat
    var height: CGFloat = 8

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
            .fill(Theme.Colors.neutral3)
            .frame(minWidth: 0, idealWidth: width, maxWidth: width, minHeight: height, idealHeight: height, maxHeight: height)
            .accessibilityHidden(true)
    }
}

// MARK: - Link row

/// A full-width row under a hairline that opens another screen: the title, a caption summary that gives way at its tail,
/// and a chevron. Hover eases a `neutral-2` fill. VoiceOver reads the title and summary as one button
struct LinkRow: View {
    let title: String
    let detail: String
    let hint: String
    let open: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: open) {
            HStack(spacing: Theme.Spacing.xs) {
                Text(title)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .fixedSize()
                Spacer(minLength: 0)
                Text(detail)
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .lineLimit(1)
                    .truncationMode(.tail)
                PaperIconView(icon: .chevronRight, color: Theme.Colors.neutral7)
                    .frame(width: 14, height: 14)
            }
            .padding(.vertical, Theme.Spacing.s)
            .padding(.horizontal, Theme.Spacing.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion)) {
            $0.background(isHovered ? Theme.Colors.neutral2 : Theme.Colors.clear)
        }
        .onHover { isHovered = $0 }
        .themeDivider(.top)
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(detail)")
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }
}
