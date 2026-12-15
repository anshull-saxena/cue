import CoreGraphics
import Foundation

public func labNow() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

public struct FrameGeometry: Sendable, Equatable {
    public let origin: CGPoint
    public let screenSize: CGSize

    public init(origin: CGPoint, screenSize: CGSize) {
        self.origin = origin
        self.screenSize = screenSize
    }
}

/// Packed BGRA pixels in row-major order, starting at the upper left.
public struct Frame: Sendable {
    public let id: Int
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    public let capturedAt: TimeInterval
    public let geometry: FrameGeometry

    public init(id: Int, width: Int, height: Int, pixels: [UInt8], capturedAt: TimeInterval,
                geometry: FrameGeometry? = nil) {
        self.id = id
        self.width = width
        self.height = height
        self.pixels = pixels
        self.capturedAt = capturedAt
        self.geometry = geometry ?? FrameGeometry(origin: .zero, screenSize: CGSize(width: width, height: height))
    }

    public var isValid: Bool {
        width > 0 && height > 0 && width <= Int.max / 4 / height && pixels.count == width * height * 4
            && capturedAt.isFinite && geometry.origin.x.isFinite && geometry.origin.y.isFinite
            && geometry.screenSize.width.isFinite && geometry.screenSize.width > 0
            && geometry.screenSize.height.isFinite && geometry.screenSize.height > 0
    }

    public func contains(_ point: CGPoint) -> Bool {
        point.x >= 0 && point.y >= 0 && point.x < CGFloat(width) && point.y < CGFloat(height)
    }

    public func screenPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: geometry.origin.x + (point.x + 0.5) * geometry.screenSize.width / CGFloat(width),
                y: geometry.origin.y + (point.y + 0.5) * geometry.screenSize.height / CGFloat(height))
    }

    public func cgImage() -> CGImage? {
        guard isValid, let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: [.byteOrder32Little, alpha], provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
