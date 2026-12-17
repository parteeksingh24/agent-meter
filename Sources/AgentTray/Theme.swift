import AppKit
import SwiftUI

// Agent Meter's Graphical theme, as adapted by docs/design/accepted-design.md
// Literal values live only in this file; docs/design/native-theme.md maps each role to its source

struct RGBA: Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let opacity: Double

    init(_ hex: UInt32, opacity: Double = 1) {
        red = Double((hex >> 16) & 0xFF) / 255
        green = Double((hex >> 8) & 0xFF) / 255
        blue = Double(hex & 0xFF) / 255
        self.opacity = opacity
    }

    static let clear = RGBA(0x000000, opacity: 0)

    var resolved: Color.Resolved {
        Color.Resolved(colorSpace: .sRGB, red: Float(red), green: Float(green), blue: Float(blue), opacity: Float(opacity))
    }

    func opacity(_ fraction: Double) -> RGBA {
        RGBA(red: red, green: green, blue: blue, opacity: opacity * fraction)
    }

    private init(red: Double, green: Double, blue: Double, opacity: Double) {
        self.red = red
        self.green = green
        self.blue = blue
        self.opacity = opacity
    }
}

/// A theme role with one sRGB value per appearance, resolved from the view's color scheme
struct ThemeColor: ShapeStyle, Hashable, Sendable {
    let light: RGBA
    let dark: RGBA

    init(light: RGBA, dark: RGBA) {
        self.light = light
        self.dark = dark
    }

    init(_ both: RGBA) {
        self.init(light: both, dark: both)
    }

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        color(for: environment.colorScheme)
    }

    func color(for scheme: ColorScheme) -> Color.Resolved {
        (scheme == .dark ? dark : light).resolved
    }

    /// Graphical `-transparent` counterpart: the same channels at 20% unless a role says otherwise
    func transparent(_ fraction: Double = Theme.Opacity.transparent) -> ThemeColor {
        ThemeColor(light: light.opacity(fraction), dark: dark.opacity(fraction))
    }
}

// MARK: - Preferences

enum AccentChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case neon
    case teal
    case blue
    case purple

    static let `default` = AccentChoice.neon

    var id: Self { self }

    var title: String {
        switch self {
        case .neon: "Neon"
        case .teal: "Teal"
        case .blue: "Blue"
        case .purple: "Purple"
        }
    }
}

enum AppearancePreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    static let `default` = AppearancePreference.system

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// For `NSApp.appearance`, which reaches the menu-bar window and Settings together
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

// MARK: - Theme

enum Theme {
    /// Paper token names with the `-dark` variants folded into one role
    enum Colors {
        static let neutral1 = ThemeColor(light: RGBA(0xFFFFFF), dark: RGBA(0x000000))
        static let neutral2 = ThemeColor(light: RGBA(0xFAFAFA), dark: RGBA(0x202020))
        static let neutral3 = ThemeColor(light: RGBA(0xF0F0F0), dark: RGBA(0x2B2B2B))
        static let neutral4 = ThemeColor(light: RGBA(0xDEDEDE), dark: RGBA(0x383838))
        static let neutral5 = ThemeColor(light: RGBA(0xC5C5C5), dark: RGBA(0x505050))
        static let neutral6 = ThemeColor(light: RGBA(0x969696), dark: RGBA(0x777777))
        static let neutral7 = ThemeColor(light: RGBA(0x6C6C6C), dark: RGBA(0xA3A3A3))
        static let neutral8 = ThemeColor(light: RGBA(0x454545), dark: RGBA(0xC6C6C6))
        static let neutral9 = ThemeColor(light: RGBA(0x252525), dark: RGBA(0xE5E5E5))
        static let neutral10 = ThemeColor(light: RGBA(0x000000), dark: RGBA(0xFFFFFF))

        static let color1 = ThemeColor(light: RGBA(0xE0E709), dark: RGBA(0xF4F83B))
        static let color2 = ThemeColor(RGBA(0x76EF6B))
        static let color3 = ThemeColor(RGBA(0x009FF0))
        static let color4 = ThemeColor(RGBA(0xE864FF))

