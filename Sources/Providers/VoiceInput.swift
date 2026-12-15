import Foundation
import SkySteerCore

public enum VoiceStatus: String, Sendable {
    case listening, speaking, transcribing, off, failed
}

/// Finer-grained voice events for UI and tests. Text stays in memory; never log it.
public enum VoiceEvent: Sendable, Equatable {
    case connected
    case speechStarted
    /// The user started speaking again while an earlier sentence was pending or had just started a run.
    case bargeIn
    case partial(String)
    /// A stable partial was handed to `prepare` at a confirmed pause; carries the ticket kept for the final.
    case prepared(ticket: Int?)
    case final(String, accepted: Bool)
    case stopWord
    case empty
    /// A fragment arrived for a discarded sentence, or after stop; it was ignored.
    case droppedLate
    case failed(ProviderError)
    case closed
}

/// What voice input drives. `Session` conforms; tests use a recorder.
public protocol SpeechTarget: AnyObject, Sendable {
    var speechTicket: Int { get }
    /// Speech started, or with `ticket` went on after its words were prepared. Voids whatever is running and
    /// returns the ticket the words now belong to. Nil when `ticket` is no longer current: then nothing changes.
    func holdForSpeech(ticket: Int?) -> Int?
    @discardableResult func prepare(_ text: String, ticket: Int?) -> Int?
    @discardableResult func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool
    func stop(_ reason: String)
}

extension Session: SpeechTarget {
    public var speechTicket: Int { gate.ticket }
    public func holdForSpeech(ticket: Int?) -> Int? {
        if let ticket, !gate.isCurrent(ticket) { return nil }
        holdForSpeech()
        return gate.ticket
    }
}

public struct VoiceOptions: Sendable {
    public var model = "gpt-live-transcribe"
    public var endpoint = OpenAITranscriptionSocket.endpoint
    public var prompt: String? = "Short spoken instructions for operating a Mac, in English."
    /// A partial that stays unchanged this long may be used to start planning (once per sentence).
    public var steadyFor: TimeInterval = 0.1
    /// A short pause inside a sentence, before it is committed, after which a steady partial may be
    /// prepared. If the sentence goes on, the plan is voided at once and may be prepared again.
    public var prepareAfterQuiet: TimeInterval = 0.25
    public var minPrepareCharacters = 4
    /// After a confirmed pause, hand a stable partial to `Session.prepare`, which may execute at once,
    /// instead of waiting for the final transcript. The final still follows with the same ticket.
    public var prepareAtPause = true
    /// Quiet that ends a sentence in continuous mode.
    public var pauseAfter: TimeInterval = 0.3
    public var threshold = 0.012
    /// Audio kept from just before speech so first syllables are not cut off.
    public var preroll: TimeInterval = 0.4
    /// Shortest audio worth committing on release (seconds).
    public var minCommit: TimeInterval = 0.1
    public var readyTimeout: TimeInterval = 5
    public var finalTimeout: TimeInterval = 5
    /// Audio buffered before the service is ready, at most.
    public var maxBacklog: TimeInterval = 30
    public var tick: TimeInterval = 0.05

    public init() {}

    static let bytesPerSecond = 48_000.0
}

/// Real-time voice input: local energy VAD, streaming transcription over WebSocket, local
/// stop words, stable-partial planning and ordered finals tied to Session tickets.
public final class VoiceInput: Sendable {
    private let controller: VoiceController

    public convenience init(session: Session, apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) {
        self.init(target: session, apiKey: apiKey, onStatus: onStatus)
    }

    /// The microphone and OpenAI transcription, driving any target.
    public convenience init(target: any SpeechTarget, apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) {
        let options = VoiceOptions()
        self.init(target: target, options: options, audio: Microphone(),
                  connect: { try OpenAITranscriptionSocket(apiKey: apiKey, endpoint: options.endpoint) },
                  onStatus: onStatus)
    }

    public init(target: any SpeechTarget, options: VoiceOptions = .init(), audio: any AudioSource,
                connect: @escaping @Sendable () throws -> any TranscriptionSocket,
                clock: @escaping @Sendable () -> TimeInterval = { labNow() },
                onStatus: @escaping @Sendable (VoiceStatus) -> Void,
                onEvent: @escaping @Sendable (VoiceEvent) -> Void = { _ in }) {
        controller = VoiceController(target: target, options: options, audio: audio, connect: connect,
                                     clock: clock, onStatus: onStatus, onEvent: onEvent)
    }

    /// Opens the microphone and a new transcription connection. `continuous: false` is push to talk:
    /// actions are held from this moment until `finishSpeaking()`.
    public func start(continuous: Bool) async throws { try await controller.start(continuous: continuous) }

