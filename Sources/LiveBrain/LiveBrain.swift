import Foundation
import Providers
import CueCore

public typealias LiveReader = @Sendable (URLRequest, LiveRunLog?, @escaping @Sendable () -> Void, (String) -> Void) async throws -> Void

/// A press of Send: when it happened, and how long focus and the first picture took after it.
public struct Sent: Sendable {
    public let at: Double, waitMs: Double, focusReady: Bool
    public init(at: Double, waitMs: Double, focusReady: Bool) { (self.at, self.waitMs, self.focusReady) = (at, waitMs, focusReady) }
}

/// Streams /v1/responses and runs each line the moment its newline arrives, without waiting for a new frame.
/// A request cannot take in anything new once it is sent, so new words or the user starting to speak cancel the stream
/// and start another with the latest frame and the results so far. A changed screen does not: each command is checked
/// right before it is sent, and one that no longer fits drops the rest of the reply.
/// Every post goes through `gate`; stop, takeover, speech and new words advance it, which voids older posts.
@MainActor public final class LiveBrain {
    struct Words {
        let utterance: Int, text: String
        let at: Double
        var sent: Sent?
        /// The user's Continue, which brings no words.
        var isContinue: Bool { text.isEmpty }
        /// The beginning of what the user is saying right now, which `talk` holds.
        var isTalk = false
    }

