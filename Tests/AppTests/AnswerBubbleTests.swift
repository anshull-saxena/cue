import AppKit
import SwiftUI
import XCTest
import CueCore
@testable import CueApp
@testable import LiveBrain

/// The answer bubble: where it goes, and that it says the whole answer. No window reaches the screen.
@MainActor final class AnswerBubbleTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let card = CGSize(width: BubbleLayout.width, height: 120)

    func testSitsRightOfThePointWhenThereIsRoom() {
        let place = BubbleLayout.place(card, near: CGPoint(x: 300, y: 500), in: screen)
        XCTAssertEqual(place.card.minX, 300 + BubbleLayout.gap)
        XCTAssertEqual(place.card.midY, 500, "Level with the point")
        XCTAssertTrue(screen.contains(place.card))
    }

    func testGoesLeftNearTheRightEdge() {
        let place = BubbleLayout.place(card, near: CGPoint(x: 1300, y: 500), in: screen)
        XCTAssertEqual(place.card.maxX, 1300 - BubbleLayout.gap)
    }

    func testGoesBelowOrAboveWhenNeitherSideHasRoom() {
        let narrow = CGRect(x: 0, y: 0, width: 600, height: 875)
        let high = BubbleLayout.place(card, near: CGPoint(x: 300, y: 700), in: narrow)
        XCTAssertEqual(high.card.maxY, 700 - BubbleLayout.gap, "Below the point")
        let low = BubbleLayout.place(card, near: CGPoint(x: 300, y: 100), in: narrow)
        XCTAssertEqual(low.card.minY, 100 + BubbleLayout.gap, "Above the point")
    }

    func testStaysOnScreenWhenNothingFits() {
        let tiny = CGRect(x: 0, y: 0, width: 500, height: 200)
        let place = BubbleLayout.place(card, near: CGPoint(x: 250, y: 100), in: tiny)
        XCTAssertTrue(tiny.insetBy(dx: BubbleLayout.margin, dy: BubbleLayout.margin).contains(place.card))
    }

    func testTheWindowLeavesRoomForTheShadowAndTheCloseButton() {
        let place = BubbleLayout.place(card, near: CGPoint(x: 300, y: 500), in: screen)
        XCTAssertEqual(place.frame.minX, place.card.minX - BubbleLayout.insets.left)
        XCTAssertEqual(place.frame.maxY, place.card.maxY + BubbleLayout.insets.top)
        XCTAssertGreaterThan(BubbleLayout.insets.top, BubbleStyle.closeOffset, "The close button over the corner is not cut off")
        XCTAssertGreaterThan(BubbleLayout.insets.left, BubbleStyle.closeOffset)
    }

    func testWithoutAPointItGoesUnderTheCapsule() {
        let capsule = CGRect(x: 530, y: 800, width: 380, height: 60)
        let place = BubbleLayout.place(card, below: capsule, in: screen)
        XCTAssertEqual(place.card.midX, capsule.midX)
        XCTAssertLessThan(place.card.maxY, capsule.minY)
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

    func testBlankLinesPartParagraphsAndBoldIsSemibold() {
        XCTAssertEqual(AnswerCard.paragraphs("One\nstill one\n\nTwo\n\n\n"), ["One\nstill one", "Two"])
        let styled = AnswerCard.styled("Press **u** to undo.")
        XCTAssertEqual(String(styled.characters), "Press u to undo.")
        XCTAssertEqual(styled.runs.filter { $0.font != nil }.count, 1)
        XCTAssertEqual(String(AnswerCard.styled("a [b").characters), "a [b")
    }

    func testALongAnswerStopsGrowingAndScrolls() {
        let long = (1...40).map { "Line \($0) of a long summary." }.joined(separator: "\n")
        XCTAssertEqual(AnswerBubbleController.cardSize(long).height,
                       BubbleLayout.maxTextHeight + BubbleStyle.padding.top + BubbleStyle.padding.bottom)
        XCTAssertLessThan(AnswerBubbleController.cardSize("Short.").height, 80)
    }

    /// Drawn over a busy backdrop like the design's. CUE_RENDER_DIR keeps the pictures.
    func testDrawsInBothThemesWithTheCloseButtonOnlyOnHover() throws {
        let vim = "In Vim, press **u** to undo your last change and **Ctrl+R** to redo it.\n\n"
            + "To undo several changes at once, type a number first: **5u** undoes the last five."
        for (hovering, cost) in [(false, nil), (true, nil), (false, "About $0.018")] as [(Bool, String?)] {
            for dark in [false, true] {
                let bubble = BubbleModel()
                (bubble.text, bubble.hovering, bubble.cost) = (vim, hovering, cost)
                (bubble.width, bubble.tail) = (AnswerBubbleController.cardSize(vim).width, CGPoint(x: 10, y: 120))
                let view = ZStack {
                    Color(red: 220 / 255, green: 221 / 255, blue: 224 / 255)
                    HStack(spacing: 0) {
                        Color.white
                        Color(red: 47 / 255, green: 107 / 255, blue: 192 / 255)
                    }
                    AnswerBubbleView(bubble: bubble, copy: {}, close: {})
                }
                let size = try render(view, dark: dark, name: "answer-bubble-\(cost != nil ? "cost" : hovering ? "hover" : "rest")-\(dark ? "dark" : "light")")
                // The window is sized before the card is drawn, so both have to agree on the height.
                let card = AnswerBubbleController.cardSize(vim).height + (cost == nil ? 0 : BubbleStyle.footer)
                XCTAssertEqual(size.height, card + BubbleLayout.insets.top + BubbleLayout.insets.bottom, accuracy: 1)
                XCTAssertEqual(size.width, bubble.width + BubbleLayout.insets.left + BubbleLayout.insets.right, accuracy: 0.5)
            }
        }
    }

    func testItGoesWhereItCoversLeastOfWhatIsMarked() {
        let point = CGPoint(x: 600, y: 450), right = CGRect(x: 640, y: 380, width: 300, height: 100)
        let place = BubbleLayout.place(card, near: point, in: screen, avoiding: [right])
        XCTAssertEqual(place.card.maxX, point.x - BubbleLayout.gap, "The other side is free")
        XCTAssertFalse(place.card.intersects(right))
    }

    func testAShortAnswerGetsASmallCloud() {
        XCTAssertLessThan(AnswerBubbleController.cardSize("Yes, it is.").width, BubbleLayout.width / 2)
        XCTAssertEqual(AnswerBubbleController.cardSize(String(repeating: "A long answer goes on. ", count: 30)).width, BubbleLayout.width)
    }

    func testTheAnswerStandsOverTheMarks() {
        XCTAssertGreaterThan(ScreenMarks.level.rawValue, NSWindow.Level.statusBar.rawValue)
    }

    func testTheCloudGrowsOutOfItsTrail() throws {
        let card = CGRect(x: 58, y: 58, width: 300, height: 90)
        let whole = Cloud.path(around: card).boundingBox
        XCTAssertTrue(whole.contains(card), "the words stand on it")
        XCTAssertTrue(card.insetBy(dx: -Cloud.reach, dy: -Cloud.reach).contains(whole))
        XCTAssertEqual(Cloud.spring(0), 0)
        XCTAssertEqual(Cloud.spring(2), 1)
        XCTAssertTrue(Cloud.trail(from: CGPoint(x: 100, y: 100), to: card).isEmpty)

        let bubble = BubbleModel(), text = "The key point: a habit needs a cue, a routine and a reward."
        let size = AnswerBubbleController.cardSize(text)
        (bubble.text, bubble.width, bubble.tail) = (text, size.width, CGPoint(x: 12, y: 58 + size.height / 2))
        for (index, age) in [0.05, 0.16, 0.24, 0.34, 0.5, 9].enumerated() {
            let view = ZStack {
                Color(red: 0.75, green: 0.8, blue: 0.86)
                CloudBackground(bubble: bubble, isStill: true).drawing(age)
                if age > 0.3 { AnswerCard(text: text, width: size.width).padding(58) }
            }.frame(width: size.width + 116, height: size.height + 116)
            _ = try render(view, dark: false, name: "cloud-\(index)")
        }
    }
}
