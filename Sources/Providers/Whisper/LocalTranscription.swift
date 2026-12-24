import Foundation

/// How local speech recognition is set up.
public struct LocalSpeechOptions: Sendable, Equatable {
    /// Transcribes also while somebody speaks, and tells the words so far. Otherwise only when they pause.
    public var tellsAlong = false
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
        let audio: String?, item_id: String?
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
            case Self.released: await keyLetGo(message.item_id ?? "")
            case "input_audio_buffer.commit": await commit()
            case "input_audio_buffer.clear": clear()
            default: break
            }
        } catch is CancellationError {} catch { fail(error) }
    }

    /// The socket is closed. What is still being transcribed is for nobody.
    func end() {
        last?.cancel()
        forgetWords()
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
        return hint + (first.isEmpty ? last : first.joined(separator: ", ") + " and " + last) + "."
    }

    /// The start of the hint. Whisper sometimes writes the hint down as if somebody had said it.
    static let hint = "I am using "

    /// When the hint turns up in the words, the sound is transcribed once more without it. Whoever really said that keeps it.
    static func transcribe(_ sound: [Int16], _ request: SpeechRequest, _ engine: any SpeechEngine) async throws -> String? {
        let text = try await engine.transcribe(sound, request)
        guard request.prompt.hasPrefix(hint), let text, text.range(of: hint.trimmingCharacters(in: .whitespaces), options: .caseInsensitive) != nil else { return text }
        var plain = request
        plain.prompt = ""
        return try await engine.transcribe(sound, plain)
    }

    // MARK: While the user speaks

    /// The type of the event that brings the words so far. The service has none like it.
    static let soFar = "cue.words_so_far"
    /// The newest look at the sound, right or wrong. Known words can act on it before a second look agrees.
    static let guess = "cue.guess"
    /// So quiet for this long that a sentence is probably over, though the key is still down.
    static let pause = 0.12
    /// A pause as long as this ends a piece. What was said in it is settled, so a long speech is never transcribed again as a whole.
    static let breath = 0.45
    /// New sound before it is worth another look.
    static let step = 0.3

    /// The key was let go, though the microphone is still open. The service has no such message.
    static let released = "cue.released"
    /// The answer: it has been quiet since, so no more of the sentence comes.
    static let nothingMore = "cue.nothing_more"
    /// This much quiet at the end, at least `quietAfter` of it from after the release, and the last word is whole.
    static let quietAtEnd = 0.09, quietAfter = 0.06
    /// The quiet after the voice inside the last window with a voice, and what the last window was filled up with.
    private var softEnd = 0, padding = 0
    /// Which release it was, and the sound judged since.
    private var letGo: (id: String, judged: Int, isAnswered: Bool)?

    /// Settled pieces of the open sentence, and what is certain of the piece after them.
    private var settled = "", certain: [Substring] = [], lastSeen: [Substring] = [], told = ""
    /// The look at the sound so far that is under way, and the newest one that is done.
    private var look: (task: Task<String?, Error>, samples: Int)?
    private var done: (text: String, samples: Int)?
    private var lookedAt = 0
    /// Somebody has spoken since the last settled piece.
    private var spoke = false

    private func forgetWords() {
        look?.task.cancel()
        (look, done) = (nil, nil)
        (settled, certain, lastSeen, told, lookedAt, spoke) = ("", [], [], "", 0, false)
    }

    /// A look at this much sound heard all that was said, and a bit of the quiet after it.
    private func isWhole(_ samples: Int?) -> Bool {
        guard let samples else { return false }
        // Once the key is up, all that was said is enough. Whisper fills up with silence by itself. A few
        // thousandths of a second are lost in the counting.
        if letGo != nil { return samples + Self.window / 5 >= sound.count - unjudged.count + padding - quiet - softEnd }
        return Double(samples - (sound.count - quiet)) / Self.rate >= Self.pause * 0.8
    }

    /// Called for every bit of an open sentence, after `sound` and `quiet` are up to date.
    private func keepUp(_ id: String) {
        guard spoke else { return }
        if Double(quiet) / Self.rate >= Self.pause || letGo != nil && quiet > 0 {
            guard !isWhole(look?.samples), !isWhole(done?.samples) else { return }
            // One from before the pause would only make the look at everything wait.
            look?.task.cancel()
            start(id)
        } else if options.tellsAlong, look == nil, Double(sound.count - lookedAt) / Self.rate >= Self.step {
            start(id)
        }
    }

    /// What is there is transcribed at once, while the microphone still waits for the end of a last word. Should there be
    /// one, this look is not whole and another one follows.
    private func keyLetGo(_ id: String) {
        guard !isHandsFree else { return }
        letGo = (id, 0, false)
        guard spoke, !isWhole(look?.samples), !isWhole(done?.samples) else { return }
        look?.task.cancel()
        start("local-\(stream)-\(count + 1)")
    }

    private func sayWhenQuiet() {
        guard let now = letGo, !now.isAnswered, spoke || !settled.isEmpty, Double(now.judged) / Self.rate >= Self.quietAfter,
              Double(quiet) / Self.rate >= Self.quietAtEnd else { return }
        letGo?.isAnswered = true
        inbox.push(Self.nothingMore, ["item_id": now.id])
    }

    private func start(_ id: String) {
        let samples = sound.count
        let task = Task { [engine, request, sound] in try await Self.transcribe(sound, request, engine) }
        (look, lookedAt) = ((task, samples), samples)
        Task { [weak self] in
            let text = try? await task.value
            await self?.saw(text ?? nil, samples, id)
        }
    }

    private func saw(_ text: String?, _ samples: Int, _ id: String) {
        // Another look or another sentence has taken its place.
        guard look?.samples == samples else { return }
        look = nil
        guard let text else { return }
        done = (text, samples)
        // Whisper changes its mind about capitals and commas all the time, which changes nothing for anybody.
        func plain(_ text: some StringProtocol) -> String { text.lowercased().filter { !$0.isPunctuation && !$0.isWhitespace } }
        let words = text.split(whereSeparator: \.isWhitespace)
        // Two looks in a row agree on these, or nothing was said after them.
        let agreed = isWhole(samples) && (letGo != nil || Double(quiet) / Self.rate >= Self.pause * 1.5) ? words.count
            : Self.agreed(words.map(plain), lastSeen.map(plain))
        if agreed >= certain.count { certain = Array(words.prefix(agreed)) }
        lastSeen = words
        if options.tellsAlong { inbox.push(Self.guess, ["item_id": id, "transcript": Self.join(settled, text)]) }
        let all = Self.join(settled, certain.joined(separator: " "))
        guard plain(all) != plain(told), !plain(all).isEmpty else { return }
        // One or two words are rarely something to do, and asking about them delays the look at the next ones.
        guard letGo != nil && isWhole(samples) || Double(quiet) / Self.rate >= Self.pause || all.split(separator: " ").count >= 3 else { return }
        told = all
        inbox.push(Self.soFar, ["item_id": id, "transcript": all])
    }

    /// This many words after one that differs have to be the same for it to be behind us.
    static let anchor = 3

    /// How many words of the newer look the one before agrees on. The end may still change. But a word further back that comes
    /// out as "5" one time and as "five" the next does not hold back everything said since: once the words after it are the
    /// same, it counts as it is now.
    static func agreed(_ words: [String], _ before: [String]) -> Int {
        var i = 0, j = 0
        while i < words.count, j < before.count {
            if words[i] == before[j] {
                (i, j) = (i + 1, j + 1)
                continue
            }
            // One word for another, one more, one less, or two for one.
            let next = [(1, 1), (1, 0), (0, 1), (2, 1), (1, 2)].first { step in
                let a = i + step.0, b = j + step.1
                guard a + anchor <= words.count, b + anchor <= before.count else { return false }
                return words[a..<(a + anchor)] == before[b..<(b + anchor)]
            }
            guard let next else { break }
            (i, j) = (i + next.0, j + next.1)
        }
        return i
    }

    private static func join(_ first: String, _ second: String) -> String {
        first.isEmpty ? second : second.isEmpty ? first : first + " " + second
    }

    /// After a breath, what was said until here is settled, and the next piece starts with fresh sound.
    private func settlePiece() {
        guard spoke, Double(quiet) / Self.rate >= Self.breath, let done, isWhole(done.samples) else { return }
        settled = Self.join(settled, done.text)
        sound = Array(sound.suffix(Int(Self.pause * Self.rate)))
        (look, self.done, quiet) = (nil, nil, sound.count)
        (certain, lastSeen, lookedAt, spoke) = ([], [], sound.count, false)
    }

    /// The words of the whole sentence, with as little left to transcribe as possible.
    private func finalWords() -> Task<String?, Error> {
        let settled = settled
        if !settled.isEmpty, !spoke { return Task { settled } }
        if let done, isWhole(done.samples) { return Task { Self.join(settled, done.text) } }
        if let look, isWhole(look.samples) {
            // Not cancelled by `forgetWords`: it belongs to the sentence now.
            self.look = nil
            return Task {
                let text = try await withTaskCancellationHandler { try await look.task.value } onCancel: { look.task.cancel() }
                return Self.join(settled, text ?? "")
            }
        }
        look?.task.cancel()
        return Task { [engine, request, sound] in
            let text = try await Self.transcribe(sound, request, engine)
            return settled.isEmpty ? text : Self.join(settled, text ?? "")
        }
    }

    private func hearHeld(_ samples: [Int16], isLast: Bool = false) async {
        sound += samples
        unjudged += samples
        // The end of a sentence is judged whole, however short it is.
        if isLast, !unjudged.isEmpty {
            padding = (Self.window - unjudged.count % Self.window) % Self.window
            unjudged += [Int16](repeating: 0, count: padding)
        }
        let whole = unjudged.count / Self.window * Self.window
        guard whole > 0 else { return }
        let piece = Array(unjudged.prefix(whole))
        unjudged.removeFirst(whole)
        guard let odds = try? await engine.speech(in: piece, stream: stream) else { return }
        for (index, odd) in odds.enumerated() {
            judgeQuiet(Double(odd))
            if quiet == 0 { softEnd = Self.quietEnd(of: piece[min(index * Self.window, whole)..<min((index + 1) * Self.window, whole)]) }
        }
        guard !isLast else { return }
        letGo?.judged += whole
        keepUp("local-\(stream)-\(count + 1)")
        settlePiece()
        sayWhenQuiet()
    }

    /// How many samples at the end are far quieter than the loudest part, an eighth of a window at a time.
    static func quietEnd(of window: ArraySlice<Int16>) -> Int {
        let size = Self.window / 8
        let loud = stride(from: window.startIndex, to: window.endIndex, by: size).map { at in
            window[at..<min(at + size, window.endIndex)].reduce(0) { max($0, abs(Int($1))) }
        }
        guard let most = loud.max(), let last = loud.lastIndex(where: { $0 * 12 >= most }) else { return 0 }
        return (loud.count - 1 - last) * size
    }

    /// Anything that may be a voice counts, so no soft last word is lost.
    private func judgeQuiet(_ odd: Double) {
        if odd >= max(0.05, request.threshold - 0.3) { (spoke, quiet) = (true, 0) } else { quiet += Self.window }
    }

    /// 16 kHz sound as it is, for a measurement.
    func hearNow(_ samples: [Int16]) async { await hearHeld(samples) }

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
            (open, quiet, recent, spoke) = (next, 0, [], true)
            return inbox.push("input_audio_buffer.speech_started", ["item_id": next])
        }
        // A little less sure is still the same voice, so a sentence is not cut at every soft syllable.
        quiet = odds < max(0.05, request.threshold - 0.15) ? quiet + window.count : 0
        if Double(quiet) / Self.rate >= options.endAfter * (trailsOff ? 2 : 1) || Double(sound.count) / Self.rate >= options.longest { close(id) } else { keepUp(id) }
    }

    /// Whisper ends words that were left hanging with dots or a comma, in any language.
    private var trailsOff: Bool {
        guard let done, isWhole(done.samples) else { return false }
        let text = done.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["...", "…", ","].contains { text.hasSuffix($0) }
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
        (sound, unjudged, open, quiet, recent, letGo, softEnd, padding) = ([], [], nil, 0, [], nil, 0, 0)
        forgetWords()
        resampler = Resampler()
    }

    private func deliver(_ id: String) {
        let words = finalWords()
        (letGo, softEnd, padding) = (nil, 0, 0)
        forgetWords()
        if !isHandsFree { unjudged = [] }
        (sound, quiet, recent) = ([], 0, [])
        inbox.push("input_audio_buffer.committed", ["item_id": id])
        let before = last
        // In order, and one after another. Cancelling the last one cancels those it waits for.
        last = Task { [inbox, weak self] in
            await withTaskCancellationHandler { await before?.value } onCancel: {
                before?.cancel()
                words.cancel()
            }
            guard !Task.isCancelled else { return }
            do {
                let text = try await withTaskCancellationHandler { try await words.value } onCancel: { words.cancel() }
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
        (options.sessionLength, options.releaseAfter, options.tellsWhenQuiet) = (.greatestFiniteMagnitude / 4, 12, true)
        return options
    }
}
