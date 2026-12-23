import AppKit

/// Something drawn freely over the screen: a line, a shape, an emoji or handwriting. Unlike a mark it is about nothing on
/// the page, so it stays from one sentence to the next, which is what a game or a picture needs.
public struct Sketch: Equatable, Sendable {
    public enum Move: Equatable, Sendable { case start(CGPoint), line(CGPoint), curve(CGPoint, CGPoint, CGPoint), close }
    public struct Spot: Equatable, Sendable { public var center: CGPoint, size: CGFloat }
    public enum Content: Equatable, Sendable {
        case path([Move], width: CGFloat, filled: Bool)
        /// A shape by name, or an emoji.
        case stamp(String, [Spot])
        case words(String, at: CGPoint, size: CGFloat)
    }
    public let color: Ink
    public let content: Content

    /// The same thing in other units, such as display points instead of image pixels.
    func mapped(scale: CGFloat, _ map: (CGPoint) -> CGPoint) -> Sketch {
        switch content {
        case .path(let moves, let width, let filled):
            let moved = moves.map { move -> Move in
                switch move {
                case .start(let a): return .start(map(a))
                case .line(let a): return .line(map(a))
                case .curve(let a, let b, let c): return .curve(map(a), map(b), map(c))
                case .close: return .close
                }
            }
            return Sketch(color: color, content: .path(moved, width: width * scale, filled: filled))
        case .stamp(let what, let spots): return Sketch(color: color, content: .stamp(what, spots.map { Spot(center: map($0.center), size: $0.size * scale) }))
        case .words(let text, let at, let size): return Sketch(color: color, content: .words(text, at: map(at), size: size * scale))
        }
    }
}

/// A color by name or as #rrggbb.
public struct Ink: Equatable, Sendable {
    public let red, green, blue: Double
    static let named: [String: UInt32] = [
        "orange": 0xFF6B33, "red": 0xF03E3E, "pink": 0xFF5CA8, "purple": 0x9B5DE5, "blue": 0x2F6BFF, "cyan": 0x22C1DC, "green": 0x2EB872,
        "yellow": 0xFFC928, "brown": 0x9A6236, "white": 0xFFFFFF, "gray": 0x8A909B, "grey": 0x8A909B, "black": 0x111317,
    ]
    static let standard = Ink("orange")!

    init(red: Double, green: Double, blue: Double) { (self.red, self.green, self.blue) = (red, green, blue) }
    init?(_ name: String) {
        let name = name.lowercased()
        guard let value = Self.named[name] ?? (name.count == 7 && name.hasPrefix("#") ? UInt32(name.dropFirst(), radix: 16) : nil) else { return nil }
        self.init(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
    var cgColor: CGColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1).cgColor }
    var light: Double { 0.299 * red + 0.587 * green + 0.114 * blue }
}

// MARK: Reading what the model writes

extension Sketch {
    static let shapes = ["heart", "star", "check", "cross", "circle"]
    static let mostSpots = 60, mostMoves = 600

