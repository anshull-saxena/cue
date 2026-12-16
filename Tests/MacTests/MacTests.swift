import CoreGraphics
import SkySteerCore
import XCTest
@testable import MacDesktop

final class MacTests: XCTestCase {
    func testMissingMonitorRefusesInput() {
        let sink = EventSink()
        XCTAssertThrowsError(try sink.prepare(.rightClick(.zero))) { error in
            XCTAssertEqual(error as? Rejection, .listeningLost)
        }
    }

    func testMousePairsClickStateScrollAndTaggedDragWithoutPosting() throws {
        let sink = EventSink()
        let point = CGPoint(x: 17, y: 31)
        let pair = try sink.build(.click(point, count: 2))
        XCTAssertEqual(pair.map(\.type), [.leftMouseDown, .leftMouseUp])
        for event in pair {
            XCTAssertEqual(event.getIntegerValueField(.mouseEventClickState), 2)
            XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), sink.marker)
            XCTAssertEqual(event.location, point)
        }
        let right = try sink.build(.rightClick(point))
        XCTAssertEqual(right.map(\.type), [.rightMouseDown, .rightMouseUp])
        let scroll = try XCTUnwrap(sink.build(.scroll(point, lines: 4)).first)
        XCTAssertEqual(scroll.getIntegerValueField(.scrollWheelEventDeltaAxis1), -4)
        XCTAssertEqual(scroll.location, point)
        let drag = try [InputAction.dragDown(.zero), .dragMove(point), .dragUp(point)].flatMap(sink.build)
        XCTAssertEqual(drag.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertTrue(drag.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == sink.marker })
    }

    func testKeyPairsAndUTF16PayloadWithoutPosting() throws {
        let sink = EventSink()
        let chord = try XCTUnwrap(KeyChord("cmd+a"))
        let keys = try sink.build(.key(chord))
        XCTAssertEqual(keys.map(\.type), [.keyDown, .keyUp])
        XCTAssertTrue(keys.allSatisfy { $0.flags.contains(.maskCommand) })
        XCTAssertThrowsError(try sink.build(.key(XCTUnwrap(KeyChord("cmd+shift+q")))))
        XCTAssertThrowsError(try sink.build(.key(XCTUnwrap(KeyChord("ctrl+cmd+q")))))
        for text in ["cmd+t", "cmd+n", "cmd+r", "cmd+tab", "cmd+space", "cmd+return", "shift+return", "cmd+shift+t", "ctrl+tab"] {
            let built = try sink.build(.key(XCTUnwrap(KeyChord(text))))
            XCTAssertEqual(built.map(\.type), [.keyDown, .keyUp], text)
        }
        let shiftReturn = try sink.build(.key(XCTUnwrap(KeyChord("shift+return"))))
        XCTAssertTrue(shiftReturn.allSatisfy { $0.flags.contains(.maskShift) && !$0.flags.contains(.maskCommand) })
        XCTAssertThrowsError(try sink.build(.text("bad\ntext")))
        XCTAssertThrowsError(try sink.build(.text("123456789")))
        let text = "a\u{1F603}z"
        let event = try XCTUnwrap(sink.build(.text(text)).first)
        var output = [UniChar](repeating: 0, count: 20)
        var count = 0
        event.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &count, unicodeString: &output)
        XCTAssertEqual(String(decoding: output.prefix(count), as: UTF16.self), text)
    }

    func testEscapeAndOtherKeysTakeOverButNotHeldOnesOrOurOwn() throws {
        func reason(_ key: CGKeyCode, repeats: Bool = false, marker: Int64 = 0) throws -> Rejection? {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeats ? 1 : 0)
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            return TakeoverDetector.reason(type: .keyDown, event: event, marker: 55)
        }
        XCTAssertEqual(try reason(53), .takeoverEscape)
        XCTAssertEqual(try reason(0), .takeoverKey, "typing in an app is taking over too")
        XCTAssertNil(try reason(53, repeats: true))
        XCTAssertNil(try reason(0, repeats: true))
        XCTAssertNil(try reason(0, marker: 55), "what SkySteer types itself is not the user")
        XCTAssertNil(try reason(53, marker: 55))
    }

    func testMovingNeverTakesOverAndOtherMouseInputSaysWhatItWas() throws {
        let event = try XCTUnwrap(CGEvent(source: nil))
        func reason(_ type: CGEventType) -> Rejection? { TakeoverDetector.reason(type: type, event: event, marker: 55) }
        XCTAssertNil(reason(.mouseMoved))
        XCTAssertEqual(reason(.leftMouseDown), .takeoverClick)
        XCTAssertEqual(reason(.rightMouseDown), .takeoverClick)
        XCTAssertEqual(reason(.leftMouseDragged), .takeoverDrag)
        XCTAssertEqual(reason(.scrollWheel), .takeoverScroll)
        for type in [CGEventType.leftMouseDown, .leftMouseDragged, .scrollWheel] { XCTAssertTrue(reason(type)?.isPause == true) }
        event.setIntegerValueField(.eventSourceUserData, value: 55)
        for type in [CGEventType.leftMouseDown, .leftMouseDragged, .scrollWheel] { XCTAssertNil(reason(type)) }
    }

    func testEverythingTheSinkSendsCarriesItsMark() throws {
        let sink = EventSink(), point = CGPoint(x: 4, y: 5)
        let actions: [InputAction] = [.move(point), .click(point, count: 1), .scroll(point, lines: 2), .text("héllo"), .key(KeyChord("return")!)]
        for event in try actions.flatMap(sink.build) {
            XCTAssertNil(TakeoverDetector.reason(type: event.type, event: event, marker: sink.marker))
        }
        XCTAssertEqual(try sink.build(.move(point)).map(\.type), [.mouseMoved])
    }

    @MainActor func testSettingsLinksArePermissionSpecific() {
        let urls = Access.allCases.map { Permissions.settingsURL(for: $0).absoluteString }
        XCTAssertEqual(Set(urls).count, 4)
        XCTAssertEqual(urls.compactMap { URL(string: $0)?.query },
                       ["Privacy_ScreenCapture", "Privacy_Accessibility", "Privacy_ListenEvent", "Privacy_Microphone"])
    }
}
