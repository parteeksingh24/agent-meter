import AppKit
import SwiftUI

// Small rewards for poking at the panel. Each one plays only from the pointer, adds no accessibility element, and leaves
// every reading as it was. Reduce Motion skips them, except the doze, which only fades. Values live in `Theme.Motion.Egg`

/// The detail header's mark squishes on each click and springs back. The mark is not a button: the gesture adds no
/// focus stop, and the mark stays hidden from VoiceOver
struct PokeBounce: ViewModifier {
    @State private var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale, anchor: .bottom)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !reduceMotion else { return }
                withAnimation(Theme.Motion.Egg.pokePress) {
                    scale = Theme.Motion.Egg.pokeScale
                } completion: {
                    withAnimation(Theme.Motion.Egg.pokeRelease) { scale = 1 }
                }
            }
    }
}

/// Whether the event behind a control change came from the mouse. A `ButtonStyle` can't tell a click from Space or
/// Return, so movement keyed to a press checks the event first, and keyboard activation never moves anything
enum PointerEvent {
    static var isCurrent: Bool {
        guard let type = NSApp.currentEvent?.type else { return false }
        return type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged
    }
}

/// The one slow breath of a dozing 0%, from the digits' baseline: in for `breathIn`, out for `breathOut`
struct DozeBreath {
    var width: CGFloat = 1
    var height: CGFloat = 1

    @KeyframesBuilder<DozeBreath>
    static var keyframes: some Keyframes<DozeBreath> {
        let egg = Theme.Motion.Egg.self
        KeyframeTrack(\.width) {
            LinearKeyframe(1, duration: egg.breathDelay)
            CubicKeyframe(egg.breathScale.width, duration: egg.breathIn)
            CubicKeyframe(1, duration: egg.breathOut)
        }
        KeyframeTrack(\.height) {
            LinearKeyframe(1, duration: egg.breathDelay)
            CubicKeyframe(egg.breathScale.height, duration: egg.breathIn)
            CubicKeyframe(1, duration: egg.breathOut)
        }
    }
}

/// One z of the dozing 0% at a point in its life. `tilt` is a share of `zTilt`, mirrored for odd z's
struct DozeZPose {
    var progress: Double
    var offset: CGSize
    var scale: CGFloat
    var tilt: Double

    /// The pose at `progress`, straight between the two poses around it, as CSS keyframes run under one easing
    static func at(_ progress: Double, in poses: [DozeZPose]) -> DozeZPose {
        let next = poses.firstIndex { $0.progress >= progress } ?? poses.count - 1
        guard next > 0 else { return poses[next] }
        let from = poses[next - 1]
        let to = poses[next]
        let share = (progress - from.progress) / (to.progress - from.progress)
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * share }
        return DozeZPose(
            progress: progress,
            offset: CGSize(width: mix(from.offset.width, to.offset.width), height: mix(from.offset.height, to.offset.height)),
            scale: mix(from.scale, to.scale),
            tilt: mix(from.tilt, to.tilt)
        )
    }
}

/// How far a z, or a still doze, is through its life on its own easing: 0 before it starts, 1 once it is gone
struct DozeLife {
    var progress: Double = 0
}

/// The z's of a dozing 0%, from the top-trailing corner of the digits. Apply it outside the lean so the z's rise
/// straight. `drift` plays four z's that grow, wobble, and shrink away up and to the right. `still` is the Reduce
/// Motion doze: the digits dim while one larger z fades in place, and nothing moves
struct DozeZs: ViewModifier {
    let drift: Int
    let still: Int

    func body(content: Content) -> some View {
        let egg = Theme.Motion.Egg.self
        content
            .keyframeAnimator(initialValue: DozeLife(), trigger: still) { digits, life in
                // Up over the first `stillFade` of its life, held, and down over the last
                let presence = min(1, life.progress / egg.stillFade, (1 - life.progress) / egg.stillFade)
                digits
                    .opacity(1 - presence * (1 - egg.stillValueOpacity))
                    .overlay(alignment: .topTrailing) {
                        DozeZ(size: egg.stillZSize)
                            .opacity(presence)
                            .zCorner(egg.stillZCorner)
                    }
            } keyframes: { _ in
                KeyframeTrack(\.progress) {
                    MoveKeyframe(0)
                    LinearKeyframe(1, duration: egg.stillLife, timingCurve: egg.stillCurve)
                }
            }
            .overlay(alignment: .topTrailing) {
                ZStack {
                    ForEach(0..<egg.zCount, id: \.self) { index in
                        DriftingZ(index: index, trigger: drift)
                    }
                }
                .zCorner(egg.zCorner)
            }
    }
}

/// One drifting z. It waits its turn, then grows, wobbles, and shrinks away on one ease-in-out over the whole life,
/// as the lab's CSS keyframes do, rather than easing each step
private struct DriftingZ: View {
    let index: Int
    let trigger: Int

    var body: some View {
        let egg = Theme.Motion.Egg.self
        let start = egg.zStart + Double(index) * egg.zStagger
        let tilt = index.isMultiple(of: 2) ? egg.zTilt : -egg.zTilt
        DozeZ(size: egg.zSize)
            .keyframeAnimator(initialValue: DozeLife(), trigger: trigger) { z, life in
                let pose = DozeZPose.at(life.progress, in: egg.zPoses)
                z
                    .rotationEffect(.degrees(pose.tilt * tilt))
                    .scaleEffect(pose.scale)
                    .offset(pose.offset)
                    // Hidden while it waits its turn and once it has shrunk away
                    .opacity(life.progress > 0 && life.progress < 1 ? 1 : 0)
            } keyframes: { _ in
                // A new click restarts every z from its first frame instead of running the old one backward
                KeyframeTrack(\.progress) {
                    MoveKeyframe(0)
                    LinearKeyframe(0, duration: start)
                    LinearKeyframe(1, duration: egg.zLife, timingCurve: .easeInOut)
                }
            }
    }
}

/// A drawn z, `size` points square
private struct DozeZ: View {
    let size: CGFloat

    var body: some View {
        DozeZShape()
            .strokeBorder(
                Theme.Colors.neutral6,
                style: StrokeStyle(lineWidth: Theme.Motion.Egg.zStroke, lineCap: .round, lineJoin: .round)
            )
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A top bar, a diagonal, and a bottom bar. Stroked with `strokeBorder`, the round caps stay inside the frame
private struct DozeZShape: InsettableShape {
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: inset, dy: inset)
        var path = Path()
        path.move(to: CGPoint(x: box.minX, y: box.minY))
        path.addLine(to: CGPoint(x: box.maxX, y: box.minY))
        path.addLine(to: CGPoint(x: box.minX, y: box.maxY))
        path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
        return path
    }

    func inset(by amount: CGFloat) -> DozeZShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}

private extension View {
    /// In a `.topTrailing` overlay, puts this view's bottom-leading corner `corner` away from the host's top-trailing
    /// corner
    nonisolated func zCorner(_ corner: CGSize) -> some View {
        alignmentGuide(.trailing) { $0[.leading] - corner.width }
            .alignmentGuide(.top) { $0[.bottom] - corner.height }
    }
}
