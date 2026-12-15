import Foundation
import SkySteerCore

public typealias LiveReader = @Sendable (URLRequest, LiveRunLog?, @escaping @Sendable () -> Void, (String) -> Void) async throws -> Void

/// Streams /v1/responses and runs each line the moment its newline arrives, without waiting for a new frame.
/// A request cannot take in anything new once it is sent, so new words or a materially changed screen cancel
/// the stream and start another. Every post goes through `gate`; stop, takeover and new words advance it.
@MainActor public final class LiveBrain {
    struct Words {
        let utterance: Int, text: String
        var final = true, heard = true
        let at: Double
    }

    private enum Piece { case first(Double), line(String, Double) }

    public let gate = LiveGate()
    public let options: LiveOptions
    private let key: String
    private let frames: LiveFrameSource
    private let desktop: LiveDesktop
    private let executor: Executor
    private let log: LiveRunLog?
    private let onEvent: (LabEvent) -> Void
    private let reader: LiveReader

    private var history: [[String: Any]] = []
    private var pending: [Words] = [], told: Set<Int> = []
    private let wake = AsyncStream<Void>.makeStream()
    private var taskOpen = false, stopRequested = false, halfHeard = false
    private var unfinished: Int?
    private var streaming = false, screenReplans = 0, turnCount = 0
    private var readerTask: Task<Void, Never>?, running: Task<Outcome, Never>?, loop: Task<Void, Never>?
    private var current: (utterance: Int, partialAt: Double?) = (0, nil)
    private var utterances = 0
    private var ended: Set<Int> = []
    private var lastGuardMs: Double?
    public private(set) var isConfirming = false

    public init(options: LiveOptions, key: String, frames: LiveFrameSource, desktop: LiveDesktop, sink: any InputSink,
                log: LiveRunLog?, confirm: @escaping @Sendable (ConfirmRequest) async -> Bool,
                onEvent: @escaping (LabEvent) -> Void, reader: LiveReader? = nil) {
        (self.options, self.key, self.frames, self.desktop, self.log, self.onEvent)
            = (options, key, frames, desktop, log, onEvent)
        self.reader = reader ?? { request, log, first, line in
            try await LiveAPI.read(request, log: log, onFirst: first, onLine: line)
        }
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
        executor.isInstructionComplete = { [weak self] in self?.unfinished == nil }
        executor.waitForInstruction = { [weak self] in
            while self?.unfinished != nil { try await Task.sleep(nanoseconds: 10_000_000) }
            return self?.halfHeard == false
        }
        executor.checkUser = { [weak self] in
            guard let self else { throw CancellationError() }
            if self.stopRequested { throw Refusal(code: "stopped", message: "the user stopped", reason: .cancelled) }
        }
        executor.ask = { [weak self] request in
            guard let self else { return false }
            self.isConfirming = true
            defer { self.isConfirming = false }
            return await confirm(request)
        }
        executor.emit = { [weak self] event in self?.emit(event) }
        executor.onGuard = { [weak self] ms in self?.lastGuardMs = ms }
    }

