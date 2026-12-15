import Foundation

public enum Rejection: String, Error, Sendable, Codable {
    case staleTarget, windowChanged, focusChanged, streamStalled, displayChanged
    case outOfBounds, ownWindow, secureField, blockedApp, blockedKey, declined, invalid
    case superseded, inputFailed, partialInput, unknownTarget, unavailable, modelFailed
    case maxTurns, noProgress, timeout, cancelled, takeover, listeningLost

    public var isStale: Bool {
        [.staleTarget, .windowChanged, .focusChanged, .displayChanged].contains(self)
    }

    public var text: String { rawValue }
}

/// In-memory only. Persist TimingRecord instead.
public struct LabEvent: Sendable {
    public enum Kind: String, Sendable, Codable {
        case instruction, speechStarted, speechEnded, transcriptFinal, preparing
        case request, firstDelta, command, confirmAsked, confirmed, rejected
        case posted, dryRun, waitStarted, waitEnded, stopped, finished, failed
    }

    public let kind: Kind
    public let at: TimeInterval
    public let run: Int
    public let turn: Int
    public let frameID: Int?
    public let verb: String?
    public let reason: Rejection?
    public let ms: Double?
    public let changed: Double?
    public let note: String?

    public init(_ kind: Kind, at: TimeInterval = labNow(), run: Int, turn: Int = 0, frameID: Int? = nil,
                verb: String? = nil, reason: Rejection? = nil, ms: Double? = nil, changed: Double? = nil,
                note: String? = nil) {
        self.kind = kind
        self.at = at
        self.run = run
        self.turn = turn
        self.frameID = frameID
        self.verb = verb
        self.reason = reason
        self.ms = ms
        self.changed = changed
        self.note = note
    }
}

public struct TimingRecord: Encodable, Sendable {
    public let kind: LabEvent.Kind
    public let run: Int
    public let turn: Int
    public let frameID: Int?
    public let verb: String?
    public let reason: Rejection?
    public let tMS: Double
    public let ms: Double?
    public let changed: Double?

    enum CodingKeys: String, CodingKey {
        case kind, run, turn, verb, reason, ms, changed
        case tMS = "t_ms"
        case frameID = "frame_id"
    }

    public init(event: LabEvent, since: TimeInterval) {
        kind = event.kind
        run = event.run
        turn = event.turn
        frameID = event.frameID
        verb = event.verb.flatMap { Command.verbs.contains($0) ? $0 : nil }
        reason = event.reason
        tMS = (event.at - since) * 1000
        ms = event.ms
        changed = event.changed
    }
}
