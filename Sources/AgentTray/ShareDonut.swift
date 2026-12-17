import AgentTrayCore
import AppKit
import Charts
import SwiftUI

/// A donut adapted from BK Lit's custom center and slice growth: the center names the hovered or current provider,
/// the hovered slice grows outward. Paper's hover specimen leaves the other slices as they are. Reduce Motion
/// updates values without growth or easing. Clicking the hole ripples the slices, an easter egg
struct ShareDonut: View {
    /// Paper's donut box: the 60 pt radius, 4 pt hover growth, and the slice edge
    static let side: CGFloat = 130

    let shares: ProviderShares

    @State private var hovered: MeterProvider?
    @State private var showsCoverage = false
    @State private var coverageMonitor: Any?
    /// Slices grown by the hole-click ripple. Hover waits while it plays, so the center and legend never flicker
    @State private var rippled: Set<MeterProvider> = []
    @State private var rippling = false
    @Environment(\.accentChoice) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.l) {
            donut
            VStack(alignment: .leading, spacing: 2) {
                ForEach(shares.shares) { share in
                    legendRow(share)
                }
                coverage
                    .padding(.top, Theme.Spacing.xs)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Provider shares")
        .onChange(of: showsCoverage) { _, shows in
            if shows { monitorCoverage() } else { stopMonitoringCoverage() }
        }
        .onDisappear(perform: stopMonitoringCoverage)
    }

    private var donut: some View {
        let focus = shares.shares.first { $0.provider == hovered } ?? shares.shares[0]
        return ZStack {
            sectors(edge: true)
            sectors(edge: false)
                // The center sits in the hole, behind the marks, as in Apple's WWDC23 donut
                .chartBackground { proxy in
                    GeometryReader { geometry in
                        let frame = proxy.plotFrame.map { geometry[$0] } ?? .zero
                        VStack(spacing: 0) {
                            Text(Format.share(focus.percent))
                                .themeText(.displaySmall)
                                .foregroundStyle(Theme.Colors.neutral10)
                            Text(focus.provider.displayName)
                                .themeText(.caption)
                                .foregroundStyle(Theme.Colors.neutral7)
                        }
                        .position(x: frame.midX, y: frame.midY)
                        // A readout swaps; only the slice eases, or the digits would blend mid-change
                        .transaction { $0.animation = nil }
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        let origin = proxy.plotFrame.map { geometry[$0].origin } ?? .zero
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                guard !rippling else { return }
                                guard case .active(let location) = phase else { hovered = nil; return }
                                hovered = provider(at: CGPoint(x: location.x - origin.x, y: location.y - origin.y), proxy: proxy)
                            }
                            // Hover ignores the hole, so a click there is free. Pointer only, never under Reduce Motion
                            .onTapGesture { location in
                                let center = CGPoint(x: origin.x + proxy.plotSize.width / 2, y: origin.y + proxy.plotSize.height / 2)
                                guard hypot(location.x - center.x, location.y - center.y) < Theme.Chart.donutInnerRadius else { return }
                                ripple()
                            }
                    }
                }
        }
        .frame(width: Self.side, height: Self.side)
        .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion), value: hovered)
    }

    /// Swift Charts can't stroke a sector. Paper's centered 1 pt edge becomes an edge-colored layer half a point
    /// larger on every side, under a fill layer half a point smaller
    private func sectors(edge: Bool) -> some View {
        let half = Theme.Border.s / 2
        let inset = edge ? -half : half
        return Chart(shares.shares) { share in
            let grown = share.provider == hovered || rippled.contains(share.provider)
            let growth = grown && !reduceMotion ? Theme.Chart.donutHoverGrowth : 0
            SectorMark(
                angle: .value("Tokens", share.total.double),
                innerRadius: .fixed(Theme.Chart.donutInnerRadius + inset),
                outerRadius: .fixed(Theme.Chart.donutOuterRadius + growth - inset),
                angularInset: Theme.Chart.donutGap + (edge ? 0 : Theme.Border.s)
            )
            .foregroundStyle(edge ? edgeColor(share.provider) : fillColor(share.provider))
            .accessibilityLabel(share.provider.displayName)
            .accessibilityValue("\(Format.share(share.percent)), \(Format.seriesValue(share.total, metric: shares.metric))")
            .accessibilityHidden(edge)
        }
        .chartLegend(.hidden)
    }

    private func legendRow(_ share: ProviderShares.Share) -> some View {
        let isAnchor = share.provider == shares.anchor
        let swatch = RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
        return HStack(spacing: Theme.Spacing.xs) {
            swatch.fill(fillColor(share.provider))
                .overlay(swatch.strokeBorder(edgeColor(share.provider), lineWidth: Theme.Border.s))
                .frame(width: 10, height: 10)
            Text(share.provider.displayName)
                .themeText(isAnchor ? .title : .body)
                .foregroundStyle(isAnchor ? Theme.Colors.neutral10 : Theme.Colors.neutral8)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Format.axisValue(share.total, metric: shares.metric))
                .themeText(isAnchor ? .value : Theme.TextStyle(role: .data, step: .s, weight: .regular))
                .foregroundStyle(isAnchor ? Theme.Colors.neutral10 : Theme.Colors.neutral7)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, Theme.Spacing.xs)
        .background {
            // On the slice's clock, so one hover eases the slice and its row together
            RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)
                .fill(share.provider == hovered ? Theme.Colors.neutral3 : Theme.Colors.clear)
                .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion), value: hovered)
        }
        .onHover { isHovered in
            guard !rippling else { return }
            hovered = isHovered ? share.provider : nil
        }
        .accessibilityElement(children: .combine)
    }

    /// Paper's outline trigger. The disclosure floats in content, 4 pt above it, as Paper places it
    private var coverage: some View {
        Button { setCoverage(!showsCoverage) } label: {
            HStack(spacing: Theme.Spacing.xxs) {
                Text("\(shares.shares.count) providers")
                InfoGlyph()
            }
        }
        .buttonStyle(.themeOutline(vertical: Theme.Spacing.xxs, horizontal: Theme.Spacing.xs, edge: .inside))
        .accessibilityLabel("Coverage, \(shares.shares.count) providers")
        .accessibilityHint(showsCoverage ? "Hide details" : "Show details")
        .overlay(alignment: .topLeading) {
            // The guide must sit outside the conditional, which would otherwise drop it
            Group {
                if showsCoverage {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Recorded days")
                            .themeText(.label)
                            .foregroundStyle(Theme.Colors.neutral10)
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                            ForEach(shares.shares) { share in
                                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
                                    Text(share.provider.displayName)
                                        .themeText(.caption)
                                        .foregroundStyle(Theme.Colors.neutral8)
                                    Spacer(minLength: 0)
                                    Text("\(share.recordedDays) of \(shares.rangeDays) days")
                                        .themeText(.dataCaption)
                                        .foregroundStyle(Theme.Colors.neutral7)
                                }
                            }
                        }
                        .padding(.top, Theme.Spacing.xs)
                        // The note sits apart from the list so it doesn't read as another row
                        Text(coverageDescription)
                            .themeText(.caption)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Theme.Spacing.s)
                    }
                    .padding(Theme.Spacing.m)
                    .frame(width: 234, alignment: .leading)
                    .themeSurface(.floating)
                    .accessibilityElement(children: .combine)
                    // Grows from the corner nearest the trigger; leaving, it only fades
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: Theme.Motion.popupScale, anchor: .bottomLeading)),
                        removal: .opacity
                    ))
                }
            }
            .fixedSize()
            .alignmentGuide(.top) { $0[.bottom] + Theme.Spacing.xxs }
        }
    }

    private var coverageDescription: String {
        let differs = Set(shares.shares.map(\.recordedDays)).count > 1
        return "Percentages use each provider's recorded days." + (differs ? " Coverage differs by provider." : "")
    }

    /// Any click or Escape closes the disclosure. The close waits a turn, so a click on the trigger toggles it shut
    /// instead of reopening it
    private func monitorCoverage() {
        stopMonitoringCoverage()
        coverageMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            let escape: UInt16 = 53
            let isEscape = event.type == .keyDown && event.keyCode == escape
            guard isEscape || event.type != .keyDown else { return event }
            MainActor.assumeIsolated {
                if isEscape { setCoverage(false) } else { DispatchQueue.main.async { setCoverage(false) } }
            }
            return isEscape ? nil : event
        }
    }

    /// Each slice grows by the hover growth in turn, in drawing order, then settles. Nothing rotates, so every slice
    /// stays at its true angle. Hover clears first and resumes once the last slice settles
    private func ripple() {
        guard !reduceMotion, !rippling else { return }
        let egg = Theme.Motion.Egg.self
        let order = shares.shares.map(\.provider)
        rippling = true
        hovered = nil
        for (index, provider) in order.enumerated() {
            let start = egg.rippleStagger * Double(index)
            DispatchQueue.main.asyncAfter(deadline: .now() + start) {
                withAnimation(egg.rippleGrow) { _ = rippled.insert(provider) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + start + egg.rippleHold) {
                withAnimation(egg.rippleSettle) { _ = rippled.remove(provider) }
            }
        }
        let end = egg.rippleStagger * Double(max(order.count - 1, 0)) + egg.rippleHold + egg.rippleSettleTime
        DispatchQueue.main.asyncAfter(deadline: .now() + end) { rippling = false }
    }

    /// Pointer changes animate. Space, Return, Escape, and Reduce Motion cut
    private func setCoverage(_ shows: Bool) {
        let fromKeyboard = NSApp.currentEvent?.type == .keyDown
        withAnimation(fromKeyboard ? nil : Theme.Motion.small.animation(reduceMotion: reduceMotion)) { showsCoverage = shows }
    }

    private func stopMonitoringCoverage() {
        if let coverageMonitor { NSEvent.removeMonitor(coverageMonitor) }
        coverageMonitor = nil
    }

    /// Peers take the neutral ramp in share order, strongest first, so the legend swatch matches its slice
    private func fillColor(_ provider: MeterProvider) -> ThemeColor {
        if provider == shares.anchor { return accent.fill }
        let ramp = Theme.Chart.donutPeerRamp
        let rank = shares.shares.dropFirst().firstIndex { $0.provider == provider }.map { $0 - 1 } ?? 0
        return ramp[min(rank, ramp.count - 1)]
    }

    /// The accent's meter edge, which dark appearance leaves off, as Paper does
    private func edgeColor(_ provider: MeterProvider) -> ThemeColor {
        provider == shares.anchor ? accent.fillEdge : Theme.Colors.neutral7
    }

    /// The slice under a plot-space point. As in BK Lit, the hitbox keeps the base ring: the hole, the growth, and
    /// the outside hover nothing
    private func provider(at point: CGPoint, proxy: ChartProxy) -> MeterProvider? {
        let center = CGPoint(x: proxy.plotSize.width / 2, y: proxy.plotSize.height / 2)
        let distance = hypot(point.x - center.x, point.y - center.y)
        guard distance >= Theme.Chart.donutInnerRadius, distance <= Theme.Chart.donutOuterRadius,
              let value = proxy.value(atAngle: proxy.angle(at: point), as: Double.self) else { return nil }
        var cumulative = 0.0
        for share in shares.shares {
            cumulative += share.total.double
            if value <= cumulative { return share.provider }
        }
        return shares.shares.last?.provider
    }
}

