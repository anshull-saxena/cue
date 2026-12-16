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

    /// Scrolling an answer in the capsule, or pressing one of its buttons, leaves the task alone.
    func testInputOnSkySteersOwnWindowIsNoTakeoverAndKeepsItsWindowToTheEnd() throws {
        var own = OwnInput()
        func take(_ type: CGEventType, phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none, over: Bool) throws -> Bool {
            let event = try XCTUnwrap(CGEvent(source: nil))
            event.type = type
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            return own.take(type, event, isForUs: false, isOverUs: { over })
        }
        for over in [true, false] {
            XCTAssertEqual(try take(.leftMouseDown, over: over), over)
            XCTAssertEqual(try take(.leftMouseDragged, over: !over), over)
            XCTAssertEqual(try take(.scrollWheel, over: over), over, "a wheel")
            XCTAssertEqual(try take(.scrollWheel, over: !over), !over, "each turn of it by itself")
            XCTAssertEqual(try take(.scrollWheel, phase: .began, over: over), over, "a trackpad")
            XCTAssertEqual(try take(.scrollWheel, phase: .changed, over: !over), over)
            XCTAssertEqual(try take(.scrollWheel, phase: .ended, over: !over), over)
            XCTAssertEqual(try take(.scrollWheel, momentum: .begin, over: !over), over)
            XCTAssertEqual(try take(.scrollWheel, momentum: .continuous, over: !over), over)
            XCTAssertEqual(try take(.scrollWheel, phase: .mayBegin, over: !over), !over)
        }
    }

    // MARK: Talk key

    private let rightCommand = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)

    private func take(_ key: inout TalkKeyDetector, _ type: CGEventType, code: Int64? = nil,
                      flags: CGEventFlags = [], at now: Double) -> TalkGesture? {
        // An event without a type keeps no key code.
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code ?? key.key.keyCode), keyDown: true)!
        event.type = type
        event.flags = flags
        XCTAssertTrue(type != .flagsChanged || TakeoverDetector.reason(type: type, event: event, marker: 55) == nil)
        return key.take(type, event, now: now)
    }

    func testTheTalkKeyTellsAHoldFromATapAndTwoTaps() {
        var key = TalkKeyDetector()
        func press(_ from: Double, _ to: Double) -> [TalkGesture?] {
            [take(&key, .flagsChanged, flags: rightCommand, at: from), take(&key, .flagsChanged, at: to)]
        }
        XCTAssertEqual(press(1, 1.25), [.pressed, .released])
        XCTAssertEqual(press(2, 2.1), [.pressed, .tapped])
        XCTAssertEqual(press(2.3, 2.4), [.pressed, .doubleTapped])
        XCTAssertEqual(press(2.5, 2.6), [.pressed, .tapped], "a third tap starts over")
        XCTAssertEqual(press(3, 3.1), [.pressed, .tapped], "too late for a second one")
        XCTAssertEqual(press(3.2, 4), [.pressed, .released], "a hold right after a tap is a hold")
        XCTAssertEqual(press(4.1, 4.2), [.pressed, .tapped], "and no first tap")
    }

    func testAShortcutWithTheTalkKeyCancelsIt() {
        for type in [CGEventType.keyDown, .leftMouseDown, .rightMouseDown] {
            var key = TalkKeyDetector()
            XCTAssertEqual(take(&key, .flagsChanged, flags: rightCommand, at: 1), .pressed)
            XCTAssertEqual(take(&key, type, code: 8, flags: rightCommand, at: 1.1), .cancelled)
            XCTAssertNil(take(&key, type, code: 9, flags: rightCommand, at: 1.2))
            XCTAssertNil(take(&key, .flagsChanged, at: 1.3), "its release says nothing more")
            XCTAssertEqual(take(&key, .flagsChanged, flags: rightCommand, at: 1.4), .pressed)
            XCTAssertEqual(take(&key, .flagsChanged, at: 1.5), .tapped, "the shortcut was no first tap")
        }
        // Scrolling and moving are no shortcuts.
        var key = TalkKeyDetector()
        _ = take(&key, .flagsChanged, flags: rightCommand, at: 1)
        XCTAssertNil(take(&key, .scrollWheel, flags: rightCommand, at: 1.1))
        XCTAssertNil(take(&key, .mouseMoved, flags: rightCommand, at: 1.1))
        XCTAssertEqual(take(&key, .flagsChanged, at: 1.5), .released)
    }

    func testTheTalkKeyWithOtherModifiersIsAShortcut() {
        var key = TalkKeyDetector()
        let shift = CGEventFlags(rawValue: rightCommand.rawValue | CGEventFlags.maskShift.rawValue)
        XCTAssertNil(take(&key, .flagsChanged, flags: shift, at: 1))
        XCTAssertNil(take(&key, .flagsChanged, at: 1.5))
        XCTAssertEqual(take(&key, .flagsChanged, flags: rightCommand, at: 2), .pressed)
        XCTAssertEqual(take(&key, .flagsChanged, code: 56, flags: shift, at: 2.1), .cancelled)
        // Left Command, alone and together with the right one.
        let left = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
        XCTAssertNil(take(&key, .flagsChanged, code: 55, flags: left, at: 3))
        XCTAssertNil(take(&key, .flagsChanged, flags: CGEventFlags(rawValue: left.rawValue | 0x10), at: 3.1))
        XCTAssertNil(take(&key, .flagsChanged, flags: left, at: 3.5))
    }

    /// Every key that can be set is told from the same key on the other side and from a shortcut.
    func testEachTalkKeyIsHeldAloneAndOnItsOwnSide() {
        let keys: [(TalkKey, CGEventFlags, own: UInt64, twin: UInt64)] = [
            (.rightCommand, .maskCommand, 0x10, 0x8), (.rightOption, .maskAlternate, 0x40, 0x20),
            (.leftOption, .maskAlternate, 0x20, 0x40), (.rightControl, .maskControl, 0x2000, 0x1),
            (.leftControl, .maskControl, 0x1, 0x2000), (.rightShift, .maskShift, 0x4, 0x2),
        ]
        XCTAssertEqual(keys.map(\.0).count, TalkKey.allCases.count)
        XCTAssertEqual(Set(TalkKey.allCases.map(\.keyCode)).count, TalkKey.allCases.count)
        for (talkKey, mask, own, twin) in keys {
            var key = TalkKeyDetector()
            _ = key.use(talkKey)
            let held = CGEventFlags(rawValue: mask.rawValue | own), other = CGEventFlags(rawValue: mask.rawValue | twin)
            XCTAssertEqual(take(&key, .flagsChanged, flags: held, at: 1), .pressed, talkKey.name)
            XCTAssertEqual(take(&key, .flagsChanged, at: 1.5), .released, talkKey.name)
            // Without the bits of its side, the key code alone has to do.
            XCTAssertEqual(take(&key, .flagsChanged, flags: mask, at: 2), .pressed, talkKey.name)
            XCTAssertEqual(take(&key, .flagsChanged, at: 2.5), .released, talkKey.name)
            XCTAssertNil(take(&key, .flagsChanged, code: 0, flags: other, at: 3), talkKey.name)
            XCTAssertNil(take(&key, .flagsChanged, flags: held.union(other), at: 3.1), talkKey.name)
            let shortcut = held.union(mask == .maskShift ? .maskCommand : .maskShift)
            XCTAssertNil(take(&key, .flagsChanged, flags: shortcut, at: 4), talkKey.name)
        }
    }

    func testChangingTheTalkKeyDropsAPressOfTheOldOne() {
        var key = TalkKeyDetector()
        XCTAssertNil(key.use(.rightCommand))
        XCTAssertEqual(take(&key, .flagsChanged, flags: rightCommand, at: 1), .pressed)
        XCTAssertEqual(key.use(.rightOption), .cancelled)
        XCTAssertNil(take(&key, .flagsChanged, code: TalkKey.rightCommand.keyCode, at: 1.5))
        let option = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        XCTAssertEqual(take(&key, .flagsChanged, flags: option, at: 2), .pressed)
        XCTAssertEqual(take(&key, .flagsChanged, at: 2.5), .released)
    }

    func testATalkKeyWhoseReleaseWasLostIsLetGoOfAfterTwoLooks() {
        var key = TalkKeyDetector()
        XCTAssertNil(key.check { false })
        _ = take(&key, .flagsChanged, flags: rightCommand, at: 1)
        XCTAssertNil(key.check { true })
        XCTAssertNil(key.check { false }, "the release may be on its way")
        XCTAssertNil(key.check { true })
        XCTAssertNil(key.check { false })
        XCTAssertEqual(key.check { false }, .cancelled)
        XCTAssertNil(key.check { false })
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