        static let success = ThemeColor(RGBA(0x76EF6B))
        static let warning = ThemeColor(RGBA(0xFFA344))
        static let error = ThemeColor(RGBA(0xFF5263))
        /// Light `error-text`; dark text uses `error` directly, as Paper does
        static let errorText = ThemeColor(light: RGBA(0xC4303F), dark: RGBA(0xFF5263))

        /// `edge-light` / `edge-dark`: visible edges in both appearances
        static let edge = ThemeColor(light: RGBA(0x000000, opacity: 0.1), dark: RGBA(0xFFFFFF, opacity: 0.1))

        /// Graphical `primaryForeground`: text on `color-1`
        static let primaryForeground = ThemeColor(light: neutral9.light, dark: neutral2.dark)

        static let clear = ThemeColor(.clear)
    }

    /// Accepted added roles. Light-only literals; each accent table chooses where they apply
    enum Usage {
        static let inkNeon = RGBA(0x5B7C04)
        static let inkBlue = RGBA(0x0578B6)
        static let inkPurple = RGBA(0xA404BA)
        static let inkTeal = RGBA(0x037F7D)
        static let fillTeal = RGBA(0x06CCC8)
        static let warningEdge = RGBA(0xA35E04)
    }

    enum Status {
        static let warningFill = Colors.warning
        static let warningEdge = ThemeColor(light: Usage.warningEdge, dark: .clear)
        /// Warning as text or a glyph: usage-warning-edge in light, warning in dark
        static let warningInk = ThemeColor(light: Usage.warningEdge, dark: Colors.warning.dark)
        /// Exhausted meters tint the track instead of drawing a fill
        static let exhaustedTrack = Colors.error.transparent(0.28)

        // The service state pill. Degraded is a warning wash behind the warning ink, since degraded never tints the
        // icon. Outage is the solid warning fill, the icon's own color, with ink that stays dark in both appearances
        // because the fill does not change

        /// 12% keeps the light ink at 4.7:1 on the wash; Graphical's 20% `-transparent` would drop it to 4.4:1
        static let degradedPillFill = Colors.warning.transparent(0.12)
        static let degradedPillInk = warningInk
        static let outagePillFill = warningFill
        static let outagePillInk = ThemeColor(Colors.neutral9.light)
    }

    enum Opacity {
        static let transparent = 0.2
        /// Paper `opacity-wash`
        static let wash = 0.45
        /// Stale rows keep the last value and dim its marks
        static let staleIcon = 0.5
        static let staleMark = 0.4
        /// A pressable status pill rings itself in its own ink on hover, which leaves the text's contrast alone, and
        /// washes the ink over its fill while pressed
        static let pillHoverEdge = 0.3
        static let pillPressTint = 0.12
    }

    // MARK: Typography

    enum FontRole: Sendable {
        case ui
        case data

        /// Paper font roles, bundled and registered by `AppFonts`
        var family: String {
            switch self {
            case .ui: "Inter"
            case .data: "Geist Mono"
            }
        }

        var isInstalled: Bool {
            switch self {
            case .ui: Self.uiInstalled
            case .data: Self.dataInstalled
            }
        }

        // Checked once, so registration must come first. Calling it here keeps the order independent of launch code
        private static let uiInstalled = isAvailable(FontRole.ui.family)
        private static let dataInstalled = isAvailable(FontRole.data.family)

        private static func isAvailable(_ family: String) -> Bool {
            AppFonts.register()
            return NSFontManager.shared.availableMembers(ofFontFamily: family) != nil
        }

        /// The Paper family when installed, otherwise SF Pro for `ui` and SF Mono for `data`
        func nsFont(size: CGFloat, weight: FontWeight) -> NSFont {
            if isInstalled {
                let descriptor = NSFontDescriptor(fontAttributes: [
                    .family: family,
                    .traits: [NSFontDescriptor.TraitKey.weight: weight.nsWeight],
                ])
                if let font = NSFont(descriptor: descriptor, size: size) {
                    return font
                }
            }
            switch self {
            case .ui: return NSFont.systemFont(ofSize: size, weight: weight.nsWeight)
            case .data: return NSFont.monospacedSystemFont(ofSize: size, weight: weight.nsWeight)
            }
        }
    }

