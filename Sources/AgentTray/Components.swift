import AppKit
import SwiftUI

/// The right side of a display readout. `detailIsData` uses the data caption, for a figure such as a balance.
struct ReadoutContext: Equatable {
    var title: String
    var detail: String
    var detailIsData = false
}

// MARK: - Typography and surfaces

extension View {
    /// Applies a complete text bundle, including the step's line height and tracking. A font taller than its
    /// step overhangs the line box evenly, as CSS half-leading does, so the box is always the step's line height
    func themeText(_ style: Theme.TextStyle) -> some View {
        let delta = style.leadingDelta
        return font(style.font)
            .tracking(style.tracking.points(at: style.step.size))
            .lineSpacing(max(0, delta))
            .padding(.vertical, delta / 2)
    }

    /// `fill` and `edge` override the surface's own for interaction states, such as a hovered Select's `neutral-5` edge.
    /// `edgePlacement` follows Paper where one surface is drawn both ways, as the outline buttons are
    func themeSurface(_ surface: Theme.Surface, fill: ThemeColor? = nil, edge: ThemeColor? = nil,
                      edgePlacement: Theme.EdgePlacement? = nil) -> some View {
        let spec = surface.spec
        return modifier(SurfaceModifier(spec: Theme.SurfaceSpec(
            fill: fill ?? spec.fill, radius: spec.radius, edge: edge ?? spec.edge,
            edgePlacement: edgePlacement ?? spec.edgePlacement, shadows: spec.shadows
        )))
    }

    /// One-sided hairline drawn inside the view, as Graphical dividers are
    func themeDivider(_ edge: VerticalEdge, color: ThemeColor = Theme.Colors.neutral3, width: CGFloat = Theme.Border.s) -> some View {
        overlay(alignment: edge == .top ? .top : .bottom) {
            Rectangle()
                .fill(color)
                .frame(height: width)
                .accessibilityHidden(true)
        }
    }
}

private struct SurfaceModifier: ViewModifier {
    let spec: Theme.SurfaceSpec
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: spec.radius, style: .continuous)
        content
            .clipShape(shape)
            .background {
                // One shape per layer so shadows sit side by side, as CSS layers do, instead of compounding
                ZStack {
                    ForEach(spec.shadows, id: \.self) { shadow in
                        shape.fill(spec.fill)
                            .shadow(color: Color(shadow.color.color(for: colorScheme)), radius: shadow.radius, x: shadow.x, y: shadow.y)
                    }
                    shape.fill(spec.fill)
                }
            }
            .overlay {
                switch spec.edgePlacement {
                case .outside:
                    shape.inset(by: -Theme.Border.s / 2).stroke(spec.edge, lineWidth: Theme.Border.s)
                case .inside:
                    shape.strokeBorder(spec.edge, lineWidth: Theme.Border.s)
                }
            }
    }
}

// MARK: - Buttons

/// Compact Graphical buttons. Native `Button` keeps keyboard activation, focus, and VoiceOver
struct ThemeButtonStyle: ButtonStyle {
    enum Variant {
        /// Filled `color-1` action, such as "Connect a provider…"
        case primary
        /// Field-surface action, such as "Quit Agent Meter". A label led by a glyph, such as "+ Add account…", sits
        /// closer to the leading edge
        case secondary(leading: CGFloat = Theme.Layout.controlInset)
        /// 28 pt glyph button in nav bars and footers. Give it an accessibility label and help text
        case icon
        /// Graphical outline on the `outline` surface. Paper sizes and edges Reconnect and the coverage trigger
        /// differently, so each call site passes its own padding and edge placement
        case outline(vertical: CGFloat, horizontal: CGFloat, edge: Theme.EdgePlacement)
        /// Graphical link inside a caption, such as "Use Automatic", in the caption's own text role or the `label` role
        /// for an action that needs you, such as "Sign in". The hover fill bleeds past the text, so the text stays aligned
        /// with the caption around it
        case link(Theme.TextStyle)
    }

    let variant: Variant
    /// Reports a press the mouse holds, never one from Space or Return, for a control that moves its own glyph
    var onPointerPress: ((Bool) -> Void)? = nil

    func makeBody(configuration: Configuration) -> some View {
        ThemeButton(variant: variant, configuration: configuration)
            .onChange(of: configuration.isPressed) { _, pressed in
                guard let onPointerPress, !pressed || PointerEvent.isCurrent else { return }
                onPointerPress(pressed)
            }
    }
}