    /// Push-to-talk release (or end of continuous listening): commits what was said, delivers the
    /// remaining finals, then closes.
    public func finishSpeaking() async { await controller.finish() }

    /// Closes at once. Anything that arrives afterwards is discarded.
    public func abort() async { await controller.abort() }

    var currentEngine: VoiceEngine? { get async { await controller.engine } }
}

actor VoiceController {
    private let target: any SpeechTarget
    private let options: VoiceOptions
    private let audio: any AudioSource
    private let connect: @Sendable () throws -> any TranscriptionSocket
    private let clock: @Sendable () -> TimeInterval
    private let onStatus: @Sendable (VoiceStatus) -> Void
    private let onEvent: @Sendable (VoiceEvent) -> Void
    private(set) var engine: VoiceEngine?

    init(target: any SpeechTarget, options: VoiceOptions, audio: any AudioSource,
         connect: @escaping @Sendable () throws -> any TranscriptionSocket, clock: @escaping @Sendable () -> TimeInterval,
         onStatus: @escaping @Sendable (VoiceStatus) -> Void, onEvent: @escaping @Sendable (VoiceEvent) -> Void) {
        self.target = target
        self.options = options
        self.audio = audio
        self.connect = connect
        self.clock = clock
        self.onStatus = onStatus
        self.onEvent = onEvent
    }

    func start(continuous: Bool) async throws {
        if let old = engine {
            // A connection that is only waiting for its last finals may finish on its own;
            // one that is still listening is closed so two microphones never run at once.
            if await !old.isEnding { await old.abort() }
            engine = nil
        }
        let next = VoiceEngine(target: target, options: options, audio: audio, connect: connect, continuous: continuous,
                               clock: clock, onStatus: onStatus, onEvent: onEvent)
        // Known before it opens the microphone, so an abort in the meantime reaches it.
        engine = next
        do { try await next.start() } catch {
            if engine === next { engine = nil }
            throw error
        }
    }

    func finish() async { await engine?.finish() }

    func abort() async {
        await engine?.abort()
        engine = nil
    }
}

