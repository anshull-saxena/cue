import Foundation

/// How local speech recognition is set up.
public struct LocalSpeechOptions: Sendable, Equatable {
    public var request = SpeechRequest()
    /// Hands-free: this much quiet ends a sentence.
    public var endAfter: TimeInterval = 0.8
    /// Hands-free: a sentence is never longer than this.
    public var longest: TimeInterval = 45
    public init() {}
}

/// Speech recognition on this Mac in place of the realtime service, behind the same messages. So `VoiceInput` keeps its one
/// set of rules for holding, ordering, interrupting and losing speech, whoever does the listening. Nothing leaves the Mac, and
/// sound is only ever in memory.
public final class LocalTranscriptionSocket: TranscriptionSocket, @unchecked Sendable {
    private let inbox = Inbox()
    private let work: AsyncStream<String>.Continuation
    private let worker: Task<Void, Never>

    public init(engine: any SpeechEngine, options: LocalSpeechOptions = .init()) {
        let (messages, work) = AsyncStream<String>.makeStream()
        self.work = work
        let listener = LocalListener(engine: engine, options: options, inbox: inbox)
        worker = Task {
            await engine.retain()
            for await message in messages {
                if Task.isCancelled { break }
                await listener.take(message)
            }
            await listener.end()
            await engine.release()
        }
    }

    deinit { close() }

    public func send(_ text: String) async throws {
        if inbox.isClosed { throw ProviderError.cancelled }
        work.yield(text)
    }
    public func receive() async throws -> String { try await inbox.next() }
    /// The helper is on this Mac; when it goes, `receive` says so.
    public func ping(_ pong: @escaping @Sendable (Error?) -> Void) { pong(inbox.isClosed ? ProviderError.streamEnded : nil) }
    public func close() {
        inbox.finish(.cancelled)
        work.finish()
        worker.cancel()
    }

    /// What the service would have sent, waiting to be read.
    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = [], waiting: CheckedContinuation<String, Error>?, ended: ProviderError?

        var isClosed: Bool { lock.withLock { ended != nil } }

        func push(_ type: String, _ fields: [String: Any] = [:]) {
            let text = TranscriptionProtocol.json(fields.merging(["type": type]) { $1 })
            let reader = lock.withLock { () -> CheckedContinuation<String, Error>? in
                guard ended == nil else { return nil }
                guard let reader = waiting else {
                    items.append(text)
                    return nil
                }
                waiting = nil
                return reader
            }
            reader?.resume(returning: text)
        }

        func finish(_ error: ProviderError) {
            let reader = lock.withLock { () -> CheckedContinuation<String, Error>? in
                guard ended == nil else { return nil }
                ended = error
                defer { waiting = nil }
                return waiting
            }
            reader?.resume(throwing: error)
        }

        func next() async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                let now = lock.withLock { () -> Result<String, Error>? in
                    if !items.isEmpty { return .success(items.removeFirst()) }
                    if let ended { return .failure(ended) }
                    waiting = continuation
                    return nil
                }
                if let now { continuation.resume(with: now) }
            }
        }
    }
}

