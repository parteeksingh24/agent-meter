import AppKit
import Combine
import SwiftUI

/// One choice in a Select menu. Consecutive options that share a section sit under one header
struct MenuOption {
    let title: String
    var section: String? = nil
}

/// The rows a Select shows and where its highlight is. `selected` and `highlighted` index `rows`; only option
/// rows take either, and choosing reports the option's position among the options the caller passed
@MainActor
final class MenuState: ObservableObject {
    enum Row {
        case header(String)
        case option(Int, MenuOption)
    }

    let rows: [Row]
    /// The rows arrows, type-select, hover, and clicks can reach, in order
    let optionRows: [Int]
    let selected: Int?
    let label: Text
    @Published var highlighted: Int?
    /// Keyboard and type-select highlights scroll into view. Hover never scrolls, so the row under the pointer holds still
    let reveals = PassthroughSubject<Int, Never>()

    init(options: [MenuOption], selected: Int?, label: Text, highlightsSelection: Bool) {
        var rows: [Row] = []
        for (index, option) in options.enumerated() {
            if let section = option.section, index == 0 || options[index - 1].section != section {
                rows.append(.header(section))
            }
            rows.append(.option(index, option))
        }
        let optionRows = rows.indices.filter { if case .option = rows[$0] { true } else { false } }
        self.rows = rows
        self.optionRows = optionRows
        self.selected = selected.map { optionRows[$0] }
        self.label = label
        highlighted = highlightsSelection ? self.selected ?? optionRows.first : nil
    }

    func option(at row: Int) -> (index: Int, option: MenuOption)? {
        guard case let .option(index, option) = rows[row] else { return nil }
        return (index, option)
    }
}

/// Paper's Select menu in a borderless child panel of the trigger's window. The parent stays key, so the
/// MenuBarExtra window never resigns and closes; keys and outside clicks reach the menu through event monitors
@MainActor
final class MenuPanel: NSPanel {
    private enum Dismissal {
        case pointer, keyboard, system
    }

    private static var current: MenuPanel?

    private let state: MenuState
    private let minWidth: CGFloat
    private let onChoose: (Int) -> Void
    private let hosting = MenuHostingView(rootView: AnyView(EmptyView()))
    private weak var parentWindowRef: NSWindow?
    private var surfaceFrame = CGRect.zero
    /// How far the list has scrolled up inside the surface. Zero when it fits
    private var scrollOffset: CGFloat = 0
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    /// Room for the window shadow, which a borderless panel would otherwise clip
    private static let margins: NSEdgeInsets = {
        let shadows = Theme.Surface.menu.spec.shadows
        let edge = Theme.Border.s
        return NSEdgeInsets(
            top: (shadows.map { $0.blur - $0.y }.max() ?? 0) + edge,
            left: (shadows.map { $0.blur + abs($0.x) }.max() ?? 0) + edge,
            bottom: (shadows.map { $0.blur + $0.y }.max() ?? 0) + edge,
            right: (shadows.map { $0.blur + abs($0.x) }.max() ?? 0) + edge
        )
    }()

    /// `selected` and the index passed to `choose` count options only, never section headers
    static func open(options: [MenuOption], selected: Int?, label: Text, below anchor: NSView?, choose: @escaping (Int) -> Void) {
        current?.dismiss(.system)
        guard let anchor, let parent = anchor.window, !options.isEmpty else { return }
        // Space or Return on the trigger starts on the current option; a click lets hover lead
        let fromKeyboard = NSApp.currentEvent?.type == .keyDown
        let state = MenuState(options: options, selected: selected, label: label, highlightsSelection: fromKeyboard)
        let panel = MenuPanel(state: state, minWidth: max(Theme.Menu.minWidth, anchor.bounds.width), choose: choose)
        panel.show(below: anchor, in: parent)
        current = panel
    }

    private init(state: MenuState, minWidth: CGFloat, choose: @escaping (Int) -> Void) {
        self.state = state
        self.minWidth = minWidth
        onChoose = choose
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        hosting.setAccessibilityRole(.menu)
        hosting.onPointer = { [weak self] point in self?.pointerMoved(to: point) }
        contentView = hosting
        acceptsMouseMovedEvents = true
    }

