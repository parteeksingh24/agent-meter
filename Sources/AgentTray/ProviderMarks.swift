import AgentTrayCore
import SwiftUI

// Vendor artwork from docs/design/assets/provider-marks. Colors here are the vendors' own, not theme roles.
// Trademarks belong to their respective owners; see Resources/Licenses/THIRD-PARTY-NOTICES.txt.

/// A provider's mark in its 22 pt slot, at the size Paper draws it
struct ProviderMark: View {
    let provider: MeterProvider
    var dimmed = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let artwork = ProviderArtwork.artwork(for: provider)
        Canvas { context, size in
            artwork.draw(in: &context, size: size, scheme: colorScheme)
        }
        .frame(width: artwork.size.width, height: artwork.size.height)
        .frame(width: Theme.Layout.markSlot, height: Theme.Layout.markSlot)
        .opacity(dimmed ? Theme.Opacity.staleIcon : 1)
        .accessibilityHidden(true)
    }
}

struct ProviderArtwork {
    enum Fill {
        /// `currentColor` in the source SVG, drawn in the primary text role
        case ink
        case fixed(RGBA)
    }

    struct Layer {
        let path: Path
        let fill: Fill
    }

    let viewBox: CGRect
    let size: CGSize
    let layers: [Layer]

    func draw(in context: inout GraphicsContext, size target: CGSize, scheme: ColorScheme) {
        let scale = min(target.width / viewBox.width, target.height / viewBox.height)
        let offset = CGPoint(
            x: (target.width - viewBox.width * scale) / 2 - viewBox.minX * scale,
            y: (target.height - viewBox.height * scale) / 2 - viewBox.minY * scale
        )
        let transform = CGAffineTransform(translationX: offset.x, y: offset.y).scaledBy(x: scale, y: scale)
        for layer in layers {
            let path = layer.path.applying(transform)
            switch layer.fill {
            case .ink:
                context.fill(path, with: .color(Color(Theme.Colors.neutral10.color(for: scheme))))
            case .fixed(let rgba):
                context.fill(path, with: .color(Color(rgba.resolved)))
            }
        }
    }

    static func artwork(for provider: MeterProvider) -> ProviderArtwork {
        switch provider {
        case .codex: openAI
        case .grok: xAI
        case .claude: claude
        case .antigravity: antigravity
        }
    }

    private static let openAI = ProviderArtwork(
        viewBox: CGRect(x: 0, y: 0, width: 320, height: 320), size: CGSize(width: 18, height: 18),
        layers: [Layer(path: SVGPath.parse("m297.06 130.97c7.26-21.79 4.76-45.66-6.85-65.48-17.46-30.4-52.56-46.04-86.84-38.68-15.25-17.18-37.16-26.95-60.13-26.81-35.04-.08-66.13 22.48-76.91 55.82-22.51 4.61-41.94 18.7-53.31 38.67-17.59 30.32-13.58 68.54 9.92 94.54-7.26 21.79-4.76 45.66 6.85 65.48 17.46 30.4 52.56 46.04 86.84 38.68 15.24 17.18 37.16 26.95 60.13 26.8 35.06.09 66.16-22.49 76.94-55.86 22.51-4.61 41.94-18.7 53.31-38.67 17.57-30.32 13.55-68.51-9.94-94.51zm-120.28 168.11c-14.03.02-27.62-4.89-38.39-13.88.49-.26 1.34-.73 1.89-1.07l63.72-36.8c3.26-1.85 5.26-5.32 5.24-9.07v-89.83l26.93 15.55c.29.14.48.42.52.74v74.39c-.04 33.08-26.83 59.9-59.91 59.97zm-128.84-55.03c-7.03-12.14-9.56-26.37-7.15-40.18.47.28 1.3.79 1.89 1.13l63.72 36.8c3.23 1.89 7.23 1.89 10.47 0l77.79-44.92v31.1c.02.32-.13.63-.38.83l-64.41 37.19c-28.69 16.52-65.33 6.7-81.92-21.95zm-16.77-139.09c7-12.16 18.05-21.46 31.21-26.29 0 .55-.03 1.52-.03 2.2v73.61c-.02 3.74 1.98 7.21 5.23 9.06l77.79 44.91-26.93 15.55c-.27.18-.61.21-.91.08l-64.42-37.22c-28.63-16.58-38.45-53.21-21.95-81.89zm221.26 51.49-77.79-44.92 26.93-15.54c.27-.18.61-.21.91-.08l64.42 37.19c28.68 16.57 38.51 53.26 21.94 81.94-7.01 12.14-18.05 21.44-31.2 26.28v-75.81c.03-3.74-1.96-7.2-5.2-9.06zm26.8-40.34c-.47-.29-1.3-.79-1.89-1.13l-63.72-36.8c-3.23-1.89-7.23-1.89-10.47 0l-77.79 44.92v-31.1c-.02-.32.13-.63.38-.83l64.41-37.16c28.69-16.55 65.37-6.7 81.91 22 6.99 12.12 9.52 26.31 7.15 40.1zm-168.51 55.43-26.94-15.55c-.29-.14-.48-.42-.52-.74v-74.39c.02-33.12 26.89-59.96 60.01-59.94 14.01 0 27.57 4.92 38.34 13.88-.49.26-1.33.73-1.89 1.07l-63.72 36.8c-3.26 1.85-5.26 5.31-5.24 9.06l-.04 89.79zm14.63-31.54 34.65-20.01 34.65 20v40.01l-34.65 20-34.65-20z"), fill: .ink)]
    )