/// Listens for one socket: collects sound, finds where sentences start and end when hands-free is on, and has them transcribed
/// in the order they were said.
actor LocalListener {
    /// What Silero judges at a time: 32 ms.
    static let window = 512
    static let rate = 16_000.0
    /// Sound kept from before speech was noticed, so its first syllable is whole.
    static let lead = 0.5
    /// This many of the last six windows have to be speech, about an eighth of a second. A click of the keyboard is shorter.
    static let startWindows = 4

    private struct Message: Decodable {
        struct Session: Decodable {
            struct Audio: Decodable { let input: Input }
            struct Input: Decodable { let transcription: Transcription, turn_detection: Turns? }
            struct Turns: Decodable { let type: String }
            struct Transcription: Decodable { let languages: [String]?, keywords: [String]? }
            let audio: Audio
        }
        let type: String
        let audio: String?
        let session: Session?
    }

    private static let streams = Counter()
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt32 = 0
        func next() -> UInt32 { lock.withLock { value &+= 1; return value } }
    }

    private let engine: any SpeechEngine
    private let options: LocalSpeechOptions
    private let inbox: LocalTranscriptionSocket.Inbox
    private let stream = LocalListener.streams.next()
    private var request: SpeechRequest
    private var isHandsFree = false
    private var resampler = Resampler()
    /// The sentence so far, or while none is open hands-free, the lead of the next one.
    private var sound: [Int16] = []
    /// Not yet judged: less than a window.
    private var unjudged: [Int16] = []
    private var recent: [Bool] = []
    private var open: String?, quiet = 0
    private var count = 0
    private var last: Task<Void, Never>?

    init(engine: any SpeechEngine, options: LocalSpeechOptions, inbox: LocalTranscriptionSocket.Inbox) {
        (self.engine, self.options, self.inbox, request) = (engine, options, inbox, options.request)
    }

    func take(_ text: String) async {
        guard let message = try? JSONDecoder().decode(Message.self, from: Data(text.utf8)) else { return }
        do {
            switch message.type {
            case "session.update": try await setUp(message.session)
            case "input_audio_buffer.append":
                guard let pcm = message.audio.flatMap({ Data(base64Encoded: $0) }) else { return }
                try await hear(resampler.process(pcm))
            case "input_audio_buffer.commit": await commit()
            case "input_audio_buffer.clear": clear()
            default: break
            }
        } catch is CancellationError {} catch { fail(error) }
    }

    /// The socket is closed. What is still being transcribed is for nobody.
    func end() {
        last?.cancel()
        forgetEarly()
        (sound, unjudged) = ([], [])
    }

    private func fail(_ error: Error) {
        switch error as? WhisperError {
        case .stopped, nil: inbox.finish(.streamEnded)
        // Trying again by itself would not help.
        case let problem?: inbox.finish(.invalidConfig(problem.errorDescription ?? "Local speech recognition could not start."))
        }
    }

    private func setUp(_ session: Message.Session?) async throws {
        if let input = session?.audio.input {
            isHandsFree = input.turn_detection != nil
            if options.request.prompt.isEmpty { request.prompt = Self.prompt(input.transcription.keywords ?? []) }
        }
        try await engine.prepare()
        inbox.push("session.updated")
    }

    /// Whisper goes on in the style of the text before, so the names are in a sentence. A bare list makes it write lists.
    static func prompt(_ names: [String]) -> String {
        guard let last = names.prefix(12).last else { return "" }
        let first = names.prefix(12).dropLast()
        return "I am using " + (first.isEmpty ? last : first.joined(separator: ", ") + " and " + last) + "."
    }

    // MARK: While the key is held

    /// So quiet for this long that the sentence is probably over, though the key is still down.
    static let pause = 0.12

    /// Words of the sentence so far, transcribed before the key is let go of. They stay in here, and count only if nothing
    /// more was said until then. Otherwise the whole sentence is transcribed, as if this had never been.
    private var early: Task<String?, Error>?
    private var spoke = false

    /// 16 kHz sound as it is, for a measurement.
    func hearNow(_ samples: [Int16]) async { await hearHeld(samples) }

    private func forgetEarly() {
        early?.cancel()
        early = nil
    }

    private func hearHeld(_ samples: [Int16], isLast: Bool = false) async {
        sound += samples
        unjudged += samples
        // The end of a sentence is judged whole, however short it is.
        if isLast, !unjudged.isEmpty {
            unjudged += [Int16](repeating: 0, count: (Self.window - unjudged.count % Self.window) % Self.window)
        }
        let whole = unjudged.count / Self.window * Self.window
        guard whole > 0 else { return }
        let piece = Array(unjudged.prefix(whole))
        unjudged.removeFirst(whole)
        guard let odds = try? await engine.speech(in: piece, stream: stream) else { return forgetEarly() }
        for odd in odds {
            // Anything that may be a voice counts, so no soft last word is lost.
            if Double(odd) >= max(0.05, request.threshold - 0.3) {
                (spoke, quiet) = (true, 0)
                forgetEarly()
            } else {
                quiet += Self.window
            }
        }
        guard spoke, !isLast, early == nil, Double(quiet) / Self.rate >= Self.pause else { return }
        early = Task { [engine, request, sound] in try await engine.transcribe(sound, request) }
    }

    private func hear(_ samples: [Int16]) async throws {
        guard isHandsFree else {
            await hearHeld(samples)
            return
        }
        unjudged += samples
        let whole = unjudged.count / Self.window * Self.window
        guard whole > 0 else { return }
        let piece = Array(unjudged.prefix(whole))
        unjudged.removeFirst(whole)
        let odds = try await engine.speech(in: piece, stream: stream)
        for (index, odd) in odds.enumerated() where (index + 1) * Self.window <= piece.count {
            judge(Double(odd), piece[(index * Self.window)..<((index + 1) * Self.window)])
        }
    }

    /// One window of sound and how likely it is speech.
    private func judge(_ odds: Double, _ window: ArraySlice<Int16>) {
        sound += window
        guard let id = open else {
            recent = Array((recent + [odds >= request.threshold]).suffix(6))
            let keep = Int(Self.lead * Self.rate)
            if sound.count > keep { sound.removeFirst(sound.count - keep) }
            guard recent.filter({ $0 }).count >= Self.startWindows else { return }
            count += 1
            let next = "local-\(stream)-\(count)"
            (open, quiet, recent) = (next, 0, [])
            return inbox.push("input_audio_buffer.speech_started", ["item_id": next])
        }
        // A little less sure is still the same voice, so a sentence is not cut at every soft syllable.
        quiet = odds < max(0.05, request.threshold - 0.15) ? quiet + window.count : 0
        if Double(quiet) / Self.rate >= options.endAfter || Double(sound.count) / Self.rate >= options.longest { close(id) }
    }

    /// Hands-free: the sentence is over.
    private func close(_ id: String) {
        open = nil
        inbox.push("input_audio_buffer.speech_stopped", ["item_id": id])
        deliver(id)
    }

    private func commit() async {
        if isHandsFree {
            guard let id = open else { return inbox.push("error", ["error": ["code": "input_audio_buffer_commit_empty"]]) }
            open = nil
            return deliver(id)
        }
        await hearHeld(resampler.finish(), isLast: true)
        guard !sound.isEmpty else { return inbox.push("error", ["error": ["code": "input_audio_buffer_commit_empty"]]) }
        count += 1
        deliver("local-\(stream)-\(count)")
    }

    private func clear() {
        (sound, unjudged, open, quiet, recent) = ([], [], nil, 0, [])
        spoke = false
        forgetEarly()
        resampler = Resampler()
    }

    private func deliver(_ id: String) {
        let samples = sound, early = early
        (self.early, spoke) = (nil, false)
        if !isHandsFree { unjudged = [] }
        (sound, quiet, recent) = ([], 0, [])
        inbox.push("input_audio_buffer.committed", ["item_id": id])
        let before = last
        // In order, and one after another. Cancelling the last one cancels those it waits for.
        last = Task { [engine, inbox, request, weak self] in
            await withTaskCancellationHandler { await before?.value } onCancel: {
                before?.cancel()
                early?.cancel()
            }
            guard !Task.isCancelled else { return }
            do {
                let text: String?
                if let early { text = try await withTaskCancellationHandler { try await early.value } onCancel: { early.cancel() } } else {
                    text = try await engine.transcribe(samples, request)
                }
                inbox.push(TranscriptionProtocol.eventPrefix + "completed", ["item_id": id, "transcript": text ?? ""])
            } catch is CancellationError {} catch {
                inbox.push(TranscriptionProtocol.eventPrefix + "failed", ["item_id": id])
                await self?.fail(error)
            }
        }
    }
}

extension VoiceInput {
    /// The microphone and Whisper on this Mac, driving any target. Needs no key and no network.
    public convenience init(target: any SpeechTarget, engine: any SpeechEngine, speech: LocalSpeechOptions, options: VoiceOptions = .init(),
                            audio: any AudioSource = Microphone(), onStatus: @escaping @Sendable (VoiceStatus) -> Void,
                            onLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.init(target: target, options: options.local, audio: audio,
                  connect: { LocalTranscriptionSocket(engine: engine, options: speech) }, onStatus: onStatus, onLevel: onLevel)
    }
}

extension VoiceOptions {
    /// Loading the model takes longer than a handshake, and there is no session that could expire.
    var local: VoiceOptions {
        var options = self
        (options.readyTimeout, options.finalTimeout, options.maxBacklog) = (120, 50, 120)
        (options.sessionLength, options.releaseAfter) = (.greatestFiniteMagnitude / 4, 12)
        return options
    }
}
