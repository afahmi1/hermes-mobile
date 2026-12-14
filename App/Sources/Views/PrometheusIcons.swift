import SwiftUI
import UIKit

/// Prometheus' own icons, for the concepts that are Prometheus' own (bots, projects, models, pins, the Mac).
/// Universal controls stay SF Symbols. Sources: App/Icons/source; `App/Icons/sync.sh` flattens the built set
/// into Assets.xcassets/Icons as template vectors. APIs that take a symbol string accept `icon.symbol` ("pm.bot").
enum PrometheusIcon: String, CaseIterable {
    case archive, unarchive, book, bot, bots, chip, folder, mac, pin, plug, puzzle, spark
    case botFilled = "bot-filled", clockRepeat = "clock-repeat", folderFilled = "folder-filled", folderPlus = "folder-plus"
    case macOff = "mac-off", pinFilled = "pin-filled", pinOff = "pin-off", puzzleFilled = "puzzle-filled"
    case shieldCheck = "shield-check"

    /// The string form for APIs that take an SF Symbol name.
    var symbol: String { "pm." + rawValue }

    init?(symbol: String) {
        guard symbol.hasPrefix("pm.") else { return nil }
        self.init(rawValue: String(symbol.dropFirst(3)))
    }

    /// SF Symbols draw a glyph about 1.35 times the point size of the text beside them; measured in the
    /// simulator against copy, quote and share in the message actions and against pin.fill in the chat list.
    static let textScale: CGFloat = 1.35

    static func pointSize(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 34
        case .title: 28
        case .title2: 22
        case .title3: 20
        case .callout: 16
        case .subheadline: 15
        case .footnote: 13
        case .caption: 12
        case .caption2: 11
        default: 17
        }
    }
}

extension Image {
    /// The template vector at its natural 24 pt. Tint it with `.foregroundStyle`.
    static func prometheus(_ icon: PrometheusIcon) -> Image {
        Image("Icons/\(icon.rawValue)").renderingMode(.template)
    }

    /// The vector redrawn at `side` points, for places that show an image at its own size: tab items (31 pt, the
    /// size of iOS's tab symbols), menus and swipe actions (22 pt).
    static func prometheus(_ icon: PrometheusIcon, side: CGFloat) -> Image {
        guard let vector = UIImage(named: "Icons/\(icon.rawValue)") else { return prometheus(icon) }
        let size = CGSize(width: side, height: side)
        let drawn = UIGraphicsImageRenderer(size: size).image { _ in vector.draw(in: CGRect(origin: .zero, size: size)) }
        return Image(uiImage: drawn.withRenderingMode(.alwaysTemplate))
    }

    static func prometheusTab(_ icon: PrometheusIcon) -> Image { prometheus(icon, side: 31) }

    /// An SF Symbol name or a "pm." icon, for menus and swipe actions.
    static func hm(_ symbol: String) -> Image {
        if let icon = PrometheusIcon(symbol: symbol) { return prometheus(icon, side: 22) }
        return Image(systemName: symbol)
    }
}

/// A Prometheus icon sized like an SF Symbol in `style`, scaling with Dynamic Type.
struct PIcon: View {
    let icon: PrometheusIcon
    @ScaledMetric private var side: CGFloat

    init(_ icon: PrometheusIcon, relativeTo style: Font.TextStyle = .body) {
        self.icon = icon
        _side = ScaledMetric(wrappedValue: (PrometheusIcon.pointSize(style) * PrometheusIcon.textScale).rounded(), relativeTo: style)
    }

    var body: some View {
        // Decorative: it always sits beside words or inside a labeled control. Left exposed, VoiceOver reads the
        // asset name ("Icons/pin").
        Image.prometheus(icon).resizable().scaledToFit().frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// An SF Symbol name or a "pm." icon. SF Symbols keep following the surrounding font; Prometheus icons size to `style`.
struct HMIcon: View {
    let symbol: String
    var style: Font.TextStyle = .body

    init(_ symbol: String, relativeTo style: Font.TextStyle = .body) {
        self.symbol = symbol
        self.style = style
    }

    var body: some View {
        if let icon = PrometheusIcon(symbol: symbol) { PIcon(icon, relativeTo: style) } else { Image(systemName: symbol) }
    }
}

extension Label where Title == Text, Icon == PIcon {
    /// `Label("Pinned", icon: .pinFilled, relativeTo: .caption)`, the counterpart of `Label(_:systemImage:)`.
    init(_ title: some StringProtocol, icon: PrometheusIcon, relativeTo style: Font.TextStyle = .body) {
        self.init { Text(title) } icon: { PIcon(icon, relativeTo: style) }
    }
}

extension Label where Title == Text, Icon == Image {
    /// For menus, context menus and swipe actions, which show only a plain image.
    init(_ title: some StringProtocol, menuIcon icon: PrometheusIcon) {
        self.init { Text(title) } icon: { Image.prometheus(icon, side: 22) }
    }
}