    public var run: Int { gate.ticket }
    public var isTaskOpen: Bool { taskOpen }

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.runLoop() }
    }

    // MARK: Input

    /// Typed text, or a voice transcript that is already final.
    public func submit(_ text: String) {
        hear(text: text, utterance: nil, final: true)
    }

    /// Words that start a task, continue an unfinished sentence, or correct the open task.
    /// Pass the utterance of an earlier partial to say the speaker went on.
    public func hear(text raw: String, utterance: Int?, final: Bool, heard: Bool = true) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let id = utterance ?? newUtterance()
        let words = Words(utterance: id, text: text, final: final, heard: heard, at: nowMs())
        log?.write(final ? "text_submitted" : "partial_submitted", at: words.at, ["utterance": id])
        if !words.final { unfinished = id } else if unfinished == id { unfinished = nil }
        if !words.heard { halfHeard = true }
        pending.removeAll { $0.utterance == id }
        pending.append(words)
        if taskOpen && !stopRequested {
            replan("words")
            running?.cancel()
        }
        let ticket = gate.advance()
        emit(LabEvent(final ? .instruction : .preparing, run: ticket, note: text))
        if !taskOpen {
            taskOpen = true
            wake.continuation.yield()
        }
    }

    /// The utterance most recently heard as a partial, if it has not ended.
    public var openUtterance: Int? { unfinished }

    /// The final transcript said nothing new: whatever is running goes on.
    public func confirmSpeech(heard: Bool = true) {
        if !heard { halfHeard = true }
        unfinished = nil
    }

    /// Ends the open task without asking the model. Takeover and stop both land here.
    public func stopTask(_ reason: Rejection = .cancelled) {
        let old = gate.ticket
        gate.advance()
        (unfinished, pending) = (nil, [])
        guard taskOpen, !stopRequested else { return }
        log?.write("task_stopped", ["reason": reason.rawValue])
        stopRequested = true
        replan("stop")
        running?.cancel()
        end(old, LabEvent(.stopped, run: old, reason: reason, note: reason.text))
    }

    public func shutdown() {
        stopTask(.cancelled)
        wake.continuation.finish()
        loop?.cancel()
        readerTask?.cancel()
    }

    /// Takes the slow first-request cost with a synthetic image. Runs no command.
    public func prime() {
        let frame = SyntheticScreen.frame()
        let body = LiveAPI.body(options: options, history: [], words: ["role": "user", "content": "Instruction: none yet. Write done."],
                                frame: frame, speakerStillTalking: false)
        guard let request = try? LiveAPI.request(options: options, key: key, body: body) else { return }
        let log = log
        Task.detached {
            let first = await LiveAPI.prime(request)
            log?.write("prime_done", first.map { ["first_output_ms": ($0 * 10).rounded() / 10] } ?? [:])
        }
    }

    private func newUtterance() -> Int {
        utterances += 1
        return utterances
    }

    // MARK: Tasks

    private func runLoop() async {
        for await _ in wake.stream {
            let run = gate.ticket
            do {
                try await task()
            } catch is CancellationError {
            } catch let error as CommandError {
                end(gate.ticket, LabEvent(.failed, run: gate.ticket, reason: .modelFailed, note: error.message))
            } catch let error as URLError {
                end(gate.ticket, LabEvent(.failed, run: gate.ticket, reason: .modelFailed, note: redact(error.localizedDescription)))
            } catch {
                end(run, LabEvent(.failed, run: gate.ticket, reason: .modelFailed, note: "the request failed"))
            }
            (unfinished, halfHeard, stopRequested) = (pending.last { !$0.final }?.utterance, pending.contains { !$0.heard }, false)
            // Words that came in while the last task was ending start the next one.
            if pending.isEmpty { taskOpen = false } else { wake.continuation.yield() }
            if Task.isCancelled { return }
        }
    }

    private func replan(_ reason: String) {
        guard streaming else { return }
        streaming = false
        log?.write("stream_cancelled", ["reason": reason])
        readerTask?.cancel()
    }

    private func task() async throws {
        screenReplans = 0
        history = Array(history.suffix(30))
        var settleFrom: Double?, first = true
        for _ in 0..<options.maxTurns {
            try Task.checkCancellation()
            if stopRequested { break }
            let frame: LiveFrame? = if let settleFrom { await frames.settled(after: settleFrom, settle: options.settle) }
                else { frames.latest }
            guard let frame else { throw CommandError(message: "no screen frame") }
            if stopRequested { break }
            takeWords(first: first)
            first = false
            let result = try await turn(frame)
            settleFrom = result.lastRun
            // Until the sentence ends there is nothing more to do, unless the screen changed under the plan.
            if !result.cut {
                while unfinished != nil, pending.isEmpty, !stopRequested { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            if stopRequested { break }
            if result.finished, pending.isEmpty {
                let run = gate.ticket
                return end(run, LabEvent(.finished, run: run, note: result.note ?? "Done"))
            }
        }
        if stopRequested {
            history.append(["role": "user", "content": "The user stopped this task. Do not continue it."])
        } else {
            let run = gate.ticket
            end(run, LabEvent(.failed, run: run, reason: .maxTurns, note: Rejection.maxTurns.text))
        }
    }

    private func takeWords(first: Bool) {
        for (index, words) in pending.enumerated() {
            let lead = told.contains(words.utterance) ? "The speaker went on. The whole instruction is now: "
                : first && index == 0 ? "Instruction: " : "New words from the user: "
            history.append(["role": "user", "content": lead + words.text])
            told.insert(words.utterance)
            current = (words.utterance, words.final ? nil : words.at)
        }
        pending = []
    }

    /// `finished`: the model says it is done. `lastRun`: when the last command ended. `cut`: the screen cancelled the stream.
    private func turn(_ frame: LiveFrame) async throws -> (finished: Bool, note: String?, lastRun: Double?, cut: Bool) {
        let body = LiveAPI.body(options: options, history: history, words: nil, frame: frame, speakerStillTalking: unfinished != nil)
        let request = try LiveAPI.request(options: options, key: key, body: body)
        let utterance = current.utterance, partialAt = current.partialAt
        let windows = desktop.windows()
        let (pieces, continuation) = AsyncThrowingStream<Piece, Error>.makeStream()
        let log = log, read = reader
        turnCount += 1
        streaming = true
        let turn = turnCount, run = gate.ticket, started = nowMs()
        emit(LabEvent(.request, run: run, turn: turn, frameID: frame.id))
        // Reading on its own task keeps arrival times right while a command is still running.
        let readerTask = Task.detached { [weak self] in
            let failure: Error?
            do {
                try await read(request, log, { continuation.yield(.first(nowMs())) }) { continuation.yield(.line($0, nowMs())) }
                failure = nil
            } catch { failure = error }
            await self?.readerEnded(turn)
            continuation.finish(throwing: Task.isCancelled ? nil : failure)
        }
        self.readerTask = readerTask
        let watcher = Task { [weak self] in await self?.watchScreen(since: frame) }
        defer { readerTask.cancel(); watcher.cancel(); streaming = false }

        var said: [String] = [], results: [String] = [], finished = false, note: String?, commands = 0, lastRun: Double?
        for try await piece in pieces {
            if !pending.isEmpty || stopRequested { break } // the user changed the plan, so the rest of it must not run
            guard case .line(let line, let arrived) = piece else {
                if case .first(let at) = piece {
                    emit(LabEvent(.firstDelta, run: run, turn: turn, frameID: frame.id, ms: at - started))
                }
                continue
            }
            if commands == options.maxCommandsPerTurn { results.append("only \(commands) commands run per turn"); break }
            said.append(line)
            let step: Step
            do { step = try Step(line: line) } catch let error as CommandError {
                results.append(error.message) // later lines assumed this one ran, so drop them
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: error.message))
                break
            }
            if step.command == .done {
                finished = true
                let remark = line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init)
                note = remark?.isEmpty == false ? String(remark!.prefix(200)) : nil
                break
            }
            log?.write("command_ready", at: arrived, ["name": step.name, "frame_ms": frame.capturedAt, "utterance": utterance])
            emit(LabEvent(.command, run: run, turn: turn, frameID: frame.id, verb: step.verb))
            let latest = frames.latest
            lastGuardMs = nil
            let context = StepContext(run: run, turn: turn, frame: frame, windows: windows)
            let task = Task { [executor] in await executor.perform(step, context) }
            running = task
            let outcome = await task.value
            running = nil
            log?.command(step, outcome, on: frame, current: latest, position: commands, readyAt: arrived, dryRun: executor.dryRun,
                         utterance: utterance, partialAt: partialAt, guardMs: lastGuardMs)
            switch outcome {
            case .executed:
                emit(LabEvent(executor.dryRun ? .dryRun : .posted, run: run, turn: turn, frameID: frame.id, verb: step.verb,
                              ms: nowMs() - started, changed: outcome.changed))
            case .refused(_, let message, let reason, let changed):
                if gate.isCurrent(run) {
                    emit(LabEvent(.rejected, run: run, turn: turn, frameID: frames.latest?.id, verb: step.verb, reason: reason,
                                  changed: changed, note: message))
                }
                // Without a live takeover monitor nothing may be posted; asking the model again cannot fix that.
                if reason == .listeningLost { stopTask(.listeningLost) }
            }
            results.append("\(step.name): \(outcome.forModel)")
            commands += 1
            screenReplans = 0
            if outcome.ran { lastRun = nowMs() }
            // A refused command means the plan no longer fits the screen: drop the rest and look again.
            if !outcome.ran { break }
        }
        try Task.checkCancellation()
        if !said.isEmpty { history.append(["role": "assistant", "content": said.joined(separator: "\n")]) }
        if !results.isEmpty { history.append(["role": "user", "content": "Results:\n" + results.joined(separator: "\n")]) }
        // A complete but empty answer means there is nothing to do. A cancelled stream is not an answer.
        let cut = readerTask.isCancelled && pending.isEmpty && !stopRequested
        return (finished || (said.isEmpty && !readerTask.isCancelled), note, lastRun, cut)
    }

    private func readerEnded(_ turn: Int) { if turn == turnCount { streaming = false } }

    /// A screen that never rests must not cancel every stream: after two in a row without a command, one runs to the end.
    private func watchScreen(since frame: LiveFrame) async {
        while screenReplans < 2, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(1_000_000_000 / max(1, options.fps)))
            guard streaming, let latest = frames.latest, latest.differsMaterially(from: frame) else { continue }
            screenReplans += 1
            return replan("screen")
        }
    }

    // MARK: Events

    private func emit(_ event: LabEvent) {
        guard !ended.contains(event.run) else { return }
        onEvent(event)
    }

    /// Each run gets at most one terminal event.
    private func end(_ run: Int, _ event: LabEvent) {
        guard ended.insert(run).inserted else { return }
        onEvent(event)
    }
}
