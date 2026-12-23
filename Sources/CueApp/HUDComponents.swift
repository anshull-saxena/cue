import AppKit
import SwiftUI

/// The look of what floats over other apps: one ink card, the same on a light and a dark desktop. It is opaque, so
/// macOS has no blur to compute behind it while the screen changes.
enum HUDStyle {
    static let rowHeight: CGFloat = 44
    static let padding: CGFloat = 11
    /// The compact pill, and the room on each side of the notch.
    static let compactHeight: CGFloat = 36, ear: CGFloat = 44
    static let openRadius: CGFloat = 24, notchRadius: CGFloat = 11
    static let cornerRadius: CGFloat = 10

    static let ink = Color(.sRGB, red: 11 / 255, green: 12 / 255, blue: 14 / 255)
    static let rule = Color(.sRGB, red: 42 / 255, green: 45 / 255, blue: 51 / 255)
    static let glyph = Color(.sRGB, red: 226 / 255, green: 229 / 255, blue: 234 / 255)

    static func buttonFill(hovered: Bool) -> Color { .white.opacity(hovered ? 0.18 : 0.09) }

    static func toneColor(_ tone: HUDTone) -> Color {
        switch tone {
        case .accent: return Theme.accent
        case .warning: return Theme.signal
        case .success: return Theme.success
        case .danger: return Theme.error
        case .neutral: return Theme.textSecondary
        }
    }
}

extension View {
    func inkCard(radius: CGFloat = HUDStyle.cornerRadius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background {
            shape.fill(HUDStyle.ink).shadow(color: .black.opacity(0.28), radius: 9, y: 5)
        }
        .overlay(shape.strokeBorder(HUDStyle.rule, lineWidth: 1))
    }
}

/// Hover and pointing-hand tracking for controls inside a non-activating panel where SwiftUI `.onHover` is unreliable.
struct HUDHoverCursorArea: NSViewRepresentable {
    var pointingHand: Bool = true
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.pointingHand = pointingHand
        view.onHover = onHover
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.pointingHand = pointingHand
        view.onHover = onHover
    }

    final class TrackingView: NSView {
        var pointingHand = true
        var onHover: ((Bool) -> Void)?
        private var hovering = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            // `inVisibleRect` follows the size by itself, also while the island moves.
            guard trackingAreas.isEmpty else { return }
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: pointingHand ? [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect]
                        : [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                    owner: self
                )
            )
        }

        override func mouseEntered(with event: NSEvent) {
            hovering = true
            if pointingHand { NSCursor.pointingHand.set() }
            onHover?(true)
        }

        override func mouseMoved(with event: NSEvent) {
            if hovering, pointingHand { NSCursor.pointingHand.set() }
        }

        override func mouseExited(with event: NSEvent) {
            guard hovering else { return }
            hovering = false
            if pointingHand { NSCursor.arrow.set() }
            onHover?(false)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil, hovering {
                hovering = false
                if pointingHand { NSCursor.arrow.set() }
                onHover?(false)
            }
        }
    }
}

/// A 24-point icon button on the capsule.
struct HUDIconButton<Icon: View>: View {
    let label: String
    var hint: String? = nil
    var tintFill: Color? = nil
    var isDisabled: Bool = false
    var onHover: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            icon()
                .frame(width: 24, height: 24)
                .background(backgroundFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1)
        .overlay {
            if !isDisabled {
                HUDHoverCursorArea { inside in
                    hovering = inside
                    onHover(inside)
                }
            }
        }
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
    }

    private var backgroundFill: Color {
        if let tintFill {
            return tintFill.opacity(hovering ? 0.30 : 0.20)
        }
        return HUDStyle.buttonFill(hovered: hovering)
    }
}

/// Crisp vector microphone glyph: active microphone when unmuted, slashed when muted.
struct HUDMicIcon: View {
    let active: Bool
    let holding: Bool
    let pending: Bool

