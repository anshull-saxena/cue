import AppKit
import SwiftUI
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// The answer bubble: where it goes, and that it says the whole answer. No window reaches the screen.
@MainActor final class AnswerBubbleTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let body = CGSize(width: BubbleLayout.width, height: 200)

    func testSitsRightOfThePointWhenThereIsRoom() throws {
        let place = BubbleLayout.place(body, pointingAt: CGPoint(x: 300, y: 500), in: screen)
        XCTAssertEqual(place.tail, .left)
        XCTAssertEqual(place.frame.minX, 300 + BubbleLayout.gap - BubbleLayout.tail)
        XCTAssertEqual(place.frame.width, body.width + BubbleLayout.tail)
        // The tail meets the body at the point's height, measured from the top.
        XCTAssertEqual(place.offset, place.frame.maxY - 500)
        XCTAssertTrue(screen.contains(place.frame))
    }

    func testGoesLeftNearTheRightEdge() {
        let place = BubbleLayout.place(body, pointingAt: CGPoint(x: 1300, y: 500), in: screen)
        XCTAssertEqual(place.tail, .right)
        XCTAssertEqual(place.frame.maxX, 1300 - BubbleLayout.gap + BubbleLayout.tail)
        XCTAssertTrue(screen.contains(place.frame))
    }

    func testGoesBelowOrAboveWhenNeitherSideHasRoom() {
        let narrow = CGRect(x: 0, y: 0, width: 600, height: 875)
        let high = BubbleLayout.place(body, pointingAt: CGPoint(x: 300, y: 700), in: narrow)
        XCTAssertEqual(high.tail, .top, "Below the point, tail on top")
        XCTAssertLessThan(high.frame.maxY, 700)
        let low = BubbleLayout.place(body, pointingAt: CGPoint(x: 300, y: 100), in: narrow)
        XCTAssertEqual(low.tail, .bottom, "Above the point, tail underneath")
        XCTAssertGreaterThan(low.frame.minY, 100)
        XCTAssertEqual(low.offset, 300 - low.frame.minX)
    }

    func testStaysOnScreenWithoutATailWhenNothingFits() {
        let tiny = CGRect(x: 0, y: 0, width: 500, height: 260)
        let place = BubbleLayout.place(body, pointingAt: CGPoint(x: 250, y: 130), in: tiny)
        XCTAssertNil(place.tail)
        XCTAssertTrue(tiny.insetBy(dx: BubbleLayout.margin, dy: BubbleLayout.margin).contains(place.frame))
    }

    func testTheTailNeverLeavesTheBody() {
        // A point near the top of the screen: the body is pushed down, the tail still starts inside the side.
        let place = BubbleLayout.place(body, pointingAt: CGPoint(x: 300, y: 870), in: screen)
        XCTAssertEqual(place.tail, .left)
        XCTAssertEqual(place.offset, BubbleLayout.tailInset)
    }

    func testWithoutAPointItGoesUnderTheCapsule() {
        let capsule = CGRect(x: 530, y: 800, width: 380, height: 60)
        let place = BubbleLayout.place(body, below: capsule, in: screen)
        XCTAssertNil(place.tail)
        XCTAssertEqual(place.frame.midX, capsule.midX)
        XCTAssertLessThan(place.frame.maxY, capsule.minY)
    }

    func testBrainPointsAreFlippedIntoAppKit() {
        XCTAssertEqual(BubbleLayout.appKitPoint(CGPoint(x: 100, y: 75), mainHeight: 900), CGPoint(x: 100, y: 825))
    }

    func testTheCapsuleRemembersWhereTheAnswerPoints() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 1, note: "Summarize this page"))
        hud.apply(LabEvent(.answered, run: 1, note: "A summary.", point: CGPoint(x: 640, y: 300)))
        XCTAssertEqual(hud.anchor, CGPoint(x: 640, y: 300))
        hud.apply(LabEvent(.instruction, run: 2, note: "Open the File menu"))
        XCTAssertNil(hud.anchor, "A new task closes the bubble")
    }

    func testMarkdownIsStyledAndPlainTextKept() {
        XCTAssertEqual(String(AnswerBubbleView.styled("**Founded** in 1987.\nSecond line").characters), "Founded in 1987.\nSecond line")
        XCTAssertEqual(String(AnswerBubbleView.styled("a [b").characters), "a [b")
    }

    func testDrawsEveryTailAndALongAnswerScrolls() throws {
        let long = (1...30).map { "Line \($0) of a long summary about the Harbor Lantern Festival." }.joined(separator: "\n")
        for (name, tail) in [("left", BubbleLayout.Side.left), ("top", .top), ("none", nil)] as [(String, BubbleLayout.Side?)] {
            for dark in [false, true] {
                let bubble = BubbleModel()
                bubble.text = name == "none" ? long : "**The Harbor Lantern Festival** began in 1987 and drew 41,000 visitors last year."
                (bubble.tail, bubble.offset) = (tail, 40)
                let size = try render(AnswerBubbleView(bubble: bubble, copy: {}, close: {}), dark: dark, name: "answer-bubble-\(name)-\(dark)")
                let expected = BubbleLayout.width + (tail == .left ? BubbleLayout.tail : 0)
                XCTAssertEqual(size.width, expected, accuracy: 0.5)
                if name == "none" { XCTAssertLessThan(size.height, BubbleLayout.maxTextHeight + 80, "A long answer scrolls inside") }
            }
        }
    }
}
