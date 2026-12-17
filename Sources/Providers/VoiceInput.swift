import Foundation
import SkySteerCore

public enum VoiceStatus: String, Sendable {
    case listening, speaking, transcribing, off, failed
    /// What was said had no words in it. Another status follows at once.
    case unheard
}

/// Finer-grained voice events for UI and tests. Text stays in memory; never log it.
public enum VoiceEvent: Sendable, Equatable {
    case connected
    case speechStarted
    /// The user started speaking again while an earlier sentence was pending or had just started a run.
    case bargeIn
    case partial(String)
    case final(String, accepted: Bool)
    case empty
    /// A fragment or final arrived for an already-settled or unknown sentence; it was ignored.
    case droppedLate
    case failed(ProviderError)
    case closed
}

/// What voice input drives. The app connects it to the live brain; tests use a recorder.
public protocol SpeechTarget: AnyObject, Sendable {
    var speechTicket: Int { get }
    /// Speech started. Voids whatever is running and returns the ticket its words belong to. Nil when nothing said counts.
    func holdForSpeech() -> Int?
    /// The whole sentence. Partial transcripts are only shown; nothing is planned on them.
    @discardableResult func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool
    /// Words that began with `ticket` were lost. Whatever runs must not go on by itself, unless something newer has
    /// already replaced them.
    func stop(_ reason: String, ticket: Int?)
    /// What started at `ticket` held no words at all, not even partly: music, a cough, typing. What it held goes on.
    func heardNothing(ticket: Int?)
    /// What `heardNothing` let go of goes on, and words have come after all. Holds like `holdForSpeech` and returns the new
    /// ticket. Nil when a stop, typed words or the end of the session have replaced what began with `ticket`.
    func holdAgain(ticket: Int?) -> Int?
}

public struct VoiceOptions: Sendable {
    public var model = "gpt-live-transcribe"
    public var endpoint = OpenAITranscriptionSocket.endpoint
    /// Optional transcription prompt; omitted by default so language detection stays unbiased.
    public var prompt: String? = nil
    /// Languages to expect, as ISO 639-1 codes. Empty leaves them out.
    public var languages: [String] = []
    /// Names that may be said. Asked for, off the main thread, when a connection opens and before the sound of a hold is
    /// uploaded. Never log them.
    public var keywords: @Sendable () -> [String] = { [] }
    /// Quiet that ends a sentence in continuous mode. Long enough to pause for a moment within one.
    public var pauseAfter: TimeInterval = 0.7
    public var threshold = 0.012
    /// Audio kept from just before speech so first syllables are not cut off.
    public var preroll: TimeInterval = 0.4
    /// Shortest audio worth committing on release (seconds).
    public var minCommit: TimeInterval = 0.1
    public var readyTimeout: TimeInterval = 5
    /// Without any words for this long, none are expected: neither of a finished sentence nor, hands-free, of sound that
    /// goes on and on, such as music.
    public var finalTimeout: TimeInterval = 5
    /// Audio buffered before the service is ready, at most.
    public var maxBacklog: TimeInterval = 30
    public var tick: TimeInterval = 0.05
    /// Push to talk: nothing is uploaded or shown before the key has been down this long.
    public var holdAfter = TalkKey.holdAfter
    /// Push to talk: the microphone hands over sound in pieces, and the one under way at release still has the end of
    /// the last word. So it stays open this long after the release.
    public var releaseTail: TimeInterval = 0.15
    /// A connection can be gone without a sign, as after sleep or a change of network. One that is kept ready is asked
    /// this often whether it is still there.
    public var pingEvery: TimeInterval = 15
    /// Push to talk: between two sentences, a connection that has said nothing for this long is replaced.
    public var silenceLimit: TimeInterval = 35
    /// The service ends a session after an hour. Between two sentences it is replaced this long before.
    public var expiryMargin: TimeInterval = 300
    /// How often a connection that is kept ready is looked at, and the least time between two opened ahead of a press.
    public var checkEvery: TimeInterval = 1, reopenAfter: TimeInterval = 15

