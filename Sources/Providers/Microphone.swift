import AVFoundation
import Foundation

/// Source of 24 kHz mono 16-bit little-endian PCM, delivered in order.
public protocol AudioSource: AnyObject, Sendable {
    func start() throws -> AsyncStream<Data>
    func stop()
}

/// Microphone through AVAudioEngine. Audio is converted in the tap and handed over in bounded
/// chunks; nothing is written to disk. The caller is responsible for microphone permission.
///
/// When the input device or its format changes, such as AirPods connecting, AVAudioEngine stops. The microphone then
/// starts a new engine for the new input and goes on yielding into the same stream, so callers notice nothing.
public final class Microphone: AudioSource, @unchecked Sendable {
    public static let sampleRate = 24_000.0
    /// A device switch can take a moment to settle.
    static let restartTries = 3
    static let restartDelay = 0.5

    private let lock = NSLock()
    private let restarts = DispatchQueue(label: "io.github.withalignai.skysteer.microphone")
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var continuation: AsyncStream<Data>.Continuation?
    /// Changes with every start and stop, so a restart under way knows when it is no longer wanted.
    private var session = 0

    public init() {}

    public func start() throws -> AsyncStream<Data> {
        stop()
        // Bounded: if the consumer falls behind, the oldest audio is dropped rather than piling up.
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(200))
        let engine = AVAudioEngine()
        do {
            try Self.open(engine, into: continuation)
        } catch {
            continuation.finish()
            throw error
        }
        lock.lock()
        session += 1
        self.continuation = continuation
        use(engine)
        lock.unlock()
        return stream
    }

    public func stop() {
        lock.lock()
        session += 1
        let engine = self.engine
        let continuation = self.continuation
        drop()
        self.continuation = nil
        lock.unlock()
        Self.close(engine)
        continuation?.finish()
    }

    /// Installs the tap for the current input format and starts the engine. Leaves nothing installed when it throws.
    private static func open(_ engine: AVAudioEngine, into continuation: AsyncStream<Data>.Continuation) throws {
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0, from.channelCount > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: from, to: to) else {
            throw ProviderError.invalidConfig("The microphone format is not supported.")
        }
        input.installTap(onBus: 0, bufferSize: 2400, format: from) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * sampleRate / from.sampleRate) + 64
            guard let pcm = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: capacity) else { return }
            var used = false
            converter.convert(to: pcm, error: nil) { _, status in
                if used {
                    status.pointee = .noDataNow
                    return nil
                }
                used = true
                status.pointee = .haveData
                return buffer
            }
            guard pcm.frameLength > 0, let samples = pcm.int16ChannelData?[0] else { return }
            continuation.yield(Data(bytes: samples, count: Int(pcm.frameLength) * 2))
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw ProviderError.invalidConfig("The microphone could not start.")
        }
    }

    private static func close(_ engine: AVAudioEngine?) {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    /// Holding the lock.
    private func use(_ engine: AVAudioEngine) {
        self.engine = engine
        let session = self.session
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            // Never on the posting thread: the engine must outlive its notification handler.
            restarts.async { self.restart(session, from: engine, attempt: 1) }
        }
    }

    /// Holding the lock. Leaves no engine behind.
    private func drop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine = nil
    }

    /// Runs on `restarts` and holds the lock throughout, so a `stop()` either comes first and the restart does nothing,
    /// or comes after and stops the engine it started.
    private func restart(_ session: Int, from old: AVAudioEngine?, attempt: Int) {
        lock.lock()
        defer { lock.unlock() }
        // A notification the engine posted twice, or a session that is over, needs no new engine.
        guard session == self.session, engine === old, let continuation else { return }
        drop()
        Self.close(old)
        let engine = AVAudioEngine()
        do {
            try Self.open(engine, into: continuation)
            use(engine)
        } catch where attempt < Self.restartTries {
            restarts.asyncAfter(deadline: .now() + Self.restartDelay) { [weak self] in
                self?.restart(session, from: nil, attempt: attempt + 1)
            }
        } catch {
            self.continuation = nil
            continuation.finish()
        }
    }
}
