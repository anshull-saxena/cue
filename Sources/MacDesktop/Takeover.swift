import ApplicationServices
import Foundation
import SkySteerCore

enum TakeoverDetector {
    /// How the user took over, or nil when this event leaves the task running. Moving the mouse never pauses.
    /// The answer names only the kind of input: no position, no key.
    static func reason(type: CGEventType, event: CGEvent, marker: Int64) -> Rejection? {
        guard event.getIntegerValueField(.eventSourceUserData) != marker else { return nil }
        switch type {
        case .keyDown:
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return nil }
            return event.getIntegerValueField(.keyboardEventKeycode) == 53 ? .takeoverEscape : .takeoverKey
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return .takeoverClick
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .takeoverDrag
        case .scrollWheel: return .takeoverScroll
        default: return nil
        }
    }
}

/// Using SkySteer itself is not taking over another app; its buttons say what they do to the task.
struct OwnInput {
    /// The button went down, or the scroll began, on one of SkySteer's own windows. What follows goes to the same window.
    private var gesture = false, scroll = false

    /// `isForUs`: macOS names SkySteer as the receiver. `isOverUs` looks at the windows under the pointer.
    mutating func take(_ type: CGEventType, _ event: CGEvent, isForUs: Bool, isOverUs: () -> Bool) -> Bool {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            gesture = isForUs || isOverUs()
            return gesture
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return gesture
        case .scrollWheel:
            // A trackpad names the phase of its scroll, also while it runs on by itself. A wheel does not.
            let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
            let goesOn = phase != 0 ? phase != Self.began && phase != Self.mayBegin
                : event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
            if !goesOn { scroll = isForUs || isOverUs() }
            return scroll
        // Esc pauses wherever it is pressed.
        case .keyDown: return isForUs && event.getIntegerValueField(.keyboardEventKeycode) != 53
        default: return false
        }
    }

    private static let began = Int64(CGScrollPhase.began.rawValue), mayBegin = Int64(CGScrollPhase.mayBegin.rawValue)
}

/// What the takeover monitor watches over. It calls `stop` with a `Rejection` raw value when the user takes over
/// or monitoring is lost.
public protocol TakeoverTarget: AnyObject, Sendable {
    func stop(_ reason: String)
    /// The talk key alone never takes over. Called on the thread of the monitor, so it must not wait for anything.
    func talk(_ gesture: TalkGesture)
}

public final class Takeover: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: Listener?

    public init() {}

    /// Real input from `sink` is allowed only while this monitor is listening and has seen the user.
    public func start(target: any TakeoverTarget, sink: EventSink, talkKey: TalkKeySetting) throws {
        guard CGPreflightListenEventAccess(), CGPreflightPostEventAccess() else { throw Rejection.listeningLost }
        try lock.withLock {
            guard listener == nil else { throw Rejection.unavailable }
            let next = Listener(session: target, sink: sink, setting: talkKey)
            try next.start()
            listener = next
        }
    }

    public func stop() {
        let old = lock.withLock {
            defer { listener = nil }
            return listener
        }
        old?.invalidate()
    }

    deinit { stop() }

    /// A listener is never reused.
    private final class Listener: @unchecked Sendable {
        private let session: any TakeoverTarget
        private let sink: EventSink
        private let setting: TalkKeySetting
        /// Read and written on the tap thread only.
        private var own = OwnInput()
        /// On the tap thread only, too.
        private var talkKey = TalkKeyDetector()
        private let lifecycle = NSLock()
        private var closed = false
        private var port: CFMachPort?
        private var inputSource: CFRunLoopSource?

        init(session: any TakeoverTarget, sink: EventSink, setting: TalkKeySetting) {
            (self.session, self.sink, self.setting) = (session, sink, setting)
        }

        func start() throws {
            let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
            let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, context in
                if let context {
                    Unmanaged<Listener>.fromOpaque(context).takeUnretainedValue().receive(type, event)
                }
                return Unmanaged.passUnretained(event)
            }
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                              options: .listenOnly, eventsOfInterest: mask, callback: callback,
                                              userInfo: Unmanaged.passUnretained(self).toOpaque()),
                  let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                throw Rejection.listeningLost
            }
            port = tap
            inputSource = source
            do { try sink.attach(tap) }
            catch {
                CFMachPortInvalidate(tap)
                throw error
            }
            CGEvent.tapEnable(tap: tap, enable: true)
            guard CGEvent.tapIsEnabled(tap: tap) else {
                invalidate()
                throw Rejection.listeningLost
            }
            Thread.detachNewThread { [self] in
                guard let tap = port, let source = inputSource else { return }
                Thread.current.name = "SkySteer input monitor"
                let loop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(loop, source, .defaultMode)
                defer {
                    CFRunLoopRemoveSource(loop, source, .defaultMode)
                    invalidate()
                }
                while CFMachPortIsValid(tap) {
                    CFRunLoopRunInMode(.defaultMode, 0.25, false)
                    if let gesture = talkKey.use(setting.key) ?? talkKey.check(isDown: talkKey.key.isPhysicallyDown) { session.talk(gesture) }
                    // A permission taken away ends this monitor for good: giving it back must not bring Execute back.
                    if CFMachPortIsValid(tap) && (!CGEvent.tapIsEnabled(tap: tap) || !CGPreflightListenEventAccess()
                                                  || !AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
                        invalidate()
                    }
                }
            }
        }

        func invalidate() {
            guard let port, lifecycle.withLock({
                guard !closed else { return false }
                closed = true
                return true
            }) else { return }
            sink.detach(port)
            CFMachPortInvalidate(port)
            session.stop(Rejection.listeningLost.rawValue)
            // Its release would never be seen.
            session.talk(.cancelled)
        }

        private func isOwn(_ type: CGEventType, _ event: CGEvent) -> Bool {
            own.take(type, event, isForUs: event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(getpid()),
                     isOverUs: { Self.isOverOwnWindow(event.location) })
        }

        /// The capsule lives above the ordinary windows of other apps.
        private static func isOverOwnWindow(_ point: CGPoint) -> Bool {
            let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] ?? []
            for entry in entries {
                guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                      let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: dictionary), !rect.isEmpty,
                      (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0, rect.contains(point) else { continue }
                if pid == getpid() { return true }
                if entry[kCGWindowLayer as String] as? Int == 0 { return false }
            }
            return false
        }

        private func receive(_ type: CGEventType, _ event: CGEvent) {
            guard let port, CFMachPortIsValid(port) else { return }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                invalidate()
                return
            }
            guard event.getIntegerValueField(.eventSourceUserData) != sink.marker else { return }
            sink.observedInput(port)
            if let reason = TakeoverDetector.reason(type: type, event: event, marker: sink.marker), !isOwn(type, event) { session.stop(reason.rawValue) }
            // After a takeover, so that dropping what was being said cannot let the task go on first.
            if let gesture = talkKey.use(setting.key) { session.talk(gesture) }
            if let gesture = talkKey.take(type, event, now: ProcessInfo.processInfo.systemUptime) { session.talk(gesture) }
        }
    }
}
