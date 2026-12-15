import CoreGraphics
import Foundation
import SkySteerCore

struct TakeoverDetector {
    private var escape: TimeInterval?
    private var run: Int?

    mutating func shouldPause(type: CGEventType, event: CGEvent, marker: Int64, now: TimeInterval,
                              ticket: Int, confirming: Bool, ownClick: Bool) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) != marker else { return false }
        if run != ticket {
            run = ticket
            escape = nil
        }
        switch type {
        case .keyDown:
            guard event.getIntegerValueField(.keyboardEventKeycode) == 53,
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
            // Single Esc pauses immediately during a task; while an approval panel is open,
            // single Esc still lets Deny handle it and a second Esc within 0.6 s triggers takeover.
            if !confirming {
                escape = nil
                return true
            }
            if let escape, now - escape <= 0.6 {
                self.escape = nil
                return true
            }
            escape = now
        case .mouseMoved:
            return false
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return !(confirming && ownClick)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            return true
        default: break
        }
        return false
    }
}

/// What the takeover monitor watches over. It reads the run ticket and approval state on every
/// event and calls `stop` with a `Rejection` raw value when the user takes over or monitoring is lost.
public protocol TakeoverTarget: AnyObject, Sendable {
    var takeoverTicket: Int { get }
    var isConfirming: Bool { get }
    func stop(_ reason: String)
}

public final class Takeover: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: Listener?

    public init() {}

    /// Real input from `sink` is allowed only while this monitor is listening and has seen the user.
    public func start(target: any TakeoverTarget, sink: EventSink) throws {
        guard CGPreflightListenEventAccess(), CGPreflightPostEventAccess() else { throw Rejection.listeningLost }
        try lock.withLock {
            guard listener == nil else { throw Rejection.unavailable }
            let next = Listener(session: target, sink: sink)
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

    /// Detector state belongs only to the tap thread. A listener is never reused.
    private final class Listener: @unchecked Sendable {
        private let session: any TakeoverTarget
        private let sink: EventSink
        private var detector = TakeoverDetector()
        private let lifecycle = NSLock()
        private var closed = false
        private var port: CFMachPort?
        private var inputSource: CFRunLoopSource?

        init(session: any TakeoverTarget, sink: EventSink) {
            self.session = session
            self.sink = sink
        }

        func start() throws {
            let types: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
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
                    if CFMachPortIsValid(tap) && (!CGEvent.tapIsEnabled(tap: tap) || !CGPreflightListenEventAccess()) {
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
        }

        // Approval panels live above the ordinary windows of other apps.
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
            let confirming = session.isConfirming
            let ownClick = confirming && (type == .leftMouseDown || type == .rightMouseDown) &&
                (event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(getpid()) ||
                 Self.isOverOwnWindow(event.location))
            if detector.shouldPause(type: type, event: event, marker: sink.marker, now: labNow(),
                                    ticket: session.takeoverTicket, confirming: confirming, ownClick: ownClick) {
                session.stop(Rejection.takeover.rawValue)
            }
        }
    }
}