    enum FontWeight: Sendable {
        case regular
        case medium
        case heavy

        var nsWeight: NSFont.Weight {
            switch self {
            case .regular: .regular
            case .medium: .medium
            case .heavy: .bold
            }
        }
    }

    enum TextStep: Sendable {
        case xxs, xs, s, m, l, xl, xxl

        var size: CGFloat {
            switch self {
            case .xxs: 10
            case .xs: 12
            case .s: 14
            case .m: 16
            case .l: 24
            case .xl: 36
            case .xxl: 48
            }
        }

        var lineHeight: CGFloat {
            switch self {
            case .xxs: 14
            case .xs: 16
            case .s: 20
            case .m: 24
            case .l: 32
            case .xl: 40
            case .xxl: 52
            }
        }
    }

    enum Tracking: Sendable {
        case none
        /// Paper `tracking-display`, -0.02em
        case display

        func points(at size: CGFloat) -> CGFloat {
            switch self {
            case .none: 0
            case .display: size * -0.02
            }
        }
    }

    /// A complete Graphical text bundle: font role, step (size and line height), weight, and tracking
    struct TextStyle: Sendable {
        let role: FontRole
        let step: TextStep
        let weight: FontWeight
        var tracking: Tracking = .none
        var tabularDigits = false

        var nsFont: NSFont {
            role.nsFont(size: step.size, weight: weight)
        }

        var font: Font {
            let font = Font(nsFont as CTFont)
            return tabularDigits ? font.monospacedDigit() : font
        }

        /// The step's line height minus the resolved font's natural line. Negative when the font runs taller,
        /// as Inter does at `xl` (44 pt against Paper's 40)
        var leadingDelta: CGFloat {
            step.lineHeight - NSLayoutManager().defaultLineHeight(for: nsFont)
        }

        /// Headroom and remaining allowance values. Inter's "$" and "," ink stays inside the 40 pt line; only lowercase
        /// descenders such as "g" overhang it, by 1 pt
        static let display = TextStyle(role: .ui, step: .xl, weight: .medium, tracking: .display, tabularDigits: true)
        /// Donut center share
        static let displaySmall = TextStyle(role: .ui, step: .l, weight: .medium, tracking: .display, tabularDigits: true)
        static let heading = TextStyle(role: .ui, step: .m, weight: .medium)
        /// Nav title, provider name, selected tab
        static let title = TextStyle(role: .ui, step: .s, weight: .medium)
        static let body = TextStyle(role: .ui, step: .s, weight: .regular)
        /// Section headers and compact control labels
        static let label = TextStyle(role: .ui, step: .xs, weight: .medium)
        static let caption = TextStyle(role: .ui, step: .xs, weight: .regular)
        static let value = TextStyle(role: .data, step: .s, weight: .medium)
        static let dataCaption = TextStyle(role: .data, step: .xs, weight: .regular)
        /// Customize glyph preview number
        static let dataLabel = TextStyle(role: .data, step: .xs, weight: .medium)
        static let axis = TextStyle(role: .data, step: .xxs, weight: .regular)
        static let axisEmphasis = TextStyle(role: .data, step: .xxs, weight: .medium)
    }

    // MARK: Scales

    enum Spacing {
        static let zero: CGFloat = 0
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let s: CGFloat = 12
        static let m: CGFloat = 16
        static let l: CGFloat = 24
        static let xl: CGFloat = 32
        static let xxl: CGFloat = 48
    }

    /// `full` is drawn with `Capsule`
    enum Radius {
        static let zero: CGFloat = 0
        static let xs: CGFloat = 3
        static let s: CGFloat = 6
        static let m: CGFloat = 9
        static let l: CGFloat = 17
        static let xl: CGFloat = 26
    }

    enum Border {
        static let none: CGFloat = 0
        static let s: CGFloat = 1
        static let m: CGFloat = 1
        static let l: CGFloat = 2
    }

