import CoreGraphics
import CoreVideo
import SkySteerCore
import XCTest
@testable import MacDesktop

final class MacTests: XCTestCase {
    func testCompleteIdleAndLateTimestamps() {
        var frames = FreshFrames()
        let image = Frame(id: 1, width: 1, height: 1, pixels: [1, 2, 3, 255], capturedAt: 1)
        frames.receive(nil, at: 0.8, now: 1)
        XCTAssertEqual(frames.freshAt, 0)
        frames.receive(image, at: 1, now: 1)
        XCTAssertTrue(frames.ready(since: 0.9, now: 1.25))
        XCTAssertFalse(frames.ready(since: 0.9, now: 1.26))
        frames.receive(nil, at: 1.3, now: 1.31)
        XCTAssertTrue(frames.ready(since: 1.28, now: 1.4))
        XCTAssertEqual(frames.frame?.capturedAt, 1)
        frames.receive(image, at: 1.2, now: 1.4)
        frames.receive(nil, at: 1.8, now: 1.4)
        XCTAssertEqual(frames.freshAt, 1.3)
        XCTAssertFalse(frames.ready(since: 1.31, now: 1.4))
    }

    func testCopyRemovesPaddingAndDoesNotRetainSystemBuffer() throws {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 3, 2, kCVPixelFormatType_32BGRA, options, &buffer), kCVReturnSuccess)
        let value = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(value, []), kCVReturnSuccess)
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(value))
        let stride = CVPixelBufferGetBytesPerRow(value)
        XCTAssertGreaterThan(stride, 12)
        memset(bytes, 0, 2 * stride)
        memset(bytes, 1, 12)
        memset(bytes + stride, 2, 12)
        CVPixelBufferUnlockBaseAddress(value, [])
        let result = try XCTUnwrap(ScreenCapture.copyBGRA(value))
        CVPixelBufferLockBaseAddress(value, [])
        memset(bytes, 0, 2 * stride)
        CVPixelBufferUnlockBaseAddress(value, [])
        XCTAssertEqual(result, [UInt8](repeating: 1, count: 12) + [UInt8](repeating: 2, count: 12))
    }

    func testStoppedCaptureCannotReportFreshness() async {
        let capture = ScreenCapture { XCTFail("Manual stop is not a failure") }
        await capture.stop()
        XCTAssertNil(capture.latestFrame())
        let ok = await capture.confirmFresh(since: labNow(), timeout: 1)
        XCTAssertFalse(ok)
    }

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
