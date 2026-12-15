import Foundation
import CoreGraphics

public enum FrameDiff {
    public static let pixelThreshold = 22

    public static func changedFraction(_ a: Frame, _ b: Frame, in rect: CGRect) -> Double {
        guard a.isValid, b.isValid, a.width == b.width, a.height == b.height,
              a.geometry == b.geometry else { return 1 }
        let area = rect.integral.intersection(CGRect(x: 0, y: 0, width: a.width, height: a.height))
        guard !area.isEmpty else { return 1 }
        return a.pixels.withUnsafeBufferPointer { old in
            b.pixels.withUnsafeBufferPointer { new in
                var count = 0
                let left = Int(area.minX), right = Int(area.maxX)
                for row in Int(area.minY)..<Int(area.maxY) {
                    var i = 4 * (row * a.width + left)
                    for _ in left..<right {
                        if abs(Int(old[i]) - Int(new[i])) > pixelThreshold ||
                            abs(Int(old[i+1]) - Int(new[i+1])) > pixelThreshold ||
                            abs(Int(old[i+2]) - Int(new[i+2])) > pixelThreshold { count += 1 }
                        i += 4
                    }
                }
                return Double(count) / (area.width * area.height)
            }
        }
    }

    public struct Tiles: Sendable, Equatable {
        public let total: Int
        public let rects: [CGRect]
        public var count: Int { rects.count }
    }

    public static func tiles(_ a: Frame, _ b: Frame, size: Int = 32) -> Tiles {
        guard size > 0, a.isValid, b.isValid else { return Tiles(total: 0, rects: []) }
        var total = 0
        var changed: [CGRect] = []
        for y in stride(from: 0, to: a.height, by: size) {
            for x in stride(from: 0, to: a.width, by: size) {
                let tile = CGRect(x: x, y: y, width: min(size, a.width - x), height: min(size, a.height - y))
                total += 1
                if changedFraction(a, b, in: tile) > 0.01 { changed.append(tile) }
            }
        }
        return Tiles(total: total, rects: changed)
    }
}

public struct StabilityWatcher: Sendable {
    public private(set) var sawChange = false
    private var last: Frame
    private var since: TimeInterval
    private let stableFor: TimeInterval
    private let minTiles: Int

    public init(baseline: Frame, requireChange: Bool = true, stableFor: TimeInterval = 0.35, minTiles: Int = 2) {
        last = baseline
        since = baseline.capturedAt
        sawChange = !requireChange
        self.stableFor = stableFor
        self.minTiles = minTiles
    }

    public mutating func feed(_ frame: Frame, at now: TimeInterval) -> Bool {
        if frame.id != last.id {
            let tiles = FrameDiff.tiles(last, frame)
            if tiles.total > 0 && tiles.count >= min(tiles.total, minTiles) {
                sawChange = true
                since = now
            }
            last = frame
        }
        return sawChange && now - since >= stableFor
    }
}