    private func show(below anchor: NSView, in parent: NSWindow) {
        appearance = parent.effectiveAppearance
        parentWindowRef = parent
        let trigger = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = (parent.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        // Paper hangs the range menu from the trigger's trailing edge, where the trigger ends its row
        place(beside: trigger, on: screen, trailing: trigger.midX > parent.frame.midX)
        parent.addChildWindow(self, ordered: .above)
        orderFront(nil)
        startMonitoring(parent)
        announce(state.highlighted ?? state.selected)
    }

    /// Sizes the list to the room `screen` leaves beside `trigger`. Internal so the snapshot harness can pass a short screen
    func place(beside trigger: CGRect, on screen: CGRect, trailing: Bool) {
        let margins = Self.margins
        hosting.rootView = list(maxHeight: nil)
        let size = hosting.fittingSize
        let natural = CGSize(width: size.width - margins.left - margins.right, height: size.height - margins.top - margins.bottom)
        var x = trailing ? trigger.maxX - natural.width : trigger.minX
        x = min(max(x, screen.minX + Theme.Menu.screenInset), screen.maxX - Theme.Menu.screenInset - natural.width)
        let (y, height) = Self.placement(trigger: trigger, screen: screen, surface: natural)
        if height < natural.height { hosting.rootView = list(maxHeight: height) }
        scrollOffset = 0
        surfaceFrame = CGRect(x: x, y: y, width: natural.width, height: height)
        setFrame(CGRect(x: x - margins.left, y: y - margins.bottom, width: size.width, height: height + margins.top + margins.bottom), display: false)
        // The list scrolls to the keyboard's starting row here, before the panel first draws
        hosting.layoutSubtreeIfNeeded()
    }

    /// Below the trigger when the list fits there, else above when it fits there. A list that fits neither way
    /// scrolls below, or above when below is under `minScrollHeight` and above has more room. A trigger outside the
    /// visible frame leaves no room either way, so the list gets none rather than a negative height
    static func placement(trigger: CGRect, screen: CGRect, surface: CGSize) -> (y: CGFloat, height: CGFloat) {
        let below = trigger.minY - Theme.Menu.offset - (screen.minY + Theme.Menu.screenInset)
        let above = screen.maxY - Theme.Menu.screenInset - (trigger.maxY + Theme.Menu.offset)
        let flips = surface.height > below && (surface.height <= above || (below < Theme.Menu.minScrollHeight && above > below))
        let height = max(0, min(surface.height, flips ? above : below))
        return (flips ? trigger.maxY + Theme.Menu.offset : trigger.minY - Theme.Menu.offset - height, height)
    }

    private func list(maxHeight: CGFloat?) -> AnyView {
        let margins = Self.margins
        let list = MenuList(state: state, minWidth: minWidth, maxHeight: maxHeight,
                            scrolled: { [weak self] offset in self?.scrolled(to: offset) },
                            choose: { [weak self] index in self?.choose(index, via: .pointer) })
        return AnyView(list.padding(EdgeInsets(top: margins.top, leading: margins.left, bottom: margins.bottom, trailing: margins.right)))
    }

    private func scrolled(to offset: CGFloat) {
        scrollOffset = offset
        // The wheel slides rows under a still pointer, so hover follows. A key's reveal keeps the key's highlight
        if NSApp.currentEvent?.type == .scrollWheel { pointerMoved(to: mouseLocationOutsideOfEventStream) }
    }

    private func startMonitoring(_ parent: NSWindow) {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                guard let self else { return event }
                if event.window === self {
                    let point = self.convertPoint(toScreen: event.locationInWindow)
                    if self.surfaceFrame.contains(point) {
                        // The menu owns its clicks: an option chooses, a header or the padding does nothing
                        if let row = self.row(at: point), self.state.option(at: row) != nil { self.choose(row, via: .pointer) }
                        return nil
                    }
                }
                // Like a system menu, the dismissing click does nothing else, so it can't reopen the menu
                self.dismiss(.pointer)
                return nil
            },
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                // A command shortcut belongs to the app, as with a system menu: close and let it through
                if event.modifierFlags.contains(.command) {
                    self.dismiss(.keyboard)
                    return event
                }
                self.handleKey(event)
                return nil
            },
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss(.pointer) }
            },
        ].compactMap { $0 }
        let center = NotificationCenter.default
        observers = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification].map { name in
            center.addObserver(forName: name, object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss(.system) }
            }
        }
    }

    private func handleKey(_ event: NSEvent) {
        let rows = state.optionRows
        let position = state.highlighted.flatMap(rows.firstIndex)
        switch event.specialKey {
        case .upArrow?:
            highlight(rows[position.map { ($0 - 1 + rows.count) % rows.count } ?? rows.count - 1])
        case .downArrow?:
            highlight(rows[position.map { ($0 + 1) % rows.count } ?? 0])
        case .home?, .pageUp?:
            highlight(rows[0])
        case .end?, .pageDown?:
            highlight(rows[rows.count - 1])
        case .carriageReturn?, .enter?:
            chooseHighlighted()
        default:
            let escape = "\u{1B}"
            switch event.charactersIgnoringModifiers {
            case escape?: dismiss(.keyboard)
            case " "?: chooseHighlighted()
            case let typed? where typed.count == 1: typeSelect(typed)
            default: break
            }
        }
    }

    /// Matches an option's own title or its section, so "c" still reaches Codex's options under their header
    private func typeSelect(_ prefix: String) {
        let rows = state.optionRows
        let start = state.highlighted.flatMap(rows.firstIndex).map { $0 + 1 } ?? 0
        let order = rows.indices.map { rows[(start + $0) % rows.count] }
        let match = order.first { row in
            guard let option = state.option(at: row)?.option else { return false }
            return [option.title, option.section].contains { $0?.lowercased().hasPrefix(prefix.lowercased()) == true }
        }
        if let match { highlight(match) }
    }

    /// The row under a screen point, from the list's fixed geometry: padding, then rows with gaps, scrolled by
    /// `scrollOffset`. Headers are rows too
    private func row(at point: CGPoint) -> Int? {
        guard surfaceFrame.contains(point) else { return nil }
        let x = point.x - surfaceFrame.minX
        let fromTop = surfaceFrame.maxY - point.y + scrollOffset - Theme.Menu.padding
        guard x >= Theme.Menu.padding, x <= surfaceFrame.width - Theme.Menu.padding, fromTop >= 0 else { return nil }
        let pitch = Theme.Menu.rowHeight + Theme.Menu.rowGap
        let row = Int(fromTop / pitch)
        guard fromTop - CGFloat(row) * pitch < Theme.Menu.rowHeight, row < state.rows.count else { return nil }
        return row
    }

    /// Hover follows a tracking area, which keeps working while the panel is not key
    private func pointerMoved(to locationInWindow: CGPoint?) {
        let hovered = locationInWindow.flatMap { self.row(at: self.convertPoint(toScreen: $0)) }.flatMap { state.option(at: $0) != nil ? $0 : nil }
        if state.highlighted != hovered { state.highlighted = hovered }
    }

    private func highlight(_ index: Int) {
        state.highlighted = index
        state.reveals.send(index)
        announce(index)
    }

    private func chooseHighlighted() {
        if let index = state.highlighted { choose(index, via: .keyboard) } else { dismiss(.keyboard) }
    }

    private func choose(_ row: Int, via dismissal: Dismissal) {
        guard let index = state.option(at: row)?.index else { return }
        onChoose(index)
        dismiss(dismissal)
    }

    /// The parent window keeps VoiceOver focus on the trigger, so the highlighted option is spoken instead,
    /// with its section: "Codex, 5-hour left"
    private func announce(_ row: Int?) {
        guard let row, let option = state.option(at: row)?.option else { return }
        let title = [option.section, option.title].compactMap { $0 }.joined(separator: ", ") + (row == state.selected ? ", selected" : "")
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
            .announcement: title,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Idempotent: monitors and observers go once, and only a pointer close fades
    private func dismiss(_ dismissal: Dismissal) {
        guard Self.current === self else { return }
        Self.current = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard dismissal == .pointer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishClose()
            return
        }
        ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Theme.Motion.small.duration
            context.timingFunction = Theme.Menu.closeTiming
            animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { self.finishClose() }
        }
    }

    private func finishClose() {
        parentWindowRef?.removeChildWindow(self)
        orderOut(nil)
    }
}

