import CoreGraphics
import Vision

/// Finds where words stand on the screen, on this Mac, so that a mark sits on the very line and not near it.
enum TextFinder {
    struct Line: Sendable {
        let text: String, box: CGRect
        /// The box of each word, in pixels of the 1280 image.
        let words: [(word: String, box: CGRect)]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = 0 // 0 cold, 1 warming, 2 warm

    /// The exact reader takes up to half a minute the first time in a process, and 0.07 seconds after that. So it is got ready
    /// when a session starts, on a small empty picture, and until then the quick one does the work.
    static func warmUp() {
        guard lock.withLock({ if state == 0 { state = 1; return true } else { return false } }) else { return }
        Task.detached(priority: .utility) {
            if let context = CGContext(data: nil, width: 320, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let image = context.makeImage() {
                try? VNImageRequestHandler(cgImage: image).perform([request(.accurate)])
            }
            lock.withLock { state = 2 }
        }
    }

    private static func request(_ level: VNRequestTextRecognitionLevel) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        (request.recognitionLevel, request.usesLanguageCorrection, request.automaticallyDetectsLanguage) = (level, false, level == .accurate)
        return request
    }

    static func lines(in frame: LiveFrame) async -> [Line] {
        guard let image = frame.picture() else { return [] }
        let size = frame.geometry.pixels
        return await Task.detached(priority: .userInitiated) { () -> [Line] in
            let request = request(lock.withLock { state == 2 } ? .accurate : .fast)
            guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
            func place(_ box: CGRect) -> CGRect {
                CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height)
            }
            return (request.results ?? []).compactMap { found in
                guard let best = found.topCandidates(1).first else { return nil }
                var words: [(String, CGRect)] = []
                best.string.enumerateSubstrings(in: best.string.startIndex..., options: .byWords) { word, range, _, _ in
                    if let word, let box = try? best.boundingBox(for: range) { words.append((plain(word), place(box.boundingBox))) }
                }
                return Line(text: best.string, box: place(found.boundingBox), words: words)
            }
        }.value
    }

    private static func plain(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// One box for each line the words run over. Forgives a word or two that were read differently.
    static func find(_ phrase: String, in lines: [Line]) -> [CGRect] {
        var wanted: [String] = []
        phrase.enumerateSubstrings(in: phrase.startIndex..., options: .byWords) { word, _, _, _ in if let word { wanted.append(plain(word)) } }
        wanted.removeAll(where: \.isEmpty)
        let all = lines.enumerated().flatMap { index, line in line.words.map { (line: index, word: $0.word, box: $0.box) } }
        guard !wanted.isEmpty, all.count >= wanted.count else { return [] }
        var best = (score: 0, at: 0)
        for start in 0...(all.count - wanted.count) {
            let score = wanted.indices.reduce(0) { $0 + (all[start + $1].word == wanted[$1] ? 1 : 0) }
            if score > best.score { best = (score, start) }
            if score == wanted.count { break }
        }
        guard Double(best.score) >= Double(wanted.count) * 0.75 else { return [] }
        let hit = all[best.at..<(best.at + wanted.count)]
        return Dictionary(grouping: hit, by: \.line).sorted { $0.key < $1.key }.map { _, words in words.dropFirst().reduce(words[0].box) { $0.union($1.box) } }
    }
}
