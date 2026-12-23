import CoreGraphics
import Foundation

/// The cloud Cue speaks in: round puffs along the edge of the text, over a filled middle.
public enum Cloud {
    public struct Puff: Sendable {
        public let center: CGPoint, radius: CGFloat
        /// Its place in the row, 0 to 1, so that puffs grow and breathe one after the other.
        public let turn: Double
    }

    /// How far the puffs reach out over the text's own rectangle at most.
    public static let reach: CGFloat = 24

    /// The same rectangle always gives the same cloud.
    public static func puffs(around rect: CGRect) -> [Puff] {
        let base = min(24, max(14, rect.height * 0.28)), row = rect.insetBy(dx: base * 0.62, dy: base * 0.62)
        guard row.width > 0, row.height > 0 else { return [] }
        let length = 2 * (row.width + row.height), count = max(8, Int(length / (base * 1.55)))
        return (0..<count).map { index in
            let turn = Double(index) / Double(count)
            var way = CGFloat(turn) * length
            let center: CGPoint
            if way < row.width { center = CGPoint(x: row.minX + way, y: row.minY) } else {
                way -= row.width
                if way < row.height { center = CGPoint(x: row.maxX, y: row.minY + way) } else {
                    way -= row.height
                    if way < row.width { center = CGPoint(x: row.maxX - way, y: row.maxY) } else { center = CGPoint(x: row.minX, y: row.maxY - (way - row.width)) }
                }
            }
            // Uneven, like a cloud and not like a cog.
            let size = 1.12 + 0.2 * sin(Double(index) * 2.4) + 0.08 * sin(Double(index) * 5.1)
            return Puff(center: center, radius: base * CGFloat(size), turn: turn)
        }
    }

    /// `grown` is the size of a puff right now, 1 when it is at rest; `middle` that of the middle.
    public static func path(around rect: CGRect, middle: CGFloat = 1, grown: (Puff) -> CGFloat = { _ in 1 }) -> CGPath {
        let path = CGMutablePath(), core = rect.insetBy(dx: rect.width * (1 - middle) / 2 + 4 + 14 * (1 - middle), dy: rect.height * (1 - middle) / 2 + 4 + 14 * (1 - middle))
        if core.width > 0, core.height > 0 {
            let corner = min(14, core.width / 2, core.height / 2)
            path.addRoundedRect(in: core, cornerWidth: corner, cornerHeight: corner)
        }
        for puff in puffs(around: rect) {
            let radius = max(0, puff.radius * grown(puff))
            // They start in the middle and move out as it grows.
            let center = CGPoint(x: rect.midX + (puff.center.x - rect.midX) * middle, y: rect.midY + (puff.center.y - rect.midY) * middle)
            path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        }
        return path
    }

    /// The small puffs between what the cloud is about and the cloud, the smallest first.
    public static func trail(from point: CGPoint, to rect: CGRect) -> [Puff] {
        let edge = CGPoint(x: min(max(point.x, rect.minX), rect.maxX), y: min(max(point.y, rect.minY), rect.maxY))
        let way = hypot(edge.x - point.x, edge.y - point.y)
        guard way > 16 else { return [] }
        return [(0.12, 3.0), (0.36, 5.0), (0.66, 8.0)].map { at, radius in
            Puff(center: CGPoint(x: point.x + (edge.x - point.x) * at, y: point.y + (edge.y - point.y) * at), radius: min(radius, way / 4), turn: at)
        }
    }

    /// Up, a little too far, and back to 1.
    public static func spring(_ seconds: Double) -> CGFloat {
        seconds <= 0 ? 0 : seconds > 1.2 ? 1 : CGFloat(1 - exp(-8.5 * seconds) * cos(13 * seconds))
    }
}