    public init() {}

    static let bytesPerSecond = 48_000.0
}

/// Real-time voice input: local energy VAD, streaming transcription over WebSocket,
/// and ordered finals tied to the target's tickets.
public final class VoiceInput: Sendable {
    private let controller: VoiceController

    /// The microphone and OpenAI transcription, driving any target.
    public convenience init(target: any SpeechTarget, apiKey: String, options: VoiceOptions = .init(),
                            onStatus: @escaping @Sendable (VoiceStatus) -> Void,
                            onLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.init(target: target, options: options, audio: Microphone(),
                  connect: { try OpenAITranscriptionSocket(apiKey: apiKey, endpoint: options.endpoint) },
                  onStatus: onStatus, onLevel: onLevel)
    }

    public init(target: any SpeechTarget, options: VoiceOptions = .init(), audio: any AudioSource,
                connect: @escaping @Sendable () throws -> any TranscriptionSocket,
                clock: @escaping @Sendable () -> TimeInterval = { labNow() },
                onStatus: @escaping @Sendable (VoiceStatus) -> Void,
                onEvent: @escaping @Sendable (VoiceEvent) -> Void = { _ in },
                onLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        controller = VoiceController(target: target, options: options, audio: audio, connect: connect,
                                     clock: clock, onStatus: onStatus, onEvent: onEvent, onLevel: onLevel)
    }

    /// Keeps a connection ready for push to talk until `abort`, so a press need not wait for one. Opens no microphone and
    /// sends no sound. One that closes is replaced in the background.
    public func keepReady() async { await controller.keepReady() }

    /// Opens the microphone and a transcription connection. `continuous: false` is push to talk: actions are held from
    /// this moment until what was said is transcribed. Its connection stays open for the next press, its microphone not.
    public func start(continuous: Bool) async throws { try await controller.start(continuous: continuous) }

    /// Push-to-talk release: closes the microphone and commits what was said. Continuous listening also delivers the
    /// remaining finals, then closes.
    public func finishSpeaking() async { await controller.finish() }

    /// The key was only tapped or belonged to a shortcut. Nothing of this press is submitted.
    public func cancelSpeaking() async { await controller.cancelSpeaking() }

    /// Push to talk gives the microphone up, and it is closed when this returns. What was let go of is still delivered;
    /// that connection closes after that, or now.
    public func retire() async { await controller.retire() }

    /// Closes at once. Anything that arrives afterwards is discarded.
    public func abort() async { await controller.abort() }

    var currentEngine: VoiceEngine? { get async { await controller.engine } }
    /// What `keepReady` does by itself every `checkEvery`.
    func checkConnection() async { await controller.check() }
}