extension ButtonStyle where Self == ThemeButtonStyle {
    static var themePrimary: ThemeButtonStyle { ThemeButtonStyle(variant: .primary) }
    static var themeSecondary: ThemeButtonStyle { ThemeButtonStyle(variant: .secondary()) }
    /// The secondary button with a leading glyph, as Paper's "+ Add account…"
    static var themeSecondaryGlyph: ThemeButtonStyle { ThemeButtonStyle(variant: .secondary(leading: Theme.Spacing.xs)) }
    static var themeIcon: ThemeButtonStyle { ThemeButtonStyle(variant: .icon) }
    static var themeLink: ThemeButtonStyle { ThemeButtonStyle(variant: .link(.caption)) }
    static var themeLinkMedium: ThemeButtonStyle { ThemeButtonStyle(variant: .link(.label)) }
    static func themeOutline(vertical: CGFloat, horizontal: CGFloat, edge: Theme.EdgePlacement) -> ThemeButtonStyle {
        ThemeButtonStyle(variant: .outline(vertical: vertical, horizontal: horizontal, edge: edge))
    }
}

private struct ThemeButton: View {
    let variant: ThemeButtonStyle.Variant
    let configuration: ButtonStyleConfiguration

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    // Press feedback is an instant fill change, never movement: a ButtonStyle can't tell a click from
    // Space or Return, and keyboard activation must not move. Only pointer hover eases, and not under Reduce Motion
    var body: some View {
        styledLabel
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }

    /// Hover eases the fill alone. `withAnimation` or a whole-view `.animation(value:)` would also ease the rest of
    /// the update, such as the panel sliding back up when the window snaps to a shorter screen under the pointer.
    /// A press changes instantly
    private var hoverAnimation: Animation? {
        configuration.isPressed ? nil : Theme.Motion.small.animation(reduceMotion: reduceMotion)
    }

    @ViewBuilder
    private var styledLabel: some View {
        switch variant {
        case .primary:
            let label = configuration.label
                .themeText(.title)
                .padding(.vertical, 6)
                .padding(.horizontal, Theme.Spacing.s)
            if isEnabled {
                label
                    .foregroundStyle(Theme.Colors.primaryForeground)
                    .themeSurface(.primaryAction)
            } else {
                label
                    .foregroundStyle(Theme.Colors.neutral6)
                    .background(Theme.Colors.neutral3, in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)
                            .strokeBorder(Theme.Colors.neutral4.transparent(), lineWidth: Theme.Border.s)
                    }
            }
        case .secondary(let leading):
            configuration.label
                .themeText(.label)
                .foregroundStyle(isEnabled ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
                .padding(.vertical, Theme.Spacing.xxs)
                .padding(.leading, leading)
                .padding(.trailing, Theme.Layout.controlInset)
                .animation(hoverAnimation) { $0.background(interactionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)) }
                .themeSurface(.field, edge: isEnabled ? nil : Theme.Colors.neutral4.transparent())
        case .icon:
            configuration.label
                .foregroundStyle(isEnabled ? Theme.Colors.neutral8 : Theme.Colors.neutral6)
                .frame(width: Theme.Layout.iconButton, height: Theme.Layout.iconButton)
                .animation(hoverAnimation) { $0.background(interactionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)) }
        case .outline(let vertical, let horizontal, let edge):
            configuration.label
                .themeText(.label)
                .foregroundStyle(isEnabled ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
                .padding(.vertical, vertical)
                .padding(.horizontal, horizontal)
                .animation(hoverAnimation) { $0.background(interactionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)) }
                .themeSurface(.outline, edge: isEnabled ? nil : Theme.Colors.neutral4.transparent(), edgePlacement: edge)
        case .link(let style):
            configuration.label
                .themeText(style)
                .foregroundStyle(isEnabled ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
                .padding(.horizontal, Theme.Spacing.xxs)
                .animation(hoverAnimation) { $0.background(interactionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)) }
                .padding(.horizontal, -Theme.Spacing.xxs)
        }
    }

    /// Solid `neutral-3` hover and `neutral-4` press. Graphical's 20% ghost hover is invisible on `neutral-1`
    private var interactionFill: ThemeColor {
        guard isEnabled else { return Theme.Colors.clear }
        if configuration.isPressed { return Theme.Colors.neutral4 }
        return isHovered ? Theme.Colors.neutral3 : Theme.Colors.clear
    }
}