    /// `[color] [width] [fill] M 10 10 L ...`, the path as in SVG.
    init(pen text: String) throws {
        var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)[...], color = Ink.standard, width: CGFloat = 5, filled = false
        while let word = words.first {
            if let ink = Ink(word) { color = ink } else if let number = Double(word), number.isFinite { width = min(60, max(1, number)) } else if word.lowercased() == "fill" { filled = true } else { break }
            words.removeFirst()
        }
        guard let moves = SVGPath.moves(words.joined(separator: " ")) else {
            throw CommandError(message: "pen: a color and a path as in SVG, such as pen red M 100 100 L 200 150", code: CommandError.badArguments)
        }
        self.init(color: color, content: .path(moves, width: width, filled: filled))
    }

    /// `heart [color] x y size, x y size`, or an emoji instead of the name.
    init(stamp text: String) throws {
        var words = text.replacingOccurrences(of: ",", with: " ").split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let what = words.isEmpty ? "" : words.removeFirst(), color = words.first.flatMap { Ink($0) }
        if color != nil { words.removeFirst() }
        let isEmoji = what.count <= 2 && what.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
        let numbers = words.compactMap(Double.init).filter(\.isFinite)
        guard isEmoji || Self.shapes.contains(what), numbers.count == words.count, !numbers.isEmpty, numbers.count % 3 == 0, numbers.count <= Self.mostSpots * 3 else {
            throw CommandError(message: "stamp: \(Self.shapes.joined(separator: ", ")) or one emoji, then x y size for each, with commas between", code: CommandError.badArguments)
        }
        let spots = stride(from: 0, to: numbers.count, by: 3).map { Spot(center: CGPoint(x: numbers[$0], y: numbers[$0 + 1]), size: min(800, max(8, numbers[$0 + 2]))) }
        self.init(color: color ?? (what == "check" ? Ink("green")! : ["heart", "cross"].contains(what) ? Ink("red")! : what == "star" ? Ink("yellow")! : .standard), content: .stamp(what, spots))
    }

    /// `x y size [color] the words`.
    init(write text: String) throws {
        let words = text.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init), numbers = words.prefix(3).compactMap(Double.init).filter(\.isFinite)
        guard numbers.count == 3, words.count == 4 else {
            throw CommandError(message: "write: x y size, a color and the words, such as write 300 200 40 blue Your turn", code: CommandError.badArguments)
        }
        let rest = words[3].split(separator: " ", maxSplits: 1).map(String.init), ink = rest.count == 2 ? Ink(rest[0]) : nil
        self.init(color: ink ?? .standard, content: .words(String((ink == nil ? words[3] : rest[1]).prefix(300)), at: CGPoint(x: numbers[0], y: numbers[1]), size: min(300, max(10, numbers[2]))))
    }
}

