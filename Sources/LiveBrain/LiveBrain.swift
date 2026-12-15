import Foundation
import Providers
import SkySteerCore

public typealias LiveReader = @Sendable (URLRequest, LiveRunLog?, @escaping @Sendable () -> Void, (String) -> Void) async throws -> Void

/// A press of Send: when it happened, and how long focus and the first picture took after it.
public struct Sent: Sendable {
    public let at: Double, waitMs: Double, focusReady: Bool
    public init(at: Double, waitMs: Double, focusReady: Bool) { (self.at, self.waitMs, self.focusReady) = (at, waitMs, focusReady) }
}

/// Streams /v1/responses and runs each line the moment its newline arrives, without waiting for a new frame.
/// A request cannot take in anything new once it is sent, so new words, the user starting to speak, or a
/// materially changed screen cancel the stream and start another with the latest frame and the results so far.
/// Every post goes through `gate`; stop, takeover, speech and new words advance it, which voids older posts.
@MainActor public final class LiveBrain {
    struct Words {
        let utterance: Int, text: String
        var final = true, heard = true
        let at: Double
        var sent: Sent?
    }

    /// Filled in by the reader before it ends the stream.
    private final class ReplyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var reply: LiveSocket.Chain?, fallback = false
        var chain: LiveSocket.Chain? { get { lock.withLock { reply } } set { lock.withLock { reply = newValue } } }
        var fellBack: Bool { get { lock.withLock { fallback } } set { lock.withLock { fallback = newValue } } }
    }

    private enum Piece { case first(Double), line(String, Double) }

    /// Replies in a row that held no command before the task stops as unusable.
    static let maxEmptyReplies = 3

    public let gate = LiveGate()
    public let options: LiveOptions
    private let key: String
    private let frames: LiveFrameSource
    private let desktop: LiveDesktop
    private let executor: Executor
    private let log: LiveRunLog?
    /// The same log, marked with the open task, and with its latest request.
    private var taskLog: LiveRunLog?, requestLog: LiveRunLog?
    private var taskCount = 0, taskEnded = true, previewed = false
    private let onEvent: (LabEvent) -> Void
    private let reader: LiveReader
    /// The session's lasting connection. Nil means HTTPS for every request.
    private let socket: LiveSocket?
    /// What the next request may go on from instead of carrying the whole context.
    private var chain: LiveSocket.Chain?
    /// The socket could not serve this task, so the rest of it stays on HTTPS.
    private var socketFailed = false

    private var history: [[String: Any]] = []
    private var pending: [Words] = [], told: Set<Int> = []
    private let wake = AsyncStream<Void>.makeStream()
    private var taskOpen = false, stopRequested = false, halfHeard = false, speaking = false
    private var unfinished: Int?
    /// The ticket of the newest words taken in. A stop from before it is about something older.
    private var heardAt = 0
    private var streaming = false, screenReplans = 0, turnCount = 0, emptyReplies = 0
    private var readerTask: Task<Void, Never>?, running: Task<Outcome, Never>?, loop: Task<Void, Never>?
    private var current: (utterance: Int, partialAt: Double?) = (0, nil)
    private var ended: Set<Int> = []
    private var lastGuardMs: Double?
    /// Whether the open task has done anything, and why its last action was refused. A task whose every
    /// action was refused is not done, whatever the model says.
    private var acted = false, refusal: Rejection?
    /// The run the open task reports under. Changes with every instruction or correction.
    public private(set) var run = 0

    public init(options: LiveOptions, key: String, frames: LiveFrameSource, desktop: LiveDesktop, sink: any InputSink,
                log: LiveRunLog?, confirm: @escaping @Sendable (ConfirmRequest) async -> Bool,
                onEvent: @escaping (LabEvent) -> Void, reader: LiveReader? = nil,
                connect: (@Sendable () throws -> any ResponsesChannel)? = nil) {
        (self.options, self.key, self.frames, self.desktop, self.log, self.onEvent)
            = (options, key, frames, desktop, log, onEvent)
        socket = connect.map { LiveSocket(log: log, connect: $0) }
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
            if self.speaking { throw Refusal(code: "speaking", message: "the user started speaking", reason: .superseded) }
        }
        executor.ask = { [weak self] request in
            let log = self?.taskLog
            log?.write("approval_asked")
            let allowed = await confirm(request)
            log?.write("approval_answered", ["allowed": allowed])
            return allowed
        }
        executor.emit = { [weak self] event in self?.emit(event) }
        executor.onGuard = { [weak self] ms in self?.lastGuardMs = ms }
    }

    public var isTaskOpen: Bool { taskOpen }
    /// An approval question is open. Read by the takeover monitor from its own thread.
    public nonisolated var isConfirming: Bool { gate.isConfirming }

    public func start() {
        guard loop == nil else { return }
        socket?.open()
        loop = Task { [weak self] in await self?.runLoop() }
    }

    // MARK: Input

    /// Typed text, or a voice transcript that is already final.
    public func submit(_ text: String) {
        hear(text: text, utterance: nil, final: true)
    }

    /// Words that start a task, continue an unfinished sentence, or correct the open task.
    /// Pass the utterance of an earlier partial to say the speaker went on. Utterances are named by the gate
    /// ticket they began with, so a larger one was spoken later. `ticket` is a gate ticket the caller already
    /// took; when the gate has moved past it, something newer happened and the words are dropped.
    public func hear(text raw: String, utterance: Int?, final: Bool, heard: Bool = true, ticket: Int? = nil, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let ticket, !gate.isCurrent(ticket) { return }
        let ticket = ticket ?? gate.advance()
        let id = utterance ?? ticket
        let words = Words(utterance: id, text: text, final: final, heard: heard, at: nowMs(), sent: sent)
        log?.write(final ? "text_submitted" : "partial_submitted", at: words.at, ["utterance": id])
        if words.final, words.heard { halfHeard = false }
        settleUnfinished(with: id)
        if !words.final { unfinished = id }
        if !words.heard { halfHeard = true }
        speaking = false
        pending.removeAll { $0.utterance == id }
        pending.append(words)
        if taskOpen && !stopRequested {
            replan("words")
            running?.cancel()
        }
        (run, heardAt) = (ticket, ticket)
        emptyReplies = 0
        emit(LabEvent(final ? .instruction : .preparing, run: run, note: text))
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// The end of a sentence that a newer sentence has already interrupted. It becomes part of what the user
    /// asked for, but nothing runs until the newer words arrive.
    public func hearEarlier(text raw: String, utterance id: Int, ticket: Int, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if gate.isDiscarded(ticket) { return logDropped(sent, .superseded) }
        log?.write("text_submitted", ["utterance": id])
        heardAt = max(heardAt, ticket)
        if unfinished == id { unfinished = nil }
        pending.removeAll { $0.utterance == id }
        pending.append(Words(utterance: id, text: text, at: nowMs(), sent: sent))
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// Later words settle an earlier sentence. One whose end never came stays half heard, so nothing risky
    /// runs on it.
    private func settleUnfinished(with id: Int) {
        guard let open = unfinished else { return }
        if open < id { halfHeard = true }
        unfinished = nil
    }

    /// The final transcript said nothing new: whatever is running goes on, and nothing is redone.
    public func confirmSpeech(ticket: Int? = nil) {
        if let ticket, !gate.isCurrent(ticket) { return }
        unfinished = nil
        speaking = false
    }

    /// True while a spoken sentence has begun and its end has not been delivered.
    public var isAwaitingSpeech: Bool { speaking || unfinished != nil || gate.isSpeaking }

    /// The user started typing over whatever was said or running. Old posts and spoken words that no request
    /// has used yet are void from here on; the returned ticket belongs to the typed words.
    public func holdForTyping() -> Int {
        let ticket = gate.discardAndHold()
        socket?.open()
        (unfinished, halfHeard, pending) = (nil, false, [])
        holdForSpeech(ticket: ticket)
        return ticket
    }

    /// Waits until the keyboard is back with the user's app and the newest picture shows it, at most `FocusReturn.limit`.
    /// False when that could not be confirmed in time. Ends early when anything newer has happened since `ticket`.
    public func waitForFocus(sentAt: Double, ticket: Int) async -> Bool {
        var focus = FocusReturn(sentAt: sentAt)
        while gate.isCurrent(ticket) {
            let held = desktop.ownsKeyboard || desktop.frontApp().map { $0.pid == getpid() } ?? true
            switch focus.check(now: nowMs(), held: held, checkedAt: frames.checkedAt) {
            case .confirmed: return true
            case .timedOut: return false
            case .wait: try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        return false
    }

    /// Words that were refused because the user stopped or took over first. Says so instead of staying silent.
    public func reportDropped(_ reason: Rejection, sent: Sent? = nil) {
        logDropped(sent, reason)
        guard !taskOpen else { return }
        onEvent(LabEvent(.stopped, run: gate.ticket, reason: reason, note: reason.text))
    }

    /// A task the user sent that never began. It is still part of their history.
    public func logDropped(_ sent: Sent?, _ reason: Rejection) {
        guard let sent else { return }
        log?.write("send_dropped", ["sent_ms": sent.at, "wall_ms": Self.wallMs(at: sent.at), "dry_run": executor.dryRun,
                                    "reason": reason.rawValue])
    }

    private static func wallMs(at time: Double) -> Double { Date().timeIntervalSince1970 * 1000 - (nowMs() - time) }

    private func openTask() {
        taskOpen = true
        taskCount += 1
        (taskEnded, previewed) = (false, false)
        taskLog = log?.scoped(["task": taskCount])
        let start = pending.first.map { $0.sent?.at ?? $0.at } ?? nowMs()
        taskLog?.write("task_started", ["sent_ms": start, "wall_ms": Self.wallMs(at: start), "dry_run": executor.dryRun])
    }

    private func closeTask(_ outcome: String, reason: Rejection? = nil, failure: String? = nil) {
        guard !taskEnded else { return }
        taskEnded = true
        var fields: [String: Any] = ["outcome": outcome]
        fields["reason"] = reason?.rawValue
        fields["failure"] = failure
        taskLog?.write("task_ended", fields)
    }

    /// The user started speaking, or went on after a short pause. The current command and stream are dropped
    /// at once; the task waits for the words, which correct it, or for a stop. The caller has already advanced
    /// the gate and passes that ticket, so a late call cannot hold anything newer.
    public func holdForSpeech(ticket: Int) {
        guard gate.isCurrent(ticket) else { return }
        speaking = true
        guard taskOpen, !stopRequested else {
            socket?.open()
            return
        }
        taskLog?.write("speech_hold")
        replan("speech")
        running?.cancel()
    }

    /// Ends the open task without asking the model. Takeover, lost monitoring and stop all land here.
    /// `advance` is false when the caller already moved the gate, so words said since then survive. It passes the
    /// `ticket` of its stop: from another thread the stop can get here after newer words, which it must leave alone.
    /// A lost monitor is never out of date.
    public func stopTask(_ reason: Rejection = .cancelled, advance: Bool = true, ticket: Int? = nil) {
        if let ticket, heardAt > ticket, reason != .listeningLost { return }
        if advance { gate.advance(stop: true) }
        // Words that came in after an earlier stop and have no task yet.
        if stopRequested { pending.forEach { logDropped($0.sent, reason) } }
        (unfinished, pending, speaking) = (nil, [], gate.isSpeaking)
        guard taskOpen, !stopRequested else {
            // Without the monitor no later task can act either, so this is worth saying even when idle.
            if reason == .listeningLost { reportDropped(reason) }
            return
        }
        taskLog?.write("task_stopped", ["reason": reason.rawValue])
        stopRequested = true
        replan("stop")
        running?.cancel()
        end(run, LabEvent(.stopped, run: run, reason: reason, note: reason.text))
    }

    public func shutdown() {
        stopTask(.cancelled)
        wake.continuation.finish()
        loop?.cancel()
        readerTask?.cancel()
        socket?.close()
    }

    /// Takes the slow first-request cost with a synthetic image. Runs no command and sends no screen.
    public func prime() { Self.prime(options: options, key: key, log: log) }

    /// The same request whatever speed the session uses.
    nonisolated static func primeRequest(options: LiveOptions, key: String) throws -> URLRequest {
        var options = options
        options.effort = ExecuteSpeed.standard.effort
        let body = LiveAPI.body(options: options, history: [], words: ["role": "user", "content": "Instruction: none yet. Write done."],
                                frame: SyntheticScreen.frame(), speakerStillTalking: false)
        return try LiveAPI.request(options: options, key: key, body: body)
    }

    public nonisolated static func prime(options: LiveOptions, key: String, log: LiveRunLog? = nil) {
        guard let request = try? primeRequest(options: options, key: key) else { return }
        Task.detached {
            let first = await LiveAPI.prime(request)
            log?.write("prime_done", first.map { ["first_output_ms": ($0 * 10).rounded() / 10] } ?? [:])
        }
    }

    // MARK: Tasks

    private func runLoop() async {
        for await _ in wake.stream {
            do {
                try await task()
            } catch is CancellationError {
            } catch { fail(error) }
            closeTask("replaced")
            (unfinished, halfHeard, stopRequested) = (pending.last { !$0.final }?.utterance, pending.contains { !$0.heard }, false)
            // Words that came in while the last task was ending start the next one.
            if pending.isEmpty { taskOpen = false } else {
                openTask()
                wake.continuation.yield()
            }
            if Task.isCancelled { return }
        }
    }

    /// A failure of the old plan must not end the run that newer words just started.
    private func fail(_ error: Error) {
        guard pending.isEmpty, !stopRequested else { return }
        let rejection = error as? Rejection
        end(run, LabEvent(.failed, run: run, reason: rejection ?? .modelFailed, note: rejection?.text ?? Self.failure(error)?.hint),
            failure: rejection == nil ? Self.failure(error)?.code ?? "other" : nil)
    }

    /// The kind of a failed request. Server text never gets past here.
    private nonisolated static func failure(_ error: Error) -> ProviderError? {
        error as? ProviderError ?? (error as? URLError).map { ProviderError.from($0) }
    }

    private func replan(_ reason: String) {
        guard streaming else { return }
        streaming = false
        requestLog?.write("stream_cancelled", ["reason": reason])
        readerTask?.cancel()
    }

    private func task() async throws {
        screenReplans = 0
        emptyReplies = 0
        executor.forgetClick()
        (acted, refusal) = (false, nil)
        // A task starts from the text of earlier ones, never from their pictures.
        (chain, socketFailed) = (nil, false)
        history = Array(history.suffix(30))
        var lookAt: Double?, click: ClickResult?, first = true
        for _ in 0..<options.maxTurns {
            try Task.checkCancellation()
            var frame: LiveFrame?
            // While the user is speaking nothing runs; the words that follow decide what happens. Both can also
            // begin while the screen settles, so a picture is sent only when neither did.
            repeat {
                while mustHold { try await Task.sleep(nanoseconds: 10_000_000) }
                if stopRequested { break }
                frame = if let lookAt { await frames.settled(at: lookAt, after: click) } else { frames.latest }
            } while mustHold
            if stopRequested { break }
            guard let frame else { throw Rejection.streamStalled }
            // Real input that could not be posted is not worth a request or a screenshot. Posting checks again.
            do { try (executor.sink as? any PreparedInputSink)?.checkListening() } catch {
                stopTask(.listeningLost)
                break
            }
            takeWords(first: first)
            first = false
            let result = try await turn(frame)
            click = result.pacing.click
            lookAt = result.pacing.lookAt(settle: options.settle, interval: 1000 / max(1, options.fps))
            // Until the sentence ends there is nothing more to do, unless the screen changed under the plan.
            if !result.cut {
                while unfinished != nil, pending.isEmpty, !stopRequested { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            if stopRequested { break }
            if result.finished, pending.isEmpty, !acted, let refusal {
                taskLog?.write("done_without_action", ["reason": refusal.rawValue])
                return end(run, LabEvent(.failed, run: run, reason: refusal, note: refusal.text))
            }
            if result.finished, pending.isEmpty {
                return end(run, LabEvent(.finished, run: run, note: result.note ?? "Done"))
            }
            if emptyReplies >= Self.maxEmptyReplies {
                return end(run, LabEvent(.failed, run: run, reason: .invalid, note: "The model gave no command it could run."))
            }
        }
        if stopRequested {
            history.append(["role": "user", "content": "The user stopped this task. Do not continue it."])
        } else if pending.isEmpty {
            end(run, LabEvent(.failed, run: run, reason: .maxTurns, note: Rejection.maxTurns.text))
        }
    }

    /// The user is speaking, or stopped from another thread and `stopTask` is still on its way here.
    private var mustHold: Bool { !stopRequested && (speaking || gate.isSpeaking || gate.wasStopped(since: heardAt)) }

    private func takeWords(first: Bool) {
        for (index, words) in pending.enumerated() {
            let lead = told.contains(words.utterance) ? "The speaker went on. The whole instruction is now: "
                : first && index == 0 ? "Instruction: " : "New words from the user: "
            history.append(["role": "user", "content": lead + words.text])
            // A different instruction is judged by its own actions.
            if !told.contains(words.utterance) { (acted, refusal) = (false, nil) }
            told.insert(words.utterance)
            current = (words.utterance, words.final ? nil : words.at)
            var fields: [String: Any] = ["utterance": words.utterance, "sent_ms": words.sent?.at ?? words.at, "typed": words.sent != nil]
            fields["wait_ms"] = words.sent?.waitMs
            fields["focus_ready"] = words.sent?.focusReady
            taskLog?.write("words_used", fields)
        }
        pending = []
    }

    /// `finished`: the model wrote done, or a rehearsal showed its one step. `cut`: the screen cancelled the stream.
    private func turn(_ frame: LiveFrame) async throws -> (finished: Bool, note: String?, pacing: Pacing, cut: Bool) {
        // While the speaker may still be talking the prompt allows an empty reply; it is not a failure.
        let talking = unfinished != nil
        let request = LiveRequest(options: options, history: history, frame: frame, speakerStillTalking: talking, chain: chain)
        chain = nil
        let utterance = current.utterance, partialAt = current.partialAt
        let windows = desktop.windows()
        let (pieces, continuation) = AsyncThrowingStream<Piece, Error>.makeStream()
        turnCount += 1
        let log = taskLog?.scoped(["request": turnCount]), read = reader
        requestLog = log
        let socket = socketFailed ? nil : socket, key = key, box = ReplyBox()
        streaming = true
        let turn = turnCount, run = self.run, started = nowMs()
        emit(LabEvent(.request, run: run, turn: turn, frameID: frame.id))
        // Reading on its own task keeps arrival times right while a command is still running.
        let readerTask = Task.detached { [weak self] in
            let failure: Error?
            do {
                let first: @Sendable () -> Void = { continuation.yield(.first(nowMs())) }
                let line: (String) -> Void = { continuation.yield(.line($0, nowMs())) }
                do {
                    guard let socket else { throw LiveSocket.Unavailable(reason: "") }
                    box.chain = try await socket.respond(request, log: log, onFirst: first, onLine: line)
                } catch let problem as LiveSocket.Unavailable {
                    if socket != nil {
                        box.fellBack = true
                        log?.write("transport_fallback", ["reason": problem.reason])
                    }
                    try Task.checkCancellation()
                    try await read(request.http(key: key), log, first, line)
                }
                failure = nil
            } catch {
                failure = error
                if !Task.isCancelled { log?.write("request_failed", ["failure": Self.failure(error)?.code ?? "other"]) }
            }
            await self?.readerEnded(turn)
            continuation.finish(throwing: Task.isCancelled ? nil : failure)
        }
        self.readerTask = readerTask
        let watcher = Task { [weak self] in await self?.watchScreen(since: frame, turn: turn) }
        defer { readerTask.cancel(); watcher.cancel(); streaming = false }

        var said: [String] = [], results: [String] = [], finished = false, note: String?, commands = 0, pacing = Pacing()
        var lineCount = 0, skipped = 0, refused = false, invalid: String?
        var lost: Error?
        do { for try await piece in pieces {
            // The user changed the plan, started speaking or stopped, or the screen changed under it, so the rest
            // of it must not run, whether or not it has already arrived.
            if !pending.isEmpty || stopRequested || speaking || readerTask.isCancelled { break }
            guard case .line(let line, let arrived) = piece else {
                if case .first(let at) = piece {
                    emit(LabEvent(.firstDelta, run: run, turn: turn, frameID: frame.id, ms: at - started))
                }
                continue
            }
            if commands == options.maxCommandsPerTurn { results.append("only \(commands) commands run per turn"); break }
            said.append(line)
            lineCount += 1
            let step: Step
            do { step = try Step(line: line) } catch let error as CommandError {
                // Only the fixed command name and reason code are logged, never the line itself.
                log?.write("line_rejected", ["name": Step.knownName(in: line) ?? "other", "reason": error.code, "line": lineCount, "utterance": utterance])
                if error.code == CommandError.notACommand {
                    // Explanatory text is never executed; the commands around it still are.
                    skipped += 1
                    continue
                }
                results.append(error.message) // later lines assumed this one ran, so drop them
                invalid = error.code
                refusal = .invalid
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model wrote a command SkySteer could not read."))
                break
            }
            if step.command == .done {
                // Nothing is finished while the sentence goes on, or when the reply explained instead of acting.
                if talking || (commands == 0 && skipped > 0) { break }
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
                         utterance: utterance, partialAt: partialAt, guardMs: lastGuardMs, posted: executor.posted, wokeEarly: executor.wokeEarly)
            switch outcome {
            case .executed:
                let isWait = step.name == "wait"
                if !isWait { acted = true }
                if executor.dryRun, !isWait {
                    // Nothing really happened, so the screen will not show a result: the lines after this one, or
                    // another look, would plan on a step that was never taken.
                    let preview = "Would \(step.summary)."
                    emit(LabEvent(.dryRun, run: run, turn: turn, frameID: frame.id, verb: step.verb,
                                  ms: nowMs() - started, changed: outcome.changed, note: preview))
                    (finished, note, previewed) = (true, preview, true)
                } else {
                    emit(LabEvent(executor.dryRun ? .waitEnded : .posted, run: run, turn: turn, frameID: frame.id, verb: step.verb,
                                  ms: nowMs() - started, changed: outcome.changed))
                }
            case .refused(let code, let message, let reason, let changed):
                refused = true
                // An interruption by the user is not a failure of the action.
                if !["superseded", "speaking", "stopped", "cancelled"].contains(code) { refusal = reason }
                if gate.isCurrent(run) {
                    emit(LabEvent(.rejected, run: run, turn: turn, frameID: frames.latest?.id, verb: step.verb, reason: reason,
                                  changed: changed, note: message))
                }
                // Without a live takeover monitor nothing may be posted; asking the model again cannot fix that.
                if reason == .listeningLost { stopTask(.listeningLost) }
                // A refused approval ends the task; what already ran stays. Words that arrived since the answer
                // have moved the gate on, and then they decide instead.
                if reason == .declined, gate.advance(from: run, stop: true) != nil { stopTask(.declined, advance: false) }
            }
            let wokeEarly = step.name == "wait" && outcome.ran && executor.wokeEarly
            results.append("\(step.name): " + (wokeEarly ? "the screen changed, so the lines after it did not run; look at the new image"
                                              : finished ? "only previewed in rehearsal; it was not done, so the screen shows no result"
                                              : outcome.forModel))
            commands += 1
            screenReplans = 0
            if outcome.ran, step.name == "wait" { (pacing.wait, pacing.click) = (nowMs(), nil) }
            // Text that was only partly typed changed the screen too.
            else if outcome.ran || executor.posted != nil {
                let now = nowMs(), isOnly = commands == 1 && outcome.ran, pixel = step.coordinates.first
                pacing.click = isOnly ? executor.beforeClick.flatMap { before in
                    pixel.map { ClickResult(before: before, pixel: CGPoint(x: $0.0, y: $0.1), at: now) }
                } : nil
                pacing.input = now
            }
            // A refused command means the plan no longer fits the screen: drop the rest and look again.
            if !outcome.ran || wokeEarly || finished { break }
        } } catch { lost = error }
        let cancelled = readerTask.isCancelled
        if lost != nil {
            // What already ran must reach the next request, or the model would do it again.
            if commands > 0 { results.append("The connection was lost, so the rest of your reply did not arrive or run.") }
        } else if !finished, commands == 0, !cancelled, pending.isEmpty, !stopRequested, !speaking, !(talking && invalid == nil) {
            // A reply with nothing to run is not an answer, and never counts as done.
            emptyReplies += 1
            let reason = invalid ?? (lineCount == 0 ? "empty_reply" : skipped > 0 ? "text_only" : "no_command")
            log?.write("no_command", ["reason": reason, "lines": lineCount, "utterance": utterance, "streak": emptyReplies])
            if invalid == nil {
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model replied without a command."))
            }
            results.append("Your reply had no command SkySteer can run. Reply only with commands from the list, one per line.")
        } else if commands > 0 {
            emptyReplies = 0
        }
        if !said.isEmpty { history.append(["role": "assistant", "content": said.joined(separator: "\n")]) }
        if box.fellBack { socketFailed = true }
        // The next request may carry only what is new if the model's own memory of this turn is exactly what happened:
        // a whole reply, every line of it run, and no half sentence behind it.
        if commands > 0, commands == lineCount, !refused, !talking, lost == nil, !cancelled, var next = box.chain, next.lines == lineCount {
            next.from = history.count
            chain = next
        }
        if !results.isEmpty { history.append(["role": "user", "content": "Results:\n" + results.joined(separator: "\n")]) }
        try Task.checkCancellation()
        if let lost, !finished { throw lost }
        let cut = cancelled && !finished && pending.isEmpty && !stopRequested && !speaking
        return (finished, note, pacing, cut)
    }

    private func readerEnded(_ turn: Int) { if turn == turnCount { streaming = false } }

    /// A screen that never rests must not cancel every stream: after two in a row without a command, one runs to the end.
    private func watchScreen(since frame: LiveFrame, turn: Int) async {
        while screenReplans < 2 {
            // Cancelled here means its request is over; another one may already be streaming.
            do { try await Task.sleep(nanoseconds: UInt64(1_000_000_000 / max(1, options.fps))) } catch { return }
            guard turn == turnCount else { return }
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
    private func end(_ run: Int, _ event: LabEvent, failure: String? = nil) {
        // A task opened by the end of an earlier sentence still has the run of the task before it, which has ended.
        closeTask(event.kind == .finished ? (previewed ? "previewed" : "finished") : event.kind == .failed ? "failed" : "stopped",
                  reason: event.reason, failure: failure)
        guard ended.insert(run).inserted else { return }
        onEvent(event)
    }
}
