import AppKit
import SwiftUI

/// Adaptive frosted-glass palette shared by the floating pill, detached stop button, and lower status bubble.
enum HUDGlassStyle {
    static let pillHeight: CGFloat = 34
    static let stopButtonGap: CGFloat = 6
    static let bubbleGap: CGFloat = 6
    static let bubbleCornerRadius: CGFloat = 12

    static func tint(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 40 / 255, green: 40 / 255, blue: 44 / 255).opacity(0.76)
            : Color(red: 250 / 255, green: 250 / 255, blue: 252 / 255).opacity(0.84)
    }

    static func ring(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.16) : .black.opacity(0.11)
    }

    static func divider(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.18) : .black.opacity(0.10)
    }

    static func buttonFill(_ scheme: ColorScheme, hovered: Bool, emphasized: Bool = false) -> Color {
        if emphasized {
            return scheme == .dark
                ? Color.white.opacity(hovered ? 0.20 : 0.14)
                : Color.black.opacity(hovered ? 0.11 : 0.06)
        }
        return scheme == .dark
            ? Color.white.opacity(hovered ? 0.15 : 0.08)
            : Color.black.opacity(hovered ? 0.09 : 0.045)
    }

    static func glyph(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 238 / 255, green: 238 / 255, blue: 242 / 255)
            : Color(red: 30 / 255, green: 30 / 255, blue: 32 / 255)
    }

    static func stopBase(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 58 / 255, green: 58 / 255, blue: 62 / 255)
            : Color(red: 30 / 255, green: 30 / 255, blue: 32 / 255)
    }

    static func toneColor(_ tone: HUDTone) -> Color {
        switch tone {
        case .accent: return Color(nsColor: .systemBlue)
        case .warning: return Color(nsColor: .systemOrange)
        case .success: return Color(nsColor: .systemGreen)
        case .danger: return Color(nsColor: .systemRed)
        case .neutral: return Color.secondary
        }
    }
}

extension View {
    /// Applies the adaptive frosted glass surface, specular hairline, and soft outer shadow in any shape.
    func hudGlass<S: InsettableShape>(in shape: S) -> some View {
        modifier(HUDGlassModifier(shape: shape))
    }
}

private struct HUDGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background(HUDGlassStyle.tint(scheme), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(HUDGlassStyle.ring(scheme), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.36 : 0.14), radius: 10, y: 5)
    }
}

/// Pill outline rendered via `Path` so `.ultraThinMaterial` clips cleanly without edge artifacts.
struct HUDPillShape: InsettableShape {
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: inset, dy: inset)
        guard box.width > 0, box.height > 0 else { return Path() }
        return Path(roundedRect: box, cornerRadius: min(box.width, box.height) / 2, style: .circular)
    }

    func inset(by amount: CGFloat) -> HUDPillShape {
        var copy = self
        copy.inset += amount
        return copy
    }
}

/// Rounded rectangle rendered via `Path` so `.ultraThinMaterial` clips cleanly without edge artifacts.
struct HUDRoundedRectShape: InsettableShape {
    var cornerRadius: CGFloat = HUDGlassStyle.bubbleCornerRadius
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: inset, dy: inset)
        guard box.width > 0, box.height > 0 else { return Path() }
        let half = min(box.width, box.height) / 2
        let radius = max(0, min(cornerRadius - inset, half))
        let style: RoundedCornerStyle = radius >= half - 0.5 ? .circular : .continuous
        return Path(roundedRect: box, cornerRadius: radius, style: style)
    }

    func inset(by amount: CGFloat) -> HUDRoundedRectShape {
        var copy = self
        copy.inset += amount
        return copy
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
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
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

/// A 24-point circular icon button on the floating pill.
struct HUDCircleButton<Icon: View>: View {
    let label: String
    var hint: String? = nil
    var tintFill: Color? = nil
    var isDisabled: Bool = false
    var onHover: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @Environment(\.colorScheme) private var scheme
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
        return HUDGlassStyle.buttonFill(scheme, hovered: hovering)
    }
}

/// Detached circular Stop control beside the pill: white rounded square inside a dark circle that turns red on hover.
struct HUDStopButton: View {
    var onHover: (Bool) -> Void = { _ in }
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(hovering ? Color(nsColor: .systemRed) : HUDGlassStyle.stopBase(scheme))
                    .frame(width: 22.4, height: 22.4)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 8.8, height: 8.8)
            }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .frame(width: HUDGlassStyle.pillHeight, height: HUDGlassStyle.pillHeight)
            .hudGlass(in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .overlay {
            HUDHoverCursorArea { inside in
                hovering = inside
                onHover(inside)
            }
        }
        .accessibilityLabel("Stop")
        .accessibilityHint("Stops the current task now.")
    }
}

/// Crisp vector microphone glyph: active microphone when unmuted, red slashed microphone when muted.
struct HUDMicIcon: View {
    let active: Bool
    let holding: Bool
    let pending: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if pending {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUDGlassStyle.glyph(scheme))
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
            let color = holding ? Color(nsColor: .systemOrange) : HUDGlassStyle.glyph(scheme)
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
            let color = Color(nsColor: .systemRed)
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
