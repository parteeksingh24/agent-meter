import AgentTrayCore
import AppKit
import SwiftUI

/// The status item: the featured reading, drawn as Meter, Arc, or Logo
struct MenuBarLabel: View {
    @ObservedObject var app: AppModel

    var body: some View {
        if let store = app.store {
            FeaturedLabel(store: store, preferences: app.preferences)
        } else {
            Image(nsImage: MenuBarGlyph.image(.meter, reading: nil))
                .accessibilityLabel("Agent Meter, usage history unavailable")
        }
    }
}

private struct FeaturedLabel: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences

    var body: some View {
        let reading = preferences.featuredReading(store: store)
        let outage = ServiceDisruptions(store: store).hasOutage
        HStack(spacing: Theme.Spacing.xxs) {
            Image(nsImage: MenuBarGlyph.image(preferences.glyph, reading: reading, outage: outage))
                .renderingMode(outage ? .original : .template)
            if let number = preferences.iconNumber(reading) {
                Text(number)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reading.map { "Agent Meter, \($0.spoken)" } ?? "Agent Meter")
        // Status can be unknown, so no value claims the services are fine
        .accessibilityValue(outage ? "Service outage" : "")
    }
}

enum MenuBarGlyph {
    /// A template image, so the menu bar tints it for its own appearance and state. During a vendor outage the same
    /// glyph is drawn in warning ink instead, in the same slot
    @MainActor
    static func image(_ glyph: Preferences.Glyph, reading: FeaturedReading?, outage: Bool = false) -> NSImage {
        let renderer = ImageRenderer(content: GlyphDrawing(glyph: glyph, reading: reading))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let drawn = renderer.nsImage ?? NSImage(size: GlyphDrawing.slot)
        guard outage else {
            drawn.isTemplate = true
            return drawn
        }
        // Not a template, so the menu bar no longer tints it. The ink is chosen when the menu bar draws, so it follows
        // the menu bar's own appearance rather than the app's
        let image = NSImage(size: drawn.size, flipped: false) { rect in
            drawn.draw(in: rect)
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let ink = dark ? Theme.Status.warningInk.dark : Theme.Status.warningInk.light
            NSColor(srgbRed: ink.red, green: ink.green, blue: ink.blue, alpha: ink.opacity).setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.accessibilityDescription = "Agent Meter, service outage"
        return image
    }
}

/// Drawn in black; the template flag hands color to the system, or the outage ink replaces it
struct GlyphDrawing: View {
    /// Every style takes the same slot, so switching styles never shifts the menu bar
    static let slot = CGSize(width: 18, height: 16)
    private static let meterSize = CGSize(width: 18, height: 14)
    private static let logoSize = CGSize(width: 16, height: 16)

    let glyph: Preferences.Glyph
    let reading: FeaturedReading?

    var body: some View {
        Canvas { context, _ in
            switch glyph {
            case .meter: drawMeter(in: &context, size: Self.centered(&context, Self.meterSize))
            case .arc: drawArc(in: &context, size: Self.centered(&context, Self.meterSize))
            case .logo:
                // No featured provider means no mark to borrow; the empty meter says "nothing featured"
                if let provider = reading?.provider {
                    let size = Self.centered(&context, Self.logoSize)
                    monochrome(ProviderArtwork.artwork(for: provider)).draw(in: &context, size: size, scheme: .light)
                } else {
                    drawMeter(in: &context, size: Self.centered(&context, Self.meterSize))
                }
            }
        }
        .frame(width: Self.slot.width, height: Self.slot.height)
    }

    /// Moves the origin so a drawing of `size` sits in the middle of the slot
    private static func centered(_ context: inout GraphicsContext, _ size: CGSize) -> CGSize {
        context.translateBy(x: (slot.width - size.width) / 2, y: (slot.height - size.height) / 2)
        return size
    }

    private func monochrome(_ artwork: ProviderArtwork) -> ProviderArtwork {
        ProviderArtwork(viewBox: artwork.viewBox, size: artwork.size, layers: artwork.layers.map { .init(path: $0.path, fill: .fixed(RGBA(0x000000))) })
    }

    /// Unbounded values and pins that are not reporting draw dashed tracks: there is no fraction to fill
    private var isUnbounded: Bool { reading != nil && reading?.percentLeft == nil }

    private var trackStyle: StrokeStyle {
        StrokeStyle(lineWidth: 1, dash: isUnbounded ? Theme.Chart.unknownMeterDash : [])
    }

    private func drawMeter(in context: inout GraphicsContext, size: CGSize) {
        let bars = [reading?.percentLeft, reading?.secondaryPercentLeft]
        for (row, percent) in bars.enumerated() {
            // Inset 1 pt each side, so a number beside the meter has room
            let track = CGRect(x: 1.5, y: 1.5 + CGFloat(row) * 7, width: size.width - 3, height: 5)
            context.stroke(Path(roundedRect: track, cornerRadius: 2.5), with: .color(.black), style: trackStyle)
            if let percent, percent > 0 {
                let inner = track.insetBy(dx: 1.5, dy: 1.5)
                let width = max(inner.height, inner.width * percent / 100)
                context.fill(Path(roundedRect: CGRect(x: inner.minX, y: inner.minY, width: width, height: inner.height), cornerRadius: 1), with: .color(.black))
            }
        }
    }

    private func drawArc(in context: inout GraphicsContext, size: CGSize) {
        let diameter = min(size.width, size.height) - 2
        let rect = CGRect(x: (size.width - diameter) / 2, y: (size.height - diameter) / 2, width: diameter, height: diameter)
        if isUnbounded {
            context.stroke(Path(ellipseIn: rect), with: .color(.black), style: StrokeStyle(lineWidth: 1.5, dash: Theme.Chart.unknownMeterDash))
            return
        }
        context.stroke(Path(ellipseIn: rect), with: .color(.black.opacity(0.3)), lineWidth: 2)
        guard let percent = reading?.percentLeft, percent > 0 else { return }
        var arc = Path()
        arc.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: diameter / 2,
                   startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * percent / 100), clockwise: false)
        context.stroke(arc, with: .color(.black), style: StrokeStyle(lineWidth: 2, lineCap: .round))
    }
}
