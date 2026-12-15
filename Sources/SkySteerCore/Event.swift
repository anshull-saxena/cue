import Foundation

public enum Rejection: String, Error, Sendable, Codable, CaseIterable {
    case staleTarget, windowChanged, focusChanged, streamStalled, displayChanged
    case outOfBounds, ownWindow, secureField, blockedApp, blockedKey, declined, invalid
    case superseded, inputFailed, partialInput, unknownTarget, unavailable, modelFailed
    case maxTurns, noProgress, timeout, cancelled, takeover, listeningLost

    public var isStale: Bool {
        [.staleTarget, .windowChanged, .focusChanged, .displayChanged].contains(self)
    }

    public var text: String {
        switch self {
        case .staleTarget: return "The target changed. Check the new screen."
        case .windowChanged: return "A different window is under the pointer."
        case .focusChanged: return "The focused field changed."
        case .streamStalled: return "A fresh screen image was not available."
        case .displayChanged: return "The display changed."
        case .outOfBounds: return "The coordinates are outside the image."
        case .ownWindow: return "SkySteer cannot control its own windows."
        case .secureField: return "Secure input is active or the target is a password field."
        case .blockedApp: return "This application does not allow automated input."
        case .blockedKey: return "This shortcut is disabled."
        case .declined: return "Approval was declined."
        case .invalid: return "The command was invalid."
        case .superseded: return "A new instruction replaced this task."
        case .inputFailed: return "The input could not be posted."
        case .partialInput: return "Only part of the input was sent. Check the result before retrying."
        case .unknownTarget: return "The target could not be verified."
        case .unavailable: return "This operation is unavailable."
        case .modelFailed: return "The model did not return a complete action."
        case .maxTurns: return "The task reached its turn limit."
        case .noProgress: return "The task made no progress."
        case .timeout: return "The request timed out."
        case .cancelled: return "The task was cancelled."
        case .takeover: return "Paused for manual control. Resume to plan again."
        case .listeningLost: return "Input monitoring stopped. Check permissions before resuming."
        }
    }
}

/// In-memory only: a note can hold the user's words. Never log it.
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