/// Paper's 12 pt info glyph
private struct InfoGlyph: View {
    var body: some View {
        Canvas { context, _ in
            let ink = GraphicsContext.Shading.style(Theme.Colors.neutral8)
            context.stroke(Path(ellipseIn: CGRect(x: 1, y: 1, width: 10, height: 10)), with: ink, lineWidth: 1.1)
            var stem = Path()
            stem.move(to: CGPoint(x: 6, y: 5.4))
            stem.addLine(to: CGPoint(x: 6, y: 8.6))
            context.stroke(stem, with: ink, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: 5.3, y: 3, width: 1.4, height: 1.4)), with: ink)
        }
        .frame(width: 12, height: 12)
        .accessibilityHidden(true)
    }
}

/// The Providers view without a comparison. It keeps the donut's slot: a dashed ring, the same
/// "unknown is not zero" outline as the meters, and one short reason. No share is computed from incomparable totals
struct SharesUnavailable: View {
    var body: some View {
        let ringInset = (ShareDonut.side / 2 - Theme.Chart.donutOuterRadius) + Theme.Border.s / 2
        HStack(alignment: .center, spacing: Theme.Spacing.l) {
            ZStack {
                Circle()
                    .inset(by: ringInset)
                    .stroke(Theme.Chart.unknownMeterOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.unknownMeterDash))
                Circle()
                    .inset(by: ringInset + Theme.Chart.donutOuterRadius - Theme.Chart.donutInnerRadius - Theme.Border.s)
                    .stroke(Theme.Chart.unknownMeterOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Chart.unknownMeterDash))
                Text("—")
                    .themeText(.displaySmall)
                    .foregroundStyle(Theme.Colors.neutral7)
            }
            .frame(width: ShareDonut.side, height: ShareDonut.side)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Nothing to compare")
                    .themeText(.title)
                    .foregroundStyle(Theme.Colors.neutral10)
                Text("Fewer than two providers have token records in this range.")
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