    enum Layout {
        /// Paper `container-popover`
        static let popoverWidth: CGFloat = 420
        static let iconButton: CGFloat = 28
        static let markSlot: CGFloat = 22
        static let meterHeight: CGFloat = 6
        /// The service state pill's inset around its `label` text: 18 pt tall, so it sits inside a 20 pt title line
        static let pillInsets = EdgeInsets(top: 1, leading: 7, bottom: 1, trailing: 7)
        /// The open-page glyph inside the detail's pill
        static let pillGlyph: CGFloat = 10
        /// The theme switch's track. List headers center over it, so rows and headers share one column
        static let switchSize = CGSize(width: 32, height: 18)
        /// A reorderable row's drag handle glyph
        static let dragHandle: CGFloat = 14
        /// Between a row's columns: mark, name, controls, and handle, as Paper's Favorites and account rows, and a
        /// meter row's label, meter, and value
        static let rowGap: CGFloat = 10
        /// A compact `field` control's horizontal inset around its `label` text: the secondary button, and the Select
        /// trigger before its title
        static let controlInset: CGFloat = 10
        /// Paper's state block top, 20 pt from the nav bar or the tabs to the block's heading. The first-read skeleton
        /// and the empty overview start there too
        static let stateBlockTop: CGFloat = 20
    }

    /// Paper's underlined text link on the accounts screen: a 1 pt `neutral-6` rule 3 pt under the baseline
    enum Link {
        static let underline = Colors.neutral6
        static let underlineOffset: CGFloat = 3
    }

    // MARK: Shadows and surfaces

    /// One CSS shadow layer. SwiftUI shadows take a radius of half the CSS blur and have no spread
    struct Shadow: Hashable, Sendable {
        let color: ThemeColor
        let x: CGFloat
        let y: CGFloat
        let blur: CGFloat
        let spread: CGFloat

        var radius: CGFloat { blur / 2 }
    }

    enum Shadows {
        /// Approximates the system window shadow. Dark has no contact layer in Paper
        static let window: [Shadow] = [
            Shadow(color: ThemeColor(light: RGBA(0x000000, opacity: 0x38 / 255), dark: RGBA(0x000000, opacity: 0x99 / 255)), x: 0, y: 18, blur: 48, spread: -12),
            Shadow(color: ThemeColor(light: RGBA(0x000000, opacity: 0x0F / 255), dark: .clear), x: 0, y: 2, blur: 6, spread: 0),
        ]
        static let field: [Shadow] = [
            Shadow(color: ThemeColor(light: RGBA(0x000000, opacity: 0x0A / 255), dark: .clear), x: 0, y: 1, blur: 1, spread: 0),
        ]
        static let tooltip: [Shadow] = [
            Shadow(color: ThemeColor(RGBA(0x000000, opacity: 0x40 / 255)), x: 0, y: 6, blur: 16, spread: -4),
        ]
        static let segmentThumb: [Shadow] = [
            Shadow(color: ThemeColor(light: RGBA(0x000000, opacity: 0x1F / 255), dark: RGBA(0x000000, opacity: 0x59 / 255)), x: 0, y: 1, blur: 3, spread: 0),
        ]
    }

    enum EdgePlacement: Sendable {
        case outside
        case inside
    }

    struct SurfaceSpec: Sendable {
        let fill: ThemeColor
        let radius: CGFloat
        let edge: ThemeColor
        let edgePlacement: EdgePlacement
        let shadows: [Shadow]
    }

    enum Surface: Sendable {
        /// The popover body when drawn in content. MenuBarExtra's own window supplies the native shadow
        case popover
        /// Graphical Popover and menus drawn in content, such as the coverage disclosure
        case floating
        /// Compact Select trigger and secondary button
        case field
        /// Primary action on `color-1`
        case primaryAction
        case tooltip
        /// Select options. Paper's dark menu sits on `neutral-2`, as the trigger does
        case menu
        /// Secondary button without the field shadow, as Paper's Reconnect
        case outline
        /// Paper's command chip (artboard F, "CLI older than 1.5.22"): a command to copy, in `dataCaption` text on
        /// `neutral-2` inside the edge, at the 32 pt height of the buttons beside it
        case code