/// One microphone session over one connection. Each start builds a new engine, so results from
/// an old connection have nowhere to go.
actor VoiceEngine {
    enum Outcome: Equatable { case text(String), empty, failed }

    struct Utterance {
        var itemID: String?
        var ticket: Int?
        var committed = false
        var committedAt: TimeInterval = 0
        var partial = ""
        var changedAt: TimeInterval
        /// The partial the target started on. Nil once the speaker went on.
        var prepared: String?
        var discarded = false
        var result: Outcome?
        var audioBytes = 0
    }

    private enum Outgoing { case audio(Data), commit }

    private let target: any SpeechTarget
    private let options: VoiceOptions
    private let audio: any AudioSource
    private let connect: @Sendable () throws -> any TranscriptionSocket
    let continuous: Bool
    private let clock: @Sendable () -> TimeInterval
    private let onStatus: @Sendable (VoiceStatus) -> Void
    private let onEvent: @Sendable (VoiceEvent) -> Void

    private var socket: (any TranscriptionSocket)?
    private var outbox: AsyncStream<String>.Continuation?
    private var tasks: [Task<Void, Never>] = []
    private var vad: EnergyVAD
    private(set) var utterances: [Utterance] = []
    private var settledItems: Set<String> = []
    private var preroll: [Data] = []
    private var backlog: [Outgoing] = []
    private var backlogBytes = 0
    private(set) var ready = false
    private(set) var isEnding = false
    private(set) var isOver = false
    private var simplified = false
    private var startedAt: TimeInterval = 0
    private var lastAccepted = false
    private(set) var status: VoiceStatus = .off

    init(target: any SpeechTarget, options: VoiceOptions, audio: any AudioSource,
         connect: @escaping @Sendable () throws -> any TranscriptionSocket, continuous: Bool,
         clock: @escaping @Sendable () -> TimeInterval, onStatus: @escaping @Sendable (VoiceStatus) -> Void,
         onEvent: @escaping @Sendable (VoiceEvent) -> Void) {
        self.target = target
        self.options = options
        self.audio = audio
        self.connect = connect
        self.continuous = continuous
        self.clock = clock
        self.onStatus = onStatus
        self.onEvent = onEvent
        vad = EnergyVAD(threshold: options.threshold, pauseAfter: options.pauseAfter)
    }

    // MARK: Lifecycle

    func start() throws {
        guard socket == nil, !isOver else { return }
        let socket = try connect()
        let stream: AsyncStream<Data>
        do { stream = try audio.start() } catch {
            socket.close()
            throw error
        }
        self.socket = socket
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
        tasks.append(Task { [weak self] in
            for await chunk in stream { await self?.append(chunk) }
        })
        let tickNanos = UInt64(max(options.tick, 0.005) * 1_000_000_000)
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNanos)
                await self?.tick()
            }
        })
        enqueue(TranscriptionProtocol.sessionUpdate(model: options.model, prompt: options.prompt, simplified: false))
        setStatus(.listening)
        if !continuous { speechStarted() }
    }

    func finish() {
        guard !isOver, !isEnding else { return }
        isEnding = true
        audio.stop()
        if let i = openIndex {
            if Double(utterances[i].audioBytes) >= options.minCommit * VoiceOptions.bytesPerSecond {
                commitOpen()
            } else {
                let discarded = utterances[i].discarded
                utterances.remove(at: i)
                if !discarded {
                    onEvent(.empty)
                    // Actions were held for this speech; with nothing heard, stop in a safe state.
                    target.stop("No speech was heard.")
                }
            }
        }
        if !utterances.isEmpty { setStatus(.transcribing) }
        drain()
    }

    func abort() {
        guard !isOver else { return }
        shutdown()
        setStatus(.off)
        onEvent(.closed)
    }

    private func fail(_ error: ProviderError) {
        guard !isOver else { return }
        let held = utterances.contains { !$0.discarded }
        shutdown()
        // Something the user said may be lost, and it may have been "stop".
        if held { target.stop("Voice input failed.") }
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
        audio.stop()
        backlog = []
        backlogBytes = 0
        preroll = []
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
        let change = vad.feed(chunk)
        guard continuous else {
            upload(chunk)
            return
        }
        switch change {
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
                // Sound again within the short pause: the sentence is not over, and the VAD reports no new start.
                if vad.quietFor == 0 { speechWentOn() }
                prepareAtPause()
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
        let bargeIn = lastAccepted || utterances.contains { !$0.discarded }
        lastAccepted = false
        // Hold first, without waiting for the network.
        let ticket = target.holdForSpeech(ticket: nil)
        utterances.append(Utterance(ticket: ticket, changedAt: clock()))
        if bargeIn { onEvent(.bargeIn) }
        onEvent(.speechStarted)
        setStatus(.speaking)
    }

    /// The newest sentence continues after its first words were prepared. Those words are no longer the
    /// instruction, so their plan is voided now instead of when the final arrives.
    private func speechWentOn() {
        guard let i = utterances.indices.last, utterances[i].prepared != nil, !utterances[i].discarded else { return }
        utterances[i].prepared = nil
        if let ticket = target.holdForSpeech(ticket: utterances[i].ticket) { utterances[i].ticket = ticket }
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
        prepareAtPause()
        // A final may already have arrived for this sentence before the commit was recorded.
        drain()
    }

    /// After a pause (a short one inside continuous speech, or the commit at VAD silence or push-to-talk
    /// release), the oldest sentence whose live partial has stayed unchanged for `steadyFor` is handed to
    /// `prepare`, which may start executing at once. Only the head is eligible, so sentences reach the
    /// target in spoken order. A sentence is prepared again only after its words changed or the speaker went
    /// on. The returned ticket is kept for its final, which confirms the plan when it says the same thing and
    /// corrects it otherwise.
    private func prepareAtPause() {
        guard options.prepareAtPause, let u = utterances.first, u.result == nil, u.prepared == nil,
              !u.discarded else { return }
        let shortPause = continuous && utterances.count == 1 && !u.committed && vad.speaking
            && vad.quietFor >= options.prepareAfterQuiet
        guard u.committed || shortPause else { return }
        let text = u.partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= options.minPrepareCharacters, clock() - u.changedAt >= options.steadyFor,
              !StopWords.matches(text) else { return }
        utterances[0].prepared = text
        if let ticket = target.prepare(text, ticket: u.ticket) { utterances[0].ticket = ticket }
        onEvent(.prepared(ticket: utterances[0].ticket))
    }

    private func enqueue(_ text: String) {
        guard !isOver else { return }
        outbox?.yield(text)
    }

    // MARK: Server events

    func handle(_ text: String) {
        guard !isOver else { return }
        guard let event = try? JSONDecoder().decode(TranscriptionProtocol.ServerEvent.self, from: Data(text.utf8)) else { return }
        let prefix = TranscriptionProtocol.eventPrefix
        switch event.type {
        case "session.updated":
            guard !ready else { return }
            ready = true
            for item in backlog {
                switch item {
                case .audio(let pcm): enqueue(TranscriptionProtocol.append(pcm))
                case .commit: enqueue(TranscriptionProtocol.commit)
                }
            }
            backlog = []
            backlogBytes = 0
            onEvent(.connected)
        case "input_audio_buffer.committed":
            if let id = event.item_id { _ = index(for: id, committedOnly: true) }
        case prefix + "delta":
            guard let id = event.item_id, let i = index(for: id) else { return onEvent(.droppedLate) }
            guard !utterances[i].discarded else { return onEvent(.droppedLate) }
            utterances[i].partial += event.delta ?? ""
            utterances[i].changedAt = clock()
            if StopWords.matches(utterances[i].partial) { return stopWordHeard() }
            if i == utterances.indices.last {
                if let earlier = utterances[i].prepared, !Transcript.isSame(earlier, utterances[i].partial) { speechWentOn() }
                onEvent(.partial(utterances[i].partial))
            }
        case prefix + "completed":
            let transcript = (event.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            settle(event.item_id, transcript.isEmpty ? .empty : .text(transcript))
        case prefix + "failed":
            settle(event.item_id, .failed)
        case "error":
            handleError(event.error?.code ?? event.error?.type ?? "")
        default:
            break
        }
    }

    /// The service names items in the order of the commits, so an unknown item belongs to the oldest
    /// sentence that has no name yet. Items already settled are late and get nil.
    private func index(for id: String, committedOnly: Bool = false) -> Int? {
        if let i = utterances.firstIndex(where: { $0.itemID == id }) { return i }
        guard !settledItems.contains(id) else { return nil }
        guard let i = utterances.firstIndex(where: { $0.itemID == nil && (!committedOnly || $0.committed) }) else { return nil }
        utterances[i].itemID = id
        return i
    }

    private func settle(_ id: String?, _ outcome: Outcome) {
        guard let id, let i = index(for: id), utterances[i].result == nil else { return onEvent(.droppedLate) }
        utterances[i].result = outcome
        drain()
    }

    private func handleError(_ code: String) {
        if !ready, !simplified {
            // Optional hints were refused: drop them once and try again.
            simplified = true
            enqueue(TranscriptionProtocol.sessionUpdate(model: options.model, prompt: nil, simplified: true))
            return
        }
        if code == "input_audio_buffer_commit_empty" {
            if let i = utterances.firstIndex(where: { $0.committed && $0.result == nil }) {
                utterances[i].result = .empty
                drain()
            }
            return
        }
        fail(code.contains("invalid_api_key") ? .unauthorized : .invalidResponse("The transcription service reported an error."))
    }

    private func stopWordHeard() {
        target.stop("Stop word heard.")
        for i in utterances.indices { utterances[i].discarded = true }
        onEvent(.stopWord)
    }

    // MARK: Ordering

    /// Delivers finished sentences strictly in spoken order. A sentence whose final never comes
    /// fails after `finalTimeout` so it cannot hold newer ones back forever.
    private func drain() {
        let now = clock()
        while let head = utterances.first, head.committed {
            var outcome = head.result
            if outcome == nil, now - head.committedAt >= options.finalTimeout { outcome = .failed }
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
        if u.discarded { return onEvent(.droppedLate) }
        switch outcome {
        case .text(let text):
            if StopWords.matches(text) { return stopWordHeard() }
            let stillSpeaking = continuous && openIndex != nil
            // The ticket was taken right after this sentence's hold (or returned by its preparation).
            // The session deduplicates a same-ticket final and replans only on a real change; a stop or
            // newer sentence in between makes it refuse the ticket.
            let accepted = target.submit(text, stillSpeaking: stillSpeaking, ticket: u.ticket)
            lastAccepted = accepted
            onEvent(.final(text, accepted: accepted))
        case .empty:
            onEvent(.empty)
            // Also when a partial was prepared: without a final nobody knows what was really said. A newer
            // sentence has already voided this one and goes on by itself.
            if !utterances.contains(where: { !$0.discarded }) { target.stop("Speech without recognizable words.") }
        case .failed:
            // The lost words may have been a correction or a stop, so nothing prepared from them goes on.
            onEvent(.failed(.invalidResponse("A sentence could not be transcribed.")))
            target.stop("A sentence could not be transcribed.")
        }
    }

    // MARK: Timer

    func tick() {
        guard !isOver else { return }
        let now = clock()
        if !ready, now - startedAt > options.readyTimeout { return fail(.timeout) }
        prepareAtPause()
        drain()
    }

    private func setStatus(_ next: VoiceStatus) {
        guard next != status else { return }
        status = next
        onStatus(next)
    }
}
