import AppKit

/// Where the pointer is on its way from one place to another.
struct Glide {
    let from: CGPoint, to: CGPoint, seconds: Double

    init(from: CGPoint, to: CGPoint, most: Double = 0.2) {
        (self.from, self.to) = (from, to)
        let distance = hypot(to.x - from.x, to.y - from.y)
        // Long enough to follow with the eyes, short enough to cost nothing beside a request of two seconds.
        seconds = distance < 4 ? 0 : min(most, 0.08 + distance / 7000)
    }

    /// Starts fast and settles gently, on a slight arc like a hand. `time` in seconds from the start.
    func point(at time: Double) -> CGPoint {
        guard seconds > 0, time < seconds else { return to }
        let t = max(0, time / seconds), eased = 1 - pow(1 - t, 3)
        let dx = to.x - from.x, dy = to.y - from.y, bend = sin(.pi * eased) * 0.04
        return CGPoint(x: from.x + dx * eased - dy * bend, y: from.y + dy * eased + dx * bend)
    }
}

/// A soft light under the pointer while Cue moves it, and a ring where it clicks. Takes no clicks and is in no picture the
/// model gets, as those leave out Cue's own windows.
@MainActor final class PointerHalo {
    private static let size = 72.0
    let panel: NSPanel, ring = CAShapeLayer()
    private let glow = CALayer()
    private var fade: Task<Void, Never>?
    static let color = NSColor(srgbRed: 1, green: 0.42, blue: 0.2, alpha: 1)

    init() {
        let size = Self.size, frame = CGRect(x: 0, y: 0, width: size, height: size)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // The window list of the checks before a click ends below this level.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)))
        (panel.isOpaque, panel.backgroundColor, panel.hasShadow, panel.ignoresMouseEvents) = (false, .clear, false, true)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        (panel.hidesOnDeactivate, panel.isReleasedWhenClosed, panel.animationBehavior) = (false, false, .none)
        panel.setAccessibilityElement(false)
        let view = NSView(frame: frame)
        view.wantsLayer = true
        panel.contentView = view
        let light = CAGradientLayer()
        light.type = .radial
        light.frame = frame
        (light.startPoint, light.endPoint) = (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 1))
        light.colors = [Self.color.withAlphaComponent(0.55).cgColor, Self.color.withAlphaComponent(0.18).cgColor, Self.color.withAlphaComponent(0).cgColor]
        light.locations = [0, 0.35, 0.7]
        glow.frame = frame
        glow.addSublayer(light)
        ring.frame = frame
        ring.path = CGPath(ellipseIn: frame.insetBy(dx: 22, dy: 22), transform: nil)
        (ring.fillColor, ring.strokeColor, ring.lineWidth, ring.opacity) = (nil, Self.color.cgColor, 2.5, 0)
        view.layer?.addSublayer(glow)
        view.layer?.addSublayer(ring)
    }

    /// `point` in global display points with the origin at the top left of the main display.
    func move(to point: CGPoint) {
        guard let main = NSScreen.screens.first else { return }
        fade?.cancel()
        fade = nil
        panel.setFrameOrigin(NSPoint(x: point.x - Self.size / 2, y: main.frame.maxY - point.y - Self.size / 2))
        if panel.alphaValue < 1 { panel.alphaValue = 1 }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// The pointer has arrived. A ring runs out from it when it clicked, and the light goes out.
    func arrive(clicked: Bool) {
        if clicked, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let grow = CABasicAnimation(keyPath: "transform.scale"), out = CABasicAnimation(keyPath: "opacity"), both = CAAnimationGroup()
            (grow.fromValue, grow.toValue, out.fromValue, out.toValue) = (0.5, 2.1, 0.95, 0)
            (both.animations, both.duration, both.timingFunction) = ([grow, out], 0.38, CAMediaTimingFunction(name: .easeOut))
            ring.add(both, forKey: "click")
        }
        fade?.cancel()
        fade = Task { [panel] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            for step in 1...12 {
                guard !Task.isCancelled else { return }
                panel.alphaValue = 1 - Double(step) / 12
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
    }
}

/// A soft outline around the field that gets keys, or the window that has come to the front. Like the light at the pointer it
/// takes no clicks and is in no picture.
@MainActor final class FrameLight {
    let panel: NSPanel
    private let line = CALayer(), margin = 14.0
    private var fade: Task<Void, Never>?

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)))
        (panel.isOpaque, panel.backgroundColor, panel.hasShadow, panel.ignoresMouseEvents) = (false, .clear, false, true)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        (panel.hidesOnDeactivate, panel.isReleasedWhenClosed, panel.animationBehavior) = (false, false, .none)
        panel.setAccessibilityElement(false)
        let view = NSView()
        view.wantsLayer = true
        panel.contentView = view
        let color = PointerHalo.color.cgColor
        (line.borderColor, line.borderWidth, line.cornerRadius) = (color, 2.5, 9)
        (line.shadowColor, line.shadowOpacity, line.shadowRadius, line.shadowOffset) = (color, 0.9, 7, .zero)
        view.layer?.addSublayer(line)
    }

    /// Grows out of the pointer into the place where a window is about to be.
    func fly(from point: CGPoint, to rect: CGRect) {
        show(rect, for: 1.0)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let end = line.frame, start = CGRect(x: point.x - rect.minX + margin - 14, y: rect.maxY - point.y + margin - 14, width: 28, height: 28)
        let move = CABasicAnimation(keyPath: "position"), grow = CABasicAnimation(keyPath: "bounds"), both = CAAnimationGroup()
        move.fromValue = CGPoint(x: start.midX, y: start.midY)
        move.toValue = CGPoint(x: end.midX, y: end.midY)
        (grow.fromValue, grow.toValue) = (CGRect(origin: .zero, size: start.size), CGRect(origin: .zero, size: end.size))
        (both.animations, both.duration, both.timingFunction) = ([move, grow], 0.3, CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1))
        line.add(both, forKey: "fly")
    }

    /// `rect` in global display points with the origin at the top left of the main display.
    func show(_ rect: CGRect, for seconds: Double = 0.65) {
        guard let main = NSScreen.screens.first else { return }
        fade?.cancel()
        let outer = rect.insetBy(dx: -margin, dy: -margin)
        panel.setFrame(NSRect(x: outer.minX, y: main.frame.maxY - outer.maxY, width: outer.width, height: outer.height), display: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.frame = CGRect(x: margin - 3, y: margin - 3, width: rect.width + 6, height: rect.height + 6)
        CATransaction.commit()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        fade = Task { [panel] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            for step in 1...14 {
                guard !Task.isCancelled else { return }
                panel.alphaValue = 1 - Double(step) / 14
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
    }
}