/// The path syntax of SVG, which models write well.
enum SVGPath {
    static func moves(_ text: String) -> [Sketch.Move]? {
        var out: [Sketch.Move] = [], at = CGPoint.zero, first = CGPoint.zero, handle: CGPoint?, command: Character = " "
        var rest = Substring(text)
        func skip() { while let c = rest.first, c == " " || c == "," || c == "\t" { rest.removeFirst() } }
        func number() -> CGFloat? {
            skip()
            var word = "", hasDot = false, hasPower = false
            while let c = rest.first {
                if c.isASCII, c.isNumber {} else if (c == "-" || c == "+") && (word.isEmpty || word.last == "e") {} else if c == ".", !hasDot, !hasPower { hasDot = true }
                else if c == "e" || c == "E", !word.isEmpty, !hasPower { hasPower = true; word.append("e"); rest.removeFirst(); continue } else { break }
                word.append(c)
                rest.removeFirst()
            }
            return Double(word).flatMap { $0.isFinite && abs($0) < 100_000 ? CGFloat($0) : nil }
        }
        func point(_ isRelative: Bool) -> CGPoint? {
            guard let x = number(), let y = number() else { return nil }
            return isRelative ? CGPoint(x: at.x + x, y: at.y + y) : CGPoint(x: x, y: y)
        }
        func mirrored() -> CGPoint { handle.map { CGPoint(x: 2 * at.x - $0.x, y: 2 * at.y - $0.y) } ?? at }
        func quad(_ c: CGPoint, _ end: CGPoint) {
            out.append(.curve(CGPoint(x: at.x + (c.x - at.x) * 2 / 3, y: at.y + (c.y - at.y) * 2 / 3), CGPoint(x: end.x + (c.x - end.x) * 2 / 3, y: end.y + (c.y - end.y) * 2 / 3), end))
        }
        var last: Character = " "
        while true {
            skip()
            guard let next = rest.first else { break }
            if next.isASCII, next.isLetter { command = next; rest.removeFirst() } else if command == "M" { command = "L" } else if command == "m" { command = "l" }
            let isRelative = command.isLowercase, kind = Character(command.uppercased())
            guard kind == "M" || !out.isEmpty else { return nil }
            var newHandle: CGPoint?
            switch kind {
            case "M":
                guard let end = point(isRelative) else { return nil }
                out.append(.start(end)); (at, first) = (end, end)
            case "L", "H", "V":
                let end: CGPoint
                if kind == "L" { guard let p = point(isRelative) else { return nil }; end = p } else {
                    guard let n = number() else { return nil }
                    end = kind == "H" ? CGPoint(x: isRelative ? at.x + n : n, y: at.y) : CGPoint(x: at.x, y: isRelative ? at.y + n : n)
                }
                out.append(.line(end)); at = end
            case "C":
                guard let a = point(isRelative), let b = point(isRelative), let end = point(isRelative) else { return nil }
                out.append(.curve(a, b, end)); (newHandle, at) = (b, end)
            case "S":
                let a = "CS".contains(last) ? mirrored() : at
                guard let b = point(isRelative), let end = point(isRelative) else { return nil }
                out.append(.curve(a, b, end)); (newHandle, at) = (b, end)
            case "Q", "T":
                let c: CGPoint
                if kind == "Q" { guard let p = point(isRelative) else { return nil }; c = p } else { c = "QT".contains(last) ? mirrored() : at }
                guard let end = point(isRelative) else { return nil }
                quad(c, end); (newHandle, at) = (c, end)
            case "A":
                guard let rx = number(), let ry = number(), let turn = number(), let large = flag(), let sweep = flag(), let end = point(isRelative) else { return nil }
                out += arc(from: at, to: end, rx: abs(rx), ry: abs(ry), turn: turn * .pi / 180, isLarge: large, isClockwise: sweep); at = end
            case "Z":
                out.append(.close); at = first
                // Numbers after a Z belong to nothing.
                skip()
                if let c = rest.first, !c.isLetter { return nil }
            default: return nil
            }
            (handle, last) = (newHandle, kind)
            guard out.count <= Sketch.mostMoves else { return nil }
        }
        /// 0 or 1, which may be written without a space after it.
        func flag() -> Bool? {
            skip()
            guard let c = rest.first, c == "0" || c == "1" else { return nil }
            rest.removeFirst()
            return c == "1"
        }
        return out.count > 1 ? out : nil
    }

    /// As curves of a quarter turn at most. The formula is the one in the SVG standard.
    private static func arc(from a: CGPoint, to b: CGPoint, rx: CGFloat, ry: CGFloat, turn: CGFloat, isLarge: Bool, isClockwise: Bool) -> [Sketch.Move] {
        guard rx > 0, ry > 0, a != b else { return [.line(b)] }
        let (c, s) = (cos(turn), sin(turn)), dx = (a.x - b.x) / 2, dy = (a.y - b.y) / 2, x = c * dx + s * dy, y = c * dy - s * dx
        let grow = max(1, sqrt(x * x / (rx * rx) + y * y / (ry * ry))), rx = rx * grow, ry = ry * grow
        let below = rx * rx * y * y + ry * ry * x * x, k = (isLarge == isClockwise ? -1 : 1) * sqrt(max(0, (rx * rx * ry * ry - below) / below))
        let mx = k * rx * y / ry, my = -k * ry * x / rx, center = CGPoint(x: c * mx - s * my + (a.x + b.x) / 2, y: s * mx + c * my + (a.y + b.y) / 2)
        let start = atan2((y - my) / ry, (x - mx) / rx)
        var sweep = atan2((-y - my) / ry, (-x - mx) / rx) - start
        if isClockwise, sweep < 0 { sweep += 2 * .pi } else if !isClockwise, sweep > 0 { sweep -= 2 * .pi }
        let count = max(1, Int(ceil(abs(sweep) / (.pi / 2) - 0.001))), step = sweep / CGFloat(count), pull = 4 / 3 * tan(step / 4)
        func at(_ u: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: center.x + c * rx * u - s * ry * v, y: center.y + s * rx * u + c * ry * v) }
        return (0..<count).map { index in
            let p = start + step * CGFloat(index), q = p + step
            return .curve(at(cos(p) - pull * sin(p), sin(p) + pull * cos(p)), at(cos(q) + pull * sin(q), sin(q) - pull * cos(q)), index == count - 1 ? b : at(cos(q), sin(q)))
        }
    }
}

