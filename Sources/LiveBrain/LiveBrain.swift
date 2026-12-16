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
        /// The user's Continue, which brings no words.
        var isContinue: Bool { text.isEmpty }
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

    public let gate: LiveGate
    public let options: LiveOptions
    private let key: String
    private let frames: LiveFrameSource
    private let desktop: LiveDesktop
    private let executor: Executor
    private let log: LiveRunLog?
    /// The same log, marked with the open task, and with its latest request.
    private var taskLog: LiveRunLog?, requestLog: LiveRunLog?
    private var taskCount = 0, taskEnded = true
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
    /// The unfinished sentence a request has already used, and where the history was before it.
    private var half: (utterance: Int, start: Int)?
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
    /// Real input went out since the task opened, whichever of its instructions it was for.
    private var posted = false
    /// What the open task was asked and has done.
    private var ledger = Ledger()
    /// Commands sent since the newest picture the model has seen, with what already shows that they worked.
    private var unseen: [(id: Int, evidence: Executor.Evidence)] = []
    /// The model said done and now only looks whether it is. Nothing is sent to the Mac meanwhile: one more press of a
    /// button to be sure would already be a second message. New words or the user's Continue end it.
    private var verifying = false, looks = 0
    /// When the last real input ended. Only a picture known to be newer can show what it did.
    private var lastInputAt: Double?
    /// A task that ended before it was finished, kept so that it can go on with what it has already done. It stays the
    /// truth until a request has used it, also when newer words have opened a task that is still waiting to begin.
    private var interrupted: (ledger: Ledger, reason: String)?
    /// The part of the screen the model asked to see closely, for the next request.
    private var closeUp: CGRect?
    /// Parts of the screen that move by themselves, such as a video. They cancel a reply once, not again and again.
    private var restless: Set<Int> = []
    /// The windows there were when the request was made.
    private var seenWindows: [Int] = []
    /// The run the open task reports under. Changes with every instruction or correction.
    public private(set) var run = 0

    public init(options: LiveOptions, key: String, frames: LiveFrameSource, desktop: LiveDesktop, sink: any InputSink,
                gate: LiveGate = LiveGate(), log: LiveRunLog?, onEvent: @escaping (LabEvent) -> Void, reader: LiveReader? = nil,
                connect: (@Sendable () throws -> any ResponsesChannel)? = nil) {
        (self.options, self.key, self.frames, self.desktop, self.gate, self.log, self.onEvent)
            = (options, key, frames, desktop, gate, log, onEvent)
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
        executor.onGuard = { [weak self] ms in self?.lastGuardMs = ms }
    }

    public var isTaskOpen: Bool { taskOpen }
    /// Whether there is unfinished work to go on with.
    public var canContinue: Bool { !taskOpen && interrupted != nil }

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

    /// The user gives control back. The task goes on from a new picture and from what it has really done; nothing that was
    /// queued before is sent, and the instruction is not given again as if it were new. What was said during the pause is
    /// void too, whether its transcript arrives later or is already waiting here. Typed words are not: sending them has
    /// taken the task up again.
    public func continueTask() {
        if interrupted == nil, !taskOpen, !gate.isWorking {
            return onEvent(LabEvent(.stopped, run: gate.ticket, reason: .noInstruction, note: Rejection.noInstruction.text))
        }
        guard interrupted != nil, !pending.contains(where: { $0.sent != nil || $0.isContinue }),
              let ticket = gate.replaceSpeech(held: false) else { return }
        log?.write("task_continued")
        (run, heardAt, speaking, emptyReplies) = (ticket, ticket, false, 0)
        (unfinished, halfHeard, pending) = (nil, false, [Words(utterance: ticket, text: "", at: nowMs())])
        emit(LabEvent(.preparing, run: run))
        // An open task has used none of this yet: it is the old one winding up, which starts this by itself, or one that
        // speech has opened, which takes this up instead.
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// Words that start a task, continue an unfinished sentence, or correct the open task.
    /// Pass the utterance of an earlier partial to say the speaker went on. Utterances are named by the gate
    /// ticket they began with, so a larger one was spoken later. `ticket` is a gate ticket the caller already
    /// took; when the gate has moved past it, something newer happened and the words are dropped.
    public func hear(text raw: String, utterance: Int?, final: Bool, heard: Bool = true, ticket: Int? = nil, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let ticket = ticket ?? gate.advance()
        guard gate.accept(ticket) else { return }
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
        if let sentence = unfinished {
            for index in pending.indices where pending[index].utterance == sentence { pending[index].final = true }
            ledger.confirm(sentence)
            half = nil
        }
        unfinished = nil
        speaking = false
    }

    /// True while a spoken sentence has begun and its end has not been delivered.
    public var isAwaitingSpeech: Bool { speaking || unfinished != nil || gate.isSpeaking }

    /// The user started typing over whatever was said or running. Old posts and spoken words that no request
    /// has used yet are void from here on; the returned ticket belongs to the typed words.
    public func holdForTyping() -> Int {
        guard let ticket = gate.replaceSpeech(held: true) else { return gate.ticket }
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
        // A pause can be continued only when there is something to go on with.
        let reason = reason.isPause && interrupted == nil ? .cancelled : reason
        onEvent(LabEvent(.stopped, run: gate.ticket, reason: reason, note: reason.text))
    }

    /// A task the user sent that never began. It is still part of their history.
    public func logDropped(_ sent: Sent?, _ reason: Rejection) {
        guard let sent else { return }
        log?.write("send_dropped", ["sent_ms": sent.at, "wall_ms": Self.wallMs(at: sent.at), "dry_run": false,
                                    "reason": reason.rawValue])
    }

    private static func wallMs(at time: Double) -> Double { Date().timeIntervalSince1970 * 1000 - (nowMs() - time) }

    private func openTask() {
        taskOpen = true
        ledger = interrupted?.ledger ?? Ledger()
        taskCount += 1
        taskEnded = false
        taskLog = log?.scoped(["task": taskCount])
        let start = pending.first.map { $0.sent?.at ?? $0.at } ?? nowMs()
        taskLog?.write("task_started", ["sent_ms": start, "wall_ms": Self.wallMs(at: start), "dry_run": false])
    }

    private func closeTask(_ outcome: String, reason: Rejection? = nil, failure: String? = nil) {
        guard !taskEnded else { return }
        taskEnded = true
        var fields: [String: Any] = ["outcome": outcome]
        fields["reason"] = reason?.rawValue
        fields["failure"] = failure
        fields["sent"] = ledger.count(.sent, .partial)
        fields["verified"] = ledger.count(.verified)
        fields["not_done"] = ledger.count(.queued, .refused, .cancelled)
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
        let waiting = pending.filter { $0.final && !$0.isContinue }
        (unfinished, pending, speaking) = (nil, [], gate.isSpeaking)
        guard taskOpen, !stopRequested else {
            // Without the monitor no later task can act either, so this is worth saying even when idle.
            // Words that were dropped before they became a task were the user's doing, and should not just vanish.
            if reason == .listeningLost || (reason.isTakeover && !taskOpen) { reportDropped(reason) }
            // Stop is final, also for work that was only interrupted.
            if !reason.isPause, reason != .listeningLost { interrupted = nil }
            return
        }
        taskLog?.write("task_stopped", ["reason": reason.rawValue])
        // Words no request has used yet still belong to the task, but speech does not join one that was already paused.
        waiting.filter { interrupted == nil || $0.sent != nil }.forEach { ledger.told($0.utterance, $0.text) }
        keep(reason.isPause || reason == .listeningLost ? reason.text : nil)
        stopRequested = true
        replan("stop")
        running?.cancel()
        // A pause without a complete instruction leaves nothing to go on with.
        let shown = reason.isPause && interrupted == nil ? .noInstruction : reason
        end(run, LabEvent(.stopped, run: run, reason: shown, note: shown.text))
    }

    public func shutdown() {
        gate.close()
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

    /// Remembers the open task for later, or forgets it when there is no reason to go on with it.
    private func keep(_ reason: String?) {
        let ledger = ledger.confirmed
        interrupted = reason.flatMap { ledger.instructions.isEmpty ? nil : (ledger, $0) }
    }

    /// Takes a sentence that lost its end out of what the model is told, with the plan it made for it. Nothing was sent
    /// to the Mac for it.
    private func forgetHalfSentence() {
        guard let half else { return }
        history.removeSubrange(min(half.start, history.count)...)
        ledger = ledger.confirmed
        told.remove(half.utterance)
        (self.half, chain) = (nil, nil)
    }

    private func runLoop() async {
        for await _ in wake.stream {
            do {
                try await task()
            } catch is CancellationError {
            } catch { fail(error) }
            forgetHalfSentence()
            closeTask("replaced")
            (unfinished, halfHeard, stopRequested) = (pending.last { !$0.final }?.utterance, pending.contains { !$0.heard }, false)
            // Words that came in while the last task was ending start the next one.
            if pending.isEmpty {
                taskOpen = false
                gate.finish(run)
            } else {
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
        keep(rejection?.text ?? "The connection to the model failed.")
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
        (acted, refusal, unseen, closeUp, restless, verifying) = (false, nil, [], nil, [], false)
        posted = ledger.hasSent
        // Going on: what was sent before still has to be seen.
        if posted { unseen = [(0, .none)] }
        // A task starts from the text of earlier ones, never from their pictures.
        (chain, socketFailed) = (nil, false)
        history = Array(history.suffix(12))
        var lookAt = posted ? lastInputAt.map { $0 + options.settle } : nil, click: ClickResult?, first = true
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
            // A capture that has stalled hands out the old picture again. That one shows nothing of what was sent.
            let isNew = lastInputAt.map { frame.capturedAt > $0 || frames.checkedAt >= $0 + options.settle } ?? true
            if isNew { unseen = [] }
            takeWords(first: first)
            first = false
            compact()
            let result = try await turn(frame)
            click = result.pacing.click
            lookAt = result.pacing.lookAt(settle: options.settle, interval: 1000 / max(1, options.fps))
            // Until the sentence ends there is nothing more to do, unless the screen changed under the plan.
            if !result.cut {
                while unfinished != nil, pending.isEmpty, !stopRequested { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            if stopRequested { break }
            if result.cancelled {
                // Only while these are still the newest words: a stop or a new instruction since then has moved the gate on.
                if pending.isEmpty, gate.advance(from: run, stop: true) != nil { stopTask(.cancelledByUser, advance: false) }
                if stopRequested { break }
                continue
            }
            if let ending = result.ending, pending.isEmpty, !stopRequested {
                if case .done = ending, !unseen.isEmpty {
                    if await isConfirmed() {} else if !isNew {
                        // The capture has stalled, so there is nothing to check with.
                        return conclude(.unverified(""))
                    } else {
                        (verifying, looks) = (true, 0)
                        // Once for the whole task, not for each step: the model has to see what its last commands did.
                        taskLog?.write("checking_result")
                        history.append(["role": "user", "content": "You wrote done before the result could be seen. The new image shows the "
                            + "screen after it. Only look now; commands that act do not run. If it shows what was asked, write done. "
                            + "If it does not tell, or something is missing, write finish unverified and what you see. "
                            + "wait and inspect are allowed."])
                        continue
                    }
                }
                if !pending.isEmpty || stopRequested { continue }
                return conclude(ending)
            }
            if stopRequested { break }
            if verifying, pending.isEmpty {
                looks += 1
                if looks > 2 { return conclude(.unverified("")) }
            }
            if emptyReplies >= Self.maxEmptyReplies {
                keep("The model gave no command that could run.")
                return end(run, LabEvent(.failed, run: run, reason: .invalid, note: "The model gave no command it could run."))
            }
        }
        if stopRequested {
            forgetHalfSentence()
            if interrupted == nil { history.append(["role": "user", "content": "The user stopped this task. Do not continue it."]) }
        } else if pending.isEmpty {
            keep(Rejection.maxTurns.text)
            end(run, LabEvent(.failed, run: run, reason: .maxTurns, note: Rejection.maxTurns.text))
        }
    }

    /// How a reply ended the task.
    private enum Ending { case done(String?), unverified(String), stuck(String), asked(String) }

    private func conclude(_ ending: Ending) {
        func quoted(_ text: String?) -> String { text.flatMap { $0.isEmpty ? nil : " The model replied: “\($0)”" } ?? "" }
        switch ending {
        case .asked(let question):
            keep("You asked the user: " + question)
            end(run, LabEvent(.asked, run: run, note: question))
        case .stuck(let why):
            keep("You could not go on.")
            end(run, LabEvent(.failed, run: run, reason: .stuck, note: why.isEmpty ? nil : why))
        case .unverified(let why) where posted:
            keep("The screen did not show whether it worked.")
            end(run, LabEvent(.finishedUnverified, run: run, note: "Everything was sent, but the screen does not show whether it worked." + quoted(why)))
        case .done where !acted && refusal != nil:
            taskLog?.write("done_without_action", ["reason": refusal!.rawValue])
            keep(refusal!.text)
            end(run, LabEvent(.failed, run: run, reason: refusal, note: refusal!.text))
        case .done(let remark) where acted:
            interrupted = nil
            end(run, LabEvent(.finished, run: run, note: remark ?? "Done"))
        case .done(let remark):
            // Saying "done" is the model's word only. Nothing ran for these words, and that is not a failure either.
            interrupted = nil
            end(run, LabEvent(.finishedWithoutAction, run: run, note: (posted ? "No further action was taken." : "No action was taken.") + quoted(remark)))
        case .unverified(let why):
            interrupted = nil
            end(run, LabEvent(.finishedWithoutAction, run: run, note: "No action was taken." + quoted(why)))
        }
    }

    /// Whether the Mac itself already shows that everything sent since the newest picture worked.
    private func isConfirmed() async -> Bool {
        guard let last = unseen.last, last.evidence != .focusing else { return false }
        for (id, evidence) in unseen where evidence != .focusing {
            let holds = await executor.confirm(evidence)
            if !holds { return false }
            ledger.settle(id, .verified)
        }
        return true
    }

    /// A long task keeps its words, what it has done and the latest steps; the pictures were never in here.
    private func compact() {
        // The place where half a sentence began must stay where it is.
        guard history.count > 40, half == nil else { return }
        history = [["role": "user", "content": "The task so far.\n" + ledger.summary]] + history.suffix(12)
        chain = nil
    }

    /// The user is speaking, or stopped from another thread and `stopTask` is still on its way here.
    private var mustHold: Bool { !stopRequested && (speaking || gate.isSpeaking || gate.wasStopped(since: heardAt)) }

    private func takeWords(first: Bool) {
        // Newer words came instead of the end of an older sentence.
        if let half, !pending.isEmpty, unfinished != half.utterance, !pending.contains(where: { $0.utterance == half.utterance }) { forgetHalfSentence() }
        if first, let old = interrupted {
            history.append(["role": "user", "content": "The task before this was interrupted: \(old.reason)\n\(old.ledger.summary)\n"
                + "Commands that were not done are gone. The user may have changed things since, so only the new image counts. "
                + "Never repeat what was sent unless the image shows that it is needed."])
        }
        for (index, words) in pending.enumerated() {
            let continues = words.isContinue
            if !words.final, half == nil { half = (words.utterance, history.count) }
            else if words.final, half?.utterance == words.utterance { half = nil }
            verifying = false
            let lead = continues ? "The user gives control back: go on with that task."
                : told.contains(words.utterance) ? "The speaker went on. The whole instruction is now: "
                : first && index == 0 && interrupted == nil ? "Instruction: " : "New words from the user: "
            history.append(["role": "user", "content": lead + words.text])
            // A different instruction is judged by its own actions.
            if !told.contains(words.utterance) { (acted, refusal) = (false, nil) }
            // Going on is judged by the whole task.
            if continues { acted = posted } else { ledger.told(words.utterance, words.text, whole: words.final) }
            told.insert(words.utterance)
            current = (words.utterance, words.final ? nil : words.at)
            var fields: [String: Any] = ["utterance": words.utterance, "sent_ms": words.sent?.at ?? words.at, "typed": words.sent != nil]
            fields["wait_ms"] = words.sent?.waitMs
            fields["focus_ready"] = words.sent?.focusReady
            taskLog?.write("words_used", fields)
        }
        pending = []
        interrupted = nil
    }

    /// `cancelled`: the words say to drop the task. `cut`: the screen cancelled the stream.
    private func turn(_ frame: LiveFrame) async throws -> (ending: Ending?, cancelled: Bool, pacing: Pacing, cut: Bool) {
        // While the speaker may still be talking the prompt allows an empty reply; it is not a failure.
        let talking = unfinished != nil
        var request = LiveRequest(options: options, history: history, frame: frame, speakerStillTalking: talking, chain: chain)
        chain = nil
        if let front = desktop.frontApp()?.bundleID {
            request.focus = " In front: \(front)." + (desktop.focusedElement().map { " Keyboard focus: \($0.role)." } ?? "")
        }
        if let region = closeUp {
            do {
                request.detail = try frame.detail(x: region.minX, y: region.minY, width: region.width, height: region.height)
                taskLog?.write("looked_closer")
            } catch { request.focus += " The part you asked for could not be shown." }
        }
        closeUp = nil
        let utterance = current.utterance, partialAt = current.partialAt
        let windows = desktop.windows()
        seenWindows = Self.others(windows)
        let (pieces, continuation) = AsyncThrowingStream<Piece, Error>.makeStream()
        turnCount += 1
        let log = taskLog?.scoped(["request": turnCount]), read = reader
        requestLog = log
        let socket = socketFailed ? nil : socket, key = key, box = ReplyBox(), sending = request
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
                    box.chain = try await socket.respond(sending, log: log, onFirst: first, onLine: line)
                } catch let problem as LiveSocket.Unavailable {
                    if socket != nil {
                        box.fellBack = true
                        log?.write("transport_fallback", ["reason": problem.reason])
                    }
                    try Task.checkCancellation()
                    try await read(sending.http(key: key), log, first, line)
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
        // A button the reply left held is let go here, however the reply ends.
        defer { readerTask.cancel(); watcher.cancel(); streaming = false; gate.release(run: self.run) }

        var said: [String] = [], results: [String] = [], ending: Ending?, isCancelled = false, commands = 0, pacing = Pacing()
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
            switch step.command {
            case .cancelCurrentTask:
                // Half a sentence cannot end the task either: wait until it is whole, and let newer words decide.
                while unfinished != nil, pending.isEmpty, !stopRequested, !speaking, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                isCancelled = unfinished == nil && pending.isEmpty && !stopRequested && !speaking && gate.isCurrent(run)
            case .done, .finish, .askUser:
                // Nothing is finished while the sentence goes on, or when the reply explained instead of acting.
                if talking || (step.command == .done && commands == 0 && skipped > 0) { break }
                func short(_ text: String, _ length: Int = 200) -> String { String(text.trimmingCharacters(in: .whitespaces).prefix(length)) }
                switch step.command {
                case .askUser(let question): ending = .asked(short(question, 300))
                case .finish(.unverified, let why): ending = .unverified(short(why))
                case .finish(.stuck, let why): ending = .stuck(short(why))
                default:
                    let remark = line.split(separator: " ", maxSplits: 1).dropFirst().first.map { short(String($0)) }
                    ending = .done(remark?.isEmpty == false ? remark : nil)
                }
            case .listApps:
                commands += 1
                results.append("list_apps: " + desktop.apps().prefix(40).joined(separator: ", "))
            case .inspect(let region):
                commands += 1
                closeUp = region
                results.append("inspect: see the new image")
            default: break
            }
            if verifying, step.command.sendsInput {
                ending = .unverified("")
                results.append("\(step.name): not run, only looking was allowed")
                break
            }
            // These end the reply: what follows would not know their answer.
            if !step.command.sendsInput, step.name != "wait" { break }
            log?.write("command_ready", at: arrived, ["name": step.name, "frame_ms": frame.capturedAt, "utterance": utterance])
            emit(LabEvent(.command, run: run, turn: turn, frameID: frame.id, verb: step.verb))
            let latest = frames.latest
            let action = step.name == "wait" ? nil : ledger.queue(step.name, revision: run, frame: frame.id)
            lastGuardMs = nil
            let context = StepContext(run: run, turn: turn, frame: frame, windows: windows)
            let task = Task { [executor] in await executor.perform(step, context) }
            running = task
            let outcome = await task.value
            running = nil
            let state: ActionRecord.State
            switch outcome {
            case .executed: state = .sent
            case .refused(let code, _, _, _):
                state = executor.posted != nil ? .partial : ["superseded", "speaking", "stopped", "cancelled"].contains(code) ? .cancelled : .refused
            }
            if let action {
                ledger.settle(action, state)
                // A pause in the middle of this command has already put the task aside.
                interrupted?.ledger = ledger.confirmed
                if state == .sent || state == .partial { unseen.append((action, state == .sent ? executor.evidence : .none)) }
            }
            if executor.posted != nil { lastInputAt = nowMs() }
            log?.command(step, outcome, on: frame, current: latest, position: commands, readyAt: arrived, action: action, state: state,
                         utterance: utterance, partialAt: partialAt, guardMs: lastGuardMs, posted: executor.posted, wokeEarly: executor.wokeEarly)
            if executor.posted != nil { posted = true }
            switch outcome {
            case .executed:
                if step.name != "wait" { acted = true }
                emit(LabEvent(.posted, run: run, turn: turn, frameID: frame.id, verb: step.verb,
                              ms: nowMs() - started, changed: outcome.changed))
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
            }
            let wokeEarly = step.name == "wait" && outcome.ran && executor.wokeEarly
            results.append((action.map { "#\($0) " } ?? "") + "\(step.name): " + (wokeEarly ? "the screen changed, so the lines after it did not run; look at the new image"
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
            if !outcome.ran || wokeEarly { break }
        } } catch { lost = error }
        let cancelled = readerTask.isCancelled
        if lost != nil {
            // What already ran must reach the next request, or the model would do it again.
            if commands > 0 { results.append("The connection was lost, so the rest of your reply did not arrive or run.") }
        } else if ending == nil, !isCancelled, commands == 0, !cancelled, pending.isEmpty, !stopRequested, !speaking, !(talking && invalid == nil) {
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
        if let lost, ending == nil, !isCancelled { throw lost }
        let cut = cancelled && ending == nil && !isCancelled && pending.isEmpty && !stopRequested && !speaking
        return (ending, isCancelled, pacing, cut)
    }

    private func readerEnded(_ turn: Int) { if turn == turnCount { streaming = false } }

    /// A screen that never rests must not cancel every stream: after two in a row without a command, one runs to the end.
    private func watchScreen(since frame: LiveFrame, turn: Int) async {
        while screenReplans < 2 {
            // Cancelled here means its request is over; another one may already be streaming.
            do { try await Task.sleep(nanoseconds: UInt64(1_000_000_000 / max(1, options.fps))) } catch { return }
            guard turn == turnCount else { return }
            guard streaming, let latest = frames.latest, matters(latest, since: frame) else { continue }
            screenReplans += 1
            return replan("screen")
        }
    }

    private static func others(_ windows: [WindowStamp]) -> [Int] { windows.filter { !$0.isOwn }.map(\.id) }

    /// Whether a change concerns the task: another window came or went, or something moved in the window in front that does
    /// not move all the time. A click is still checked against the pixels around it, whatever this says.
    private func matters(_ latest: LiveFrame, since frame: LiveFrame) -> Bool {
        guard latest.differsMaterially(from: frame) else { return false }
        let windows = desktop.windows(), front = desktop.frontApp()?.pid
        if Self.others(windows) != seenWindows { restless = []; return true }
        let changed = latest.changes(since: frame).filter { cell in
            guard let front, let point = frame.geometry.point((Double(cell % Signature.columns) + 0.5) * frame.geometry.pixels.width / Double(Signature.columns),
                                                              (Double(cell / Signature.columns) + 0.5) * frame.geometry.pixels.height / Double(Signature.rows)),
                  let window = WindowList.front(at: point, in: windows) else { return true }
            return window.pid == front || window.layer != 0
        }
        guard changed.count >= 6, Set(changed).subtracting(restless).count >= 6 else { return false }
        restless.formUnion(changed)
        return true
    }

    // MARK: Events

    private func emit(_ event: LabEvent) {
        guard !ended.contains(event.run) else { return }
        onEvent(event)
    }

    /// Each run gets at most one terminal event.
    private func end(_ run: Int, _ event: LabEvent, failure: String? = nil) {
        // A task opened by the end of an earlier sentence still has the run of the task before it, which has ended.
        let outcome: String
        switch event.kind {
        case .finished: outcome = "finished"
        case .finishedWithoutAction: outcome = posted ? "finished" : "no_action"
        case .finishedUnverified: outcome = "unverified"
        case .asked: outcome = "asked"
        case .failed: outcome = "failed"
        default: outcome = "stopped"
        }
        closeTask(outcome, reason: event.reason, failure: failure)
        guard ended.insert(run).inserted else { return }
        onEvent(event)
    }
}
