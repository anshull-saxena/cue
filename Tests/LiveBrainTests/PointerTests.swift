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

    /// The real reader on a page made here. `CUE_MARKS=file.png` writes what the drawings look like on it.
    func testWordsAreFoundAndMarkedOnTheirVeryLine() async throws {
        let size = CGSize(width: 1280, height: 831), image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        func text(_ x: CGFloat, _ y: CGFloat, _ words: String, _ font: CGFloat = 19) {
            (words as NSString).draw(at: NSPoint(x: x, y: size.height - y - font), withAttributes: [.font: NSFont(name: "Georgia", size: font)!, .foregroundColor: NSColor.black])
        }
        text(140, 90, "The Habit Loop", 34)
        for (row, line) in ["Every habit begins with a cue, a signal that tells the brain to start.", "Then comes the routine, which is the behaviour itself, and at last",
                            "the reward, which helps the brain decide if this loop is worth remembering.", "Over time the loop becomes more and more automatic."].enumerated() {
            text(140, 170 + CGFloat(row) * 38, line)
        }
        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect: NSRect(x: 980, y: 831 - 620, width: 150, height: 44), xRadius: 8, yRadius: 8).fill()
        ("Continue" as NSString).draw(at: NSPoint(x: 1018, y: 831 - 610), withAttributes: [.font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor.white])
        image.unlockFocus()
        let rep = try XCTUnwrap(NSBitmapImageRep(data: image.tiffRepresentation!)), jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
        let frame = LiveFrame(id: 1, jpeg: jpeg, geometry: LiveGeometry(display: CGRect(origin: .zero, size: size), pixels: size), capturedAt: 1)
        let lines = await TextFinder.lines(in: frame)
        guard !lines.isEmpty else { throw XCTSkip("no text recognition on this machine") }

        let one = TextFinder.find("begins with a cue", in: lines), two = TextFinder.find("at last the reward, which helps", in: lines)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].midY, 181, accuracy: 9)
        XCTAssertGreaterThan(one[0].minX, 220)
        XCTAssertEqual(two.count, 2, "one place for each line")
        XCTAssertEqual(TextFinder.find("something that is not there at all", in: lines), [])

        guard let file = ProcessInfo.processInfo.environment["CUE_MARKS"] else { return }
        let canvas = MarkCanvas(), main = try XCTUnwrap(NSScreen.screens.first).frame, scale = main.width / size.width
        func onScreen(_ rect: CGRect) -> CGRect { rect.applying(CGAffineTransform(scaleX: scale, y: scale)) }
        canvas.draw(Mark(style: .highlight, places: one.map(onScreen)), isShown: false)
        canvas.draw(Mark(style: .underline, places: two.map(onScreen)), isShown: false)
        canvas.draw(Mark(style: .circle, places: TextFinder.find("more automatic", in: lines).map(onScreen), text: "The key point: it stops needing thought"), isShown: false)
        canvas.draw(Mark(style: .arrow, places: [onScreen(CGRect(x: 980, y: 576, width: 150, height: 44))], text: "Click this button"), isShown: false)
        canvas.draw(Mark(style: .box, places: TextFinder.find("The Habit Loop", in: lines).map(onScreen)), isShown: false)
        let layer = try XCTUnwrap(canvas.panel.contentView?.layer), context = try XCTUnwrap(CGContext(data: nil, width: Int(main.width), height: Int(main.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(rep.cgImage!, in: CGRect(x: 0, y: main.height - size.height * scale, width: main.width, height: size.height * scale))
        layer.layoutIfNeeded()
        context.translateBy(x: 0, y: main.height)
        context.scaleBy(x: 1, y: -1)
        layer.render(in: context)
        try NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: file))
    }
}