    /// Filled in by the reader before it ends the stream.
    private final class ReplyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var reply: LiveSocket.Chain?, fallback = false
        var chain: LiveSocket.Chain? { get { lock.withLock { reply } } set { lock.withLock { reply = newValue } } }
        var fellBack: Bool { get { lock.withLock { fallback } } set { lock.withLock { fallback = newValue } } }
        private var over = false
        var hasEnded: Bool { get { lock.withLock { over } } set { lock.withLock { over = newValue } } }
    }

    /// Some of the reply is here, so the request must not be sent again.
    private final class Answered: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// Collects every raw line delivered by the reader for one turn when recording is active.
    private final class ReceivedReply: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private var complete = false
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        func finish() { lock.withLock { complete = true } }
        func snapshot() -> (lines: [String], complete: Bool) { lock.withLock { (lines, complete) } }
    }

    private enum Piece { case first(Double), line(String, Double) }

    /// Replies in a row that held no command before the task stops as unusable.
    static let maxEmptyReplies = 3
    /// Switches to another app in a row, with nothing done in between, before the model is told so.
    static let maxIdleSwitches = 4
    /// How long the end of a reply may still take once the rest of it is dropped, in ms. Only where the next request
    /// can go on from the reply.
    static let replyTail = 150.0
    /// Refusals that mean the user spoke, stopped or took over, not that the plan failed.
    private static let interruptions: Set<String> = ["superseded", "speaking", "stopped", "cancelled"]

    public let gate: LiveGate
    public let options: LiveOptions
    private let key: String
    /// Signs requests on the user's ChatGPT plan instead of `key`.
    private let tokens: (any AccessTokenSource)?
    private let frames: LiveFrameSource
    private let desktop: LiveDesktop
    private let executor: Executor
    private let log: LiveRunLog?
    /// What the user turned on for review. Holds task content, so never the trace.
    private let recorder: SessionRecorder?
    /// The same log, marked with the open task, and with its latest request.
    private var taskLog: LiveRunLog?, requestLog: LiveRunLog?
    private var taskCount = 0, taskEnded = true
    /// The first utterance already recorded on `task_started`, and the last question asked of the user.
    private var taskStartUtterance: Int?, askedQuestion: String?
    private let onEvent: (LabEvent) -> Void
    private let reader: LiveReader
    /// What lets a request go on from the reply before it. Nil means the whole context over HTTPS for every request.
    private let socket: (any LiveConnection)?
    /// What the next request may go on from instead of carrying the whole context.
    private var chain: LiveSocket.Chain?
    /// The socket could not serve this task, so the rest of it sends the whole context over HTTPS.
    private var socketFailed = false

    private var history: [[String: Any]] = []
    private var pending: [Words] = []
    private let wake = AsyncStream<Void>.makeStream()
    private var taskOpen = false, stopRequested = false, speaking = false
    /// The ticket of the newest words taken in. A stop from before it is about something older.
    private var heardAt = 0
    private var streaming = false, turnCount = 0, emptyReplies = 0
    private var readerTask: Task<Void, Never>?, running: Task<Outcome, Never>?, loop: Task<Void, Never>?
    private var utterance = 0
    /// What the user is saying while the work goes on. `isOver` once the last word is in.
    private struct Talk { var text: String, isOver: Bool, used = "", toldOver = false }
    private var talk: Talk?
    /// Ready for what they may say next, on the picture the model has just seen.
    private var prepared: [Prepared] = []

    /// What a request says the user has said.
    private struct Told: Equatable { let text: String, isOver: Bool }
    /// A request under way, with the screen and the words it was made from.
    private struct Lane {
        let turn: Int, options: LiveOptions, frame: LiveFrame, front: (pid: Int32, bundleID: String?)?, focus: ElementRef?
        let windows: [WindowStamp], pieces: AsyncThrowingStream<Piece, Error>, reader: Task<Void, Never>, box: ReplyBox
        let received: ReceivedReply?, started: Double, log: LiveRunLog?, hasSocket: Bool
        var told: Told?
        /// Opened since it was asked. It does not know, so it will want the same again.
        var opened: [LiveCommand] = []
    }
    /// Asked with newer words while the request before is still being answered. The first of them takes over when that one
    /// has done nothing but open apps and websites, which are left out when they come again. Anything else makes them void, as
    /// they know nothing of it and saw the screen before it. So nothing is done twice.
    private var ahead: [Lane] = []
    static let betweenAsks = 400.0
    private var askedAt = 0.0, currentTurn = 0, turnCommands = 0, turnOpened: [LiveCommand] = []
    /// Commands of this turn that void what was asked ahead.
    private var isBeyondOpening: Bool { turnCommands > turnOpened.count }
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
    /// Times the model wrote `finish stuck` and was sent back to try another way, and the effort the rest of the task
    /// asks for: one step above the session's for each time, never above what the model takes.
    private var pushbacks = 0, effort = ""
    /// When the last real input ended. Only a picture known to be newer can show what it did.
    private var lastInputAt: Double?
    /// A task that ended before it was finished, kept so that it can go on with what it has already done. It stays the
    /// truth until a request has used it, also when newer words have opened a task that is still waiting to begin.
    private var interrupted: (ledger: Ledger, reason: String)?
    /// The part of the screen the model asked to see closely, for the next request.
    private var closeUp: CGRect?
    /// The picture a turn ended on with a scroll, to tell the model when the next one shows the same.
    private var scrolledFrom: LiveFrame?
    /// The last turn kept or rewrote a note.
    private var wroteNote = false
    /// Written down for the user in this task.
    private var savedNotes = 0
    private let notebook: Notebook
    /// Things on their way from one place to another, for as long as the session runs.
    let shelf: Shelf
    /// Where the words of the newest screen stand. Marking several of them reads it once.
    private var readScreen: (id: Int, lines: [TextFinder.Line])?
    var findLines: (LiveFrame) async -> [TextFinder.Line] = { await TextFinder.lines(in: $0) }
    var readLines: (LiveFrame) async -> [TextFinder.Line] = { await TextFinder.lines(in: $0, exactly: true) }
    private var earlierScreens = EarlierScreens()
    /// Turns in a row that did nothing but bring another app to the front.
    private var idleSwitches = 0
    /// The run the open task reports under. Changes with every instruction or correction.
    public private(set) var run = 0

    public init(options: LiveOptions, key: String, frames: LiveFrameSource, desktop: LiveDesktop, sink: any InputSink,
                gate: LiveGate = LiveGate(), log: LiveRunLog?, onEvent: @escaping (LabEvent) -> Void, reader: LiveReader? = nil,
                connect: (@Sendable () throws -> any ResponsesChannel)? = nil, transport: (any HTTPTransport)? = nil,
                recorder: SessionRecorder? = nil, tokens: (any AccessTokenSource)? = nil, notebook: Notebook = Notebook(), shelf: Shelf? = nil) {
        (self.notebook, self.shelf) = (notebook, shelf ?? Shelf())
        self.tokens = options.provider.usesPlan ? tokens : nil
        (self.options, self.key, self.frames, self.desktop, self.gate, self.log, self.onEvent)
            = (options, key, frames, desktop, gate, log, onEvent)
        self.recorder = recorder
        let provider = options.provider, transport = transport ?? URLSessionTransport.shared
        switch provider.wireFormat {
        case .responses: socket = connect.map { LiveSocket(log: log, connect: $0) }
        case .messages: socket = ClaudeThread(key: key, transport: transport)
        case .chatCompletions: socket = nil
        }
        let defaultSession = LiveAPI.session(for: provider)
        handshake = provider.usesPlan && reader == nil ? defaultSession : nil
        self.reader = reader ?? { request, log, first, line in
            switch provider.wireFormat {
            case .responses:
                try await LiveAPI.read(request, log: log, session: defaultSession, onFirst: first, onLine: line)
            case .chatCompletions:
                try await LiveAPI.readChat(request, localAddress: provider.destinationAddress, log: log,
                                           session: defaultSession, onFirst: first, onLine: line)
            case .messages:
                log?.write("request_sent", ["transport": "http", "host": provider.destinationHost, "chained": false,
                                            "body_bytes": request.httpBody?.count ?? 0])
                do { try await ClaudeAPI.read(request, transport: transport, log: log, onFirst: first, onLine: line) } catch
                    let refused as ClaudeAPI.Refused { throw refused.error }
            }
        }
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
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
        log?.write("session_started", ["build": BuildInfo.revision])
        openConnection()
        loop = Task { [weak self] in await self?.runLoop() }
    }

    // MARK: Input

    /// The user is about to give a task. Connects again if the connection is gone, so that Send does not wait for the
    /// handshake. Sends nothing and touches no task.
    public func openConnection() { if let socket { socket.open() } else { shakeHands() } }

    /// Without a socket, the next request finds a connection that is already open. Carries no key and no content; the answer
    /// does not matter.
    private func shakeHands() {
        guard let handshake, nowMs() - lastHandshake > 20_000, let url = URL(string: options.baseURL + "/responses") else { return }
        lastHandshake = nowMs()
        var request = URLRequest(url: url)
        (request.httpMethod, request.timeoutInterval) = ("HEAD", 5)
        handshake.dataTask(with: request).resume()
    }
    /// Only on a plan, and never with a reader of a test.
    private let handshake: URLSession?
    private var lastHandshake = -Double.infinity

    /// Typed text, or a voice transcript that is already final.
    public func submit(_ text: String) {
        hear(text: text)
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
        pending = [Words(utterance: ticket, text: "", at: nowMs())]
        emit(LabEvent(.preparing, run: run))
        // An open task has used none of this yet: it is the old one winding up, which starts this by itself, or one that
        // speech has opened, which takes this up instead.
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// Words that start a task or correct the open one: typed, or a whole spoken sentence. `ticket` is a gate ticket the
    /// caller already took; when the gate has moved past it, something newer happened and the words are dropped.
    public func hear(text raw: String, ticket: Int? = nil, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let ticket = ticket ?? gate.advance()
        guard gate.accept(ticket) else { return }
        let words = Words(utterance: ticket, text: text, at: nowMs(), sent: sent)
        log?.write("text_submitted", at: words.at, ["utterance": ticket])
        speaking = false
        pending.append(words)
        if taskOpen && !stopRequested {
            replan("words")
            running?.cancel()
        }
        (run, heardAt) = (ticket, ticket)
        emptyReplies = 0
        emit(LabEvent(.instruction, run: run, note: text))
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// How the look at the result begins. A request with new words is about more than that look.
    private static let lookOnly = "You wrote done before the result could be seen."

    // MARK: Words while the work goes on

    /// All the words so far of what the user is saying. Cancels nothing: the running reply goes on, and the next request
    /// carries them. The first ones start a task, so it is under way before the user has finished. Dropped when a stop or
    /// typed words came after `ticket`.
    public func hear(soFar raw: String, isOver: Bool, ticket: Int) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gate.isDiscarded(ticket) else { return }
        // The task these words began has failed. The rest of them alone would mean something else.
        if !taskOpen, let old = talk, !old.isOver { return talk = isOver ? nil : old }
        guard !text.isEmpty else {
            talk?.isOver = isOver
            return
        }
        if var now = talk, !now.isOver {
            (now.text, now.isOver) = (text, isOver)
            talk = now
        } else if taskOpen, let old = talk, old.used != old.text {
            // Another sentence before the end of the last one was taken in: both count.
            talk = Talk(text: old.text + " " + text, isOver: isOver, used: old.used)
        } else {
            // What was asked about the sentence before knows nothing of this one.
            dropAhead()
            talk = Talk(text: text, isOver: isOver)
        }
        log?.write("text_submitted", ["utterance": ticket])
        guard !taskOpen else { return askAhead() }
        guard let next = gate.advance(from: gate.ticket, accept: true) else { return talk = nil }
        pending = [Words(utterance: next, text: text, at: nowMs(), isTalk: true)]
        (run, heardAt, speaking, emptyReplies) = (next, next, false, 0)
        emit(LabEvent(.instruction, run: run))
        openTask()
        wake.continuation.yield()
    }

    /// Nothing more will come of what the user is saying.
    public func endTalk() { talk?.isOver = true }

    /// The user is still talking, or has said something that no request has carried yet.
    private var hasMoreToHear: Bool { talk.map { !$0.toldOver } ?? false }

    /// The model always gets all of it: the last words may have changed what the first ones mean. That the user has finished
    /// is said even when nothing was added, as some things wait for it.
    private func takeTalk(_ told: Told? = nil) {
        guard var now = talk else { return }
        let words = told ?? Told(text: now.text, isOver: now.isOver)
        guard now.used != words.text || words.isOver && !now.toldOver else { return }
        history.append(talkMessage(words, after: now))
        recorder?.record("words", task: taskCount, ["text": words.text, "is_over": words.isOver])
        taskLog?.write("words_used", ["utterance": run, "sent_ms": nowMs(), "typed": false])
        if now.used.isEmpty { ledger.told(words.text) } else { ledger.retold(words.text) }
        verifying = false
        (now.used, now.toldOver) = (words.text, words.isOver)
        talk = now
    }

    private func talkMessage(_ words: Told, after talk: Talk) -> [String: Any] {
        let lead = talk.used.isEmpty ? "Instruction" : "The user went on. All of it"
        return ["role": "user", "content": talk.used == words.text ? "The user has finished speaking and added nothing."
            : "\(lead), \(words.isOver ? "now complete" : "still being spoken"): \(words.text)"]
    }

    /// The user has just said the words this was made ready for. It goes the way of every command, with all its checks on
    /// the screen as it is now. The model hears of it with the next words.
    private func run(_ ready: Prepared) async {
        turnCommands += 1
        dropAhead()
        let action = ledger.queue(ready.step.name)
        emit(LabEvent(.command, run: run, turn: ready.context.turn, frameID: ready.context.frame.id, verb: ready.step.verb, note: ready.step.doing))
        let task = Task { [executor] in await executor.perform(ready.step, ready.context) }
        running = task
        let outcome = await task.value
        running = nil
        let state: ActionRecord.State = outcome.ran ? .sent : executor.posted != nil ? .partial : .refused
        ledger.settle(action, state)
        interrupted?.ledger = ledger
        if executor.posted != nil {
            (lastInputAt, posted) = (nowMs(), true)
            unseen.append((action, state == .sent ? executor.evidence : .none))
        }
        if outcome.ran {
            acted = true
            emit(LabEvent(.posted, run: run, turn: ready.context.turn, frameID: ready.context.frame.id, verb: ready.step.verb, changed: outcome.changed))
        }
        taskLog?.write("prepared_run", ["name": ready.step.name, "confirmed": outcome.ran])
        history.append(["role": "user", "content": "Results:\nThey said the words of your if_said, so it ran. #\(action) \(ready.step.name): \(outcome.forModel)"])
    }

    /// Finding words on the screen is slow the first time only.
    public static func getReadyToMark() { TextFinder.warmUp() }

    /// What is only drawn or kept. None of it sends anything to an app.
    private func show(_ command: LiveCommand, on frame: LiveFrame) async -> (Bool, String) {
        // Whatever the model saw, it is drawn on what is there now.
        let now = frames.latest ?? frame, geometry = now.geometry
        func place(_ rect: CGRect) -> CGRect? {
            guard let a = geometry.point(rect.minX, rect.minY), let b = geometry.point(min(rect.maxX, geometry.pixels.width - 1), min(rect.maxY, geometry.pixels.height - 1)) else { return nil }
            return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        }
        switch command {
        case .clearMarks:
            desktop.clearMarks()
            drawn = []
            return (true, "done")
        case .sketch(let sketch):
            if !desktop.hasSketches { drawn = [] }
            let scale = geometry.display.width / geometry.pixels.width
            desktop.draw(sketch.mapped(scale: scale) { CGPoint(x: geometry.display.minX + $0.x * scale, y: geometry.display.minY + $0.y * geometry.display.height / geometry.pixels.height) })
            return (true, "drawn, it stays")
        case .readText(let region):
            if LiveHardLines.isBlocked(bundleID: desktop.frontApp()?.bundleID) { return (false, "this app is off limits") }
            let lines = await readLines(now).filter { line in region.map { $0.contains(CGPoint(x: line.box.midX, y: line.box.midY)) } ?? true }
            let blocks = TextFinder.blocks(lines)
            pieces = (now, TextFinder.colors(of: blocks, in: now))
            guard !blocks.isEmpty else { return (false, "no words were found there") }
            return (true, "these are the pieces, for over:\n" + String(blocks.enumerated().map { "\($0 + 1): \($1.text)" }.joined(separator: "\n").prefix(9000)))
        case .over(let number, let text):
            guard let pieces else { return (false, "use read_text first") }
            if executor.hasChangedMuch(since: pieces.frame) { return (false, "not shown, the screen has changed; use read_text again") }
            guard pieces.blocks.indices.contains(number - 1) else { return (false, "there is no piece \(number)") }
            let (block, paper, ink) = pieces.blocks[number - 1]
            guard let place = place(block.box) else { return (false, "that is outside the image") }
            desktop.cover(Patch(place: place, text: text, line: block.line * geometry.display.height / geometry.pixels.height, paper: paper, ink: ink))
            return (true, "shown over it")
        case .draw(let style, let region, let text):
            if executor.hasChangedMuch(since: frame) { return (false, "not drawn, the screen has changed; look at the new image") }
            guard let place = place(region) else { return (false, "that is outside the image") }
            desktop.draw(Mark(style: style, places: [place], text: text))
            return (true, "drawn, it stays until the user goes on")
        case .mark(let style, let words):
            if readScreen?.id != now.id {
                // Close enough to the last one read: a blinking caret makes a new picture.
                if let old = readScreen, let seen = readFrame, now.changedCells(since: seen) == 0 { readScreen = (now.id, old.lines) } else {
                    readScreen = (now.id, await findLines(now))
                }
                readFrame = now
            }
            let places = TextFinder.find(words, in: readScreen?.lines ?? []).compactMap(place)
            guard !places.isEmpty else { return (false, "these words were not found on the screen; use them exactly as they stand there, or draw with a region") }
            desktop.draw(Mark(style: style, places: places))
            return (true, "marked, it stays until the user goes on")
        case .keepPicture(let region, let name):
            if LiveHardLines.isBlocked(bundleID: desktop.frontApp()?.bundleID) { return (false, "this app is off limits") }
            guard let picture = now.picture(of: region), shelf.keep(picture: picture, as: name.isEmpty ? "screenshot" : name) else { return (false, "the picture could not be taken") }
            return (true, "on your shelf as \(name.isEmpty ? "screenshot" : name)")
        case .volume(let change):
            guard let now = desktop.setVolume(change) else { return (false, "this sound output has no volume that can be set") }
            return (true, "the volume is \(now) of 100")
        case .keepText(let text, let name): return shelf.keep(text: text, as: name) ? (true, "on your shelf") : (false, "too long")
        case .shelfFile(let name):
            guard let item = shelf.item(name), let file = shelf.file(of: item) else { return (false, "nothing on your shelf is called that") }
            return (true, "a temporary file is at \(file.path)")
        default: return (false, "not possible")
        }
    }
    private var readFrame: LiveFrame?
    /// The pieces of text the model was given numbers for, with the colors around them.
    private var pieces: (frame: LiveFrame, blocks: [(block: TextFinder.Block, paper: Ink, ink: Ink)])?
    /// What it has drawn freely, in its own words: it does not see its drawings in the picture.
    private var drawn: [String] = []
    private var drawnBlock: String? {
        guard !drawn.isEmpty, desktop.hasSketches else { return nil }
        var kept: [String] = [], length = 0
        for line in drawn.reversed() where length + line.count < 6000 { kept.insert(line, at: 0); length += line.count }
        return "You have drawn this on the screen and it is still there. It is not in the image, but the user sees it:\n" + kept.joined(separator: "\n")
    }
    private var markedFor: String?

    /// Nothing is left to do for what was said so far. Waits for more, or for the end of it.
    private func hearOn() async throws {
        // Should the end of a sentence get lost, the task does not wait for it forever.
        let started = nowMs()
        while let talk, !talk.isOver, talk.used == talk.text, pending.isEmpty, !stopRequested {
            if nowMs() - started > options.longestSilence { return endTalk() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // The first of the words a step was made ready for: the rest is probably on its way. Not for long, as it may not be.
        let since = nowMs()
        while let talk, !talk.isOver, Talking.isBeginning(prepared, used: talk.used, now: talk.text), nowMs() - since < 700,
              pending.isEmpty, !stopRequested {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// The end of a sentence that a newer sentence has already interrupted. It becomes part of what the user
    /// asked for, but nothing runs until the newer words arrive.
    public func hearEarlier(text raw: String, ticket: Int, sent: Sent? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if gate.isDiscarded(ticket) { return logDropped(sent, .superseded) }
        // What interrupted it had no words and is over, so no others will start these.
        if let next = gate.ticketForEarlierWords() { return hear(text: text, ticket: next, sent: sent) }
        log?.write("text_submitted", ["utterance": ticket])
        heardAt = max(heardAt, ticket)
        pending.append(Words(utterance: ticket, text: text, at: nowMs(), sent: sent))
        if !taskOpen {
            openTask()
            wake.continuation.yield()
        }
    }

    /// True while a spoken sentence has begun and its end has not been delivered.
    public var isAwaitingSpeech: Bool { speaking || gate.isSpeaking }

    /// The user started typing over whatever was said or running. Old posts and spoken words that no request
    /// has used yet are void from here on; the returned ticket belongs to the typed words.
    public func holdForTyping() -> Int {
        guard let ticket = gate.replaceSpeech(held: true) else { return gate.ticket }
        openConnection()
        (pending, talk) = ([], nil)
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
        // The answer they belong to goes now as well. A drawing or a game goes on.
        desktop.clearHints()
        taskLog = log?.task(taskCount)
        let start = pending.first.map { $0.sent?.at ?? $0.at } ?? nowMs()
        var fields: [String: Any] = ["sent_ms": start, "wall_ms": Self.wallMs(at: start), "dry_run": false]
        if !options.provider.isLocal { fields["model"] = options.model }
        if options.provider.usesPlan { fields["plan"] = true }
        taskLog?.write("task_started", fields)
        let answering = interrupted != nil ? askedQuestion : nil
        askedQuestion = nil
        taskStartUtterance = pending.first?.utterance
        recorder?.beginTask(taskCount, Self.recorded(pending.first, answering: answering))
    }

    private func closeTask(_ outcome: String, reason: Rejection? = nil, failure: String? = nil, note: String? = nil) {
        guard !taskEnded else { return }
        taskEnded = true
        recorder?.record("task_ended", task: taskCount, Self.recordedEnd(outcome, reason: reason, failure: failure, note: note))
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

    /// Sound without words held the task, and the gate has let go of it with `ticket`. The task goes on from a new picture
    /// and from what it has really done, as after new words; whatever was cancelled for the sound is not sent again.
    /// Without an open task nothing happens, and a paused task stays paused.
    public func resumeAfterNoise(ticket: Int) {
        guard gate.isCurrent(ticket) else { return }
        speaking = false
        // Also words of an earlier sentence that still wait here are open to takeover from now on.
        guard taskOpen, !stopRequested, gate.goOn(ticket, with: heardAt) else { return }
        taskLog?.write("speech_released")
        // A short press can be over before the main thread hears that it began.
        replan("speech")
        running?.cancel()
        run = ticket
        emit(LabEvent(.preparing, run: run))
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
        let waiting = pending.filter { !$0.isContinue }
        (pending, speaking) = ([], gate.isSpeaking)
        talk = nil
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
        for words in waiting where interrupted == nil || words.sent != nil {
            ledger.told(words.text)
            if words.utterance != taskStartUtterance {
                recorder?.record("words_added", task: taskCount, Self.recorded(words))
            }
        }
        keep(reason.isPause || reason == .listeningLost ? reason.text : nil)
        stopRequested = true
        desktop.clearMarks()
        replan("stop")
        running?.cancel()
        end(run, LabEvent(.stopped, run: run, reason: reason, note: reason.text))
    }

    public func shutdown() {
        gate.close()
        stopTask(.cancelled)
        shelf.clear()
        wake.continuation.finish()
        loop?.cancel()
        readerTask?.cancel()
        dropAhead()
        socket?.close()
        recorder?.flush()
    }

    /// Takes the slow first-request cost with a synthetic image. Runs no command and sends no screen.
    public func prime() {
        guard options.provider.supportsWarmUp else { return }
        Self.prime(options: options, key: key, log: log)
    }

    /// The same request whatever effort the session uses: `low`, which every offered model takes.
    nonisolated static func primeRequest(options: LiveOptions, key: String) throws -> URLRequest {
        var options = options
        options.effort = ReasoningEffort.standard.rawValue
        let words = ["role": "user", "content": "Instruction: none yet. Write done."]
        if options.provider.wireFormat == .messages {
            let input = LiveAPI.input(history: [], words: words, frame: SyntheticScreen.frame())
            return try ClaudeAPI.request(options: options, key: key, body: ClaudeAPI.body(options: options, input: input))
        }
        let body = LiveAPI.body(options: options, history: [], words: words, frame: SyntheticScreen.frame())
        return try LiveAPI.request(options: options, key: key, body: body)
    }

    public nonisolated static func prime(options: LiveOptions, key: String, log: LiveRunLog? = nil) {
        guard options.provider.supportsWarmUp else { return }
        guard let request = try? primeRequest(options: options, key: key) else { return }
        Task.detached {
            let first = options.provider.wireFormat == .messages ? await ClaudeAPI.prime(request) : await LiveAPI.prime(request)
            log?.write("prime_done", first.map { ["first_output_ms": ($0 * 10).rounded() / 10] } ?? [:])
        }
    }

    /// Runs Check Model with the same request builder, SSE reader, line parser, and `VisionMarker` hit test as a real
    /// turn. Claude has to answer one in pixels, as in a task. A local model is asked in both units, because a model that is good
    /// in one can be far off in the other: 0–1000 first, and pixels unless every one of those clicks hit. Returns the unit to use.
    /// The pictures are as large as a screen; on a small one a model may hit in a unit it cannot use on a real screen.
    @discardableResult
    public nonisolated static func checkVision(config: ProviderConfig, marker: VisionMarker? = nil,
                                               session: URLSession? = nil,
                                               transport: any HTTPTransport = URLSessionTransport.shared) async throws -> CoordinateSpace {
        guard config.provider.isLocal else {
            try await checkClick(config: config, coordinates: .pixels, marker: marker ?? .randomUnambiguous(), session: session, transport: transport)
            return .pixels
        }
        var hits: [CoordinateSpace: Int] = [:]
        var miss: ProviderError?
        for unit in [CoordinateSpace.thousandths, .pixels] {
            for _ in 0..<checksPerUnit {
                do {
                    try await checkClick(config: config, coordinates: unit,
                                         marker: marker ?? .randomUnambiguous(width: 1280, height: 720),
                                         session: session, transport: transport)
                    hits[unit, default: 0] += 1
                } catch let error as ProviderError {
                    // A bad answer counts against the unit. A server that cannot be reached or refuses fails the check.
                    switch error {
                    case .visionCheckFailed, .invalidResponse: miss = error
                    default: throw error
                    }
                }
            }
            if hits[unit] == checksPerUnit { return unit }
        }
        let thousandths = hits[.thousandths, default: 0], pixels = hits[.pixels, default: 0]
        guard max(thousandths, pixels) * 2 > checksPerUnit else { throw miss ?? .visionCheckFailed("the click missed the marker") }
        return pixels > thousandths ? .pixels : .thousandths
    }

    private nonisolated static let checksPerUnit = 3

    /// One click on one test picture, asked for and read in `coordinates`. Throws unless it hits.
    private nonisolated static func checkClick(config: ProviderConfig, coordinates: CoordinateSpace, marker: VisionMarker,
                                               session: URLSession?, transport: any HTTPTransport) async throws {
        try config.validate()
        try Task.checkCancellation()
        var options = LiveOptions(config: config)
        let isClaude = config.provider.wireFormat == .messages
        options.coordinates = coordinates
        if isClaude { options.effort = ReasoningEffort.standard.rawValue }
        let profile = options.profile
        let jpeg = try ImageEncoder.jpeg(marker.frame())
        let size = CGSize(width: marker.width, height: marker.height)
        let frame = LiveFrame(id: 1, jpeg: jpeg, geometry: LiveGeometry(display: CGRect(origin: .zero, size: size), pixels: size),
                              capturedAt: nowMs())
        let history: [[String: Any]] = [["role": "user", "content": "Instruction: \(VisionMarker.task)"]]
        let request = try isClaude
            ? ClaudeAPI.request(options: options, key: config.apiKey ?? "",
                                body: ClaudeAPI.body(options: options, input: LiveAPI.input(history: history, words: nil, frame: frame)))
            : LiveAPI.chatRequest(options: options, body: LiveAPI.chatBody(options: options, history: history, frame: frame))
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func add(_ line: String) { lock.withLock { lines.append(line) } }
            var all: [String] { lock.withLock { lines } }
        }
        let collector = LineCollector()
        let readTask = Task {
            if isClaude {
                do { try await ClaudeAPI.read(request, transport: transport, log: nil, onFirst: {}, onLine: { collector.add($0) }) } catch
                    let refused as ClaudeAPI.Refused { throw refused.error }
                return
            }
            try await LiveAPI.readChat(request, localAddress: config.provider.destinationAddress, log: nil,
                                       session: session ?? LiveAPI.session(for: config.provider),
                                       onFirst: {}, onLine: { collector.add($0) })
        }
        let timeout = config.provider.requestTimeout
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0.01) * 1_000_000_000))
            if !Task.isCancelled { readTask.cancel() }
        }
        defer { watchdog.cancel(); readTask.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await readTask.value
            } onCancel: {
                watchdog.cancel()
                readTask.cancel()
            }
        } catch ProviderError.cancelled where !Task.isCancelled {
            throw ProviderError.timeout
        } catch is CancellationError where !Task.isCancelled {
            throw ProviderError.timeout
        }
        let lines = isClaude ? collector.all : LocalReply.lines(collector.all)
        guard !lines.isEmpty else {
            throw ProviderError.visionCheckFailed("the reply was empty")
        }
        var firstStep: Step?
        for line in lines {
            do {
                firstStep = try Step(line: line)
                break
            } catch let error as CommandError where error.code == CommandError.notACommand {
                continue
            } catch {
                throw ProviderError.visionCheckFailed("the reply was not a valid command")
            }
        }
        guard let step = firstStep else {
            throw ProviderError.visionCheckFailed("the reply was not a valid command")
        }
        guard profile.allowedCommands.contains(step.name),
              case .click(let x, let y, .left) = step.command else {
            throw ProviderError.visionCheckFailed("the reply was not a single click")
        }
        guard let point = coordinates.pointToPixels(CGPoint(x: x, y: y), imageSize: size), marker.accepts(point) else {
            throw ProviderError.visionCheckFailed("the click missed the marker")
        }
    }

    // MARK: Tasks

    /// Remembers the open task for later, or forgets it when there is no reason to go on with it.
    private func keep(_ reason: String?) {
        interrupted = reason.flatMap { ledger.instructions.isEmpty ? nil : (ledger, $0) }
    }

    private func runLoop() async {
        for await _ in wake.stream {
            do {
                try await task()
            } catch is CancellationError {
            } catch { fail(error) }
            closeTask("replaced")
            stopRequested = false
            // Words that came in while the last task was ending start the next one.
            if pending.isEmpty, let talk, talk.used.isEmpty, let next = gate.advance(from: gate.ticket, accept: true) {
                pending = [Words(utterance: next, text: talk.text, at: nowMs(), isTalk: true)]
                (run, heardAt) = (next, next)
                emit(LabEvent(.instruction, run: run))
            }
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
        // The last reply may already be complete while the next screen is settling.
        chain = nil
        dropAhead()
        guard streaming else { return }
        streaming = false
        requestLog?.write("stream_cancelled", ["reason": reason])
        readerTask?.cancel()
    }

    private func task() async throws {
        (emptyReplies, savedNotes) = (0, 0)
        executor.forgetClick()
        (acted, refusal, unseen, closeUp, verifying, scrolledFrom) = (false, nil, [], nil, false, nil)
        (earlierScreens, idleSwitches) = (EarlierScreens(), 0)
        // Its pictures go with the task.
        defer { earlierScreens = EarlierScreens() }
        posted = ledger.hasSent
        (pushbacks, effort) = (0, options.effort)
        // Going on: what was sent before still has to be seen.
        if posted { unseen = [(0, .none)] }
        // A task starts from the text of earlier ones, never from their pictures.
        (chain, socketFailed) = (nil, false)
        history = Array(history.suffix(12))
        var lookAt = posted ? lastInputAt.map { $0 + options.settle } : nil, click: ClickResult?, first = true, outdated = 0
        var turns = 0, limit = options.maxTurns
        while limit.map({ turns < $0 }) ?? true {
            turns += 1
            try Task.checkCancellation()
            var frame: LiveFrame?
            let next = takeNext()
            // While the user is speaking nothing runs; the words that follow decide what happens. Both can also
            // begin while the screen settles, so a picture is sent only when neither did.
            if let next { frame = next.frame } else { repeat {
                while mustHold { try await Task.sleep(nanoseconds: 10_000_000) }
                if stopRequested { break }
                // After a switch to another app the picture counts once its window has stopped moving.
                frame = if !first, executor.hasSwitchedApp(in: turnCount) { await frames.still() }
                    else if let lookAt { await frames.settled(at: lookAt, after: click) } else { frames.latest }
            } while mustHold }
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
            takeWords(first: first, told: next?.told)
            first = false
            compact()
            let result = try await turn(frame, next)
            // Listening is no work, however long somebody speaks.
            if turnCommands == 0, hasMoreToHear { turns -= 1 }
            // Reading something long takes a turn per screen; a turn that learned nothing new still counts.
            if wroteNote, let most = options.maxTurns, let now = limit { limit = min(max(most, options.maxTurnsWithNotes), now + 1) }
            click = result.pacing.click
            lookAt = result.pacing.lookAt(settle: options.settle, interval: 1000 / max(1, options.fps))
            if stopRequested { break }
            if result.cancelled {
                // Only while these are still the newest words: a stop or a new instruction since then has moved the gate on.
                if pending.isEmpty, gate.advance(from: run, stop: true) != nil { stopTask(.cancelledByUser, advance: false) }
                if stopRequested { break }
                continue
            }
            if result.ending != nil { try await hearOn() }
            // An answer is there and the user only had to let go of the key: it is shown now, and not asked for again.
            if let ending = result.ending, let now = talk, now.isOver, !now.toldOver, now.used == now.text, pending.isEmpty, !stopRequested {
                switch ending {
                case .answered, .asked:
                    talk?.toldOver = true
                    dropAhead()
                default: break
                }
            } else if let ending = result.ending, hasMoreToHear, case .answered = ending {
                history.append(["role": "user", "content": "The user did not see that answer, as they were still speaking. Write the one answer to all of their words now, as if it were the first: do not mention an earlier one and do not apologize."])
            }
            if let hit = talk.flatMap({ Talking.confirmed(prepared, used: $0.used, now: $0.text) }), !stopRequested, pending.isEmpty {
                await run(hit)
                (lookAt, click) = (lastInputAt.map { $0 + options.settle }, nil)
            }
            prepared = []
            if stopRequested { break }
            if hasMoreToHear, pending.isEmpty { continue }
            if let ending = result.ending, pending.isEmpty, !stopRequested {
                // Someone who asks for a hard task wants it tried another way before it is given up.
                if case .stuck = ending, options.profile.pushesBackOnStuck, !verifying, !mustHold, pushbacks < Self.maxPushbacks {
                    pushBack()
                    continue
                }
                // The screen became another one while the model called it done on the old one.
                let isOutdated = executor.hasChangedMuch(since: frame)
                if case .done = ending, isOutdated, verifying || !acted {
                    // The final check has one budget, whatever makes it look again.
                    if verifying { looks += 1 } else { outdated += 1 }
                    if (verifying ? looks : outdated) > 2 { return conclude(.unverified("")) }
                    history.append(["role": "user", "content": "Much of the screen changed while you replied. Look at the new image: is it done?"])
                    continue
                }
                if case .done = ending, !unseen.isEmpty || isOutdated {
                    if !isOutdated, await isConfirmed() {} else if !isNew, next == nil {
                        // The capture has stalled, so there is nothing to check with.
                        return conclude(.unverified(""))
                    } else {
                        (verifying, looks) = (true, 0)
                        // Once for the whole task, not for each step: the model has to see what its last commands did.
                        taskLog?.write("checking_result")
                        history.append(["role": "user", "content": Self.lookOnly + " The new image shows the "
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
            if executor.heldBack >= 3, pending.isEmpty { return conclude(.stuck("The screen kept changing, so no key was pressed.")) }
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
            if interrupted == nil { history.append(["role": "user", "content": "The user stopped this task. Do not continue it."]) }
        } else if pending.isEmpty {
            keep(Rejection.maxTurns.text)
            end(run, LabEvent(.failed, run: run, reason: .maxTurns, note: Rejection.maxTurns.text))
        }
    }

    static let maxPushbacks = 2

    private func pushBack() {
        pushbacks += 1
        let offered = options.provider.efforts(for: options.model)
        if let current = ReasoningEffort(rawValue: effort), let index = offered.firstIndex(of: current), index + 1 < offered.count {
            effort = offered[index + 1].rawValue
        }
        taskLog?.write("stuck_pushed_back", ["pushbacks": pushbacks, "effort": effort])
        history.append(["role": "user", "content": (pushbacks == Self.maxPushbacks ? "This is the last chance. " : "")
            + "You wrote finish stuck, but the task is not finished and the user still wants it done. Try a clearly different way "
            + "than before: for example the app's menus or its menu search, a keyboard shortcut, a right-click, another app that can "
            + "do the job, or opening the file another way. The new image shows the screen now. "
            + "Write finish stuck only when no different way is left."])
    }

    /// How a reply ended the task.
    private enum Ending { case done(String?), unverified(String), stuck(String), asked(String), answered(String, CGPoint?) }

    private func conclude(_ ending: Ending) {
        func quoted(_ text: String?) -> String { text.flatMap { $0.isEmpty ? nil : " The model replied: “\($0)”" } ?? "" }
        switch ending {
        case .answered(let text, let point):
            interrupted = nil
            taskLog?.write("answer_given", ["text_length": text.count, "notes_length": ledger.notesLength, "confirmed": point != nil])
            end(run, LabEvent(.answered, run: run, note: text, point: point))
        case .asked(let question):
            askedQuestion = question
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
            end(run, LabEvent(.finished, run: run, note: remark ?? (savedNotes > 0 ? "Saved to your Cue notes" : "Done")))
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
        guard history.count > 40 else { return }
        history = [["role": "user", "content": "The task so far.\n" + ledger.summary]] + history.suffix(12)
        chain = nil
    }

    /// The user is speaking, or stopped from another thread and `stopTask` is still on its way here.
    private var mustHold: Bool { !stopRequested && (speaking || gate.isSpeaking || gate.wasStopped(since: heardAt)) }

    /// The oldest request asked ahead, when the reply before it has done nothing and nothing else has happened.
    private func takeNext() -> Lane? {
        guard !ahead.isEmpty, !isBeyondOpening, pending.isEmpty, !stopRequested, !mustHold, closeUp == nil else {
            dropAhead()
            return nil
        }
        return ahead.removeFirst()
    }

    private func takeWords(first: Bool, told: Told? = nil) {
        if first, let old = interrupted {
            history.append(["role": "user", "content": "The task before this was interrupted: \(old.reason)\n\(old.ledger.summary)\n"
                + "Commands that were not done are gone. The user may have changed things since, so only the new image counts. "
                + "Never repeat what was sent unless the image shows that it is needed."])
        }
        // New words start from what is on the screen now, not from pictures taken for the old ones.
        if !pending.isEmpty { (earlierScreens, idleSwitches) = (EarlierScreens(), 0) }
        takeTalk(told)
        for (index, words) in pending.enumerated() where !words.isTalk {
            let continues = words.isContinue
            verifying = false
            let lead = continues ? "The user gives control back: go on with that task."
                : first && index == 0 && interrupted == nil ? "Instruction: " : "New words from the user: "
            history.append(["role": "user", "content": lead + words.text])
            // A different instruction is judged by its own actions.
            (acted, refusal) = (false, nil)
            // Going on is judged by the whole task.
            if continues { acted = posted } else { ledger.told(words.text) }
            utterance = words.utterance
            var fields: [String: Any] = ["utterance": words.utterance, "sent_ms": words.sent?.at ?? words.at, "typed": words.sent != nil]
            fields["wait_ms"] = words.sent?.waitMs
            fields["focus_ready"] = words.sent?.focusReady
            taskLog?.write("words_used", fields)
            if words.utterance != taskStartUtterance {
                recorder?.record("words_added", task: taskCount, Self.recorded(words))
            }
        }
        pending = []
        if first { taskStartUtterance = nil }
        interrupted = nil
    }

    /// Sends a request. `told`: it is asked ahead, with these words, while another one is still being answered.
    private func launch(_ frame: LiveFrame, _ history: [[String: Any]], told: Told? = nil) -> Lane {
        let isAhead = told != nil
        askedAt = nowMs()
        var options = self.options
        options.effort = effort
        let profile = options.profile
        var request = LiveRequest(options: options, history: history, frame: frame, chain: isAhead ? nil : chain)
        if !isAhead { chain = nil }
        let front = desktop.frontApp(), focus = desktop.focusedElement()
        if let app = front?.bundleID { request.focus = " In front: \(app)." + (focus.map { " Keyboard focus: \($0.role)." } ?? "") }
        if !isAhead, profile.maxImages > 1, let region = closeUp {
            do {
                request.detail = try frame.detail(x: region.minX, y: region.minY, width: region.width, height: region.height)
                taskLog?.write("looked_closer")
            } catch { request.focus += " The part you asked for could not be shown." }
        }
        if !isAhead { closeUp = nil }
        request.notes = [ledger.notesBlock, shelf.block, drawnBlock].compactMap { $0 }.joined(separator: "\n\n")
        if request.notes?.isEmpty == true { request.notes = nil }
        request.earlier = profile.maxImages > 1 && !isAhead ? earlierScreens.see(frame, app: front?.bundleID) : []
        // Over HTTPS every picture goes out again with every request, and big ones have waited up to eight seconds for an answer.
        if profile.maxImages > 1, socket == nil || socketFailed { request.earlier = request.earlier.suffix(1) }
        // What the user is saying right now is about the screen in front of them, and has to be fast.
        if talk?.isOver == false { request.earlier = [] }
        // A scroll that moved nothing is how the model learns that it reached the end.
        if let old = scrolledFrom, !old.signature.isEmpty, !frame.signature.isEmpty, !frame.differsMaterially(from: old) {
            request.focus += " The screen did not change after your last scroll: you may be at the end of it."
        }
        if !isAhead { (scrolledFrom, wroteNote) = (nil, false) }
        let windows = desktop.windows()
        let (pieces, continuation) = AsyncThrowingStream<Piece, Error>.makeStream()
        turnCount += 1
        let log = taskLog?.scoped(["request": turnCount]), read = reader
        let socket = socketFailed ? nil : socket, key = key, tokens = tokens, box = ReplyBox(), sending = request
        let bufferUntilStreamEnds = profile.bufferUntilStreamEnds
        let turn = turnCount, started = nowMs()
        let received = recorder?.isRecording(taskCount) == true ? ReceivedReply() : nil
        // Reading on its own task keeps arrival times right while a command is still running.
        let readerTask = Task.detached { [weak self] in
            let failure: Error?
            do {
                final class BufferedLines: @unchecked Sendable {
                    var items: [(String, Double)] = []
                }
                let buffered = BufferedLines()
                let answered = Answered()
                let first: @Sendable () -> Void = {
                    answered.set()
                    continuation.yield(.first(nowMs()))
                }
                let line: (String) -> Void = {
                    let at = nowMs()
                    received?.add($0)
                    if bufferUntilStreamEnds {
                        buffered.items.append(($0, at))
                    } else {
                        continuation.yield(.line($0, at))
                    }
                }
                do {
                    guard let socket else { throw LiveSocket.Unavailable(reason: "") }
                    box.chain = try await socket.respond(sending, log: log, onFirst: first, onLine: line)
                } catch let problem as LiveSocket.Unavailable {
                    if socket != nil {
                        box.fellBack = true
                        log?.write("transport_fallback", ["reason": problem.reason])
                    }
                    try Task.checkCancellation()
                    if let tokens {
                        try await PlanRequest.send(tokens, mayRepeat: { !answered.isSet }) {
                            try await read(sending.http(key: $0), log, first, line)
                        }
                    } else {
                        try await read(sending.http(key: key), log, first, line)
                    }
                }
                if !Task.isCancelled {
                    if bufferUntilStreamEnds {
                        // The recording above keeps the reply as it came.
                        let at = buffered.items.last?.1 ?? nowMs()
                        for text in LocalReply.lines(buffered.items.map(\.0)) { continuation.yield(.line(text, at)) }
                    }
                    received?.finish()
                }
                failure = nil
            } catch {
                failure = error
                if !Task.isCancelled { log?.write("request_failed", ["failure": Self.failure(error)?.code ?? "other"]) }
            }
            box.hasEnded = true
            await self?.readerEnded(turn)
            continuation.finish(throwing: Task.isCancelled ? nil : failure)
        }
        recorder?.recordRequest(task: taskCount, request: turn, at: started, image: frame.jpeg, detail: request.detail?.jpeg,
                                Self.recordedRequest(frame: frame, front: front?.bundleID, focus: focus?.role, detail: request.detail?.region))
        return Lane(turn: turn, options: options, frame: frame, front: front, focus: focus, windows: windows, pieces: pieces, reader: readerTask,
                    box: box, received: received, started: started, log: log, hasSocket: socket != nil, told: told)
    }

    private func dropAhead() {
        for lane in ahead {
            lane.reader.cancel()
            lane.log?.write("stream_cancelled", ["reason": "words"])
        }
        ahead = []
    }

    /// The user has said more while a request is being answered that may have nothing to do yet. Waiting for its end before
    /// asking about the new words was most of the delay.
    private func askAhead() {
        // A reply over a socket builds on the one before.
        guard taskOpen, streaming, !isBeyondOpening, ahead.count < options.mostAhead, socket == nil || socketFailed, options.profile.maxImages > 1,
              pending.isEmpty, !stopRequested, !mustHold, let talk, let frame = frames.latest else { return }
        let words = Told(text: talk.text, isOver: talk.isOver), before = ahead.last?.told ?? Told(text: talk.used, isOver: talk.toldOver)
        guard words != before else { return }
        let wait = askedAt + Self.betweenAsks - nowMs()
        if wait > 0, !words.isOver {
            // Words come in bits. Whatever there is by then goes out together.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e6))
                self?.askAhead()
            }
            return
        }
        let known = history.filter { ($0["content"] as? String)?.hasPrefix(Self.lookOnly) != true }
        var lane = launch(frame, known + [talkMessage(words, after: talk)], told: words)
        lane.opened = turnOpened
        ahead.append(lane)
    }

    /// `cancelled`: the words say to drop the task.
    private func turn(_ frame: LiveFrame, _ next: Lane?) async throws -> (ending: Ending?, cancelled: Bool, pacing: Pacing) {
        let lane = next ?? launch(frame, history)
        let options = lane.options, profile = options.profile, front = lane.front, focus = lane.focus, windows = lane.windows, pieces = lane.pieces
        let turn = lane.turn, readerTask = lane.reader, box = lane.box, received = lane.received, started = lane.started, log = lane.log
        let utterance = utterance, run = self.run
        (turnOpened, prepared) = ([], [])
        (currentTurn, turnCommands, requestLog, self.readerTask, streaming) = (turn, 0, log, readerTask, !box.hasEnded)
        emit(LabEvent(.request, run: run, turn: turn, frameID: frame.id))
        // Words that came while the request was made.
        askAhead()
        // A button the reply left held is let go here, however the reply ends.
        defer { readerTask.cancel(); streaming = false; gate.release(run: self.run) }

        var said: [String] = [], results: [String] = [], ending: Ending?, isCancelled = false, commands = 0, pacing = Pacing()
        var lineCount = 0, doneLines = 0, skipped = 0, refused = false, wokeUp = false, heldUp = false, noted = false, invalid: String?
        var switched = false, worked = false
        var repeated = lane.opened, marks = 0
        /// The last line was a wait that ended early while an app was opening. Only a key goes on after it.
        var cutShort = false
        var lost: Error?
        do { for try await piece in pieces {
            // The user changed the plan, started speaking or stopped, so the rest of it must not run, whether or not it
            // has already arrived.
            if !pending.isEmpty || stopRequested || speaking || readerTask.isCancelled || self.run != run { break }
            guard case .line(let line, let arrived) = piece else {
                if case .first(let at) = piece {
                    emit(LabEvent(.firstDelta, run: run, turn: turn, frameID: frame.id, ms: at - started))
                }
                continue
            }
            let commandLimit = min(options.maxCommandsPerTurn, profile.maxCommandsPerTurn)
            if commands - marks >= commandLimit { results.append("only \(commands) commands run per turn"); break }
            if cutShort {
                guard (try? Step(line: line))?.command.usesKeyboard == true else {
                    wokeUp = true
                    break
                }
                cutShort = false
                results[results.count - 1] = "wait: sent"
            }
            said.append(line)
            lineCount += 1
            // A note may quote the screen, so a page could otherwise have its own lines run.
            if noted, Step.readsAsText(line) {
                let known = Step.knownName(in: line), reason = CommandError.notACommand
                log?.write("line_rejected", ["name": known ?? "other", "reason": reason, "line": lineCount, "utterance": utterance])
                recorder?.record("line_rejected", task: taskCount,
                                 Self.recordedRejected(request: turn, line: lineCount, text: line, reason: reason, name: known))
                results.append("note: a line after it read like more of the note, so nothing from there on was kept or run; "
                    + "write line breaks in a note as \\n")
                break
            }
            let step: Step
            do { step = try Step(line: line, coordinates: profile.coordinates, imageSize: frame.geometry.pixels) } catch let error as CommandError {
                // Only the fixed command name and reason code are logged, never the line itself.
                let known = Step.knownName(in: line)
                log?.write("line_rejected", ["name": known ?? "other", "reason": error.code, "line": lineCount, "utterance": utterance])
                recorder?.record("line_rejected", task: taskCount,
                                 Self.recordedRejected(request: turn, line: lineCount, text: line, reason: error.code, name: known))
                if error.code == CommandError.notACommand {
                    // Explanatory text is never executed; the commands around it still are.
                    skipped += 1
                    continue
                }
                results.append(error.message) // later lines assumed this one ran, so drop them
                invalid = error.code
                refusal = .invalid
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model wrote a command Cue could not read."))
                break
            }
            if !profile.allowedCommands.contains(step.name) {
                log?.write("line_rejected", ["name": step.name, "reason": CommandError.unsupportedValue, "line": lineCount, "utterance": utterance])
                recorder?.record("line_rejected", task: taskCount,
                                 Self.recordedRejected(request: turn, line: lineCount, text: line, reason: CommandError.unsupportedValue, name: step.name))
                results.append("\(step.name): not available for this model")
                invalid = CommandError.unsupportedValue
                refusal = .invalid
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model wrote a command that is not available."))
                break
            }
            // Keys for an app the reply has brought to the front need no new picture. A point is from the picture before it.
            // A reply asked ahead saw the screen before what was opened since, so everything else has to wait for a look.
            if step.hasPoint && executor.hasSwitchedApp(in: turn) || !lane.opened.isEmpty && step.command.sendsInput && !step.command.opensApp {
                let message = "not done: the point is from the image before the app opened; look at the new image"
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded,
                                                              "result": "refused", "reason": "app_opened", "message": message])
                results.append("\(step.name): \(message)")
                (refused, commands) = (true, commands + 1)
                break
            }
            switch step.command {
            // A note changes nothing on the screen, and the next request carries it.
            case .ifSaid, .done, .note: break
            case .openApp, .openURL:
                if let same = repeated.firstIndex(where: { $0.opensSame(as: step.command) }) {
                    repeated.remove(at: same)
                    said.removeLast()
                    doneLines += 1
                    continue
                }
                turnCommands += 1
            case .wait where !ahead.isEmpty && commands == turnOpened.count:
                // Newer words are being answered already, and that reply brings its own look at the screen.
                said.removeLast()
                ending = .done(nil)
            default:
                turnCommands += 1
                dropAhead()
            }
            if ending != nil { break }
            switch step.command {
            case .cancelCurrentTask:
                // Newer words decide instead.
                isCancelled = pending.isEmpty && !stopRequested && !speaking && gate.isCurrent(run)
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded,
                                                              "result": isCancelled ? "cancelled" : "ignored"])
            case .ifSaid(let words, let then):
                doneLines += 1
                // Nothing is made ready for somebody who has finished.
                if let talk, !talk.isOver, prepared.count < 4 {
                    prepared.append(Prepared(words: Talking.words(words), step: Step(name: Step.name(of: then), command: then),
                                             context: StepContext(run: run, turn: turn, frame: frame, windows: windows, front: front?.pid, focus: focus)))
                }
                // The user has gone on and is being answered already. What else might have come next no longer matters.
                if commands == turnOpened.count, !ahead.isEmpty, let talk, !Talking.isBeginning(prepared, used: talk.used, now: talk.text) {
                    ending = .done(nil)
                    break
                }
                continue
            case .mark, .draw, .sketch, .readText, .over, .clearMarks, .keepPicture, .keepText, .shelfFile, .volume:
                commands += 1
                if step.verb == "keep_picture" || step.verb == "volume" { emit(LabEvent(.command, run: run, turn: turn, frameID: frame.id, verb: step.verb, note: step.doing)) } else { marks += 1 }
                // Marks that were made for other words only stand in the way of the new ones.
                switch step.command {
                case .mark, .draw, .over:
                    let words = "\(taskCount) \(talk?.used ?? "")"
                    if markedFor != words { desktop.clearHints() }
                    markedFor = words
                default: break
                }
                let (isOk, message) = await show(step.command, on: frame)
                if isOk { acted = true }
                if isOk, case .sketch = step.command { drawn.append(line.trimmingCharacters(in: .whitespaces)) }
                log?.write("shown", ["name": step.name, "confirmed": isOk])
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": isOk ? "ok" : "refused"])
                results.append("\(step.name): \(message)")
                if case .shelfFile = step.command { break }
                if case .readText = step.command { break }
                noted = step.name == "keep_text"
                continue
            case .saveNote(let text):
                (commands, noted) = (commands + 1, true)
                emit(LabEvent(.command, run: run, turn: turn, frameID: frame.id, verb: step.verb, note: step.doing))
                let isSaved = notebook.save(text)
                if isSaved { (acted, savedNotes) = (true, savedNotes + 1) }
                log?.write("note_kept", ["name": step.name, "text_length": text.count, "confirmed": isSaved])
                results.append(isSaved ? "save_note: saved for good, do not save it again" : "save_note: could not be written; tell the user")
                continue
            case .note(let text), .rewriteNotes(let text):
                commands += 1
                noted = true
                let kept: Bool
                if case .note = step.command {
                    let result = ledger.note(text)
                    kept = result == .kept || result == .cut
                    if result == .cut { results.append("note: kept, but cut to \(Ledger.noteLimit) characters") }
                    if result == .full { results.append("note: not kept, notes are full; rewrite them shorter with notes_rewrite first") }
                } else {
                    kept = ledger.rewriteNotes(text)
                    results.append(kept ? "notes_rewrite: done, \(ledger.notesLength) of \(Ledger.notesLimit) characters"
                                        : "notes_rewrite: not done, longer than \(Ledger.notesLimit) characters")
                }
                if kept, ledger.notesLength >= Ledger.notesWarning, case .note = step.command {
                    results.append("notes: nearly full, \(ledger.notesLength) of \(Ledger.notesLimit) characters")
                }
                wroteNote = wroteNote || kept
                // A pause in the middle of the reply has already put the task aside.
                interrupted?.ledger = ledger
                // Only lengths: a note is task content.
                log?.write("note_kept", ["name": step.name, "text_length": text.count, "notes_length": ledger.notesLength,
                                         "confirmed": kept])
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": kept ? "kept" : "refused"])
                continue
            case .done, .finish, .askUser, .answer:
                // Nothing is finished when the reply explained instead of acting.
                if step.command == .done, commands == 0, skipped > 0 {
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": [:],
                                                                  "result": "ignored", "reason": "text_only"])
                    break
                }
                func short(_ text: String, _ length: Int = 200) -> String { String(text.trimmingCharacters(in: .whitespaces).prefix(length)) }
                switch step.command {
                case .askUser(let question):
                    ending = .asked(short(question, 300))
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "asked"])
                case .finish(.unverified, let why):
                    ending = .unverified(short(why))
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "unverified"])
                case .finish(.stuck, let why):
                    ending = .stuck(short(why))
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "stuck"])
                case .answer(let text, let at):
                    // Two numbers outside the picture were the start of the reply, not a point: the bubble goes beside
                    // the capsule and keeps them.
                    let point = at.flatMap { frame.geometry.point($0.x, $0.y) }
                    let reply = at != nil && point == nil ? "\(Self.number(at!.x)) \(Self.number(at!.y)) \(text)" : text
                    ending = .answered(short(reply, 2000), point)
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "answered"])
                default:
                    let remark = line.split(separator: " ", maxSplits: 1).dropFirst().first.map { short(String($0)) }
                    ending = .done(remark?.isEmpty == false ? remark : nil)
                    doneLines = 1
                    recorder?.record("command", task: taskCount, ["request": turn, "name": step.name,
                                                                  "args": remark.flatMap { $0.isEmpty ? nil : ["remark": $0] } ?? [:], "result": "done"])
                }
            case .listApps:
                commands += 1
                let apps = Array(desktop.apps().prefix(40))
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": [:], "result": "ok", "apps": apps])
                results.append("list_apps: " + apps.joined(separator: ", "))
            case .inspect(let region):
                commands += 1
                closeUp = region
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded, "result": "ok"])
                results.append("inspect: see the new image")
            default: break
            }
            if verifying, step.command.sendsInput {
                ending = .unverified("")
                recorder?.record("command", task: taskCount, ["request": turn, "name": step.name, "args": step.command.recorded,
                                                              "result": "refused", "reason": "verifying", "message": "not run, only looking was allowed"])
                results.append("\(step.name): not run, only looking was allowed")
                break
            }
            // These end the reply: what follows would not know their answer.
            if !step.command.sendsInput, step.name != "wait" { break }
            log?.write("command_ready", at: arrived, ["name": step.name, "frame_ms": frame.capturedAt, "utterance": utterance])
            emit(LabEvent(.command, run: run, turn: turn, frameID: frame.id, verb: step.verb, note: step.doing))
            let latest = frames.latest
            let action = step.name == "wait" ? nil : ledger.queue(step.name)
            lastGuardMs = nil
            let context = StepContext(run: run, turn: turn, frame: frame, windows: windows, front: front?.pid, focus: focus)
            // A picture or a selection goes over the clipboard, with the checks of the shortcut it is. What the user had copied comes back.
            var performed = step, copied = 0
            switch step.command {
            case .put(let name):
                guard let item = shelf.item(name) else {
                    if let action { ledger.settle(action, .refused) }
                    results.append("put: nothing on your shelf is called that")
                    (refused, commands) = (true, commands + 1)
                    break
                }
                shelf.load(item)
                performed = try Step(name: "key", command: .key(KeyNames.chord("cmd+v")))
            case .keepSelection:
                shelf.borrow()
                copied = shelf.changeCount
                performed = try Step(name: "key", command: .key(KeyNames.chord("cmd+c")))
            default: break
            }
            if refused { break }
            if step.command.sendsInput { desktop.clearMarks() }
            let task = Task { [executor] in await executor.perform(performed, context) }
            running = task
            var outcome = await task.value
            running = nil
            if case .keepSelection(let name) = step.command {
                if outcome.ran {
                    switch await shelf.keepCopied(since: copied, as: name) {
                    case .kept: break
                    case .nothing: outcome = .refused(code: "nothing_selected", message: "nothing was selected, so nothing was copied", reason: .invalid, changed: nil)
                    case .secret: outcome = .refused(code: "password", message: "that is a secret and is not kept", reason: .secureField, changed: nil)
                    case .tooBig: outcome = .refused(code: "too_big", message: "that is too big to keep", reason: .invalid, changed: nil)
                    }
                }
                shelf.restore()
            } else if case .put = step.command { shelf.release(after: 1.5) }
            let state: ActionRecord.State
            switch outcome {
            case .executed: state = .sent
            case .refused(let code, _, _, _):
                state = executor.posted != nil ? .partial : Self.interruptions.contains(code) ? .cancelled : .refused
            }
            if let action {
                ledger.settle(action, state)
                // A pause in the middle of this command has already put the task aside.
                interrupted?.ledger = ledger
                if state == .sent || state == .partial { unseen.append((action, state == .sent ? executor.evidence : .none)) }
            }
            if executor.posted != nil { lastInputAt = nowMs() }
            log?.command(step, outcome, on: frame, current: latest, position: commands, readyAt: arrived, action: action, state: state,
                         utterance: utterance, guardMs: lastGuardMs, posted: executor.posted, wokeEarly: executor.wokeEarly,
                         unreadable: executor.unreadable)
            if executor.posted != nil { posted = true }
            switch outcome {
            case .executed:
                if step.name != "wait" { acted = true }
                if step.command.opensApp {
                    turnOpened.append(step.command)
                    for index in ahead.indices { ahead[index].opened.append(step.command) }
                }
                emit(LabEvent(.posted, run: run, turn: turn, frameID: frame.id, verb: step.verb,
                              ms: nowMs() - started, changed: outcome.changed))
            case .refused(let code, let message, let reason, let changed):
                // An interruption by the user is not a failure of the action, and leaves no reply to go on from.
                if Self.interruptions.contains(code) { heldUp = true } else { (refused, refusal) = (true, reason) }
                if gate.isCurrent(run) {
                    emit(LabEvent(.rejected, run: run, turn: turn, frameID: frames.latest?.id, verb: step.verb, reason: reason,
                                  changed: changed, note: message))
                }
                // Without a live takeover monitor nothing may be posted; asking the model again cannot fix that.
                if reason == .listeningLost { stopTask(.listeningLost) }
            }
            let wokeEarly = step.name == "wait" && outcome.ran && executor.wokeEarly
            recorder?.record("command", task: taskCount,
                             Self.recordedCommand(request: turn, step: step, outcome: outcome, action: action, state: state, wokeEarly: wokeEarly))
            results.append((action.map { "#\($0) " } ?? "") + "\(step.name): " + (wokeEarly ? "the screen changed, so the lines after it did not run; look at the new image"
                                              : outcome.forModel))
            // A model that counts in pixels would otherwise jump past what it meant to read.
            if outcome.ran, let asked = Step.cappedScroll(in: line) {
                results.append("scroll: amount is in lines, not pixels; \(Int(asked)) was cut to 30 lines, more than a screen")
            }
            commands += 1
            if outcome.ran || executor.posted != nil {
                if case .openApp = step.command { switched = true } else if step.command.sendsInput { worked = true }
            }
            scrolledFrom = outcome.ran && step.name == "scroll" ? frame : step.name == "wait" ? scrolledFrom : nil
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
            cutShort = wokeEarly && executor.isOpeningApp(in: turn)
            if !outcome.ran || wokeEarly && !cutShort {
                wokeUp = wokeEarly
                break
            }
        } } catch { lost = error }
        // Speech without words leaves no other trace than a new run.
        var isVoid: Bool { readerTask.isCancelled || self.run != run || stopRequested || speaking || !pending.isEmpty || !gate.isCurrent(run) }
        // The rest of a reply that was dropped is usually a few words away. Once it is in, the next request can go on from it
        // and the model keeps every picture it has seen; a reply cut off here would cost it all of them.
        if refused || wokeUp, !heldUp, lane.hasSocket, lost == nil, ending == nil, !isVoid {
            let end = nowMs() + Self.replyTail
            while streaming, box.chain == nil, !box.fellBack, nowMs() < end, !isVoid {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        // Read after the wait: anything that happened during it counts.
        let cancelled = readerTask.isCancelled || self.run != run
        let replyCancelled = cancelled || stopRequested || speaking || !pending.isEmpty
        recorder?.record("model_reply", task: taskCount,
                         Self.recordedReply(request: turn, received: received?.snapshot(), fallback: said,
                                            processed: lineCount, cancelled: replyCancelled,
                                            failure: lost.map { Self.failure($0)?.code ?? "other" }))
        if lost != nil {
            // What already ran must reach the next request, or the model would do it again.
            if commands > 0 { results.append("The connection was lost, so the rest of your reply did not arrive or run.") }
        } else if ending == nil, !isCancelled, commands == 0, !cancelled, pending.isEmpty, !stopRequested, !speaking {
            // A reply with nothing to run is not an answer, and never counts as done.
            emptyReplies += 1
            let reason = invalid ?? (lineCount == 0 ? "empty_reply" : skipped > 0 ? "text_only" : "no_command")
            log?.write("no_command", ["reason": reason, "lines": lineCount, "utterance": utterance, "streak": emptyReplies])
            if invalid == nil {
                emit(LabEvent(.rejected, run: run, turn: turn, reason: .invalid, note: "The model replied without a command."))
            }
            results.append("Your reply had no command Cue can run. Reply only with commands from the list, one per line.")
        } else if commands > 0 {
            emptyReplies = 0
        }
        if !said.isEmpty { history.append(["role": "assistant", "content": said.joined(separator: "\n")]) }
        if box.fellBack { socketFailed = true }
        // The next request may carry only what is new if the model's own memory of this turn is what happened: a whole reply,
        // with every line of it run or said to be not done.
        if commands > 0, commands + doneLines == lineCount, lost == nil, !heldUp, !isVoid, var next = box.chain,
           next.lines == lineCount || next.lines > lineCount && (refused || wokeUp) {
            if refused, next.lines > lineCount { results.append("The lines after that one did not run.") }
            next.from = history.count
            chain = next
        }
        idleSwitches = worked || wroteNote ? 0 : idleSwitches + (switched ? 1 : 0)
        if idleSwitches >= Self.maxIdleSwitches {
            idleSwitches = 0
            results.append("You have switched between apps several times without doing anything in them. Do not switch again now: "
                + "work on the current screen, or note what you need from it first.")
        }
        if !results.isEmpty { history.append(["role": "user", "content": "Results:\n" + results.joined(separator: "\n")]) }
        try Task.checkCancellation()
        // Speech has voided this request, so its end is no failure of the task.
        if let lost, ending == nil, !isCancelled, !speaking, self.run == run { throw lost }
        return (ending, isCancelled, pacing)
    }

    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    private func readerEnded(_ turn: Int) { if turn == currentTurn { streaming = false } }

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
        case .finished, .answered: outcome = "finished"
        case .finishedWithoutAction: outcome = posted ? "finished" : "no_action"
        case .finishedUnverified: outcome = "unverified"
        case .asked: outcome = "asked"
        case .failed: outcome = "failed"
        default: outcome = "stopped"
        }
        closeTask(outcome, reason: event.reason, failure: failure, note: event.note)
        guard ended.insert(run).inserted else { return }
        var event = event
        event.usage = taskLog?.usage
        onEvent(event)
    }

    // MARK: Recording helpers

    private static func recorded(_ words: Words?, answering: String? = nil) -> [String: Any] {
        guard let words else { return [:] }
        var fields: [String: Any] = ["utterance": words.utterance]
        if words.isContinue {
            fields["source"] = "continue"
        } else {
            fields["source"] = words.sent != nil ? "typed" : "voice"
            fields["text"] = words.text
            fields["answering_question"] = answering
        }
        return fields
    }

    private static func recordedEnd(_ outcome: String, reason: Rejection?, failure: String?, note: String?) -> [String: Any] {
        var fields: [String: Any] = ["outcome": outcome]
        fields["reason"] = reason?.rawValue
        fields["failure"] = failure
        fields["message"] = note
        return fields
    }

    private static func recordedRequest(frame: LiveFrame, front: String?, focus: String?, detail: CGRect?) -> [String: Any] {
        var fields: [String: Any] = ["width": Int(frame.geometry.pixels.width), "height": Int(frame.geometry.pixels.height)]
        fields["front_app"] = front
        fields["focus_role"] = focus
        if let detail { fields["detail_region"] = ["x": detail.minX, "y": detail.minY, "w": detail.width, "h": detail.height] }
        return fields
    }

    private static func recordedRejected(request: Int, line: Int, text: String, reason: String, name: String?) -> [String: Any] {
        var fields: [String: Any] = ["request": request, "line": line, "text": text, "reason": reason]
        fields["name"] = name
        return fields
    }

    private static func recordedCommand(request: Int, step: Step, outcome: Outcome, action: Int?,
                                        state: ActionRecord.State, wokeEarly: Bool) -> [String: Any] {
        var fields: [String: Any] = ["request": request, "name": step.name, "args": step.command.recorded]
        if let action {
            fields["action"] = action
            fields["state"] = state.rawValue
        }
        switch outcome {
        case .executed(let started, let finished, _):
            fields["result"] = "sent"
            fields["duration_ms"] = ((finished - started) * 10).rounded() / 10
            if wokeEarly { fields["woke_early"] = true }
        case .refused(let code, let message, _, _):
            fields["result"] = "refused"
            fields["reason"] = code
            fields["message"] = message
        }
        return fields
    }

    private static func recordedReply(request: Int, received: (lines: [String], complete: Bool)?, fallback: [String],
                                      processed: Int, cancelled: Bool, failure: String?) -> [String: Any] {
        let lines = received?.lines ?? fallback
        var fields: [String: Any] = [
            "request": request,
            "lines": lines,
            "text": lines.joined(separator: "\n"),
            "processed_lines": processed,
            "stream_complete": received?.complete ?? false,
        ]
        if cancelled { fields["cancelled"] = true }
        fields["failure"] = failure
        return fields
    }
}
