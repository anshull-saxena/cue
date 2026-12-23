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

    /// `exactly`: worth a wait for the exact reader, which also knows other scripts than Latin.
    static func lines(in frame: LiveFrame, exactly: Bool = false) async -> [Line] {
        guard let image = frame.picture() else { return [] }
        let size = frame.geometry.pixels
        return await Task.detached(priority: .userInitiated) { () -> [Line] in
            let request = request(exactly || lock.withLock { state == 2 } ? .accurate : .fast)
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

    // MARK: Pieces

    /// Lines that read on from one to the next: a paragraph, a heading, a button.
    struct Block: Equatable, Sendable {
        var text: String, box: CGRect
        /// How high one line is.
        var line: CGFloat
        fileprivate var last: CGRect
    }
    static let mostBlocks = 80

    static func blocks(_ lines: [Line]) -> [Block] {
        var blocks: [Block] = []
        for line in lines.sorted(by: { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }) where line.text.filter(\.isLetter).count > 1 && line.box.height > 0 {
            let high = line.box.height
            // The same letters, right below, and beginning at the same edge.
            if let index = blocks.lastIndex(where: { block in
                let gap = line.box.minY - block.last.maxY
                return gap > -high * 0.4 && gap < high * 0.75 && abs(block.last.height - high) < high * 0.3 && min(abs(block.last.minX - line.box.minX), abs(block.box.minX - line.box.minX)) < high * 1.2
            }) {
                blocks[index].text += " " + line.text
                blocks[index].box = blocks[index].box.union(line.box)
                blocks[index].line = max(blocks[index].line, high)
                blocks[index].last = line.box
            } else { blocks.append(Block(text: line.text, box: line.box, line: high, last: line.box)) }
        }
        return Array(blocks.prefix(mostBlocks))
    }

    /// The color a piece stands on, and that of its letters.
    static func colors(of blocks: [Block], in frame: LiveFrame) -> [(block: Block, paper: Ink, ink: Ink)] {
        let image = frame.picture(), scale = image.map { CGFloat($0.width) / frame.geometry.pixels.width } ?? 1
        return blocks.map { block in
            let box = block.box.insetBy(dx: -2, dy: -2)
            let cut = image?.cropping(to: CGRect(x: box.minX * scale, y: box.minY * scale, width: box.width * scale, height: box.height * scale).integral)
            let (paper, ink) = cut.flatMap(colors) ?? (Ink(red: 1, green: 1, blue: 1), Ink("black")!)
            return (block, paper, ink)
        }
    }

    /// What is there most is the paper. What differs from it most, and is not a speck, is the ink.
    static func colors(of image: CGImage) -> (paper: Ink, ink: Ink)? {
        let width = min(160, image.width), height = min(80, image.height)
        guard width > 0, height > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var buckets: [Int: (count: Int, red: Int, green: Int, blue: Int)] = [:]
        for index in 0..<(width * height) {
            let (r, g, b) = (Int(data[index * 4]), Int(data[index * 4 + 1]), Int(data[index * 4 + 2])), key = (r >> 4) * 256 + (g >> 4) * 16 + (b >> 4)
            let old = buckets[key] ?? (0, 0, 0, 0)
            buckets[key] = (old.count + 1, old.red + r, old.green + g, old.blue + b)
        }
        func ink(_ sum: (count: Int, red: Int, green: Int, blue: Int)) -> Ink {
            Ink(red: Double(sum.red) / Double(sum.count) / 255, green: Double(sum.green) / Double(sum.count) / 255, blue: Double(sum.blue) / Double(sum.count) / 255)
        }
        guard let most = buckets.values.max(by: { $0.count < $1.count }) else { return nil }
        let paper = ink(most)
        func apart(_ a: Ink) -> Double { abs(a.red - paper.red) + abs(a.green - paper.green) + abs(a.blue - paper.blue) }
        let letters = buckets.values.filter { $0.count * 250 >= width * height }.map(ink).max { apart($0) < apart($1) }
        // Too close to read: plain black or white then.
        guard let letters, apart(letters) > 0.7 else { return (paper, Ink(paper.light > 0.5 ? "black" : "white")!) }
        return (paper, letters)
    }
}
