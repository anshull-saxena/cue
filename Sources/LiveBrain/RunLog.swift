import Foundation
import SkySteerCore

/// One JSON object per line under ~/Library/Logs/SkySteer/. `TraceSchema` decides what may be written: numbers, flags
/// and fixed names only, never keys, audio, pixels, typed text (logged as a length), replies or paths.
public final class LiveRunLog: @unchecked Sendable {
    private final class File: @unchecked Sendable {
        private static let registry = NSLock()
        private static var open: Set<String> = []
        private let handle: FileHandle
        private let lock = NSLock()
        let path: String

        init(handle: FileHandle, path: String) {
            (self.handle, self.path) = (handle, path)
            Self.registry.withLock { _ = Self.open.insert(path) }
        }

        deinit { Self.registry.withLock { _ = Self.open.remove(path) } }

        static func isOpen(_ path: String) -> Bool { registry.withLock { open.contains(path) } }

        func write(_ data: Data) { lock.withLock { try? handle.write(contentsOf: data) } }
    }

    /// The lines of one task that say what it used, kept while it runs.
    private final class Tally: @unchecked Sendable {
        private static let counted: Set<String> = ["task_started", "request_sent", "response_done"]
        private let lock = NSLock()
        private var events: [TraceEvent] = []

        func take(_ record: [String: TraceValue]) {
            guard case .word(let name)? = record["event"], Self.counted.contains(name) else { return }
            lock.withLock { events.append(TraceEvent(name: name, ms: 0, inputMs: nil, fields: record)) }
        }

        var usage: TaskUsage? { TaskUsage(counting: lock.withLock { events }) }
    }

    private let file: File
    private let tally: Tally?
    /// The task and request every line of this log belongs to.
    private let scope: [String: Any]
    public var path: String { file.path }

    public static var defaultFolder: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SkySteer").path
    }

    public init(folder: String = LiveRunLog.defaultFolder) throws {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let name = "\(folder)/\(format.string(from: Date()))-live-\(getpid())"
        // Two sessions can start within a second; the second must not empty the log of the first.
        for path in [name + ".jsonl"] + (2..<10).map({ "\(name)-\($0).jsonl" }) {
            let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { continue }
            file = File(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), path: path)
            (scope, tally) = ([:], nil)
            return
        }
        throw CommandError(message: "cannot write log")
    }

    private init(file: File, scope: [String: Any], tally: Tally?) { (self.file, self.scope, self.tally) = (file, scope, tally) }

    /// The same file, with `fields` on every line. A late line of a cancelled request keeps the task it came from.
    func scoped(_ fields: [String: Any]) -> LiveRunLog { LiveRunLog(file: file, scope: scope.merging(fields) { $1 }, tally: tally) }

    /// The log of one task, which also adds up what the task uses.
    func task(_ number: Int) -> LiveRunLog { LiveRunLog(file: file, scope: scope.merging(["task": number]) { $1 }, tally: Tally()) }

    /// What the task of this log has used so far. Nil outside a task and while nothing is counted.
    var usage: TaskUsage? { tally?.usage }

    /// This process is still writing the log at `path`.
    static func isOpen(_ path: String) -> Bool { File.isOpen(path) }

    public func write(_ event: String, at time: Double = nowMs(), _ fields: [String: Any] = [:]) {
        let record = scope.merging(fields) { $1 }.merging(["event": event, "t_ms": (time * 10).rounded() / 10, "brain": "live"]) { $1 }
        guard let clean = TraceSchema.clean(record),
              var data = try? JSONSerialization.data(withJSONObject: clean.mapValues(\.json), options: .sortedKeys) else { return }
        tally?.take(clean)
        data.append(0x0A)
        file.write(data)
    }

    /// `frame` is the one the model had; `current` the newest in memory when the command started.
    /// `position` counts earlier commands of the same response, whose own effects also change the screen.
    /// `stale` says the screen changed somewhere, not that the command was refused.
    /// `dry_run` tells this from a preview in the log of an older version, where it could be true.
    /// `unreadable` says that Accessibility could not read what the command acted on.
    /// `posted` is the real input that went out, also when the command was refused halfway.
    func command(_ step: Step, _ outcome: Outcome, on frame: LiveFrame, current: LiveFrame?, position: Int, readyAt: Double,
                 action: Int?, state: ActionRecord.State, utterance: Int, guardMs: Double? = nil,
                 posted: (first: Double, count: Int)? = nil, wokeEarly: Bool = false, unreadable: Bool = false) {
        let cells = current?.changedCells(since: frame) ?? 0, stale = current?.differsMaterially(from: frame) ?? false
        var fields: [String: Any] = ["name": step.name, "frame_ms": frame.capturedAt, "position": position, "stale": stale,
                                     "changed_cells": cells, "utterance": utterance, "ready_ms": readyAt, "dry_run": false]
        if let action { fields.merge(["action": action, "state": state.rawValue]) { $1 } }
        if case .type(let text) = step.command { fields["text_length"] = text.count }
        if case .wait = step.command { fields["woke_early"] = wokeEarly }
        if unreadable { fields["unreadable"] = true }
        fields["patch_changed"] = outcome.changed
        fields["guard_ms"] = guardMs
        fields["posted_ms"] = posted?.first
        fields["posts"] = posted?.count
        switch outcome {
        case .executed(let started, let finished, _):
            fields["started_ms"] = started
            write("command_executed", at: finished, fields)
        case .refused(let code, _, _, _):
            fields["reason"] = code
            fields["stale"] = stale || code == "stale"
            write("command_refused", fields)
        }
    }
}

func tokenFields(_ response: [String: Any]?) -> [String: Any] {
    let usage = response?["usage"] as? [String: Any]
    let details = (usage?["input_tokens_details"] ?? usage?["input_token_details"]) as? [String: Any]
    return ["input_tokens": usage?["input_tokens"], "cached_tokens": details?["cached_tokens"],
            "cache_write_tokens": details?["cache_write_tokens"], "output_tokens": usage?["output_tokens"]].compactMapValues { $0 }
}