/// SwiftUI's `onHover` needs a key window. This tracking area is active always, so hover works in the child panel
private final class MenuHostingView: NSHostingView<AnyView> {
    var onPointer: ((CGPoint?) -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { onPointer?(event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { onPointer?(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { onPointer?(nil) }
}

/// Paper's option list: 24 pt rows with a 12 pt check slot on the `menu` surface. Section headers take the same
/// pitch, so pointer hit-testing stays arithmetic
private struct MenuList: View {
    private static let space = "MenuList.scroll"
    private static let listID = "MenuList.list"

    @ObservedObject var state: MenuState
    let minWidth: CGFloat
    /// The surface height the screen leaves. A taller list scrolls inside the surface
    let maxHeight: CGFloat?
    let scrolled: (CGFloat) -> Void
    let choose: (Int) -> Void
    @State private var offset: CGFloat = 0

    var body: some View {
        // Long titles truncate at the popover's width instead of widening the menu past it
        WidthCap(maxWidth: Theme.Layout.popoverWidth) {
            if let maxHeight { scrolling(height: maxHeight) } else { list }
        }
        .fixedSize(horizontal: false, vertical: true)
        .themeSurface(.menu)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(state.label)
    }

    private var list: some View {
        VStack(spacing: Theme.Menu.rowGap) {
            ForEach(state.rows.indices, id: \.self) { row in
                switch state.rows[row] {
                case .header(let title): header(title)
                case .option(_, let option): self.row(row, title: option.title)
                }
            }
        }
        .padding(Theme.Menu.padding)
        .frame(minWidth: minWidth)
    }

    /// The surface's clip shape rounds the scrolled rows at its corners
    private func scrolling(height: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                list
                    .id(Self.listID)
                    .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named(Self.space)).minY } action: { offset = $0; scrolled($0) }
            }
            .coordinateSpace(.named(Self.space))
            // Paper draws no scroller, and "Always show scroll bars" would add a track that narrows the rows
            .scrollIndicators(.never)
            .frame(height: height)
            .onAppear { if let row = state.highlighted { reveal(row, with: proxy) } }
            .onReceive(state.reveals) { reveal($0, with: proxy) }
        }
    }

    /// Scrolls the least that shows `row` and its section header. The end rows bring the list's padding along.
    /// One `scrollTo` per reveal: a second in the same turn measures from the old position and undoes the first
    private func reveal(_ row: Int, with proxy: ScrollViewProxy) {
        let headerTop = Theme.Menu.padding + CGFloat(row - 1) * (Theme.Menu.rowHeight + Theme.Menu.rowGap)
        if row == state.optionRows.first {
            proxy.scrollTo(Self.listID, anchor: .top)
        } else if row == state.optionRows.last {
            proxy.scrollTo(Self.listID, anchor: .bottom)
        } else if case .header = state.rows[row - 1], headerTop < offset {
            proxy.scrollTo(row - 1)
        } else {
            proxy.scrollTo(row)
        }
    }

    /// Non-interactive: no fill, no hover, and no button trait. The title sits in the option titles' lane, at the
    /// bottom of its row, so it reads with the options below rather than the group above
    private func header(_ title: String) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            MenuCheck().hidden()
            Text(title)
                .themeText(.label)
                .foregroundStyle(Theme.Colors.neutral7)
                .lineLimit(1)
        }
        .padding(.leading, Theme.Spacing.xs)
        .padding(.trailing, Theme.Spacing.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .frame(height: Theme.Menu.rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ index: Int, title: String) -> some View {
        let isSelected = index == state.selected
        let fill = index == state.highlighted ? Theme.Menu.highlighted : isSelected ? Theme.Menu.selected : Theme.Colors.clear
        return HStack(spacing: Theme.Spacing.xs) {
            MenuCheck().opacity(isSelected ? 1 : 0)
            Text(title)
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral10)
                .lineLimit(1)
        }
        .padding(.leading, Theme.Spacing.xs)
        .padding(.trailing, Theme.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Theme.Menu.rowHeight)
        .background(fill, in: RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { choose(index) }
    }
}

/// Paper's 12 pt check for the current option
private struct MenuCheck: View {
    var body: some View {
        Canvas { context, _ in
            var path = Path()
            path.move(to: CGPoint(x: 2.5, y: 6.5)); path.addLine(to: CGPoint(x: 5, y: 9)); path.addLine(to: CGPoint(x: 9.5, y: 3.5))
            context.stroke(path, with: .style(Theme.Menu.check), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 12, height: 12)
        .accessibilityHidden(true)
    }
}
