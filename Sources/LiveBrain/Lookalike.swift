import CoreGraphics

/// A thing of one color on the screen, such as a target in a game, and where another one that looks the same is now.
/// Looks only at pixels already in memory. One that cannot be told apart from its surroundings has no lookalike.
struct Lookalike: Sendable {
    /// The colored part around a point: its bounds in image pixels, and how many pixels of the color it has.
    struct Shape: Equatable, Sendable {
        var bounds: CGRect, area: Int
        var center: CGPoint { CGPoint(x: bounds.midX.rounded(.down), y: bounds.midY.rounded(.down)) }
    }

    static let tolerance = 20, smallest = 8.0, largestPart = 16
    let shape: Shape
    private let color: (Int, Int, Int)

    /// Nil when what is there is tiny, or runs into a good part of the screen, as a plain background does.
    init?(in frame: LiveFrame, at pixel: CGPoint) {
        guard Self.isReadable(frame), pixel.x >= 0, pixel.y >= 0, Int(pixel.x) < frame.width, Int(pixel.y) < frame.height else { return nil }
        var visited = [Bool](repeating: false, count: frame.width * frame.height)
        let start = Int(pixel.y) * frame.width + Int(pixel.x), at = start * 4
        let color = (Int(frame.pixels[at]), Int(frame.pixels[at + 1]), Int(frame.pixels[at + 2]))
        let shape = frame.pixels.withUnsafeBufferPointer { Self.fill($0, frame.width, frame.height, from: start, color, &visited) }
        guard shape.bounds.width >= Self.smallest, shape.bounds.height >= Self.smallest,
              shape.area < frame.width * frame.height / Self.largestPart else { return nil }
        (self.shape, self.color) = (shape, color)
    }

    /// Every shape in the picture with this color and nearly this size.
    func places(in frame: LiveFrame) -> [Shape] {
        guard Self.isReadable(frame) else { return [] }
        var visited = [Bool](repeating: false, count: frame.width * frame.height), found: [Shape] = []
        // Close enough together that no shape of this size can lie between the points looked at.
        let step = max(2, Int(min(shape.bounds.width, shape.bounds.height)) / 3)
        frame.pixels.withUnsafeBufferPointer { pixels in
            for y in Swift.stride(from: 0, to: frame.height, by: step) {
                for x in Swift.stride(from: 0, to: frame.width, by: step) {
                    let index = y * frame.width + x
                    guard !visited[index], Self.isNear(pixels, index, color) else { continue }
                    let other = Self.fill(pixels, frame.width, frame.height, from: index, color, &visited)
                    if isLike(other) { found.append(other) }
                }
            }
        }
        return found
    }

    func isLike(_ other: Shape) -> Bool {
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= max(3, a * 0.12) }
        return near(shape.bounds.width, other.bounds.width) && near(shape.bounds.height, other.bounds.height)
            && abs(shape.area - other.area) <= max(12, shape.area / 5)
    }

    private static func isReadable(_ frame: LiveFrame) -> Bool {
        frame.width > 0 && frame.height > 0 && frame.pixels.count == frame.width * frame.height * 4
    }

    private static func isNear(_ pixels: UnsafeBufferPointer<UInt8>, _ index: Int, _ color: (Int, Int, Int)) -> Bool {
        let at = index * 4
        return abs(Int(pixels[at]) - color.0) <= tolerance && abs(Int(pixels[at + 1]) - color.1) <= tolerance
            && abs(Int(pixels[at + 2]) - color.2) <= tolerance
    }

    /// Everything of the color that is connected with `start`.
    private static func fill(_ pixels: UnsafeBufferPointer<UInt8>, _ width: Int, _ height: Int, from start: Int,
                             _ color: (Int, Int, Int), _ visited: inout [Bool]) -> Shape {
        var stack = [start], area = 0, left = start % width, right = left, top = start / width, bottom = top
        visited[start] = true
        while let index = stack.popLast() {
            let x = index % width, y = index / width
            area += 1
            (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y))
            func visit(_ next: Int) {
                guard !visited[next], isNear(pixels, next, color) else { return }
                visited[next] = true
                stack.append(next)
            }
            if x > 0 { visit(index - 1) }
            if x < width - 1 { visit(index + 1) }
            if y > 0 { visit(index - width) }
            if y < height - 1 { visit(index + width) }
        }
        return Shape(bounds: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1), area: area)
    }
}
