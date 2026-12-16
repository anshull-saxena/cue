import Foundation

/// Corrections for one running reply. An experiment: only a `LiveSocket` made for it hands these out, one per request.
///
/// The server answers a `response.steer` with a second reply, the successor, on the same lane. The correction counts
/// only once that one is created. From the moment `steer` is called, no line reaches the caller until then.
/// One steer is under way at a time. Corrections that come meanwhile wait for the next reply to aim at.
final class LiveSteering: @unchecked Sendable {
    /// The correction was not applied and will not be. A normal new request may carry it.
    struct Refused: Error, Equatable { let code: String }
    /// The correction was sent and nobody said what became of it. It must not be sent again without asking.
    struct Unknown: Error, Equatable {}

    /// What an event means for the request as a whole.
    enum Step: Equatable { case goesOn, late, waits, commits, refused(String), unknown }
    struct Taken {
        var step = Step.goesOn, revision = 0
        let endsLane: Bool
    }

    static let lastEvents: Set<String> = ["response.completed", "response.failed", "response.incomplete", "error"]

    /// Held while a line is handed over, so none can slip out behind a `steer`. Recursive, as that line may call it.
    /// The connection is not read meanwhile, so `onLine` must be quick.
    private let lock = NSRecursiveLock()
    private var asked = 0, committed = 0, waiting: [String] = []
    private var target: String?, inFlight: Int?
    /// The target ended while a steer was under way, so its lane waits for the successor.
    private var hasEnded = false
    private var isAnswered = false
    /// The revision each message belongs to. Text events name no response.
    private var items: [String: Int] = [:]
    private var send: (@Sendable (String) -> Void)?

    /// How many corrections were asked for. Read within `onLine` it is the revision of that line; a line kept for
    /// later is out of date once this has moved on.
    var revision: Int { lock.withLock { asked } }

    /// Asks for a correction. False when the request is already over: then nothing more is reported about it.
    /// Otherwise the request ends with a reply that took it in, or throws.
    func steer(_ text: String) -> Bool {
        lock.withLock {
            guard !isAnswered else { return false }
            asked += 1
            waiting.append(text)
            sendWaiting()
            return true
        }
    }

    private func sendWaiting() {
        guard let send, let target, inFlight == nil, !waiting.isEmpty else { return }
        let event: [String: Any] = ["type": "response.steer", "previous_response_id": target,
                                    "input": waiting.map { ["role": "user", "content": $0] }]
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: .withoutEscapingSlashes) else { return }
        (inFlight, waiting) = (asked, [])
        send(String(decoding: data, as: UTF8.self))
    }

    // MARK: For the socket

    /// A request goes out, for the first time or again. Corrections wait until its reply has an id.
    func begin(_ send: @escaping @Sendable (String) -> Void) {
        lock.withLock { (self.send, target, hasEnded, items) = (send, nil, false, [:]) }
    }

    func isTarget(_ id: String) -> Bool { lock.withLock { target == id } }

    /// Follows every event of the lane in the order it arrives, also after the request was cancelled.
    func take(_ event: [String: Any]) -> Taken {
        lock.withLock {
            let type = event["type"] as? String ?? "", response = event["response"] as? [String: Any], id = response?["id"] as? String
            func taken(_ step: Step, endsLane: Bool = false) -> Taken { Taken(step: step, revision: committed, endsLane: endsLane) }

            if type == "response.created", let id {
                if target == nil { target = id } else if let revision = inFlight, id != target {
                    (committed, inFlight, target, hasEnded) = (revision, nil, id, false)
                    sendWaiting()
                    return taken(.commits)
                }
                sendWaiting()
                return taken(.goesOn)
            }
            if committed > 0, let id, id != target { return taken(.late) }
            if let item = event["item_id"] as? String ?? (event["item"] as? [String: Any])?["id"] as? String {
                if items[item, default: committed] < committed { return taken(.late) }
                items[item] = committed
            }
            if type == "response.steer.failed", inFlight != nil,
               (event["steer"] as? [String: Any])?["previous_response_id"] as? String == target {
                (inFlight, send) = (nil, nil)
                return taken(.refused((event["error"] as? [String: Any])?["code"] as? String ?? "unknown"), endsLane: hasEnded)
            }
            guard Self.lastEvents.contains(type) else { return taken(.goesOn) }
            guard inFlight != nil else {
                send = nil
                return taken(.goesOn, endsLane: true)
            }
            hasEnded = true
            let reason = (response?["incomplete_details"] as? [String: Any])?["reason"] as? String
            return taken(type == "response.completed" || type == "response.incomplete" && reason == "steered" ? .waits : .unknown)
        }
    }

    func isBehind(_ revision: Int) -> Bool { lock.withLock { revision != asked } }

    func hand(_ revision: Int, _ line: () -> Void) { lock.withLock { if revision == asked { line() } } }

    /// The reply is complete. It is the answer only if no correction came in after it ended.
    func finish() throws {
        try lock.withLock {
            guard asked == committed else { throw Refused(code: "response_already_completed") }
            isAnswered = true
        }
    }

    /// The connection is gone or silent. True when a correction is already part of the reply, so the request as it was
    /// must not be sent again.
    func cutOff() throws -> Bool {
        try lock.withLock {
            send = nil
            if inFlight != nil { throw Unknown() }
            return committed > 0
        }
    }

    /// Nothing more is sent on this lane. True while it must still be followed, because a successor may come on it.
    func release() -> Bool {
        lock.withLock {
            send = nil
            return inFlight != nil || committed > 0
        }
    }

    func end() { lock.withLock { (isAnswered, send) = (true, nil) } }
}