    private static let xAI = ProviderArtwork(
        viewBox: CGRect(x: 0, y: 20, width: 512, height: 360), size: CGSize(width: 20, height: 14),
        layers: [
            "M512.00 110.45C376.67 157.01 224.36 233.77 98.62 360.18H0.94L11.85 349.31C53.99 308.59 206.53 167.04 512.00 89.23Z",
            "M507.453 360.182H430.893L280.046 250.377C293.947 241.635 307.937 233.309 321.97 225.38L507.453 360.182Z",
            "M385.097 360.183H308.571L285.356 343.298H155.747C164.872 335.195 174.109 327.33 183.444 319.695H252.87L216.943 293.561C229.785 284.006 242.769 274.853 255.856 266.085L385.097 360.183Z",
            "M106.562 157.711L165.573 200.597C150.886 209.246 137.14 217.805 124.31 226.179L30.1019 157.675L106.562 157.711Z",
        ].map { Layer(path: SVGPath.parse($0), fill: .ink) }
    )

    private static let antigravity = ProviderArtwork(
        viewBox: CGRect(x: 0, y: 0, width: 24, height: 24), size: CGSize(width: 18, height: 18),
        layers: [Layer(path: SVGPath.parse("M21.751 22.607c1.34 1.005 3.35.335 1.508-1.508C17.73 15.74 18.904 1 12.037 1 5.17 1 6.342 15.74.815 21.1c-2.01 2.009.167 2.511 1.507 1.506 5.192-3.517 4.857-9.714 9.715-9.714 4.857 0 4.522 6.197 9.714 9.715z"), fill: .ink)]
    )

    private static let claude = ProviderArtwork(
        viewBox: CGRect(x: 0, y: 0, width: 248, height: 248), size: CGSize(width: 18, height: 18),
        layers: [Layer(path: SVGPath.parse("M52.4285 162.873L98.7844 136.879L99.5485 134.602L98.7844 133.334H96.4921L88.7237 132.862L62.2346 132.153L39.3113 131.207L17.0249 130.026L11.4214 128.844L6.2 121.873L6.7094 118.447L11.4214 115.257L18.171 115.847L33.0711 116.911L55.485 118.447L71.6586 119.392L95.728 121.873H99.5485L100.058 120.337L98.7844 119.392L97.7656 118.447L74.5877 102.732L49.4995 86.1905L36.3823 76.62L29.3779 71.7757L25.8121 67.2858L24.2839 57.3608L30.6515 50.2716L39.3113 50.8623L41.4763 51.4531L50.2636 58.1879L68.9842 72.7209L93.4357 90.6804L97.0015 93.6343L98.4374 92.6652L98.6571 91.9801L97.0015 89.2625L83.757 65.2772L69.621 40.8192L63.2534 30.6579L61.5978 24.632C60.9565 22.1032 60.579 20.0111 60.579 17.4246L67.8381 7.49965L71.9133 6.19995L81.7193 7.49965L85.7946 11.0443L91.9074 24.9865L101.714 46.8451L116.996 76.62L121.453 85.4816L123.873 93.6343L124.764 96.1155H126.292V94.6976L127.566 77.9197L129.858 57.3608L132.15 30.8942L132.915 23.4505L136.608 14.4708L143.994 9.62643L149.725 12.344L154.437 19.0788L153.8 23.4505L150.998 41.6463L145.522 70.1215L141.957 89.2625H143.994L146.414 86.7813L156.093 74.0206L172.266 53.698L179.398 45.6635L187.803 36.802L193.152 32.5484H203.34L210.726 43.6549L207.415 55.1159L196.972 68.3492L188.312 79.5739L175.896 96.2095L168.191 109.585L168.882 110.689L170.738 110.53L198.755 104.504L213.91 101.787L231.994 98.7149L240.144 102.496L241.036 106.395L237.852 114.311L218.495 119.037L195.826 123.645L162.07 131.592L161.696 131.893L162.137 132.547L177.36 133.925L183.855 134.279H199.774L229.447 136.524L237.215 141.605L241.8 147.867L241.036 152.711L229.065 158.737L213.019 154.956L175.45 145.977L162.587 142.787H160.805V143.85L171.502 154.366L191.242 172.089L215.82 195.011L217.094 200.682L213.91 205.172L210.599 204.699L188.949 188.394L180.544 181.069L161.696 165.118H160.422V166.772L164.752 173.152L187.803 207.771L188.949 218.405L187.294 221.832L181.308 223.959L174.813 222.777L161.187 203.754L147.305 182.486L136.098 163.345L134.745 164.2L128.075 235.42L125.019 239.082L117.887 241.8L111.902 237.31L108.718 229.984L111.902 215.452L115.722 196.547L118.779 181.541L121.58 162.873L123.291 156.636L123.14 156.219L121.773 156.449L107.699 175.752L86.304 204.699L69.3663 222.777L65.291 224.431L58.2867 220.768L58.9235 214.27L62.8713 208.48L86.304 178.705L100.44 160.155L109.551 149.507L109.462 147.967L108.959 147.924L46.6977 188.512L35.6182 189.93L30.7788 185.44L31.4156 178.115L33.7079 175.752L52.4285 162.873Z"), fill: .fixed(RGBA(0xD97757)))]
    )
}

