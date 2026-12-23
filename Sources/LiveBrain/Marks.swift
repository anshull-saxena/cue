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
    /// What belongs to an answer. What was drawn freely stays.
    public static func clearHints() { canvas.clear(onlyHints: true) }
}

/// Draws the marks. Takes no clicks, is in no picture the model gets, and changes nothing in the app below.
@MainActor final class MarkCanvas {
    private final class Flipped: NSView { override var isFlipped: Bool { true } }
    let panel: NSPanel
    private let view = Flipped()
    private(set) var count = 0, sketches = 0
    /// Free drawings and marks go at different times.
    private let hints = CALayer(), free = CALayer()
    /// When the pen is done with what it draws now: strokes come one after the other.
    private var penIsFree = 0.0
    private var labels: [CGRect] = [], marked: [CGRect] = []
    var taken: [CGRect] { labels + marked }
    private var watches: [Any] = [], appWatch: NSObjectProtocol?, expiry: Task<Void, Never>?
    private let color = PointerHalo.color
    /// The user may read for a while, but nothing stays forever.
    static let longest = 120.0, longestSketch = 900.0

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = ScreenMarks.level
        (panel.isOpaque, panel.backgroundColor, panel.hasShadow, panel.ignoresMouseEvents) = (false, .clear, false, true)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        (panel.hidesOnDeactivate, panel.isReleasedWhenClosed, panel.animationBehavior) = (false, false, .none)
        panel.setAccessibilityElement(false)
        view.wantsLayer = true
        panel.contentView = view
        view.layer?.addSublayer(free)
        view.layer?.addSublayer(hints)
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
        if isShown { show() }
    }

    private func show() {
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        watch()
    }

    // MARK: Free drawing

    func draw(_ sketch: Sketch, isShown: Bool = true) {
        guard let main = NSScreen.screens.first else { return }
        if panel.frame != main.frame { panel.setFrame(main.frame, display: false) }
        let now = CACurrentMediaTime(), color = sketch.color.cgColor
        var wait = max(0, penIsFree - now)
        // A long drawing gets a quicker pen, so that nobody waits for it.
        let hurry = wait > 1.6 ? 0.25 : 1.0
        func pen(_ path: CGPath, width: CGFloat, filled: Bool, seconds: Double, in parent: CALayer? = nil) {
            let layer = CAShapeLayer()
            (layer.path, layer.strokeColor, layer.lineWidth, layer.lineCap, layer.lineJoin) = (path, color, width, .round, .round)
            layer.fillColor = filled ? color : nil
            (layer.shadowColor, layer.shadowOpacity, layer.shadowRadius, layer.shadowOffset) = (NSColor.black.cgColor, 0.3, 2.5, CGSize(width: 0, height: 1))
            animate(layer, "strokeEnd", from: 0, after: wait, takes: seconds)
            if filled { animate(layer, "fillColor", from: NSColor.clear.cgColor, after: wait + seconds * 0.7, takes: 0.25) }
            (parent ?? free).addSublayer(layer)
        }
        switch sketch.content {
        case .path(let moves, let width, let filled):
            let path = Sketch.path(moves), box = path.boundingBoxOfPath, seconds = min(0.8, max(0.15, (box.width + box.height) / 1500)) * hurry
            pen(path, width: width, filled: filled, seconds: seconds)
            wait += seconds * 0.8
        case .stamp(let what, let spots):
            for spot in spots {
                let layer: CALayer, box = CGRect(x: spot.center.x - spot.size / 2, y: spot.center.y - spot.size / 2, width: spot.size, height: spot.size)
                if Sketch.shapes.contains(what) {
                    let (path, isFilled) = Sketch.shape(what, size: spot.size)
                    var toBox = CGAffineTransform(translationX: spot.size / 2, y: spot.size / 2)
                    let centered = path.copy(using: &toBox) ?? path
                    layer = CALayer()
                    layer.frame = box
                    if isFilled {
                        let shape = CAShapeLayer()
                        (shape.path, shape.fillColor, shape.shadowColor, shape.shadowOpacity, shape.shadowRadius, shape.shadowOffset) = (centered, color, NSColor.black.cgColor, 0.3, 3, CGSize(width: 0, height: 1))
                        layer.addSublayer(shape)
                        pop(layer, after: wait)
                    } else { pen(centered, width: max(4, spot.size * 0.1), filled: false, seconds: 0.3 * hurry, in: layer) }
                } else {
                    let text = CATextLayer()
                    (text.string, text.contentsScale) = (NSAttributedString(string: what, attributes: [.font: NSFont.systemFont(ofSize: spot.size * 0.82)]), scale)
                    (text.frame, text.alignmentMode) = (box.insetBy(dx: -spot.size * 0.15, dy: 0), .center)
                    layer = text
                    pop(layer, after: wait)
                }
                free.addSublayer(layer)
                wait += 0.07 * hurry
            }
        case .words(let text, let at, let size):
            let font = NSFont(name: "ChalkboardSE-Bold", size: size * 0.86) ?? .systemFont(ofSize: size * 0.86, weight: .bold)
            // Readable on anything: an edge of the opposite lightness.
            let words = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color) ?? .orange])
            let fit = words.boundingRect(with: CGSize(width: max(80, main.frame.width - at.x - 12), height: main.frame.height), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
            let layer = CALayer(), rim = CATextLayer(), letters = CATextLayer(), edge = sketch.color.light > 0.6 ? NSColor(white: 0.07, alpha: 1) : .white
            layer.frame = CGRect(x: at.x, y: at.y - size * 0.15, width: ceil(fit.width) + 4, height: ceil(fit.height) + 4)
            let thick = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: edge, .strokeColor: edge, .strokeWidth: 30])
            for (part, string) in [(rim, thick), (letters, words)] {
                (part.string, part.isWrapped, part.contentsScale, part.frame, part.masksToBounds) = (string, true, scale, layer.bounds, false)
                layer.addSublayer(part)
            }
            (rim.shadowColor, rim.shadowOpacity, rim.shadowRadius, rim.shadowOffset) = (NSColor.black.cgColor, 0.25, 3, CGSize(width: 0, height: 1))
            wipe(layer, after: wait, takes: min(0.6, 0.12 + Double(text.count) * 0.02) * hurry)
            free.addSublayer(layer)
            wait += 0.12 * hurry
        }
        penIsFree = now + wait
        sketches += 1
        if isShown { show() }
    }

    /// Other words over the ones on the page, as if a marker ran along and left them behind.
    func cover(_ patch: Patch, isShown: Bool = true) {
        guard let main = NSScreen.screens.first else { return }
        if panel.frame != main.frame { panel.setFrame(main.frame, display: false) }
        let place = patch.place.insetBy(dx: -4, dy: -2), room = CGSize(width: place.width - 6, height: place.height)
        let (font, height) = Patch.fit(patch.text, in: room, line: patch.line)
        let paper = CALayer(), words = CATextLayer(), glow = CALayer()
        // Higher than what it covers: half of that goes above it, so that the words stay on their line.
        let up = min(patch.line * 0.3, (height - place.height) / 2)
        paper.frame = CGRect(x: place.minX, y: place.minY - max(0, up), width: place.width, height: height + 2)
        (paper.backgroundColor, paper.cornerRadius) = (patch.paper.cgColor, 3)
        let style = NSMutableParagraphStyle()
        style.baseWritingDirection = .natural
        style.alignment = .natural
        words.string = NSAttributedString(string: patch.text, attributes: [.font: font, .foregroundColor: NSColor(cgColor: patch.ink.cgColor) ?? .black, .paragraphStyle: style])
        (words.isWrapped, words.contentsScale, words.alignmentMode) = (true, scale, .natural)
        words.frame = CGRect(x: 4, y: 1, width: room.width + 2, height: height)
        // A moment of highlighter, so that it is seen that something is new here.
        (glow.frame, glow.backgroundColor, glow.opacity, glow.cornerRadius) = (paper.bounds, NSColor(srgbRed: 1, green: 0.8, blue: 0.1, alpha: 0.5).cgColor, 0, 3)
        let after = Double(count % 40) * 0.05
        animate(glow, "opacity", from: 1, after: after + 0.15, takes: 0.9)
        paper.addSublayer(words)
        paper.addSublayer(glow)
        wipe(paper, after: after, takes: 0.3)
        hints.addSublayer(paper)
        count += 1
        if isShown { show() }
    }

    private var scale: CGFloat { NSScreen.screens.first?.backingScaleFactor ?? 2 }

    /// From left to right.
    private func wipe(_ layer: CALayer, after delay: Double, takes seconds: Double) {
        let mask = CAShapeLayer(), path = CGMutablePath(), box = layer.bounds.insetBy(dx: -6, dy: -6)
        path.move(to: CGPoint(x: box.minX, y: box.midY))
        path.addLine(to: CGPoint(x: box.maxX, y: box.midY))
        (mask.path, mask.strokeColor, mask.lineWidth, mask.fillColor) = (path, NSColor.black.cgColor, box.height, nil)
        animate(mask, "strokeEnd", from: 0, after: delay, takes: seconds)
        layer.mask = mask
    }

    // MARK: Shapes

    private func stroke(_ path: CGPath, width: CGFloat, after delay: Double, takes seconds: Double) {
        let layer = CAShapeLayer()
        (layer.path, layer.fillColor, layer.strokeColor, layer.lineWidth) = (path, nil, color.cgColor, width)
        (layer.lineCap, layer.lineJoin) = (.round, .round)
        (layer.shadowColor, layer.shadowOpacity, layer.shadowRadius, layer.shadowOffset) = (NSColor.black.cgColor, 0.35, 3, CGSize(width: 0, height: 1))
        animate(layer, "strokeEnd", from: 0, after: delay, takes: seconds)
        hints.addSublayer(layer)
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
            hints.addSublayer(pen)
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
                hints.addSublayer(dot)
            }
        }
        pop(bubble, after: delay + 0.22)
        hints.addSublayer(bubble)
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
            guard (try? await Task.sleep(nanoseconds: UInt64((self?.sketches ?? 0 > 0 ? Self.longestSketch : Self.longest) * 1e9))) != nil else { return }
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

    /// `onlyHints` leaves what was drawn freely, for a game or a picture that goes on.
    func clear(onlyHints: Bool = false) {
        guard count > 0 || (!onlyHints && sketches > 0) else { return }
        var old = hints.sublayers ?? []
        (count, labels, marked) = (0, [], [])
        if !onlyHints {
            old += free.sublayers ?? []
            (sketches, penIsFree) = (0, 0)
        }
        if sketches == 0 {
            expiry?.cancel()
            watches.forEach(NSEvent.removeMonitor)
            watches = []
            if let appWatch { NSWorkspace.shared.notificationCenter.removeObserver(appWatch) }
            appWatch = nil
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        CATransaction.setCompletionBlock { [weak self] in MainActor.assumeIsolated {
            old.forEach { $0.removeFromSuperlayer() }
            if self?.count == 0, self?.sketches == 0 { self?.panel.orderOut(nil) }
        } }
        old.forEach { $0.opacity = 0 }
        CATransaction.commit()
    }
}