    var body: some View {
        Group {
            if pending {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUDStyle.glyph)
            } else if active {
                liveMic
            } else {
                mutedMic
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    private var liveMic: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 14.4
            context.scaleBy(x: scale, y: scale)
            let color = holding ? Theme.signal : HUDStyle.glyph
            let stroke = StrokeStyle(lineWidth: 1.05, lineCap: .round, lineJoin: .round)

            let capsule = Path(roundedRect: CGRect(x: 4.8, y: 1.2, width: 4.8, height: 8.1), cornerRadius: 2.4)
            context.stroke(capsule, with: .color(color), style: stroke)

            var cradle = Path()
            cradle.move(to: CGPoint(x: 2.61, y: 5.79))
            cradle.addLine(to: CGPoint(x: 2.61, y: 6.81))
            cradle.addCurve(to: CGPoint(x: 7.2, y: 11.4), control1: CGPoint(x: 2.61, y: 9.342), control2: CGPoint(x: 4.668, y: 11.4))
            cradle.addCurve(to: CGPoint(x: 11.79, y: 6.81), control1: CGPoint(x: 9.732, y: 11.4), control2: CGPoint(x: 11.79, y: 9.342))
            cradle.addLine(to: CGPoint(x: 11.79, y: 5.79))
            cradle.move(to: CGPoint(x: 7.2, y: 11.4))
            cradle.addLine(to: CGPoint(x: 7.2, y: 13.2))
            context.stroke(cradle, with: .color(color), style: stroke)
        }
    }

    private var mutedMic: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 12.0
            context.scaleBy(x: scale, y: scale)
            let color = Theme.textSecondary
            let stroke = StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round)

            var path = Path()
            // Top of mic capsule
            path.move(to: CGPoint(x: 8, y: 3.15))
            path.addLine(to: CGPoint(x: 8, y: 3))
            path.addCurve(to: CGPoint(x: 6, y: 1), control1: CGPoint(x: 8, y: 1.895), control2: CGPoint(x: 7.105, y: 1))
            path.addCurve(to: CGPoint(x: 4, y: 3), control1: CGPoint(x: 4.895, y: 1), control2: CGPoint(x: 4, y: 1.895))
            path.addLine(to: CGPoint(x: 4, y: 5.5))
            // Bottom of mic capsule
            path.move(to: CGPoint(x: 4.52, y: 7.095))
            path.addCurve(to: CGPoint(x: 6, y: 7.75), control1: CGPoint(x: 4.885, y: 7.5), control2: CGPoint(x: 5.415, y: 7.75))
            path.addCurve(to: CGPoint(x: 8, y: 5.75), control1: CGPoint(x: 7.105, y: 7.75), control2: CGPoint(x: 8, y: 6.855))
            path.addLine(to: CGPoint(x: 8, y: 5.5))
            // Outer cradle (split around diagonal slash)
            path.move(to: CGPoint(x: 3.39, y: 8.475))
            path.addCurve(to: CGPoint(x: 6, y: 9.5), control1: CGPoint(x: 4.075, y: 9.11), control2: CGPoint(x: 4.99, y: 9.5))
            path.addCurve(to: CGPoint(x: 9.825, y: 5.675), control1: CGPoint(x: 8.11, y: 9.5), control2: CGPoint(x: 9.825, y: 7.785))
            path.addLine(to: CGPoint(x: 9.825, y: 4.825))
            path.move(to: CGPoint(x: 2.175, y: 4.825))
            path.addLine(to: CGPoint(x: 2.175, y: 5.675))
            path.addCurve(to: CGPoint(x: 2.475, y: 7.165), control1: CGPoint(x: 2.175, y: 6.205), control2: CGPoint(x: 2.28, y: 6.705))
            // Stem + diagonal slash
            path.move(to: CGPoint(x: 6, y: 9.5))
            path.addLine(to: CGPoint(x: 6, y: 11))
            path.move(to: CGPoint(x: 10.035, y: 1.42))
            path.addLine(to: CGPoint(x: 1.965, y: 9.495))
            context.stroke(path, with: .color(color), style: stroke)
        }
    }
}
