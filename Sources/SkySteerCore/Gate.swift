import Foundation

/// A device may construct its event pair before entering the critical section.
package protocol PreparedInputSink: InputSink {
    func prepare(_ action: InputAction) throws -> @Sendable () throws -> Void
    /// Throws unless the takeover monitor is listening, for actions that post no events of their own.
    func checkListening() throws
}

/// The last check and synchronous post share the same lock as revocation.
/// No waiting, model work, accessibility calls or user callbacks are allowed here.
public final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch = 0
    private var speaking = false
    private var confirming = false
    private var lastPost: TimeInterval = 0
    private var releaseDrag: (@Sendable () throws -> Void)?

    var postedAt: TimeInterval { lock.withLock { lastPost } }
    var isSpeaking: Bool { lock.withLock { speaking } }
    public var ticket: Int { lock.withLock { epoch } }
    public var isHeld: Bool { lock.withLock { speaking || confirming } }
    public var isConfirming: Bool { lock.withLock { confirming } }
    public func isCurrent(_ ticket: Int) -> Bool { lock.withLock { epoch == ticket } }

    // Only the owning Session can change an epoch or take it off hold.
    @discardableResult
    func advance(held: Bool = false) -> Int {
        lock.withLock {
            endDrag()
            epoch += 1
            speaking = held
            confirming = false
            return epoch
        }
    }

    func setConfirming(_ value: Bool, run: Int) throws {
        try lock.withLock {
            guard run == epoch, !speaking else { throw Rejection.superseded }
            confirming = value
        }
    }

    func waitUntilOpen(_ run: Int) async throws {
        while isHeld && isCurrent(run) { try await Task.sleep(for: .milliseconds(10)) }
        try Task.checkCancellation()
        guard isCurrent(run) else { throw Rejection.superseded }
    }

    private func endDrag() {
        let release = releaseDrag
        releaseDrag = nil
        if let release {
            try? release()
            lastPost = labNow()
        }
    }

    func release(run: Int) {
        lock.withLock { if run == epoch { endDrag() } }
    }

    func perform(_ action: InputAction, run: Int, sink: any InputSink) throws {
        func prepared(_ input: InputAction) throws -> @Sendable () throws -> Void {
            if let device = sink as? any PreparedInputSink { return try device.prepare(input) }
            return { try sink.perform(input) }
        }
        let send = try prepared(action)
        var release: (@Sendable () throws -> Void)?
        switch action {
        case .dragDown(let point), .dragMove(let point): release = try prepared(.dragUp(point))
        default: break
        }
        try lock.withLock {
            guard epoch == run, !speaking, !confirming else { throw Rejection.superseded }
            if sink.isDryRun { return try send() }
            switch action {
            case .dragMove, .dragUp:
                guard releaseDrag != nil else { throw Rejection.superseded }
            default:
                guard releaseDrag == nil else { throw Rejection.inputFailed }
            }
            if case .dragUp = action { releaseDrag = nil }
            try send()
            lastPost = labNow()
            releaseDrag = release
        }
    }
}