// MARK: - Usage meter

/// A 6 pt capsule for a provider-reported percentage. `nil` or non-finite input is drawn as "no data", never as zero
struct UsageMeter: View {
    enum Tone {
        case accent
        case warning
        /// A real 0%: the track turns error-tinted
        case exhausted
    }

    let percent: Double?
    let tone: Tone
    let accessibilityLabel: Text

    @Environment(\.accentChoice) private var accent

    init(percent: Double?, tone: Tone = .accent, accessibilityLabel: Text) {
        self.percent = percent.flatMap { $0.isFinite ? $0 : nil }
        self.tone = tone
        self.accessibilityLabel = accessibilityLabel
    }

    var body: some View {
        GeometryReader { proxy in
            if let percent {
                ZStack(alignment: .leading) {
                    Capsule().fill(tone == .exhausted ? Theme.Status.exhaustedTrack : Theme.Colors.neutral3)
                    if percent > 0 {
                        Capsule()
                            .fill(fill)
                            .overlay { Capsule().strokeBorder(edge, lineWidth: Theme.Border.s) }
                            // A tiny value still reads as a dot rather than vanishing
                            .frame(width: max(proxy.size.height, proxy.size.width * min(percent, 100) / 100))
                    }
                }
            } else {
                Capsule()
                    .inset(by: Theme.Border.s / 2)
                    .stroke(Theme.Chart.unknownMeterOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.unknownMeterDash))
            }
        }
        .frame(height: Theme.Layout.meterHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
    }

    private var fill: ThemeColor {
        tone == .accent ? accent.fill : Theme.Status.warningFill
    }

    private var edge: ThemeColor {
        tone == .accent ? accent.fillEdge : Theme.Status.warningEdge
    }

    private var accessibilityValue: Text {
        guard let percent else { return Text("no data") }
        return Text(Format.left(percent))
    }
}

// MARK: - Tabs

/// Graphical Tabs with neutral labels and a 2 pt selected underline. Arrow keys move selection without animation
struct UnderlineTabs<Selection: Hashable>: View {
    struct Tab: Identifiable {
        let value: Selection
        let title: String
        var id: Selection { value }
    }

    @Binding var selection: Selection
    let tabs: [Tab]
    let accessibilityLabel: Text

    @FocusState private var focusedTab: Selection?