        var spec: SurfaceSpec {
            switch self {
            case .popover:
                SurfaceSpec(fill: Colors.neutral1, radius: Radius.l, edge: Colors.edge, edgePlacement: .outside, shadows: Shadows.window)
            case .floating:
                SurfaceSpec(fill: Colors.neutral1, radius: Radius.m, edge: Colors.edge, edgePlacement: .outside, shadows: Shadows.window)
            case .field:
                SurfaceSpec(
                    fill: ThemeColor(light: Colors.neutral1.light, dark: Colors.neutral2.dark),
                    radius: Radius.s, edge: Colors.neutral4, edgePlacement: .outside, shadows: Shadows.field
                )
            case .primaryAction:
                SurfaceSpec(fill: Colors.color1, radius: Radius.s, edge: Colors.edge, edgePlacement: .inside, shadows: [])
            case .tooltip:
                SurfaceSpec(fill: Chart.tooltipFill, radius: Radius.s, edge: Colors.clear, edgePlacement: .outside, shadows: Shadows.tooltip)
            case .menu:
                SurfaceSpec(
                    fill: ThemeColor(light: Colors.neutral1.light, dark: Colors.neutral2.dark),
                    radius: Radius.s, edge: Colors.edge, edgePlacement: .outside, shadows: Shadows.window
                )
            case .outline:
                SurfaceSpec(fill: Colors.neutral1, radius: Radius.s, edge: Colors.neutral4, edgePlacement: .outside, shadows: [])
            case .code:
                SurfaceSpec(fill: Colors.neutral2, radius: Radius.s, edge: Colors.edge, edgePlacement: .inside, shadows: [])
            }
        }
    }

    // MARK: Charts

    enum Chart {
        static let gridTop = Colors.neutral3
        static let gridLine = Colors.neutral4
        static let gridDash: [CGFloat] = [2, 3]
        static let baseline = Colors.neutral4
        static let gridLineWidth: CGFloat = 1

        static let bar = ThemeColor(light: Colors.neutral7.light, dark: Colors.neutral6.dark)
        static let barToday = ThemeColor(light: Colors.neutral10.light, dark: Colors.neutral9.dark)
        /// Paper draws 20 pt bars at 7 days and 7 pt bars at 30. It draws no 14- or 21-day state; those keep 7 pt
        static func barWidth(days: Int) -> CGFloat { days <= 7 ? 20 : 7 }
        static let barCornerRadius: CGFloat = 1.5

        static let axisLabel = Colors.neutral7
        static let axisLabelToday = Colors.neutral10

        static let lineWidth: CGFloat = 1.5
        static let currentPointRadius: CGFloat = 4
        static let currentPointRing: CGFloat = 2
        /// The quiet estimate to the reset: a faint dashed line and a small hollow end point, approved in Paper's
        /// "5 · Fix + quiet estimate" on October 9, 2026
        static let projection = Colors.neutral5
        static let projectionDash: [CGFloat] = [2, 3]
        static let projectionPointRadius: CGFloat = 2.5
        /// An in-plot label's `neutral-1` knockout reaches this far past its text on each side, clearing gridlines and
        /// the dashes it crosses
        static let labelKnockoutInset: CGFloat = 2

        /// Quota resets and the upcoming reset: Paper's dashed `neutral-9` vertical rule
        static let resetRule = Colors.neutral9
        static let resetDash: [CGFloat] = [2, 2]
        static let resetLabel = Colors.neutral8
        /// Unsampled stretch between quota segments: Paper's dotted baseline, labeled "no data"
        static let gapLine = Colors.neutral5
        static let gapDash: [CGFloat] = [1, 4]
        static let gapLineWidth: CGFloat = 1.5
        /// Unsampled stretch inside one quota window: round dots in the line's own accent ink and width, joining the
        /// readings on either side. Approved inline as "Connect the gaps" on October 8, 2026
        static let bridgeDash: [CGFloat] = [0, 3.5]

        /// The amount in a conditional variant's header, as Paper's `GP-0` variants draw it
        static let headerValue = TextStyle(role: .data, step: .l, weight: .medium)

