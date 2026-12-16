import AppKit
import SkySteerCore
import SwiftUI

/// The colors, spaces and corners every SkySteer view shares, each with its light and dark value.
enum Theme {
    static let background = color(0xF8F8F6, 0x181818)
    static let surface = color(0xFFFFFF, 0x232323)
    static let border = color(0xE2E8EA, 0x424242)
    static let fill = color(0xF0F2F5, 0x2E2E2E)
    static let text = color(0x1E1E1E, 0xFFFFFF)
    static let textSecondary = color(0x515154, 0xA1A1A6)
    static let textMuted = color(0x86868B, 0x86868B)
    static let accent = color(0x007AFF, 0x0A84FF)
    static let success = color(0x2F7A5C, 0x6FB592)
    static let warning = color(0xE25606, 0xFF8649)
    static let error = color(0xB85040, 0xE07560)
    static let errorSurface = color(0xFBEDE9, 0x2E1812)
    static let errorHover = color(0xF9D5D4, 0x462827)

    static let primary = color(0x1B1F24, 0xFFFFFF)
    static let primaryHover = color(0x3C3C3C, 0xD4D4D4)
    static let onPrimary = color(0xFFFFFF, 0x1B1F24)
    static let secondary = color(0xF3F3F3, 0x2E2E2E)
    static let secondaryHover = color(0xE7E7E7, 0x393939)

    /// The sky of the orb, from night to day.
    static let sky = [color(0x1C2A36, 0x1C2A36), color(0x007AFF, 0x0A84FF), color(0x92C8D6, 0x92C8D6)]

    static let small: CGFloat = 4, medium: CGFloat = 8, large: CGFloat = 12, wide: CGFloat = 16, edge: CGFloat = 20
    static let keyRadius: CGFloat = 6, cardRadius: CGFloat = 12, panelRadius: CGFloat = 16

    static let title = Font.system(size: 17, weight: .semibold)
    static let heading = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 12)
    static let label = Font.system(size: 12, weight: .medium)
    static let caption = Font.system(size: 11)

    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        func solid(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let (light, dark) = (solid(light), solid(dark))
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }
}

/// The one button shape. It is drawn here because the capsule rarely has the keyboard, and macOS grays its own
/// prominent buttons in such a window.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }

    var kind = Kind.secondary
    /// For the one button that fills its card.
    var wide = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, kind: kind, wide: wide) }

    private struct Face: View {
        let configuration: Configuration
        let kind: Kind
        let wide: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovering = false

        var body: some View {
            let lit = isEnabled && (hovering || configuration.isPressed)
            configuration.label
                .font(wide ? Theme.heading : Theme.label)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Theme.large)
                .frame(minWidth: 28, maxWidth: wide ? .infinity : nil, minHeight: wide ? 36 : 24)
                .foregroundStyle(foreground)
                .background(lit ? hover : rest, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.text.opacity(contrast == .increased ? 0.6 : 0)))
                .contentShape(Capsule())
                .contentShape(.focusEffect, Capsule())
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary: return Theme.onPrimary
            case .secondary: return Theme.text
            case .destructive: return Theme.error
            }
        }

        private var rest: Color {
            switch kind {
            case .primary: return Theme.primary
            case .secondary: return Theme.secondary
            case .destructive: return Theme.errorSurface
            }
        }

        private var hover: Color {
            switch kind {
            case .primary: return Theme.primaryHover
            case .secondary: return Theme.secondaryHover
            case .destructive: return Theme.errorHover
            }
        }
    }
}

/// A round button with only a symbol. Its label and help say what it does.
struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? Theme.text : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(hovering ? Theme.secondaryHover : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A key as it looks on the keyboard.
struct Keycap: View {
    let key: TalkKey
    /// Held right now.
    var isDown = false

    var body: some View {
        Text(key.keycap)
            .font(.system(size: 11, weight: .medium))
            .fixedSize()
            .foregroundStyle(isDown ? Color.white : Theme.text)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(isDown ? Theme.accent : Theme.fill, in: RoundedRectangle(cornerRadius: Theme.keyRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.keyRadius).strokeBorder(isDown ? .clear : Theme.border))
            .accessibilityLabel(key.name)
    }
}

/// SkySteer itself: a pointer in the sky. Lit while it can use the Mac, gray while it cannot.
struct Orb: View {
    enum Ring: Equatable { case none, working, still(Color) }

    var size: CGFloat = 22
    var isLit = true
    var ring = Ring.none
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().fill(isLit ? AnyShapeStyle(LinearGradient(colors: Theme.sky, startPoint: .top, endPoint: .bottom))
                          : AnyShapeStyle(Theme.textMuted))
            Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5)
            Image(systemName: "cursorarrow")
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .frame(width: size + 8, height: size + 8)
        .overlay { ringView }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var ringView: some View {
        switch ring {
        case .none: EmptyView()
        case .still(let color): Circle().strokeBorder(color, lineWidth: 2)
        case .working:
            if reduceMotion { arc } else {
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    arc.rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2 * 360))
                }
            }
        }
    }

    private var arc: some View {
        Circle().inset(by: 1)
            .stroke(AngularGradient(colors: [Theme.accent.opacity(0), Theme.accent], center: .center),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round))
    }
}

extension TalkKey {
    var keycap: String {
        switch self {
        case .rightCommand: return "right ⌘"
        case .rightOption: return "right ⌥"
        case .rightControl: return "right ⌃"
        case .rightShift: return "right ⇧"
        case .leftOption: return "left ⌥"
        case .leftControl: return "left ⌃"
        }
    }
}

/// Small tinted button, mostly for the capsule. The capsule rarely has the keyboard, and macOS draws its own prominent
/// buttons gray in such a window, so the one that matters now would not stand out.
struct CapsuleButtonStyle: ButtonStyle {
    /// Nil for a button that is there but not the next thing to do.
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, tint: tint)
    }

    private struct Face: View {
        let configuration: Configuration
        let tint: Color?
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            configuration.label
                .font(.subheadline.weight(tint == nil || !isEnabled ? .regular : .semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .frame(minHeight: 20)
                // Text keeps the label color, which stays readable whatever accent color the user chose.
                .foregroundStyle(isEnabled ? Color.primary : Color(nsColor: .tertiaryLabelColor))
                .background(fill, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.6 : 0.08)))
                .contentShape(shape)
                .contentShape(.focusEffect, shape)
        }

        private var fill: Color {
            let pressed = configuration.isPressed
            guard isEnabled, let tint else { return Color.primary.opacity(!isEnabled ? 0.03 : pressed ? 0.18 : 0.07) }
            return tint.opacity(pressed ? 0.45 : 0.26)
        }
    }
}