    var body: some View {
        HStack(spacing: Theme.Spacing.l) {
            ForEach(tabs) { tab in
                UnderlineTabButton(title: tab.title, isSelected: tab.value == selection, isFocused: focusedTab == tab.value) {
                    selection = tab.value
                }
                .focused($focusedTab, equals: tab.value)
            }
            Spacer(minLength: 0)
        }
        .themeDivider(.bottom, color: Theme.Colors.neutral4)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard let index = tabs.firstIndex(where: { $0.value == selection }) else { return .ignored }
            let step = press.key == .leftArrow ? -1 : 1
            let next = tabs[(index + step + tabs.count) % tabs.count].value
            selection = next
            // As in the segmented control: without keyboard navigation, a request to focus a tab focuses the new chart
            if NSApp.isFullKeyboardAccessEnabled { focusedTab = next }
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct UnderlineTabButton: View {
    let title: String
    let isSelected: Bool
    let isFocused: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            // The hidden medium copy reserves the selected width so peers never shift
            ZStack {
                Text(title).themeText(.title).hidden()
                label
            }
            .padding(.vertical, Theme.Spacing.xs)
            .overlay(alignment: .bottom) {
                if isSelected {
                    Rectangle()
                        .fill(Theme.Colors.neutral10)
                        .frame(height: Theme.Border.l)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var label: some View {
        let text = Text(title).themeText(isSelected ? .title : .body)
        if let fixed = fixedForeground {
            text.foregroundStyle(fixed)
        } else {
            // Hover eases this color alone. `withAnimation` would also animate the rest of its update, such as the
            // panel sliding back up when the window snaps to a new tab's height under a resting pointer
            text.animation(Theme.Motion.small.animation(reduceMotion: reduceMotion)) {
                $0.foregroundStyle(isHovered ? Theme.Colors.neutral10 : Theme.Colors.neutral7)
            }
        }
    }

    /// Disabled, selected, and focused colors change instantly: focus and selection come from the keyboard as often as
    /// the pointer
    private var fixedForeground: ThemeColor? {
        guard isEnabled else { return Theme.Colors.neutral4 }
        return isSelected || isFocused ? Theme.Colors.neutral10 : nil
    }
}

// MARK: - Switch

/// Graphical Switch: a 32 × 18 capsule, `neutral-4` off and the accent fill with its ink edge on, around a 14 pt
/// `neutral-1` thumb with the theme edge. Disabled is Graphical's `neutral-3` track and `neutral-6` thumb, keeping the
/// thumb where the value left it. A native `Toggle` underneath keeps Space, focus, and VoiceOver's switch role.
/// The thumb slides with the small curve for pointer changes only; Reduce Motion swaps it in place
struct ThemeSwitchStyle: ToggleStyle {
    /// Draws a disabled switch on in its accent at wash strength: something else holds the value, such as a featured pin
    /// holding its Codex account shown. It reads as on, and as not this switch's to change. It takes no clicks; the caller
    /// says why in the switch's help and hint
    var held = false

    func makeBody(configuration: Configuration) -> some View {
        ThemeSwitch(configuration: configuration, held: held)
    }
}

private struct ThemeSwitch: View {
    let configuration: ToggleStyleConfiguration
    let held: Bool

    @Environment(\.accentChoice) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Group {
            // A disabled plain button dims its label, which would wash a held switch out, so a held one is no button
            if held {
                capsule
            } else {
                Button {
                    let fromKeyboard = NSApp.currentEvent?.type == .keyDown
                    withAnimation(fromKeyboard ? nil : Theme.Motion.small.animation(reduceMotion: reduceMotion)) { configuration.isOn.toggle() }
                } label: {
                    capsule
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }

    private var capsule: some View {
        let on = configuration.isOn
        let drawsEnabled = isEnabled || held
        let track = drawsEnabled ? (on ? accent.fill : Theme.Colors.neutral4) : Theme.Colors.neutral3
        let strength = held ? Theme.Opacity.wash : 1
        return Capsule()
            .fill(track.transparent(strength))
            .overlay { Capsule().strokeBorder((on && drawsEnabled ? accent.fillEdge : Theme.Colors.clear).transparent(strength), lineWidth: Theme.Border.s) }
            .overlay(alignment: on ? .trailing : .leading) {
                Circle()
                    .fill(drawsEnabled ? Theme.Colors.neutral1 : Theme.Colors.neutral6)
                    .overlay { Circle().inset(by: -Theme.Border.s / 2).stroke(Theme.Colors.edge, lineWidth: Theme.Border.s) }
                    .frame(width: 14, height: 14)
                    .padding(2)
            }
            .frame(width: Theme.Layout.switchSize.width, height: Theme.Layout.switchSize.height)
            .contentShape(Capsule())
    }
}

// MARK: - Reorderable rows

/// Paper's drag handle, which VoiceOver reads as the row's reorder control with the moves as its actions
struct DragHandle: View {
    /// The row's name, so VoiceOver says which row moves
    let name: String
    let move: (Int) -> Void

    var body: some View {
        PaperIconView(icon: .dragHandle, color: Theme.Colors.neutral6)
            .frame(width: Theme.Layout.dragHandle, height: Theme.Layout.dragHandle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Reorder \(name)")
            .accessibilityHint("Drag to reorder, or use the Move actions")
            .accessibilityActions {
                Button("Move up") { move(-1) }
                Button("Move down") { move(1) }
            }
    }
}

extension View {
    /// Paper's link underline under a link's text, so a glyph beside the text, such as a menu arrow, stays clear of it
    func linkUnderline() -> some View {
        overlay(alignment: Alignment(horizontal: .center, vertical: .firstTextBaseline)) {
            Rectangle()
                .fill(Theme.Link.underline)
                .frame(height: Theme.Border.s)
                .alignmentGuide(.firstTextBaseline) { $0[.top] - Theme.Link.underlineOffset }
                .accessibilityHidden(true)
        }
    }

    /// Option-Command-Up and Down move a row by one place, from the row or any control in it. The row takes focus
    /// only through keyboard navigation, as buttons do, so a click never rings it. Its ring follows the rows' `s` radius
    func keyboardReorder(_ move: @escaping (Int) -> Void) -> some View {
        contentShape(.focusEffect, RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
            .focusable(interactions: .activate)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard press.modifiers.intersection([.shift, .control, .option, .command]) == [.option, .command] else { return .ignored }
                move(press.key == .upArrow ? -1 : 1)
                return .handled
            }
    }
}