        /// Hover and keyboard-focus date line, the same neutral 1 pt in both appearances
        static let selectionRule = Colors.neutral10
        static let selectionRuleWidth: CGFloat = 1

        static let tooltipFill = Colors.neutral10
        static let tooltipSecondary = ThemeColor(light: Colors.neutral6.light, dark: Colors.neutral5.dark)
        static let tooltipValue = Colors.neutral1
        static let tooltipInsets = EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10)

        /// The featured activity card's average: Paper's dashed `neutral-9` rule across its bars
        static let averageRule = Colors.neutral9
        static let averageDash: [CGFloat] = [3, 3]

        static let unknownMeterOutline = Colors.neutral5
        static let unknownMeterDash: [CGFloat] = [2, 2]

        static let donutInnerRadius: CGFloat = 46
        static let donutOuterRadius: CGFloat = 60
        static let donutHoverGrowth: CGFloat = 4
        /// SectorMark's `angularInset`, which applies to each side of a slice: Paper's 1 pt seam between slice edges
        static let donutGap: CGFloat = 0.5
        /// Peer slices by share, largest first. The current provider keeps its accent
        static let donutPeerRamp = [Colors.neutral8, Colors.neutral6, Colors.neutral4, Colors.neutral3]
    }

    enum Calendar {
        static let cellHeight: CGFloat = 24
        static let cellRadius = Radius.xs
        static let cellGap = Spacing.xxs
        /// Paper's 6 pt inline padding for day numbers and weekday labels
        static let cellPadding: CGFloat = 6
        /// Scale-row swatches
        static let swatch: CGFloat = 10

        static let zeroFill = Colors.neutral3
        static let zeroForeground = Colors.neutral7
        static let missingOutline = Colors.neutral6
        static let missingForeground = Colors.neutral7
        static let missingDash: [CGFloat] = [3, 3]

        /// Hover and focus: a surface-colored gap, then a 1 pt neutral ring
        static let ringGap: CGFloat = 2
        static let ringWidth: CGFloat = 1
        static let ringGapColor = Colors.neutral1
        static let ring = Colors.neutral10
    }

    enum Segmented {
        static let track = ThemeColor(light: Colors.neutral4.light, dark: Colors.neutral3.dark)
        static let thumb = ThemeColor(light: Colors.neutral1.light, dark: Colors.neutral5.dark)
        static let selectedLabel = Colors.neutral10
        static let label = Colors.neutral8
    }

    /// Select options, as Paper's range menu
    enum Menu {
        static let minWidth: CGFloat = 108
        static let offset = Spacing.xxs
        /// The panel keeps this far from the screen's visible edge
        static let screenInset = Spacing.s
        /// Below this much room under the trigger, a list that fits nowhere scrolls above instead, when above has more
        static let minScrollHeight: CGFloat = 160
        /// The list's fixed geometry; pointer hit-testing in `MenuPanel` relies on these three
        static let padding = Spacing.xxs
        static let rowGap = Spacing.xxs
        static let rowHeight: CGFloat = 24
        static let highlighted = Colors.neutral3
        static let selected = Colors.neutral2
        static let check = Colors.neutral10
        /// AppKit form of `Motion.small`, for the pointer close fade
        static var closeTiming: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1) }
    }

    // MARK: Motion

    enum Motion: Sendable {
        /// Controls, menus, small popovers, chart transitions
        case small
        /// Dialogs, drawers, navigation surfaces, disclosure panels
        case large

        var duration: Double {
            switch self {
            case .small: 0.15
            case .large: 0.3
            }
        }

        var animation: Animation {
            switch self {
            case .small: .timingCurve(0.2, 0.8, 0.2, 1, duration: duration)
            case .large: .timingCurve(0.16, 1, 0.3, 1, duration: duration)
            }
        }

        /// Nil under Reduce Motion so values swap without movement
        func animation(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : animation
        }

        static let popupScale: CGFloat = 0.96
        /// A dragged favorite row's lift
        static let liftScale: CGFloat = 1.02
        static let pressDistance: CGFloat = 1
        /// Seconds per linear turn of the refresh glyph while a refresh runs, as `animate-spin` in T3's refresh icon
        static let spinPeriod: Double = 1

        /// Easter eggs. Each is pointer-only. Reduce Motion skips them as nonessential motion, except the doze, which
        /// only fades. Springs retarget with their velocity, so rapid clicks stack instead of restarting
        enum Egg {
            /// The detail header's mark squishes from its base on each click and springs back
            static let pokeScale: CGFloat = 0.85
            static var pokePress: Animation { .spring(duration: 0.12, bounce: 0) }
            static var pokeRelease: Animation { .spring(duration: 0.4, bounce: 0.35) }

            /// The favorite star shrinks while the pointer holds it. Adding a favorite lifts it past full size on
            /// release; removing one only springs back
            static let starPressScale: CGFloat = 0.85
            static let starLiftScale: CGFloat = 1.08
            static var starPress: Animation { .spring(duration: 0.15, bounce: 0) }
            static var starLift: Animation { .spring(duration: 0.18, bounce: 0) }
            static var starSettle: Animation { .spring(duration: 0.35, bounce: 0.4) }
            static var starRelease: Animation { .spring(duration: 0.3, bounce: 0) }

            /// A click on the share donut's hole grows each slice by the hover growth in turn, then settles it.
            /// Nothing rotates, so slices never leave their true angles, and hover waits for `rippleSettleTime`
            static let rippleStagger: Double = 0.06
            static let rippleHold: Double = 0.18
            static let rippleSettleTime: Double = 0.35
            static var rippleGrow: Animation { .spring(duration: 0.25, bounce: 0.2) }
            static var rippleSettle: Animation { .spring(duration: 0.35, bounce: 0) }

            /// A clicked real 0% settles 2 pt onto its baseline, takes one slow breath, and four drawn z's drift out of its
            /// corner. It never tilts: sleep reads from sinking and slow breathing, as Noto's sleeping face, which the
            /// z's follow, never rotates the face. The digits keep full strength, since a dimmed number means stale data
            static let dozeDrop: CGFloat = 2
            static let dozeCaptionOpacity: Double = 0.4
            static let dozeHold: Duration = .milliseconds(2900)
            static var dozeIn: Animation { .spring(duration: 0.6, bounce: 0) }
            static var dozeOut: Animation { .spring(duration: 0.45, bounce: 0.3) }
            /// The breath widens the digits a little and flattens them from the baseline, in slowly and out more slowly,
            /// nearer a sleeper's 5 s breath than the 1.3 s pant it replaced
            static let breathScale = CGSize(width: 1.015, height: 0.96)
            static let breathDelay: Double = 0.25
            static let breathIn: Double = 1.2
            static let breathOut: Double = 1.6
            /// Each z is stroked with round caps inside a `zSize` square. Its bottom-leading corner starts 4 pt in from
            /// the trailing edge of "0%" and 6 pt below the top of its 40 pt line, just above the digits, so the rise
            /// stays clear of the provider name 10 pt above the line
            static let zSize: CGFloat = 7
            static let zStroke: CGFloat = 1.5
            static let zCorner = CGSize(width: -4, height: 6)
            /// The z's take turns, each living `zLife` on one ease-in-out, after Noto's animated sleeping face
            static let zCount = 4
            static let zStart: Double = 0.3
            static let zStagger: Double = 0.45
            static let zLife: Double = 1.1
            /// Each z wobbles this many degrees one way, then the other. Odd z's mirror it
            static let zTilt: Double = 3
            /// A z's path through its eased life, where `tilt` is a share of `zTilt`. It exits by shrinking, not fading
            static let zPoses = [
                DozeZPose(progress: 0, offset: .zero, scale: 0.06, tilt: 0),
                DozeZPose(progress: 0.3, offset: CGSize(width: 4, height: -3), scale: 1.05, tilt: 1),
                DozeZPose(progress: 0.88, offset: CGSize(width: 13, height: -7), scale: 1.15, tilt: -1),
                DozeZPose(progress: 1, offset: CGSize(width: 14, height: -8), scale: 0.05, tilt: 0),
            ]
            /// Under Reduce Motion nothing moves. One larger z fades in above the "%" and out again while the digits
            /// dim, each fade taking `stillFade` of `stillLife`
            static let stillZSize: CGFloat = 8
            static let stillZCorner = CGSize(width: -2, height: 0)
            static let stillLife: Double = 2
            static let stillFade: Double = 0.15
            static let stillValueOpacity: Double = 0.55
            /// CSS `ease`
            static var stillCurve: UnitCurve {
                .bezier(startControlPoint: UnitPoint(x: 0.25, y: 0.1), endControlPoint: UnitPoint(x: 0.25, y: 1))
            }
        }
    }
}

