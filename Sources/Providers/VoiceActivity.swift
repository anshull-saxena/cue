import Foundation

/// Finds where speech starts and pauses from loudness alone. Pure value type, fed with
/// 16-bit little-endian mono PCM. Nothing leaves the Mac while it is quiet.
public struct EnergyVAD: Sendable {
    public enum Change: Equatable, Sendable { case started, paused }

    /// RMS level (0...1) that counts as voice.
    public var threshold: Double
    /// Voice must last this long before speech counts as started.
    public var startAfter: TimeInterval
    /// Quiet must last this long before speech counts as paused.
    public var pauseAfter: TimeInterval
    public private(set) var speaking = false
    /// How long it has been quiet inside the current stretch of speech; 0 when not speaking.
    public var quietFor: TimeInterval { speaking ? quiet : 0 }
    private var loud: TimeInterval = 0
    private var quiet: TimeInterval = 0

    public init(threshold: Double = 0.012, startAfter: TimeInterval = 0.12, pauseAfter: TimeInterval = 0.3) {
        self.threshold = threshold
        self.startAfter = startAfter
        self.pauseAfter = pauseAfter
    }

    public static func rms(_ pcm: Data) -> Double {
        let n = pcm.count / 2
        guard n > 0 else { return 0 }
        let sum = pcm.withUnsafeBytes { raw -> Double in
            var acc = 0.0
            for i in 0..<n {
                let s = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                acc += s * s
            }
            return acc
        }
        return (sum / Double(n)).squareRoot()
    }

    public mutating func feed(_ pcm: Data, rate: Double = 24_000) -> Change? {
        let n = pcm.count / 2
        guard n > 0, rate > 0 else { return nil }
        let duration = Double(n) / rate
        if Self.rms(pcm) >= threshold {
            loud += duration
            quiet = 0
        } else {
            quiet += duration
            if !speaking, quiet > 0.1 { loud = 0 }
        }
        if !speaking, loud >= startAfter {
            speaking = true
            return .started
        }
        if speaking, quiet >= pauseAfter {
            speaking = false
            loud = 0
            return .paused
        }
        return nil
    }

    public mutating func reset() {
        speaking = false
        loud = 0
        quiet = 0
    }
}

/// Compares the live transcript a plan started on with a later one. Only spacing, the capital of the first
/// letter and trailing neutral closing punctuation may differ; digits, signs, accents and `!`/`?` still count.
public enum Transcript {
    public static func isSame(_ a: String, _ b: String) -> Bool { key(a) == key(b) }

    static func key(_ text: String) -> String {
        var scalars = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").unicodeScalars
        while let last = scalars.last, last.properties.isWhitespace || isTrailingClosingPunctuation(last) {
            scalars.removeLast()
        }
        let trimmed = String(scalars)
        return trimmed.prefix(1).lowercased() + trimmed.dropFirst()
    }

    /// True when every NFKC-mapped scalar is neutral closing punctuation (sentence terminal, ellipsis or comma),
    /// excluding question and exclamation marks because they can change the meaning.
    private static func isTrailingClosingPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        let mapped = String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars
        guard !mapped.isEmpty else { return false }
        return mapped.allSatisfy { s in
            if s == "!" || s == "?" { return false }
            let name = s.properties.name ?? ""
            if name.contains("QUESTION") || name.contains("EXCLAMATION") || name.contains("INTERROBANG") { return false }
            if s.properties.isSentenceTerminal { return true }
            return s.properties.generalCategory == .otherPunctuation && name.contains("COMMA")
        }
    }
}
