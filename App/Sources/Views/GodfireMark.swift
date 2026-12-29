import SwiftUI

/// Prometheus's mark: fire taken from the gods, held out in an open palm. Drawn in a 100 x 100 box so it stays
/// crisp at any size; the app icon's terracotta and cream carry over. `monochrome` draws it in one ink for
/// small, quiet places (a footer, a template image).
struct GodfireMark: View {
    var monochrome = false
    @Environment(\.colorScheme) private var scheme

    static let ember = Color(red: 0.886, green: 0.345, blue: 0.169)   // #E2582B, the icon's terracotta
    static let flare = Color(red: 1.0, green: 0.741, blue: 0.369)     // #FFBD5E
    static let core = Color(red: 1.0, green: 0.953, blue: 0.863)      // #FFF3DC, the icon's cream

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 100
            let ox = (size.width - 100 * s) / 2, oy = (size.height - 100 * s) / 2
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            let ink = GraphicsContext.Shading.foreground

            if !monochrome {
                // A low halo so the fire reads as light, not a sticker.
                let glow = Path(ellipseIn: CGRect(x: ox + 18 * s, y: oy + 14 * s, width: 64 * s, height: 64 * s))
                ctx.fill(glow, with: .radialGradient(
                    Gradient(colors: [Self.flare.opacity(scheme == .dark ? 0.32 : 0.22), .clear]),
                    center: p(50, 52), startRadius: 0, endRadius: 34 * s))
            }

            // The flame: a tall central tongue between two shorter ones.
            var flame = Path()
            flame.move(to: p(50, 77))
            flame.addCurve(to: p(29, 57), control1: p(37, 77), control2: p(29, 69))
            flame.addCurve(to: p(35, 33), control1: p(29, 47), control2: p(31, 39))
            flame.addCurve(to: p(42, 47), control1: p(36, 40), control2: p(39, 45))
            flame.addCurve(to: p(50, 7), control1: p(42, 30), control2: p(45, 17))
            flame.addCurve(to: p(58, 41), control1: p(56, 19), control2: p(59, 30))
            flame.addCurve(to: p(67, 27), control1: p(61, 36), control2: p(64, 31))
            flame.addCurve(to: p(71, 57), control1: p(72, 38), control2: p(73, 49))
            flame.addCurve(to: p(50, 77), control1: p(71, 69), control2: p(63, 77))
            flame.closeSubpath()
            ctx.fill(flame, with: monochrome ? ink
                     : .linearGradient(Gradient(colors: [Self.flare, Self.ember]), startPoint: p(50, 8), endPoint: p(50, 76)))

            // The white-hot core.
            var core = Path()
            core.move(to: p(50, 72))
            core.addCurve(to: p(39, 60), control1: p(43, 72), control2: p(39, 67))
            core.addCurve(to: p(50, 34), control1: p(39, 51), control2: p(46, 43))
            core.addCurve(to: p(61, 60), control1: p(54, 43), control2: p(61, 51))
            core.addCurve(to: p(50, 72), control1: p(61, 67), control2: p(57, 72))
            core.closeSubpath()
            if monochrome {
                ctx.blendMode = .destinationOut
                ctx.fill(core, with: .color(.black))
                ctx.blendMode = .normal
            } else {
                ctx.fill(core, with: .color(Self.core))
            }

            // The open palm cupped under it: thumb rising on the left, fingers curling up on the right.
            var hand = Path()
            hand.move(to: p(11, 62))
            hand.addCurve(to: p(20, 59), control1: p(12, 59), control2: p(17, 58))
            hand.addCurve(to: p(27, 72), control1: p(23, 61), control2: p(24, 68))
            hand.addCurve(to: p(80, 69), control1: p(43, 86), control2: p(66, 85))
            hand.addCurve(to: p(84, 60), control1: p(82, 66), control2: p(82, 62))
            hand.addCurve(to: p(91, 62), control1: p(86, 57), control2: p(90, 58))
            hand.addCurve(to: p(50, 94), control1: p(93, 78), control2: p(70, 94))
            hand.addCurve(to: p(11, 62), control1: p(29, 94), control2: p(13, 79))
            hand.closeSubpath()
            ctx.fill(hand, with: monochrome ? ink : .color(Self.ember))

            // Two sparks rising off the tip: the fire is still alive.
            func spark(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
                var s4 = Path()
                s4.move(to: p(x, y - r))
                s4.addQuadCurve(to: p(x + r, y), control: p(x, y))
                s4.addQuadCurve(to: p(x, y + r), control: p(x, y))
                s4.addQuadCurve(to: p(x - r, y), control: p(x, y))
                s4.addQuadCurve(to: p(x, y - r), control: p(x, y))
                return s4
            }
            let sparkInk: GraphicsContext.Shading = monochrome ? ink : .color(Self.flare)
            ctx.fill(spark(68, 13, 5), with: sparkInk)
            ctx.fill(spark(77, 24, 2.6), with: sparkInk)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel("Prometheus")
    }
}

#Preview {
    HStack(spacing: 24) {
        GodfireMark().frame(width: 96)
        GodfireMark(monochrome: true).frame(width: 96)
    }
    .padding()
}
