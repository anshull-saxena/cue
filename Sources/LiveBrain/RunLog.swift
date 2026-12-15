import Foundation

/// One JSON object per line under ~/Library/Logs/SkySteer/. Takes numbers, flags and fixed names only:
/// never keys, audio, pixels or typed text (typing is logged as a length).
public final class LiveRunLog: @unchecked Sendable {
    private let file: FileHandle?
    private let lock = NSLock()
    public let path: String
    private var utterances = 0

    public static var defaultFolder: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SkySteer").path
    }

    public init(folder: String = LiveRunLog.defaultFolder) throws {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        path = "\(folder)/\(format.string(from: Date()))-live-\(getpid()).jsonl"
        guard FileManager.default.createFile(atPath: path, contents: nil) else { throw CommandError(message: "cannot write log") }
        file = FileHandle(forWritingAtPath: path)
    }

    /// Numbers what the user says or types, so a command can be traced to the words that caused it.
    func newUtterance() -> Int { lock.withLock { utterances += 1; return utterances } }

    public func write(_ event: String, at time: Double = nowMs(), _ fields: [String: Any] = [:]) {
        let record = fields.merging(["event": event, "t_ms": (time * 10).rounded() / 10, "brain": "live"]) { $1 }
        guard var data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys) else { return }
        data.append(0x0A)
        lock.withLock { file?.write(data) }
    }

    /// `frame` is the one the model had; `current` the newest in memory when the command started.
    /// `position` counts earlier commands of the same response, whose own effects also change the screen.
    func command(_ step: Step, _ outcome: Outcome, on frame: LiveFrame, current: LiveFrame?, position: Int, readyAt: Double,
                 dryRun: Bool, utterance: Int, partialAt: Double? = nil, guardMs: Double? = nil) {
        let cells = current?.changedCells(since: frame) ?? 0, stale = current?.differsMaterially(from: frame) ?? false
        var fields: [String: Any] = ["name": step.name, "frame_ms": frame.capturedAt, "position": position, "stale": stale,
                                     "changed_cells": cells, "utterance": utterance]
        if case .type(let text) = step.command { fields["text_length"] = text.count }
        fields["patch_changed"] = outcome.changed.map { ($0 * 1000).rounded() / 1000 }
        fields["guard_ms"] = guardMs.map { ($0 * 100).rounded() / 100 }
        switch outcome {
        case .executed(let started, let finished, let confirmed, _):
            fields.merge(["ready_ms": readyAt, "started_ms": started, "confirmed": confirmed, "dry_run": dryRun]) { $1 }
            fields["partial_ms"] = partialAt
            write("command_executed", at: finished, fields)
        case .refused(let code, _, _, _):
            fields["reason"] = code
            fields["stale"] = stale || code == "stale"
            write("command_refused", fields)
        }
    }
}

/// Server text can quote part of the key, so it is cleaned before it goes anywhere.
func redact(_ text: String) -> String {
    text.replacingOccurrences(of: #"(sk-|Bearer )\S+"#, with: "[redacted]", options: .regularExpression)
}

func tokenFields(_ response: [String: Any]?) -> [String: Any] {
    let usage = response?["usage"] as? [String: Any]
    let details = (usage?["input_tokens_details"] ?? usage?["input_token_details"]) as? [String: Any]
    return ["input_tokens": usage?["input_tokens"], "cached_tokens": details?["cached_tokens"],
            "output_tokens": usage?["output_tokens"]].compactMapValues { $0 }
}
