import Foundation

/// Turns the microphone's 24 kHz mono PCM16 into the 16 kHz Whisper takes. Works on a stream: pieces of any size give the
/// same sound as all of it at once.
struct Resampler {
    /// Input samples on each side of an output sample that count for it.
    private static let reach = 16
    /// Every output sample lies either on an input sample or halfway between two: 24 to 16 is 3 to 2.
    private static let filters: [[Float]] = [0.0, 0.5].map { offset in
        // Below 8 kHz, half the new rate, or higher sounds would come back as wrong lower ones.
        let cutoff = 0.92 * 8_000 / 24_000
        let weights = (-(reach - 1)...reach).map { index -> Double in
            let distance = Double(index) - offset
            let x = 2 * cutoff * distance
            let sinc = x == 0 ? 1 : sin(.pi * x) / (.pi * x)
            return sinc * (0.5 + 0.5 * cos(.pi * distance / Double(reach)))
        }
        let sum = weights.reduce(0, +)
        return weights.map { Float($0 / sum) }
    }

    private var held = [Float](repeating: 0, count: reach - 1)
    /// Twice the place of the next output sample, counted from the first held one.
    private var next = (reach - 1) * 2
    /// The first byte of a sample whose second one has not come yet.
    private var half: UInt8?

    mutating func process(_ pcm: Data) -> [Int16] {
        var bytes = half.map { Data([$0]) } ?? Data()
        bytes.append(pcm)
        half = bytes.count % 2 == 1 ? bytes.removeLast() : nil
        bytes.withUnsafeBytes { raw in
            held.reserveCapacity(held.count + raw.count / 2)
            for i in 0..<raw.count / 2 { held.append(Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))) }
        }
        return run()
    }

    /// The last samples, which were waiting for sound after them.
    mutating func finish() -> [Int16] {
        held.append(contentsOf: [Float](repeating: 0, count: Self.reach))
        defer { self = Resampler() }
        return run()
    }

    private mutating func run() -> [Int16] {
        var out: [Int16] = []
        out.reserveCapacity(held.count * 2 / 3 + 1)
        held.withUnsafeBufferPointer { samples in
            while next / 2 + Self.reach < samples.count {
                let filter = Self.filters[next % 2], from = next / 2 - (Self.reach - 1)
                var sum: Float = 0
                for i in 0..<filter.count { sum += filter[i] * samples[from + i] }
                out.append(Int16(max(-32_768, min(32_767, sum.rounded()))))
                next += 3
            }
        }
        let done = next / 2 - (Self.reach - 1)
        if done > 0 {
            held.removeFirst(done)
            next -= done * 2
        }
        return out
    }
}