actor VoiceController {
    private let target: any SpeechTarget
    private let options: VoiceOptions
    private let audio: any AudioSource
    private let connect: @Sendable () throws -> any TranscriptionSocket
    private let clock: @Sendable () -> TimeInterval
    private let onStatus: @Sendable (VoiceStatus) -> Void
    private let onEvent: @Sendable (VoiceEvent) -> Void
    private let onLevel: @Sendable (Double) -> Void
    private(set) var engine: VoiceEngine?
    /// Replaced, but still waiting for the transcript of their last sentence.
    private var ending: [VoiceEngine] = []
    private var keeper: Task<Void, Never>?
    /// The check under way. A press waits for it, and no check begins during a press, so each sees the engine of the other.
    private var checking: Task<Void, Never>?
    private var isStarting = false
    /// When a connection was last opened ahead of a press.
    private var reopenedAt: ContinuousClock.Instant?

    init(target: any SpeechTarget, options: VoiceOptions, audio: any AudioSource,
         connect: @escaping @Sendable () throws -> any TranscriptionSocket, clock: @escaping @Sendable () -> TimeInterval,
         onStatus: @escaping @Sendable (VoiceStatus) -> Void, onEvent: @escaping @Sendable (VoiceEvent) -> Void,
         onLevel: @escaping @Sendable (Double) -> Void) {
        self.target = target
        self.options = options
        self.audio = audio
        self.connect = connect
        self.clock = clock
        self.onStatus = onStatus
        self.onEvent = onEvent
        self.onLevel = onLevel
    }

    func keepReady() {
        guard keeper == nil else { return }
        let pause = UInt64(options.checkEvery * 1_000_000_000)
        keeper = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(nanoseconds: pause)
            }
        }
    }

    func check() async {
        guard keeper != nil, !isStarting, checking == nil else { return }
        let task = Task { await replaceLost() }
        checking = task
        await task.value
        checking = nil
    }

    private func replaceLost() async {
        if let engine, await !engine.checkIsOver() { return }
        // The session may have ended meanwhile. A service that refuses or drops every connection is not asked all the time.
        guard keeper != nil, reopenedAt.map({ ContinuousClock.now - $0 >= .seconds(options.reopenAfter) }) ?? true else { return }
        reopenedAt = .now
        let next = makeEngine(continuous: false)
        engine = next
        // If it cannot open, a press tries again and tells the user.
        do { try await next.start(talking: false) } catch { if engine === next { engine = nil } }
    }

    private func makeEngine(continuous: Bool) -> VoiceEngine {
        VoiceEngine(target: target, options: options, audio: audio, connect: connect, continuous: continuous,
                    clock: clock, onStatus: onStatus, onEvent: onEvent, onLevel: onLevel)
    }

    func start(continuous: Bool) async throws {
        isStarting = true
        defer { isStarting = false }
        await checking?.value
        if !continuous, let engine, await !engine.isStale, try await engine.beginTalking() { return }
        if let old = engine {
            // A connection that is only waiting for its last finals may finish on its own;
            // one that is still listening is closed so two microphones never run at once.
            var waiting: [VoiceEngine] = []
            for other in ending + [old] where await other.giveWay() { waiting.append(other) }
            (ending, engine) = (waiting, nil)
        }
        let next = makeEngine(continuous: continuous)
        // Known before it opens the microphone, so an abort in the meantime reaches it.
        engine = next
        do { try await next.start() } catch {
            if engine === next { engine = nil }
            throw error
        }
    }

    func finish() async { await engine?.finish() }
    func cancelSpeaking() async { await engine?.cancelTalking() }

    func retire() async {
        guard let engine else { return }
        while await engine.isCatchingTheLastWord { try? await Task.sleep(nanoseconds: 10_000_000) }
        await engine.retire()
    }

    func abort() async {
        keeper?.cancel()
        keeper = nil
        for other in ending { await other.abort() }
        ending = []
        await engine?.abort()
        engine = nil
    }
}