/// Parses the SVG path subset the vendor marks use: move, line, horizontal, vertical, cubic, smooth cubic, quadratic, close
enum SVGPath {
    static func parse(_ data: String) -> Path {
        var scanner = Tokens(Array(data.utf8))
        var path = Path()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var command: UInt8 = 0

        while let next = scanner.nextCommand(continuing: command) {
            command = next
            let relative = command >= 97
            let base = relative ? current : .zero
            func point() -> CGPoint? {
                guard let x = scanner.number(), let y = scanner.number() else { return nil }
                return CGPoint(x: base.x + x, y: base.y + y)
            }
            switch command | 0x20 {
            case UInt8(ascii: "m"):
                guard let to = point() else { return path }
                path.move(to: to)
                current = to; start = to; lastControl = nil
                // Further coordinate pairs after a move are implicit line-tos
                command = relative ? UInt8(ascii: "l") : UInt8(ascii: "L")
            case UInt8(ascii: "l"):
                guard let to = point() else { return path }
                path.addLine(to: to); current = to; lastControl = nil
            case UInt8(ascii: "h"):
                guard let x = scanner.number() else { return path }
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current); lastControl = nil
            case UInt8(ascii: "v"):
                guard let y = scanner.number() else { return path }
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current); lastControl = nil
            case UInt8(ascii: "c"):
                guard let c1 = point(), let c2 = point(), let to = point() else { return path }
                path.addCurve(to: to, control1: c1, control2: c2)
                current = to; lastControl = c2
            case UInt8(ascii: "s"):
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let c2 = point(), let to = point() else { return path }
                path.addCurve(to: to, control1: c1, control2: c2)
                current = to; lastControl = c2
            case UInt8(ascii: "q"):
                guard let control = point(), let to = point() else { return path }
                path.addQuadCurve(to: to, control: control)
                current = to; lastControl = nil
            case UInt8(ascii: "z"):
                path.closeSubpath()
                current = start; lastControl = nil
            default:
                assertionFailure("Unsupported SVG path command")
                return path
            }
        }
        return path
    }

    private struct Tokens {
        let bytes: [UInt8]
        var index = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func skipSeparators() {
            while index < bytes.count, [32, 44, 9, 10, 13].contains(bytes[index]) { index += 1 }
        }

        /// A letter starts a new command; a number repeats the previous one (close takes no arguments)
        mutating func nextCommand(continuing previous: UInt8) -> UInt8? {
            skipSeparators()
            guard index < bytes.count else { return nil }
            let byte = bytes[index]
            if (65...90).contains(byte) || (97...122).contains(byte) {
                index += 1
                return byte
            }
            return previous | 0x20 == UInt8(ascii: "z") || previous == 0 ? nil : previous
        }

        mutating func number() -> CGFloat? {
            skipSeparators()
            let begin = index
            if index < bytes.count, bytes[index] == 45 || bytes[index] == 43 { index += 1 }
            var seenDot = false
            var seenExponent = false
            while index < bytes.count {
                let byte = bytes[index]
                if (48...57).contains(byte) {
                    index += 1
                } else if byte == 46, !seenDot, !seenExponent {
                    seenDot = true; index += 1
                } else if (byte == 101 || byte == 69), !seenExponent, index > begin {
                    seenExponent = true; index += 1
                    if index < bytes.count, bytes[index] == 45 || bytes[index] == 43 { index += 1 }
                } else {
                    break
                }
            }
            guard index > begin, let value = Double(String(decoding: bytes[begin..<index], as: UTF8.self)) else { return nil }
            return CGFloat(value)
        }
    }
}
