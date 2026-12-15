import AVFoundation
import Foundation

/// Source of 24 kHz mono 16-bit little-endian PCM, delivered in order.
public protocol AudioSource: AnyObject, Sendable {
    func start() throws -> AsyncStream<Data>
    func stop()
}

/// Microphone through AVAudioEngine. Audio is converted in the tap and handed over in bounded
/// chunks; nothing is written to disk. The caller is responsible for microphone permission.
public final class Microphone: AudioSource, @unchecked Sendable {
    public static let sampleRate = 24_000.0
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<Data>.Continuation?

    public init() {}

    public func start() throws -> AsyncStream<Data> {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0, from.channelCount > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: from, to: to) else {
            throw ProviderError.invalidConfig("The microphone format is not supported.")
        }
        // Bounded: if the consumer falls behind, the oldest audio is dropped rather than piling up.
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(200))
        input.installTap(onBus: 0, bufferSize: 2400, format: from) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.sampleRate / from.sampleRate) + 64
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
            continuation.finish()
            throw ProviderError.invalidConfig("The microphone could not start.")
        }
        lock.lock()
        self.engine = engine
        self.continuation = continuation
        lock.unlock()
        return stream
    }

    public func stop() {
        lock.lock()
        let engine = self.engine
        let continuation = self.continuation
        self.engine = nil
        self.continuation = nil
        lock.unlock()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        continuation?.finish()
    }
}
