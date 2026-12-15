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
        XCTAssertThrowsError(try sink.build(.text("bad\ntext")))
        XCTAssertThrowsError(try sink.build(.text("123456789")))
        let text = "a\u{1F603}z"
        let event = try XCTUnwrap(sink.build(.text(text)).first)
        var output = [UniChar](repeating: 0, count: 20)
        var count = 0
        event.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &count, unicodeString: &output)
        XCTAssertEqual(String(decoding: output.prefix(count), as: UTF16.self), text)
    }

    func testSingleEscapePausesTaskAndApprovalPanelNeedsTwo() throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        var detector = TakeoverDetector()
        func escape(_ at: Double, run: Int = 1, confirming: Bool = false) -> Bool {
            detector.shouldPause(type: .keyDown, event: event, marker: 55, now: at, ticket: run,
                                 confirming: confirming, ownClick: false)
        }
        // Single non-autorepeat Esc pauses immediately during a running task.
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertFalse(escape(0.5))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        XCTAssertTrue(escape(0.6))

        // While an approval panel is open, single Esc lets Deny handle it; two within 0.6 s take over.
        XCTAssertFalse(escape(1, confirming: true))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertFalse(escape(1.15, confirming: true))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        XCTAssertFalse(escape(1.7, confirming: true))
        XCTAssertFalse(escape(1.75, run: 2, confirming: true))
        XCTAssertTrue(escape(2.1, run: 2, confirming: true))
    }

    func testMouseMovementDoesNotPauseWhileClicksAndDragsDo() throws {
        var event = try XCTUnwrap(CGEvent(source: nil))
        var detector = TakeoverDetector()
        func pause(_ type: CGEventType, confirming: Bool = false, own: Bool = false) -> Bool {
            detector.shouldPause(type: type, event: event, marker: 55, now: 1, ticket: 3,
                                 confirming: confirming, ownClick: own)
        }
        event.setIntegerValueField(.eventSourceUserData, value: 55)
        XCTAssertFalse(pause(.leftMouseDown))
        event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                      mouseCursorPosition: .zero, mouseButton: .left))
        event.setIntegerValueField(.mouseEventDeltaX, value: 100)
        XCTAssertFalse(pause(.mouseMoved, confirming: true))
        XCTAssertFalse(pause(.mouseMoved))
        XCTAssertFalse(pause(.mouseMoved))
        XCTAssertFalse(pause(.leftMouseDown, confirming: true, own: true))
        XCTAssertTrue(pause(.leftMouseDown, confirming: true))
        XCTAssertTrue(pause(.leftMouseDown))
        XCTAssertTrue(pause(.rightMouseDragged))
    }

    @MainActor func testSettingsLinksArePermissionSpecific() {
        let urls = Access.allCases.map { Permissions.settingsURL(for: $0).absoluteString }
        XCTAssertEqual(Set(urls).count, 4)
        XCTAssertEqual(urls.compactMap { URL(string: $0)?.query },
                       ["Privacy_ScreenCapture", "Privacy_Accessibility", "Privacy_ListenEvent", "Privacy_Microphone"])
    }
}
