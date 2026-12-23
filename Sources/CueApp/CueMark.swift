import AppKit
import SwiftUI

/// What the mark on the capsule is doing.
enum CueMood: Equatable {
    case starting
    /// The logo, with nothing going on: setup and the app icon.
    case resting
    case listening
    case thinking
    case speaking
}

/// The Cue mark: a pointer with two sound waves behind it. The pointer never moves, only what follows it does,
/// so the state reads at capsule size without pulling the eye. Only what moves is orange.
struct CueMark: View {
    let mood: CueMood
    var size: CGFloat = 24
    /// Nothing is going on, so the mark holds still and the Mac can sleep between frames.
    var isStill = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The square everything below is drawn in.
    static let side: CGFloat = 176
    static let framesPerSecond: Double = 30

    var body: some View {
        let isStill = mood == .resting || isStill || reduceMotion
        // One view for every mood. Two would fade into each other, each in its own place, while the island moves.
        TimelineView(.animation(minimumInterval: 1 / Self.framesPerSecond, paused: isStill)) { timeline in
            canvas(time: isStill ? nil : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3_600))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func canvas(time: Double?) -> some View {
        Canvas { context, canvasSize in
            let scale = min(canvasSize.width, canvasSize.height) / Self.side
            context.scaleBy(x: scale, y: scale)
            let ink = GraphicsContext.Shading.color(Theme.text), signal = GraphicsContext.Shading.color(Theme.signal)

            var pointer = context
            if mood == .starting { pointer.opacity = Self.breath(time) }
            pointer.fill(Self.pointer, with: ink)

            switch mood {
            case .starting:
                break
            case .resting, .listening, .speaking:
                for wave in 0..<2 {
                    var layer = context
                    layer.opacity = mood == .resting ? 1 : Self.waveOpacity(wave, time: time, outward: mood == .speaking)
                    layer.stroke(Self.wave(wave), with: signal, style: StrokeStyle(lineWidth: Self.waveWidth, lineCap: .round))
                }
            case .thinking:
                for dot in 0..<3 {
                    var layer = context
                    layer.opacity = Self.dotOpacity(dot, time: time)
                    layer.fill(Self.dot(dot), with: signal)
                }
            }
        }
    }

    // MARK: - Shape

    static let waveWidth: CGFloat = 14
    private static let center = CGPoint(x: 66, y: 66)
    private static let waveRadii: [CGFloat] = [62, 90]

    static let pointer: Path = {
        let corners = [CGPoint(x: 20, y: 20), CGPoint(x: 126, y: 60), CGPoint(x: 80, y: 80), CGPoint(x: 60, y: 126)]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: (corners[3].x + corners[0].x) / 2, y: (corners[3].y + corners[0].y) / 2))
        for (index, radius) in [CGFloat(10), 7, 5, 7].enumerated() {
            path.addArc(tangent1End: corners[index], tangent2End: corners[(index + 1) % 4], radius: radius)
        }
        path.closeSubpath()
        return Path(path)
    }()

    static func wave(_ index: Int) -> Path {
        var path = Path()
        path.addArc(center: center, radius: waveRadii[index], startAngle: .degrees(17), endAngle: .degrees(73), clockwise: false)
        return path
    }

    private static func dot(_ index: Int) -> Path {
        let angle = (17 + 28 * Double(index)) * .pi / 180, radius = 74.0, half: CGFloat = 10
        return Path(ellipseIn: CGRect(x: center.x + radius * cos(angle) - half, y: center.y + radius * sin(angle) - half, width: 2 * half, height: 2 * half))
    }

    // MARK: - Motion

    /// Sound comes in while listening and goes out while speaking.
    static func waveOpacity(_ index: Int, time: Double?, outward: Bool) -> Double {
        guard let time else { return 1 }
        let lag = Double(outward ? index : 1 - index) * 0.25
        return 0.35 + 0.65 * pulse(time / (outward ? 0.9 : 1.6) - lag)
    }

    static func dotOpacity(_ index: Int, time: Double?) -> Double {
        guard let time else { return 1 }
        return 0.25 + 0.75 * pulse(time / 1.1 - Double(index) / 3)
    }

    private static func breath(_ time: Double?) -> Double {
        guard let time else { return 1 }
        return 0.45 + 0.55 * pulse(time / 1.4)
    }

    /// 0...1 and back once per turn.
    private static func pulse(_ turns: Double) -> Double { 0.5 + 0.5 * cos(2 * .pi * turns) }
}

extension CueMark {
    /// The mark for the menu bar, as a template so macOS tints it for the bar.
    static func menuBarImage(side: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let scale = rect.width / Self.side
            context.scaleBy(x: scale, y: scale)
            context.setFillColor(NSColor.black.cgColor)
            context.setStrokeColor(NSColor.black.cgColor)
            context.addPath(pointer.cgPath)
            context.fillPath()
            context.setLineWidth(waveWidth)
            context.setLineCap(.round)
            for index in 0..<2 {
                context.addPath(wave(index).cgPath)
                context.strokePath()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Cue"
        return image
    }
}
