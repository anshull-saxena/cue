import AppKit
import XCTest
@testable import LiveBrain

@MainActor final class PointerTests: XCTestCase {
    func testAGlideStartsAndEndsWhereItShouldAndNeverTakesLong() {
        let glide = Glide(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 1300, y: 700))
        XCTAssertEqual(glide.point(at: 0), glide.from)
        XCTAssertEqual(glide.point(at: glide.seconds), glide.to)
        XCTAssertEqual(glide.point(at: 9), glide.to, "a late step is there already")
        XCTAssertEqual(glide.seconds, 0.2)
        var last = 0.0
        for step in 1...20 {
            let point = glide.point(at: glide.seconds * Double(step) / 20), way = hypot(point.x - 100, point.y - 100)
            XCTAssertGreaterThan(way, last, "it never turns back")
            last = way
        }
        XCTAssertEqual(Glide(from: .zero, to: CGPoint(x: 2, y: 1)).seconds, 0)
    }

    /// `CUE_HALO=file.png` writes what it looks like.
    func testTheLightTakesNoClicksAndIsAboveWhatIsChecked() throws {
        let halo = PointerHalo()
        XCTAssertTrue(halo.panel.ignoresMouseEvents)
        XCTAssertFalse(halo.panel.canBecomeKey)
        XCTAssertGreaterThanOrEqual(halo.panel.level.rawValue, Int(CGWindowLevelForKey(.cursorWindow)), "the window checks leave these levels out")
        guard let file = ProcessInfo.processInfo.environment["CUE_HALO"] else { return }
        let size = 288, view = try XCTUnwrap(halo.panel.contentView?.layer)
        halo.ring.opacity = 0.8
        let context = try XCTUnwrap(CGContext(data: nil, width: size * 2, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (index, gray) in [1.0, 0.12].enumerated() {
            context.saveGState()
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(CGRect(x: index * size, y: 0, width: size, height: size))
            context.translateBy(x: CGFloat(index * size), y: 0)
            context.scaleBy(x: 4, y: 4)
            view.render(in: context)
            context.restoreGState()
        }
        try NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: file))
    }
}
