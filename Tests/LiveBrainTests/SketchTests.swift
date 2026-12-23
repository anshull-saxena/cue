import XCTest
@testable import LiveBrain

final class SketchTests: XCTestCase {
    func testThePenReadsAPathAsInSVG() throws {
        guard case .sketch(let sketch) = try Step(line: "pen blue 6 fill M 10 10 l 20 0 v30 H10 Z").command, case .path(let moves, let width, let filled) = sketch.content else { return XCTFail() }
        XCTAssertEqual(moves, [.start(CGPoint(x: 10, y: 10)), .line(CGPoint(x: 30, y: 10)), .line(CGPoint(x: 30, y: 40)), .line(CGPoint(x: 10, y: 40)), .close])
        XCTAssertEqual(width, 6)
        XCTAssertTrue(filled)
        XCTAssertEqual(sketch.color, Ink("blue"))
        let circle = try Sketch(pen: "red M 100 50 A 50 50 0 1 1 99.9 50 Z")
        guard case .path(let round, _, _) = circle.content else { return XCTFail() }
        let box = Sketch.path(round).boundingBoxOfPath
        XCTAssertEqual(box.width, 100, accuracy: 1)
        XCTAssertEqual(box.height, 100, accuracy: 1)
        for bad in ["pen red", "pen red L 10 10", "pen red M 10", "pen red M 1 1 L nan 4"] { XCTAssertThrowsError(try Step(line: bad), bad) }
    }

    func testStampsAndHandwriting() throws {
        guard case .sketch(let hearts) = try Step(line: "stamp heart pink 200 300 60, 900 180 40").command, case .stamp("heart", let spots) = hearts.content else { return XCTFail() }
        XCTAssertEqual(spots, [.init(center: CGPoint(x: 200, y: 300), size: 60), .init(center: CGPoint(x: 900, y: 180), size: 40)])
        XCTAssertNoThrow(try Step(line: "stamp 🎉 10 10 40"))
        XCTAssertThrowsError(try Step(line: "stamp house 10 10 40"))
        XCTAssertThrowsError(try Step(line: "stamp heart 10 10"))
        XCTAssertEqual(try Step(line: "write 300 200 40 blue Your turn").command, .sketch(Sketch(color: Ink("blue")!, content: .words("Your turn", at: CGPoint(x: 300, y: 200), size: 40))))
    }

    func testLinesBecomePiecesAndKeepTheirColors() throws {
        func line(_ text: String, _ x: CGFloat, _ y: CGFloat) -> TextFinder.Line { .init(text: text, box: CGRect(x: x, y: y, width: 200, height: 20), words: []) }
        let blocks = TextFinder.blocks([line("Water boils", 10, 10), line("at 100 degrees", 11, 34), line("Menu", 400, 12), line("Another part", 10, 120)])
        XCTAssertEqual(blocks.map(\.text), ["Water boils at 100 degrees", "Menu", "Another part"])
        XCTAssertEqual(blocks[0].box, CGRect(x: 10, y: 10, width: 201, height: 44))
        let long = Patch.fit(String(repeating: "word ", count: 40), in: CGSize(width: 200, height: 44), line: 20)
        XCTAssertLessThan(long.font.pointSize, 16, "longer words get smaller letters")
    }

    func testCueSpeaksOfItselfAsCue() {
        XCTAssertTrue(LivePrompt.instructions.hasPrefix("You are Cue, a voice assistant for the Mac, made by Cleanseal."))
    }
}