// MARK: - Accent roles

extension AccentChoice {
    /// Chart wash and meter body
    var fill: ThemeColor {
        switch self {
        case .neon: Theme.Colors.color1
        case .teal: ThemeColor(Theme.Usage.fillTeal)
        case .blue: Theme.Colors.color3
        case .purple: Theme.Colors.color4
        }
    }

    /// Line, current point, and the light meter edge. Dark ink is the fill itself
    var ink: ThemeColor {
        let light: RGBA = switch self {
        case .neon: Theme.Usage.inkNeon
        case .teal: Theme.Usage.inkTeal
        case .blue: Theme.Usage.inkBlue
        case .purple: Theme.Usage.inkPurple
        }
        return ThemeColor(light: light, dark: fill.dark)
    }

    var fillEdge: ThemeColor {
        ThemeColor(light: ink.light, dark: .clear)
    }

    /// Lead-selected experiment, not a Paper-accepted node:
    /// level n = color-mix(in oklch, ink or dark fill (20·n)%, neutral-3), precomputed to sRGB
    func calendarSwatch(_ level: CalendarLevel) -> CalendarSwatch {
        calendarRamp[level.rawValue - 1]
    }

    /// Light day numbers stay `neutral-10`. Dark ones flip to `neutral-1` where the mix gets light
    private var calendarRamp: [CalendarSwatch] {
        let white = Theme.Colors.neutral10.dark
        let black = Theme.Colors.neutral1.dark
        func swatch(_ light: UInt32, _ dark: UInt32, darkText: RGBA) -> CalendarSwatch {
            CalendarSwatch(
                fill: ThemeColor(light: RGBA(light), dark: RGBA(dark)),
                foreground: ThemeColor(light: Theme.Colors.neutral10.light, dark: darkText)
            )
        }
        switch self {
        case .neon: return [
            swatch(0xD0D9C5, 0x4E4F37, darkText: white),
            swatch(0xB1C19C, 0x74763F, darkText: white),
            swatch(0x94AA72, 0x9DA043, darkText: black),
            swatch(0x779346, 0xC7CB43, darkText: black),
        ]
        case .teal: return [
            swatch(0xC8D9D8, 0x334847, darkText: white),
            swatch(0xA0C2C0, 0x376765, darkText: white),
            swatch(0x77ACA9, 0x368785, darkText: black),
            swatch(0x4C9593, 0x2CA9A6, darkText: black),
        ]
        case .blue: return [
            swatch(0xC7D8E6, 0x30414E, darkText: white),
            swatch(0x9FC0DB, 0x315774, darkText: white),
            swatch(0x76A8CF, 0x2E6F9C, darkText: white),
            swatch(0x4B90C3, 0x2487C5, darkText: black),
        ]
        case .purple: return [
            swatch(0xE3CAE7, 0x4D3951, darkText: white),
            swatch(0xD5A3DE, 0x724579, darkText: white),
            swatch(0xC67BD3, 0x9851A4, darkText: white),
            swatch(0xB650C7, 0xBF5BD1, darkText: black),
        ]
        }
    }
}

enum CalendarLevel: Int, CaseIterable, Sendable {
    case one = 1, two, three, four
}

struct CalendarSwatch: Hashable, Sendable {
    let fill: ThemeColor
    let foreground: ThemeColor
}

// MARK: - Environment

private struct AccentChoiceKey: EnvironmentKey {
    static let defaultValue = AccentChoice.default
}

extension EnvironmentValues {
    var accentChoice: AccentChoice {
        get { self[AccentChoiceKey.self] }
        set { self[AccentChoiceKey.self] = newValue }
    }
}