// MARK: Shapes

extension Sketch {
    static func path(_ moves: [Move]) -> CGPath {
        let path = CGMutablePath()
        for move in moves {
            switch move {
            case .start(let p): path.move(to: p)
            case .line(let p): path.addLine(to: p)
            case .curve(let a, let b, let p): path.addCurve(to: p, control1: a, control2: b)
            case .close: path.closeSubpath()
            }
        }
        return path
    }

    /// Around the middle of a box of this size. Filled shapes are hearts and stars; the others are strokes.
    static func shape(_ name: String, size: CGFloat) -> (path: CGPath, isFilled: Bool) {
        let h = size / 2, path = CGMutablePath()
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * h, y: y * h) }
        switch name {
        case "heart":
            path.move(to: p(0, 0.92))
            path.addCurve(to: p(-1, -0.3), control1: p(-0.35, 0.62), control2: p(-1, 0.22))
            path.addCurve(to: p(0, -0.42), control1: p(-1, -0.98), control2: p(-0.22, -1.02))
            path.addCurve(to: p(1, -0.3), control1: p(0.22, -1.02), control2: p(1, -0.98))
            path.addCurve(to: p(0, 0.92), control1: p(1, 0.22), control2: p(0.35, 0.62))
            path.closeSubpath()
            return (path, true)
        case "star":
            for index in 0..<10 {
                let turn = -CGFloat.pi / 2 + CGFloat(index) * .pi / 5, far: CGFloat = index % 2 == 0 ? 1 : 0.45, point = p(cos(turn) * far, sin(turn) * far)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.closeSubpath()
            return (path, true)
        case "check":
            path.move(to: p(-0.8, 0.1)); path.addLine(to: p(-0.25, 0.68)); path.addLine(to: p(0.85, -0.65))
        case "cross":
            path.move(to: p(-0.75, -0.75)); path.addQuadCurve(to: p(0.75, 0.75), control: p(0.06, -0.06))
            path.move(to: p(0.75, -0.75)); path.addQuadCurve(to: p(-0.75, 0.75), control: p(0.06, 0.06))
        default:
            for step in 0...48 {
                let turn = -1.9 + CGFloat(step) / 48 * (2 * .pi + 0.2), point = p(cos(turn) * 0.85, sin(turn) * 0.85)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return (path, false)
    }
}

/// Other words over the ones on the page, in the page's own colors: a translation, or simpler words.
public struct Patch: Equatable, Sendable {
    public let place: CGRect, text: String
    /// The height of one line there, which is what the new words should look like.
    public let line: CGFloat
    public let paper: Ink, ink: Ink

    /// The biggest letters with which it fits, and the room it takes. It may grow a little downwards, but not below small print.
    static func fit(_ text: String, in size: CGSize, line: CGFloat) -> (font: NSFont, height: CGFloat) {
        var points = max(8, line * 0.92), font = NSFont.systemFont(ofSize: points)
        while true {
            font = NSFont.systemFont(ofSize: points)
            let needed = (text as NSString).boundingRect(with: CGSize(width: size.width * 0.96 - 2, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
            // Some scripts, such as Devanagari, need higher lines for letters of the same size.
            if needed <= size.height * 1.08 + line * 0.5 || points <= max(8, line * 0.5) { return (font, max(size.height, ceil(needed))) }
            points *= 0.94
        }
    }
}
