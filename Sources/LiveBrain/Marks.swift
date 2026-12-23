import AppKit

/// Something drawn over the screen to show the user what is meant.
public struct Mark: Equatable, Sendable {
    public enum Style: String, CaseIterable, Sendable { case highlight, circle, underline, box, arrow, bubble }
    public let style: Style
    /// In global display points with the origin at the top left of the main display. More than one for words over several lines.
    public let places: [CGRect]
    public var text = ""
}

/// For the answer, which has to stand over the marks and not on them.
@MainActor public enum ScreenMarks {
    static let canvas = MarkCanvas()
    public static let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1)
    /// What an answer should not cover, in global display points with the origin at the top left of the main display.
    public static var taken: [CGRect] { canvas.taken }
    public static func clear() { canvas.clear() }
}

/// Draws the marks. Takes no clicks, is in no picture the model gets, and changes nothing in the app below.
@MainActor final class MarkCanvas {
    private final class Flipped: NSView { override var isFlipped: Bool { true } }
    let panel: NSPanel
    private let view = Flipped()
    private(set) var count = 0
    private var labels: [CGRect] = [], marked: [CGRect] = []
    var taken: [CGRect] { labels + marked }
    private var watches: [Any] = [], appWatch: NSObjectProtocol?, expiry: Task<Void, Never>?
    private let color = PointerHalo.color
    /// The user may read for a while, but nothing stays forever.
    static let longest = 120.0

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = ScreenMarks.level
        (panel.isOpaque, panel.backgroundColor, panel.hasShadow, panel.ignoresMouseEvents) = (false, .clear, false, true)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        (panel.hidesOnDeactivate, panel.isReleasedWhenClosed, panel.animationBehavior) = (false, false, .none)
        panel.setAccessibilityElement(false)
        view.wantsLayer = true
        panel.contentView = view
    }

    func draw(_ mark: Mark, isShown: Bool = true) {
        guard let main = NSScreen.screens.first, !mark.places.isEmpty else { return }
        if panel.frame != main.frame { panel.setFrame(main.frame, display: false) }
        let order = Double(count % 8) * 0.04
        // A box may go around half the screen. Its inside is free.
        if mark.style != .box { marked += mark.places }
        for place in mark.places { add(mark.style, place, after: order) }
        if !mark.text.isEmpty, let last = mark.places.last { label(mark.text, at: last, style: mark.style, after: order) }
        count += 1
        guard isShown else { return }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        watch()
    }

    // MARK: Shapes

    private func stroke(_ path: CGPath, width: CGFloat, after delay: Double, takes seconds: Double) {
        let layer = CAShapeLayer()
        (layer.path, layer.fillColor, layer.strokeColor, layer.lineWidth) = (path, nil, color.cgColor, width)
        (layer.lineCap, layer.lineJoin) = (.round, .round)
        (layer.shadowColor, layer.shadowOpacity, layer.shadowRadius, layer.shadowOffset) = (NSColor.black.cgColor, 0.35, 3, CGSize(width: 0, height: 1))
        animate(layer, "strokeEnd", from: 0, after: delay, takes: seconds)
        view.layer?.addSublayer(layer)
    }

    private func animate(_ layer: CALayer, _ key: String, from: Any, after delay: Double, takes seconds: Double) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let motion = CABasicAnimation(keyPath: key)
        (motion.fromValue, motion.duration, motion.beginTime, motion.fillMode) = (from, seconds, CACurrentMediaTime() + delay, .backwards)
        motion.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(motion, forKey: key)
    }

    private func add(_ style: Mark.Style, _ place: CGRect, after delay: Double) {
        switch style {
        case .highlight:
            // A pen that runs over the line.
            let pen = CAShapeLayer(), rect = place.insetBy(dx: -3, dy: -1), path = CGMutablePath()
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            (pen.path, pen.strokeColor, pen.lineWidth, pen.fillColor) = (path, NSColor(srgbRed: 1, green: 0.8, blue: 0.1, alpha: 0.42).cgColor, rect.height, nil)
            animate(pen, "strokeEnd", from: 0, after: delay, takes: 0.32)
            view.layer?.addSublayer(pen)
        case .circle:
            // Like by hand: a little open, and past its beginning.
            let rect = place.insetBy(dx: -max(10, place.width * 0.12), dy: -max(8, place.height * 0.22)), path = CGMutablePath()
            for step in 0...64 {
                let turn = -2.2 + Double(step) / 64 * (2 * .pi + 0.35), grow = 1 + Double(step) / 64 * 0.05
                let point = CGPoint(x: rect.midX + cos(turn) * rect.width / 2 * grow, y: rect.midY + sin(turn) * rect.height / 2 * grow)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            stroke(path, width: 3.5, after: delay, takes: 0.42)
        case .underline:
            let path = CGMutablePath(), y = place.maxY + 2
            path.move(to: CGPoint(x: place.minX - 2, y: y))
            path.addQuadCurve(to: CGPoint(x: place.maxX + 2, y: y - 0.5), control: CGPoint(x: place.midX, y: y + min(4, place.width / 40)))
            stroke(path, width: 3, after: delay, takes: 0.28)
        case .box:
            stroke(CGPath(roundedRect: place.insetBy(dx: -5, dy: -5), cornerWidth: 7, cornerHeight: 7, transform: nil), width: 3, after: delay, takes: 0.38)
        case .arrow:
            let (tail, tip) = arrow(to: place), path = CGMutablePath(), head = CGMutablePath()
            let dx = tip.x - tail.x, dy = tip.y - tail.y, bend = CGPoint(x: (tail.x + tip.x) / 2 - dy * 0.18, y: (tail.y + tip.y) / 2 + dx * 0.18)
            path.move(to: tail)
            path.addQuadCurve(to: tip, control: bend)
            stroke(path, width: 5, after: delay, takes: 0.26)
            let angle = atan2(tip.y - bend.y, tip.x - bend.x)
            for side in [2.55, -2.55] {
                head.move(to: tip)
                head.addLine(to: CGPoint(x: tip.x + cos(angle + side) * 20, y: tip.y + sin(angle + side) * 20))
            }
            stroke(head, width: 5, after: delay + 0.22, takes: 0.12)
        case .bubble: break
        }
    }

    /// From where there is most room, to the edge of the place.
    private func arrow(to place: CGRect) -> (tail: CGPoint, tip: CGPoint) {
        let size = panel.frame.size, center = CGPoint(x: place.midX, y: place.midY)
        let right: CGFloat = center.x < size.width / 2 ? 1 : -1, down: CGFloat = center.y < size.height / 2 ? 1 : -1
        let tip = CGPoint(x: center.x + right * min(place.width / 2, 30), y: center.y + down * (place.height / 2 + 6))
        return (CGPoint(x: tip.x + right * 80, y: tip.y + down * 95), tip)
    }

    // MARK: Words

    private func label(_ text: String, at place: CGRect, style: Mark.Style, after delay: Double) {
        let words = NSAttributedString(string: String(text.prefix(400)), attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor(white: 0.07, alpha: 1)])
        let fit = words.boundingRect(with: CGSize(width: 300, height: 600), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        let size = CGSize(width: ceil(fit.width) + 34, height: ceil(fit.height) + 26), screen = CGRect(origin: .zero, size: panel.frame.size).insetBy(dx: 16, dy: 16)
        var spots: [CGPoint]
        if style == .arrow {
            let tail = arrow(to: place).tail, isRight = tail.x > place.midX, isBelow = tail.y > place.midY
            spots = [CGPoint(x: isRight ? tail.x - 20 : tail.x + 20 - size.width, y: isBelow ? tail.y + 14 : tail.y - 14 - size.height)]
        } else {
            spots = [CGPoint(x: place.midX - size.width / 2, y: place.maxY + 34), CGPoint(x: place.midX - size.width / 2, y: place.minY - 34 - size.height),
                     CGPoint(x: place.maxX + 36, y: place.midY - size.height / 2), CGPoint(x: place.minX - 36 - size.width, y: place.midY - size.height / 2)]
        }
        func inside(_ spot: CGPoint) -> CGRect {
            CGRect(x: min(max(spot.x, screen.minX), screen.maxX - size.width), y: min(max(spot.y, screen.minY), screen.maxY - size.height), width: size.width, height: size.height)
        }
        // Where it is on the screen and covers neither what it is about nor another one.
        let taken = labels + [place]
        var rect = inside(spots[0])
        if let free = spots.map(inside).first(where: { spot in !taken.contains { $0.intersects(spot) } }) { rect = free }
        while labels.contains(where: { $0.intersects(rect) }), rect.maxY + 8 < screen.maxY { rect.origin.y += 8 }
        labels.append(rect)

        let own = CGRect(origin: .zero, size: size), bubble = CAShapeLayer(), letters = CATextLayer()
        (bubble.frame, bubble.path, bubble.fillColor) = (rect, Cloud.path(around: own), NSColor(srgbRed: 0.98, green: 0.985, blue: 1, alpha: 1).cgColor)
        (bubble.shadowColor, bubble.shadowOpacity, bubble.shadowRadius, bubble.shadowOffset) = (NSColor.black.cgColor, 0.38, 9, CGSize(width: 0, height: 3))
        letters.frame = CGRect(x: 17, y: 13, width: size.width - 34 + 2, height: size.height - 26)
        (letters.string, letters.isWrapped, letters.contentsScale) = (words, true, NSScreen.screens.first?.backingScaleFactor ?? 2)
        bubble.addSublayer(letters)
        // The arrow already leads there; everything else gets a trail of small puffs.
        if style != .arrow {
            // From the outside of the circle, not from its middle.
            let around = style == .circle ? place.insetBy(dx: -max(10, place.width * 0.12), dy: -max(8, place.height * 0.22) - 3) : place
            let edge = CGPoint(x: min(max(rect.midX, around.minX), around.maxX), y: min(max(rect.midY, around.minY), around.maxY))
            for (index, puff) in Cloud.trail(from: edge, to: rect).enumerated() {
                let dot = CAShapeLayer()
                dot.frame = CGRect(x: puff.center.x - puff.radius, y: puff.center.y - puff.radius, width: puff.radius * 2, height: puff.radius * 2)
                (dot.path, dot.fillColor) = (CGPath(ellipseIn: dot.bounds, transform: nil), bubble.fillColor)
                (dot.shadowColor, dot.shadowOpacity, dot.shadowRadius, dot.shadowOffset) = (NSColor.black.cgColor, 0.38, 4, CGSize(width: 0, height: 1))
                pop(dot, after: delay + 0.1 + Double(index) * 0.05)
                view.layer?.addSublayer(dot)
            }
        }
        pop(bubble, after: delay + 0.22)
        view.layer?.addSublayer(bubble)
    }

    private func pop(_ layer: CALayer, after delay: Double) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let motion = CAKeyframeAnimation(keyPath: "transform.scale"), steps = 36
        motion.values = (0...steps).map { max(0.01, Cloud.spring(Double($0) / Double(steps) * 0.6)) }
        (motion.duration, motion.beginTime, motion.fillMode, motion.calculationMode) = (0.6, CACurrentMediaTime() + delay, .backwards, .linear)
        layer.add(motion, forKey: "pop")
    }

    // MARK: Going away

    /// What is marked is somewhere else once the user scrolls, clicks or changes the app.
    private func watch() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: UInt64(Self.longest * 1e9))) != nil else { return }
            self?.clear()
        }
        guard watches.isEmpty else { return }
        if let mouse = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in
            // Other keys may be a note the user takes while they read.
            if event.type != .keyDown || event.keyCode == 53 { MainActor.assumeIsolated { self?.clear() } }
        }) { watches.append(mouse) }
        appWatch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
    }

    func clear() {
        guard count > 0 else { return }
        (count, labels, marked) = (0, [], [])
        expiry?.cancel()
        watches.forEach(NSEvent.removeMonitor)
        watches = []
        if let appWatch { NSWorkspace.shared.notificationCenter.removeObserver(appWatch) }
        appWatch = nil
        let old = view.layer?.sublayers ?? []
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        CATransaction.setCompletionBlock { [weak self] in MainActor.assumeIsolated {
            old.forEach { $0.removeFromSuperlayer() }
            if self?.count == 0 { self?.panel.orderOut(nil) }
        } }
        old.forEach { $0.opacity = 0 }
        CATransaction.commit()
    }
}
