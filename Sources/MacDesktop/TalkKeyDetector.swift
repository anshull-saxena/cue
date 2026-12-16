import ApplicationServices
import SkySteerCore

/// What the user does with the talk key, as the input monitor sees it.
public enum TalkGesture: Equatable, Sendable {
    case pressed
    /// Held long enough to have said something.
    case released
    /// Let go too soon for that. The second tap in a row is `doubleTapped` instead.
    case tapped, doubleTapped
    /// The key served as an ordinary modifier, or its release never came.
    case cancelled
}

/// Tells holding and tapping the talk key from using it in a shortcut. Runs on the thread of the event tap, which sees
/// events in order and at once, so no timer can get ahead of a release the way one on a busy main thread would.
struct TalkKeyDetector {
    private var pressedAt: Double?, lastTap: Double?
    /// Looks in a row that found the key up without its release having come.
    private var misses = 0

    /// `now` is in seconds.
    mutating func take(_ type: CGEventType, _ event: CGEvent, now: Double) -> TalkGesture? {
        switch type {
        case .flagsChanged:
            if event.getIntegerValueField(.keyboardEventKeycode) == TalkKey.keyCode {
                return Self.isDown(event.flags) ? press(event.flags, now) : release(now)
            }
            return Self.hasOthers(event.flags) ? interrupt() : nil
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: return interrupt()
        default: return nil
        }
    }

    /// A release can get lost, for example when the screen locks. The microphone must not stay open then. Looking twice
    /// leaves a release that is already on its way the time to arrive.
    mutating func check(isDown: () -> Bool) -> TalkGesture? {
        guard pressedAt != nil, !isDown() else {
            misses = 0
            return nil
        }
        misses += 1
        return misses > 1 ? interrupt() : nil
    }

    private mutating func press(_ flags: CGEventFlags, _ now: Double) -> TalkGesture? {
        guard pressedAt == nil else { return nil }
        // With another modifier already down this is the start of a shortcut.
        guard !Self.hasOthers(flags) else { return interrupt() }
        (pressedAt, misses) = (now, 0)
        return .pressed
    }

    private mutating func release(_ now: Double) -> TalkGesture? {
        guard let start = pressedAt else { return nil }
        let previous = lastTap
        (pressedAt, lastTap) = (nil, nil)
        if now - start >= TalkKey.holdAfter { return .released }
        if let previous, start - previous <= TalkKey.doubleWithin { return .doubleTapped }
        lastTap = now
        return .tapped
    }

    private mutating func interrupt() -> TalkGesture? {
        lastTap = nil
        guard pressedAt != nil else { return nil }
        pressedAt = nil
        return .cancelled
    }

    /// The bits that tell the left Command key from the right one, `NX_DEVICELCMDKEYMASK` and `NX_DEVICERCMDKEYMASK`.
    private static let left: UInt64 = 0x8, right: UInt64 = 0x10

    /// Some keyboards and remappers leave those bits out, then any Command counts.
    private static func isDown(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskCommand) && (flags.rawValue & right != 0 || flags.rawValue & left == 0)
    }

    private static func hasOthers(_ flags: CGEventFlags) -> Bool {
        !flags.isDisjoint(with: [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]) || flags.rawValue & left != 0
    }

    /// Both must say so: a wrong "up" would cut the user off in the middle of a sentence.
    static func isPhysicallyDown() -> Bool {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(TalkKey.keyCode))
            || CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
    }
}
