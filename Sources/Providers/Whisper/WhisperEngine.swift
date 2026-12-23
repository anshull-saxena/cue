import Foundation

/// How a sentence is to be transcribed.
public struct SpeechRequest: Sendable, Equatable {
    /// How thoroughly Whisper works. The words are mostly the same; the time is not.
    public enum Mode: UInt8, Sendable, CaseIterable, Codable { case fast = 0, balanced = 1, accurate = 2 }

    public var mode = Mode.fast
    /// How sure it has to be that a sound is speech, 0 to 1.
    public var threshold = 0.5
    /// ISO 639-1 codes to choose from. Empty is every language, and one is that one.
    public var languages: [String] = []
    /// Text in the style and with the names to expect.
    public var prompt = ""
    public init() {}
}

/// Local speech recognition. Replaceable in tests.
public protocol SpeechEngine: Sendable {
    /// Someone needs it from now on, until `release`.
    func retain() async
    func release() async
    /// Returns once it is loaded and warm.
    func prepare() async throws
    /// The words in 16 kHz mono sound. Nil when there are none.
    func transcribe(_ samples: [Int16], _ request: SpeechRequest) async throws -> String?
    /// How likely each 512 samples are speech. `stream` tells one microphone session from the next.
    func speech(in samples: [Int16], stream: UInt32) async throws -> [Float]
}