/// One connection, with one microphone session or, for push to talk, one for each press. A new connection is a new
/// engine, so results from an old one have nowhere to go.
actor VoiceEngine {
    enum Outcome: Equatable { case text(String), empty, failed }

    struct Utterance {
        var itemID: String?
        var ticket: Int?
        var committed = false
        var committedAt: TimeInterval = 0
        var partial = ""
        var result: Outcome?
        var audioBytes = 0
        /// The service has said that `itemID` is this sentence.
        var confirmed = false
        /// Never committed: a tap, a shortcut or too short a sound.
        var dropped = false
        var startedAt: TimeInterval
        /// It went on for long without words, so what it held goes on. Words that come after all hold it again.
        var isReleased = false

        var hasWords: Bool { !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private enum Outgoing { case audio(Data), commit, clear }

    private let target: any SpeechTarget
    private let options: VoiceOptions
    private let audio: any AudioSource
    private let connect: @Sendable () throws -> any TranscriptionSocket
    let continuous: Bool
    private let clock: @Sendable () -> TimeInterval
    private let onStatus: @Sendable (VoiceStatus) -> Void
    private let onEvent: @Sendable (VoiceEvent) -> Void
    private let onLevel: @Sendable (Double) -> Void

    private var socket: (any TranscriptionSocket)?
    private var outbox: AsyncStream<String>.Continuation?
    private(set) var tasks: [Task<Void, Never>] = []
    private var vad: EnergyVAD
    private(set) var utterances: [Utterance] = []
    private var settledItems: Set<String> = []
    private var preroll: [Data] = []
    private var backlog: [Outgoing] = []
    private var backlogBytes = 0
    private(set) var ready = false
    private(set) var isEnding = false
    private(set) var isOver = false
    /// A newer connection has the microphone.
    private var isReplaced = false
    /// Opened ahead of a press that has not come yet.
    private var isUnused = false
    private var simplified = false
    private var keywords: [String] = []
    /// When the service was last heard, also counting the time the Mac was asleep, and when it was last asked.
    private var heardAt = ContinuousClock.now, pingedAt = ContinuousClock.now
    private var expiresAt: Date?
    private var startedAt: TimeInterval = 0
    private var lastAccepted = false
    /// Counts the times the microphone was opened. Sound of an earlier time is late.
    private var microphone = 0, isMicrophoneOpen = false
    private var listener: Task<Void, Never>?
    /// Push to talk: when the key went down, and the sound since then while it may still be only a tap.
    private var pressedAt: TimeInterval = 0, withheld: [Data]?
    /// Push to talk: when the key was let go, until the last piece of sound is in.
    private var releasedAt: TimeInterval?
    private(set) var status: VoiceStatus = .off

    init(target: any SpeechTarget, options: VoiceOptions, audio: any AudioSource,
         connect: @escaping @Sendable () throws -> any TranscriptionSocket, continuous: Bool,
         clock: @escaping @Sendable () -> TimeInterval, onStatus: @escaping @Sendable (VoiceStatus) -> Void,
         onEvent: @escaping @Sendable (VoiceEvent) -> Void, onLevel: @escaping @Sendable (Double) -> Void) {
        self.target = target
        self.options = options
        self.audio = audio
        self.connect = connect
        self.continuous = continuous
        self.clock = clock
        self.onStatus = onStatus
        self.onEvent = onEvent
        self.onLevel = onLevel
        vad = EnergyVAD(threshold: options.threshold, pauseAfter: options.pauseAfter)
    }

    // MARK: Lifecycle

    /// `talking: false` only connects, for a press that may come later.
    func start(talking: Bool = true) throws {
        guard socket == nil, !isOver else { return }
        let socket = try connect()
        self.socket = socket
        isUnused = !talking
        do { if continuous { try openMicrophone() } else if talking { try beginTalking() } } catch {
            shutdown()
            throw error
        }
        startedAt = clock()
        let (out, continuation) = AsyncStream<String>.makeStream()
        outbox = continuation
        // One writer keeps every client event in order without suspending the actor.
        tasks.append(Task { [weak self] in
            for await text in out {
                do { try await socket.send(text) } catch {
                    await self?.connectionLost(error)
                    return
                }
            }
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await socket.receive()
                    await self?.handle(text)
                } catch {
                    await self?.connectionLost(error)
                    return
                }
            }
        })
        let tickNanos = UInt64(max(options.tick, 0.005) * 1_000_000_000)
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNanos)
                await self?.tick()
            }
        })
        keywords = options.keywords()
        sendHints()
        if continuous { setStatus(.listening) }
    }

    private func sendHints() {
        enqueue(TranscriptionProtocol.sessionUpdate(model: options.model, prompt: options.prompt, languages: options.languages,
                                                    keywords: keywords, simplified: false))
    }

    /// Apps were opened or closed since. Only before any sound of a sentence, and none is being transcribed: an update in
    /// the middle of one can cost the sound before it.
    private func refreshHints() {
        guard ready, !simplified, utterances.count == 1 else { return }
        let names = options.keywords()
        guard names != keywords else { return }
        keywords = names
        sendHints()
    }

    private func openMicrophone() throws {
        let stream = try audio.start()
        isMicrophoneOpen = true
        microphone += 1
        let id = microphone
        listener = Task { [weak self] in
            for await chunk in stream { await self?.append(chunk, from: id) }
        }
    }

    private func append(_ chunk: Data, from id: Int) { if id == microphone { append(chunk) } }

    private func closeMicrophone() {
        microphone += 1
        listener = nil
        // A newer connection may be using it by now.
        guard isMicrophoneOpen else { return }
        isMicrophoneOpen = false
        audio.stop()
        onLevel(0)
    }

    func finish() {
        guard !isOver, !isEnding else { return }
        guard continuous else {
            guard openIndex != nil, releasedAt == nil else { return }
            admit()
            guard !isOver else { return }
            releasedAt = clock()
            return setStatus(.transcribing)
        }
        isEnding = true
        closeMicrophone()
        commitOrDrop()
        if !utterances.isEmpty { setStatus(.transcribing) }
        drain()
    }

    private func commitOrDrop() {
        guard let i = openIndex else { return }
        if Double(utterances[i].audioBytes) >= options.minCommit * VoiceOptions.bytesPerSecond { commitOpen() } else {
            dropOpen()
            setStatus(.unheard)
        }
    }

    // MARK: Push to talk

    /// False when this connection cannot take another sentence.
    @discardableResult
    func beginTalking() throws -> Bool {
        guard !continuous, !isOver, !isEnding else { return false }
        // Pressed again before the last piece of the sentence before was in.
        if releasedAt != nil { endTalking() }
        guard !isOver else { return false }
        guard openIndex == nil else { return true }
        isUnused = false
        (pressedAt, withheld) = (clock(), [])
        // Held before the microphone opens, which can take a while.
        speechStarted()
        do { try openMicrophone() } catch {
            cancelTalking()
            throw error
        }
        return true
    }

    func cancelTalking() {
        // What was let go of is a whole sentence already.
        guard !continuous, !isOver, openIndex != nil, releasedAt == nil else { return }
        closeMicrophone()
        withheld = nil
        dropOpen()
        drain()
    }

    var isCatchingTheLastWord: Bool { !isOver && releasedAt != nil }

    func retire() {
        guard !continuous, !isOver else { return }
        cancelTalking()
        isEnding = true
        drain()
    }

    /// It is no tap any more.
    private func admit() {
        guard let sound = withheld else { return }
        withheld = nil
        refreshHints()
        sound.forEach(upload)
        setStatus(.speaking)
    }

    private func endTalking() {
        releasedAt = nil
        // Closing some microphones takes long, and the transcript need not wait for it.
        commitOrDrop()
        closeMicrophone()
        drain()
    }

    /// Keeps its place in the order, so the hold it took ends only once the sentences before it are delivered.
    private func dropOpen() {
        guard let i = openIndex else { return }
        if utterances[i].audioBytes > 0 {
            if ready { enqueue(TranscriptionProtocol.clear) } else { backlog.append(.clear) }
        }
        if let id = utterances[i].itemID { settledItems.insert(id) }
        (utterances[i].itemID, utterances[i].committed, utterances[i].dropped, utterances[i].result) = (nil, true, true, .empty)
    }

    /// Silent for too long or about to expire, with nothing to lose.
    var isStale: Bool {
        guard utterances.isEmpty else { return false }
        return ContinuousClock.now - heardAt >= .seconds(options.silenceLimit)
            || expiresAt.map { $0.timeIntervalSinceNow < options.expiryMargin } ?? false
    }

    /// Asks the service for a sign of life now and then. Returns whether a new connection is needed.
    func checkIsOver() -> Bool {
        if isOver { return true }
        guard !continuous, !isEnding else { return false }
        if isStale {
            closeNormally()
            return true
        }
        if ready, ContinuousClock.now - pingedAt >= .seconds(options.pingEvery) {
            pingedAt = .now
            socket?.ping { [weak self] in Task { await self?.heard() } }
        }
        return false
    }

    private func heard() { heardAt = .now }

    /// True when it stays for the transcript of its last sentence. Otherwise it is closed.
    func giveWay() -> Bool {
        guard isEnding, !isOver else {
            abort()
            return false
        }
        isReplaced = true
        return true
    }

    func abort() {
        guard !isOver else { return }
        shutdown()
        setStatus(.off)
        onEvent(.closed)
    }

    private func fail(_ error: ProviderError) {
        guard !isOver else { return }
        // Between two presses nothing is lost with the connection. The next press opens a new one.
        if !continuous, utterances.isEmpty { return closeNormally() }
        let held = utterances.last
        shutdown()
        // Something the user said may be lost, and it may have been a correction or a stop.
        if let held { target.stop("Voice input failed.", ticket: held.ticket) }
        onEvent(.failed(error))
        setStatus(.failed)
        onEvent(.closed)
    }

    private func closeNormally() {
        guard !isOver else { return }
        shutdown()
        setStatus(.off)
        onEvent(.closed)
    }

    private func shutdown() {
        isOver = true
        tasks.forEach { $0.cancel() }
        tasks = []
        outbox?.finish()
        outbox = nil
        socket?.close()
        closeMicrophone()
        backlog = []
        backlogBytes = 0
        preroll = []
        (withheld, releasedAt) = (nil, nil)
        utterances = []
    }

    func connectionLost(_ error: Error) {
        guard !isOver else { return }
        let mapped = ProviderError.from(error)
        fail(mapped == .cancelled || mapped == .network ? .streamEnded : mapped)
    }

    // MARK: Audio

    func append(_ chunk: Data) {
        guard !isOver, !isEnding, !chunk.isEmpty else { return }
        onLevel(EnergyVAD.rms(chunk))
        guard continuous else {
            guard openIndex != nil else { return }
            if withheld != nil { withheld?.append(chunk) } else { upload(chunk) }
            // Pieces from before the release may still come in after it, so only the time says when the last word is in.
            if releasedAt == nil, clock() - pressedAt >= options.holdAfter { admit() }
            return
        }
        switch vad.feed(chunk) {
        case .started:
            speechStarted()
            for p in preroll { upload(p) }
            preroll = []
            upload(chunk)
        case .paused:
            upload(chunk)
            commitOpen()
        case nil:
            if openIndex != nil {
                upload(chunk)
            } else {
                preroll.append(chunk)
                let limit = Int(options.preroll * VoiceOptions.bytesPerSecond)
                while preroll.reduce(0, { $0 + $1.count }) > limit, preroll.count > 1 { preroll.removeFirst() }
            }
        }
    }

    private var openIndex: Int? {
        guard let last = utterances.indices.last, !utterances[last].committed else { return nil }
        return last
    }

    private func speechStarted() {
        guard openIndex == nil else { return }
        let bargeIn = lastAccepted || !utterances.isEmpty
        lastAccepted = false
        // Hold first, without waiting for the network.
        let ticket = target.holdForSpeech()
        utterances.append(Utterance(ticket: ticket, startedAt: clock()))
        if bargeIn { onEvent(.bargeIn) }
        onEvent(.speechStarted)
        if continuous { setStatus(.speaking) }
    }

    private func upload(_ pcm: Data) {
        if let i = openIndex { utterances[i].audioBytes += pcm.count }
        if ready {
            enqueue(TranscriptionProtocol.append(pcm))
            return
        }
        backlog.append(.audio(pcm))
        backlogBytes += pcm.count
        if Double(backlogBytes) > options.maxBacklog * VoiceOptions.bytesPerSecond { fail(.timeout) }
    }

    private func commitOpen() {
        guard let i = openIndex else { return }
        utterances[i].committed = true
        utterances[i].committedAt = clock()
        if ready { enqueue(TranscriptionProtocol.commit) } else { backlog.append(.commit) }
        setStatus(.transcribing)
        // A final may already have arrived for this sentence before the commit was recorded.
        drain()
    }

    private func enqueue(_ text: String) {
        guard !isOver else { return }
        outbox?.yield(text)
    }

    // MARK: Server events

    func handle(_ text: String) {
        guard !isOver else { return }
        heard()
        guard let event = try? JSONDecoder().decode(TranscriptionProtocol.ServerEvent.self, from: Data(text.utf8)) else { return }
        if let expiry = event.session?.expires_at { expiresAt = Date(timeIntervalSince1970: expiry) }
        let prefix = TranscriptionProtocol.eventPrefix
        switch event.type {
        case "session.updated":
            guard !ready else { return }
            ready = true
            for item in backlog {
                switch item {
                case .audio(let pcm): enqueue(TranscriptionProtocol.append(pcm))
                case .commit: enqueue(TranscriptionProtocol.commit)
                case .clear: enqueue(TranscriptionProtocol.clear)
                }
            }
            backlog = []
            backlogBytes = 0
            onEvent(.connected)
        case "input_audio_buffer.committed":
            if let id = event.item_id { confirm(id) }
        case prefix + "delta":
            guard let id = event.item_id, let i = index(for: id) else { return onEvent(.droppedLate) }
            utterances[i].partial += event.delta ?? ""
            // A newer sentence already holds everything by itself.
            if utterances[i].isReleased, utterances[i].hasWords, i == utterances.indices.last {
                utterances[i].isReleased = false
                if let ticket = target.holdAgain(ticket: utterances[i].ticket) { utterances[i].ticket = ticket }
            }
            if i == utterances.indices.last { onEvent(.partial(utterances[i].partial)) }
        case prefix + "completed":
            let transcript = (event.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            settle(event.item_id, transcript.isEmpty ? .empty : .text(transcript))
        case prefix + "failed":
            settle(event.item_id, .failed)
        case "error":
            handleError(event.error?.code ?? event.error?.type ?? "", about: event.error?.param)
        default:
            break
        }
    }

    /// The service names items in the order of the commits, so an unknown item belongs to the oldest
    /// sentence that has no name yet. Items already settled are late and get nil.
    private func index(for id: String) -> Int? {
        if let i = utterances.firstIndex(where: { $0.itemID == id }) { return i }
        guard !settledItems.contains(id) else { return nil }
        guard let i = utterances.firstIndex(where: { $0.itemID == nil && $0.result == nil }) else { return nil }
        utterances[i].itemID = id
        return i
    }

    /// Commits are answered in order, so this name is certain. A late fragment of dropped sound may have given the
    /// sentence a wrong one before.
    private func confirm(_ id: String) {
        if let i = utterances.firstIndex(where: { $0.itemID == id }) { return utterances[i].confirmed = true }
        guard !settledItems.contains(id),
              let i = utterances.firstIndex(where: { $0.committed && !$0.confirmed && $0.result == nil }) else { return }
        if let wrong = utterances[i].itemID {
            settledItems.insert(wrong)
            utterances[i].partial = ""
        }
        (utterances[i].itemID, utterances[i].confirmed) = (id, true)
    }

    private func settle(_ id: String?, _ outcome: Outcome) {
        guard let id, let i = index(for: id), utterances[i].result == nil else { return onEvent(.droppedLate) }
        utterances[i].result = outcome
        drain()
    }

    private func handleError(_ code: String, about param: String?) {
        if !ready, !simplified {
            // Optional hints were refused: drop them once and try again.
            simplified = true
            enqueue(TranscriptionProtocol.sessionUpdate(model: options.model, prompt: nil, languages: [], keywords: [], simplified: true))
            return
        }
        // New names were refused. The ones before them still count.
        if ready, param?.hasPrefix("session.") == true { return }
        if code == "input_audio_buffer_commit_empty" {
            // A confirmed sentence had sound, so the error is about a later one.
            if let i = utterances.firstIndex(where: { $0.committed && !$0.confirmed && $0.result == nil }) {
                utterances[i].result = .empty
                drain()
            }
            return
        }
        fail(code.contains("invalid_api_key") ? .unauthorized : .invalidResponse("The transcription service reported an error."))
    }

    // MARK: Ordering

    /// Delivers finished sentences strictly in spoken order. A sentence whose final never comes
    /// fails after `finalTimeout` so it cannot hold newer ones back forever.
    private func drain() {
        let now = clock()
        while let head = utterances.first, head.committed {
            var outcome = head.result
            if outcome == nil, now - head.committedAt >= options.finalTimeout {
                // Its late transcript would pass for the next sentence, so push to talk goes on over a new connection.
                if !continuous { return fail(.timeout) }
                outcome = .failed
            }
            guard let outcome else { break }
            utterances.removeFirst()
            if let id = head.itemID { settledItems.insert(id) }
            deliver(head, outcome)
            if isOver { return }
        }
        if utterances.isEmpty {
            if isEnding { return closeNormally() }
            setStatus(.listening)
        }
    }

    private func deliver(_ u: Utterance, _ outcome: Outcome) {
        switch outcome {
        case .text(let text):
            let stillSpeaking = continuous && openIndex != nil
            // Let go of as sound without words, and the words come all at once: they hold first, like words that come
            // piece by piece, so nothing older is posted while they are on their way. A newer sentence already holds.
            let ticket = u.isReleased && utterances.isEmpty ? target.holdAgain(ticket: u.ticket) : u.ticket
            // The ticket was taken at this sentence's hold. A stop or newer words in between make the target refuse it.
            let accepted = target.submit(text, stillSpeaking: stillSpeaking, ticket: ticket)
            lastAccepted = accepted
            onEvent(.final(text, accepted: accepted))
        case .empty:
            onEvent(.empty)
            // Sound of a tap or a shortcut was never meant as speech. Words seen in a partial transcript were said, then lost.
            let hadWords = !u.dropped && u.hasWords
            if !u.dropped, !hadWords { setStatus(.unheard) }
            // A newer sentence decides by itself what happens next.
            if utterances.isEmpty {
                if hadWords { target.stop("Speech without recognizable words.", ticket: u.ticket) } else { target.heardNothing(ticket: u.ticket) }
            }
        case .failed:
            // The lost words may have been a correction or a stop, so what was running does not go on.
            onEvent(.failed(.invalidResponse("A sentence could not be transcribed.")))
            target.stop("A sentence could not be transcribed.", ticket: u.ticket)
        }
    }

    /// Music and the like can keep a sentence open without an end. The talk key says by itself when one is over. Runs
    /// after `drain`, which by then has delivered or given up every sentence before this one.
    private func releaseEndlessSound(_ now: TimeInterval) {
        guard continuous, ready, let i = openIndex, !utterances[i].isReleased, !utterances[i].hasWords,
              now - utterances[i].startedAt >= options.finalTimeout else { return }
        utterances[i].isReleased = true
        target.heardNothing(ticket: utterances[i].ticket)
    }

    // MARK: Timer

    func tick() {
        guard !isOver else { return }
        let now = clock()
        // A press on a connection that is still opening has as long as one that opens its own.
        if !ready, now - max(startedAt, pressedAt) > options.readyTimeout { return fail(.timeout) }
        if let releasedAt {
            if now - releasedAt >= options.releaseTail { endTalking() }
        } else if withheld != nil, now - pressedAt >= options.holdAfter { admit() }
        drain()
        releaseEndlessSound(now)
    }

    private func setStatus(_ next: VoiceStatus) {
        guard next != status else { return }
        status = next
        // The status is about the microphone, so of an old connection only a loss is news, and of an unused one nothing.
        if !(isReplaced || isUnused) || next == .failed { onStatus(next) }
    }
}
