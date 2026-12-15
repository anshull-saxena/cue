import Foundation
import SkySteerCore

/// What the floating capsule says. Pure value so every transition can be tested without a window.
struct HUDState: Equatable {
    enum Phase: Equatable {
        case ready, listening, planning, checking, needsApproval
        /// The user moved the mouse or keyboard. Stays here until the user resumes or gives a new task.
        case paused
        case blocked, stopped, failed, done
        /// A rehearsal showed its one step. Nothing was done.
        case preview
    }

    private(set) var phase: Phase = .ready
    private(set) var detail: String?
    /// Highest run seen. Events from older runs are late and ignored.
    private(set) var run = 0
    /// What this run only previewed, so its end is never shown as done.
    private var previewed: String?

    var title: String {
        switch phase {
        case .ready: return "Ready"
        case .listening: return "Listening"
        case .planning: return "Planning"
        case .checking: return "Checking"
        case .needsApproval: return "Needs Approval"
        case .paused: return "Paused · You're Driving"
        case .blocked: return "Blocked · Re-looking"
        case .stopped: return "Stopped"
        case .failed: return "Failed"
        case .done: return "Done"
        case .preview: return "Preview"
        }
    }

    /// A task is in flight, so Stop has something to stop.
    var isActive: Bool {
        [.listening, .planning, .checking, .needsApproval, .blocked].contains(phase)
    }

    /// Resume is only ever a user action, and only after the agent has let go.
    var isResumable: Bool {
        [.paused, .stopped, .failed].contains(phase)
    }

    mutating func apply(_ event: LabEvent) {
        if event.run < run { return }
        if event.run > run {
            run = event.run
            previewed = nil
        } else if phase == .paused {
            // Late events from the run the user took over must not wake it up.
            return
        }
        switch event.kind {
        case .speechStarted:
            set(.listening)
        case .instruction:
            set(.planning, event.note.map { "“\($0)”" })
        case .speechEnded, .transcriptFinal, .preparing, .request, .firstDelta:
            set(.planning, phase == .planning ? detail : nil)
        case .command:
            set(.checking, event.verb.map { "Checking \($0) against the live screen" })
        case .confirmAsked:
            set(.needsApproval, "Waiting for your answer")
        case .confirmed:
            set(.checking, "Approved. Re-checking the target")
        case .rejected:
            guard let reason = event.reason else { return set(.planning) }
            if reason == .takeover { return set(.paused, reason.userText) }
            set(reason.isStale ? .blocked : .planning, reason.userText)
        case .dryRun:
            let preview = (event.note ?? "Would \(event.verb ?? "act").") + " Rehearsal shows one step and did not touch your Mac."
            previewed = preview
            set(.preview, preview)
        case .posted:
            set(.planning, event.verb.map { "Sent \($0). Looking again" })
        case .waitStarted:
            set(.planning, "Waiting for the screen to settle")
        case .waitEnded:
            set(.planning)
        case .stopped:
            switch event.reason {
            case .superseded?: return
            case .takeover?: set(.paused, Rejection.takeover.userText)
            case .listeningLost?: set(.failed, Rejection.listeningLost.userText)
            case let reason?: set(.stopped, reason.userText)
            case nil: set(.stopped, event.note)
            }
        case .finished:
            if let previewed { set(.preview, previewed) } else { set(.done, event.note) }
        case .failed:
            // The note of a failed request names its kind, such as a refused key. It is fixed text, never the server's.
            let kind = event.reason == .modelFailed ? event.note : nil
            set(.failed, kind ?? event.reason?.userText ?? event.note)
        }
    }

    /// Voice status arrives outside the run numbering.
    mutating func voice(listening: Bool) {
        guard phase != .paused, phase != .needsApproval else { return }
        if listening {
            set(.listening)
        } else if phase == .listening {
            set(.ready)
        }
    }

    mutating func stoppedByUser() {
        set(.stopped, "You stopped the task")
    }

    mutating func fail(_ text: String) {
        set(.failed, text)
    }

    private mutating func set(_ phase: Phase, _ detail: String? = nil) {
        self.phase = phase
        self.detail = detail
    }
}

extension Rejection {
    /// Short, plain reasons for the capsule. Stop reasons are always stated, never shown as success.
    var userText: String {
        switch self {
        case .staleTarget: return "The target changed after the model looked."
        case .windowChanged: return "A different window is now under the target."
        case .focusChanged: return "Keyboard focus moved."
        case .streamStalled: return "The screen feed stalled."
        case .displayChanged: return "The display layout changed."
        case .outOfBounds: return "The target was off screen."
        case .ownWindow: return "A SkySteer window covers the target. Move or close it, then try again."
        case .secureField: return "Password fields are off limits."
        case .blockedApp: return "This app is off limits."
        case .blockedKey: return "That shortcut is off limits."
        case .declined: return "Not approved, so the task stopped. Steps already done are kept."
        case .invalid: return "The model sent a command SkySteer could not read."
        case .superseded: return "A newer task replaced this one."
        case .inputFailed: return "macOS did not accept the input."
        case .partialInput: return "Only part of the text was typed."
        case .unknownTarget: return "SkySteer could not identify the target."
        case .unavailable: return "This part is not available yet."
        case .modelFailed: return "The model request failed."
        case .maxTurns: return "Used every turn without finishing."
        case .noProgress: return "No progress after several tries."
        case .timeout: return "Timed out."
        case .cancelled: return "Cancelled."
        case .takeover: return "You took control with Esc or the mouse. Press Resume when ready."
        case .listeningLost: return "SkySteer has not seen your mouse or keyboard. Move the mouse or press a key, then send the task again. If that fails, turn Execute off and on."
        }
    }
}