/// Whisper in a helper process, reached only over the pipes it is started with. The helper ends when they close, so it is gone
/// with the app however the app ends. It is started when a session first needs it, stays loaded between sentences, and is
/// ended a while after the last session, which gives its memory back.
public actor WhisperEngine: SpeechEngine {
    public struct Files: Sendable, Equatable {
        public let helper: URL, model: URL, vad: URL
        public init(helper: URL, model: URL, vad: URL) { (self.helper, self.model, self.vad) = (helper, model, vad) }
    }
    public enum State: Sendable, Equatable { case off, loading, ready, failed(WhisperError) }

    enum Status: UInt8 { case text, empty, failed, cancelled }

    /// A part of a sentence may end in the middle of a letter, in Hindi above all, and some words come with invisible marks.
    static func clean(_ bytes: some Collection<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self).filter { !["\u{FFFD}", "\u{200E}", "\u{200F}"].contains($0) }
    }

    /// One running helper. A new one after a crash is a new link, so nothing late from the old one counts.
    private final class Link {
        let process: Process, input: FileHandle
        var isReady = false
        var ready: [CheckedContinuation<Void, Error>] = []
        var texts: [UInt32: CheckedContinuation<String?, Error>] = [:]
        /// Answered in the order they were asked.
        var odds: [CheckedContinuation<[Float], Error>] = []
        init(process: Process, input: FileHandle) { (self.process, self.input) = (process, input) }
    }

    private let files: Files
    private let linger: TimeInterval, loadLimit: TimeInterval, answerLimit: TimeInterval
    private let onState: @Sendable (State) -> Void
    /// Writing can wait for the helper, and must never make the actor wait.
    private let writer = DispatchQueue(label: "io.github.anshull-saxena.cue.whisper.write", qos: .userInitiated)
    private var link: Link?
    private var users = 0, lastID: UInt32 = 0
    private var ending: Task<Void, Never>?
    private(set) var state = State.off { didSet { if state != oldValue { onState(state) } } }

    public init(files: Files, linger: TimeInterval = 120, loadLimit: TimeInterval = 120, answerLimit: TimeInterval = 45,
                onState: @escaping @Sendable (State) -> Void = { _ in }) {
        (self.files, self.linger, self.loadLimit, self.answerLimit, self.onState) = (files, linger, loadLimit, answerLimit, onState)
    }

    var processID: Int32? { link.map(\.process.processIdentifier) }

    // MARK: Life

    public func retain() {
        users += 1
        ending?.cancel()
        ending = nil
    }

    public func release() {
        users = max(0, users - 1)
        guard users == 0, link != nil else { return }
        ending?.cancel()
        ending = Task { [weak self, linger] in
            guard (try? await Task.sleep(nanoseconds: UInt64(linger * 1e9))) != nil else { return }
            await self?.endIfUnused()
        }
    }

    private func endIfUnused() { if users == 0 { stop() } }

    /// Ends the helper now. Whoever still waits for words gets an error.
    public func stop() {
        guard let link else { return }
        lose(link, .stopped, state: .off)
    }

    public func prepare() async throws {
        let link = try started()
        if link.isReady { return }
        let limit = Task { [weak self, loadLimit] in
            guard (try? await Task.sleep(nanoseconds: UInt64(loadLimit * 1e9))) != nil else { return }
            await self?.gaveUp(on: link.process.processIdentifier)
        }
        defer { limit.cancel() }
        try await withCheckedThrowingContinuation { link.ready.append($0) }
    }

    private func gaveUp(on id: Int32) {
        if let link, link.process.processIdentifier == id { lose(link, .stopped, state: .failed(.stopped)) }
    }

    private func started() throws -> Link {
        if let link { return link }
        let manager = FileManager.default
        func fail(_ error: WhisperError) -> WhisperError {
            state = .failed(error)
            return error
        }
        guard manager.isExecutableFile(atPath: files.helper.path), manager.fileExists(atPath: files.vad.path) else { throw fail(.noHelper) }
        guard manager.fileExists(atPath: files.model.path) else { throw fail(.notInstalled) }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = files.helper
        process.arguments = ["--model", files.model.path, "--vad", files.vad.path]
        // It needs nothing of this one's surroundings, which may hold keys.
        process.environment = [:]
        (process.standardInput, process.standardOutput, process.standardError) = (input, output, FileHandle.nullDevice)
        process.qualityOfService = .userInitiated
        // A helper that has just ended must not end the app with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { throw fail(.noHelper) }
        let link = Link(process: process, input: input.fileHandleForWriting)
        self.link = link
        state = .loading
        let (messages, continuation) = AsyncStream<Data>.makeStream()
        let reading = output.fileHandleForReading
        // Blocks until the helper says something, so it has a thread of its own.
        Thread.detachNewThread {
            while let message = Self.read(reading) { continuation.yield(message) }
            continuation.finish()
        }
        let id = process.processIdentifier
        Task { [weak self] in
            for await message in messages { await self?.take(message, from: id) }
            await self?.ended(id)
        }
        return link
    }

    private static func read(_ handle: FileHandle) -> Data? {
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return nil }
        let length = head.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard length > 0, length < 1 << 20, let body = try? handle.read(upToCount: Int(length)), body.count == Int(length) else { return nil }
        return body
    }

    private func ended(_ id: Int32) {
        guard let link, link.process.processIdentifier == id else { return }
        lose(link, .stopped, state: .failed(.stopped))
    }

    private func lose(_ link: Link, _ error: WhisperError, state next: State) {
        guard self.link === link else { return }
        self.link = nil
        ending?.cancel()
        ending = nil
        state = next
        let process = link.process, input = link.input
        // Closing its input ends it. One that is stuck is killed, so none is ever left behind.
        writer.async { try? input.close() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        link.ready.forEach { $0.resume(throwing: error) }
        link.texts.values.forEach { $0.resume(throwing: error) }
        link.odds.forEach { $0.resume(throwing: error) }
        (link.ready, link.texts, link.odds) = ([], [:], [])
    }

    // MARK: Messages

    private func send(_ type: Character, _ body: Data, on link: Link) {
        var message = Data(capacity: body.count + 5)
        message.append(UInt32(body.count + 1))
        message.append(type.asciiValue!)
        message.append(body)
        let input = link.input
        // If it cannot be written the helper is gone, and the end of its output says so.
        writer.async { try? input.write(contentsOf: message) }
    }

    private func take(_ message: Data, from id: Int32) {
        guard let link, link.process.processIdentifier == id, let type = message.first else { return }
        let body = Data(message.dropFirst())
        switch Character(UnicodeScalar(type)) {
        case "r":
            link.isReady = true
            state = .ready
            link.ready.forEach { $0.resume() }
            link.ready = []
        case "e":
            let reason = String(decoding: body, as: UTF8.self)
            let error: WhisperError = reason == "model" ? .damaged : .noHelper
            lose(link, error, state: .failed(error))
        case "t":
            guard body.count >= 10, let waiting = link.texts.removeValue(forKey: body.number(at: 0)) else { return }
            switch Status(rawValue: body[4]) {
            case .text: waiting.resume(returning: Self.clean(body.dropFirst(10 + Int(body[9]))))
            case .empty: waiting.resume(returning: nil)
            case .cancelled: waiting.resume(throwing: CancellationError())
            case .failed, nil: waiting.resume(throwing: WhisperError.stopped)
            }
        case "v":
            guard !link.odds.isEmpty else { return }
            let count = max(0, body.count - 4) / 4
            link.odds.removeFirst().resume(returning: (0..<count).map { Float(bitPattern: body.number(at: 4 + $0 * 4)) })
        default: break
        }
    }

    public func transcribe(_ samples: [Int16], _ request: SpeechRequest) async throws -> String? {
        try await prepare()
        try Task.checkCancellation()
        guard let link else { throw WhisperError.stopped }
        lastID &+= 1
        let id = lastID
        var body = Data(capacity: samples.count * 2 + 1024)
        body.append(id)
        body.append(request.mode.rawValue)
        body.append(UInt8(max(5, min(95, (request.threshold * 100).rounded()))))
        for text in [request.languages.joined(separator: ","), String(request.prompt.prefix(800))] {
            body.append(UInt16(text.utf8.count))
            body.append(contentsOf: text.utf8)
        }
        samples.withUnsafeBytes { body.append(contentsOf: $0) }
        let process = link.process.processIdentifier
        let limit = Task { [weak self, answerLimit] in
            guard (try? await Task.sleep(nanoseconds: UInt64(answerLimit * 1e9))) != nil else { return }
            await self?.gaveUp(on: process)
        }
        defer { limit.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                link.texts[id] = continuation
                send("T", body, on: link)
            }
        } onCancel: { Task { await self.cancel(id) } }
    }

    private func cancel(_ id: UInt32) {
        guard let link, link.texts[id] != nil else { return }
        var body = Data()
        body.append(id)
        send("C", body, on: link)
    }

    public func speech(in samples: [Int16], stream: UInt32) async throws -> [Float] {
        try await prepare()
        guard let link else { throw WhisperError.stopped }
        var body = Data(capacity: samples.count * 2 + 4)
        body.append(stream)
        samples.withUnsafeBytes { body.append(contentsOf: $0) }
        return try await withCheckedThrowingContinuation { continuation in
            link.odds.append(continuation)
            send("V", body, on: link)
        }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(_ number: T) where T: UnsignedInteger {
        Swift.withUnsafeBytes(of: number.littleEndian) { append(contentsOf: $0) }
    }
    /// Four bytes at `offset`, which must be there.
    func number(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
}
