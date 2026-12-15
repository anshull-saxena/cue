import CoreGraphics
import Foundation

public struct KeyChord: Sendable, Equatable, CustomStringConvertible {
    public enum Modifier: String, CaseIterable, Sendable { case cmd, shift, opt, ctrl }
    public let modifiers: Set<Modifier>
    public let key: String

    public static let namedKeys: Set<String> = [
        "return", "escape", "tab", "space", "delete", "left", "right", "up", "down",
        "home", "end", "pageup", "pagedown",
    ]

    public init?(_ text: String) {
        var parts = text.lowercased().components(separatedBy: "+")
        guard let last = parts.popLast(), Self.namedKeys.contains(last) ||
                (last.utf8.count == 1 && "abcdefghijklmnopqrstuvwxyz0123456789".contains(last)) else { return nil }
        let flags = Set(parts.compactMap(Modifier.init(rawValue:)))
        guard flags.count == parts.count else { return nil }
        modifiers = flags
        key = last
    }

    public var description: String {
        (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [key]).joined(separator: "+")
    }
}

public enum Command: Sendable, Equatable {
    case click(CGPoint, count: Int, label: String)
    case rightClick(CGPoint, label: String)
    case drag(CGPoint, CGPoint, label: String)
    case scroll(CGPoint, lines: Int)
    case key(KeyChord)
    case type(String)
    case wait(TimeInterval)
    case waitForChange(max: TimeInterval)
    case look, say(String), done(String)

    public static let instructions = """
    Output plain commands, one per line. Each complete line runs immediately in order.
    Use integer pixel coordinates in the current image from the top left. Use look to request a new image.
    If a target changes, remaining lines are discarded. Do not repeat an action already posted.
    Quote labels, text and results as JSON strings. Syntax:
    click X Y "Label" | double_click X Y "Label" | right_click X Y "Label"
    drag X1 Y1 X2 Y2 "Label" (same window only) | scroll X Y LINES (nonzero integer, -30...30, positive down)
    key CHORD (e.g. tab, return, cmd+a) | type "Text" (single line, no control characters)
    wait SECONDS (full duration) | until SECONDS (until changed and stable) | look | say "Text" | done "Result"
    Seconds must be positive and at most 60. Each line is limited to 2000 characters.
    """
    static let verbs: Set<String> = ["click", "double_click", "right_click", "dclick", "rclick",
                                     "drag", "scroll", "key", "type", "wait", "until", "look", "say", "done"]

    public var verb: String {
        switch self {
        case .click(_, let count, _): return count == 2 ? "double_click" : "click"
        case .rightClick: return "right_click"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .key: return "key"
        case .type: return "type"
        case .wait: return "wait"
        case .waitForChange: return "until"
        case .look: return "look"
        case .say: return "say"
        case .done: return "done"
        }
    }

    var typeLength: Int? {
        if case .type(let text) = self { return text.count }
        return nil
    }

    public var point: CGPoint? {
        switch self {
        case let .click(p, _, _), let .rightClick(p, _), let .scroll(p, _), let .drag(p, _, _): return p
        default: return nil
        }
    }

    public var touchesDesktop: Bool {
        switch self {
        case .click, .rightClick, .drag, .scroll, .key, .type: return true
        default: return false
        }
    }
}

public struct ParseError: Error, Equatable, Sendable {
    public let reason: String
}

public enum CommandParser {
    public static func parse(_ raw: String) -> Result<Command, ParseError> {
        let invalid: Result<Command, ParseError> = .failure(ParseError(reason: "Invalid command or arguments."))
        guard raw.count <= 2000, !raw.contains(where: \.isNewline) else { return invalid }
        var rest = raw[...]
        func word() -> String {
            rest = rest.drop(while: \.isWhitespace)
            let token = rest.prefix(while: { !$0.isWhitespace })
            rest = rest.dropFirst(token.count).drop(while: \.isWhitespace)
            return String(token)
        }
        func point() -> CGPoint? {
            guard let x = UInt32(word()), let y = UInt32(word()) else { return nil }
            return CGPoint(x: Double(x), y: Double(y))
        }
        func string() -> String? {
            guard let value = try? JSONDecoder().decode(String.self, from: Data(rest.utf8)),
                  !value.isEmpty, !value.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                  }) else { return nil }
            return value
        }

        let verb = word()
        switch verb {
        case "click", "double_click", "dclick", "right_click", "rclick":
            guard let p = point(), let label = string() else { return invalid }
            if verb == "right_click" || verb == "rclick" { return .success(.rightClick(p, label: label)) }
            return .success(.click(p, count: verb == "click" ? 1 : 2, label: label))
        case "drag":
            guard let from = point(), let to = point(), from != to, let label = string() else { return invalid }
            return .success(.drag(from, to, label: label))
        case "scroll":
            guard let p = point(), let lines = Int(word()), rest.isEmpty, lines != 0,
                  (-30...30).contains(lines) else { return invalid }
            return .success(.scroll(p, lines: lines))
        case "key":
            guard let chord = KeyChord(word()), rest.isEmpty else { return invalid }
            return .success(.key(chord))
        case "type", "say", "done":
            guard let text = string() else { return invalid }
            if verb == "say" { return .success(.say(text)) }
            return .success(verb == "type" ? .type(text) : .done(text))
        case "wait", "until":
            guard let seconds = Double(word()), rest.isEmpty, seconds > 0, seconds <= 60 else { return invalid }
            return .success(verb == "wait" ? .wait(seconds) : .waitForChange(max: seconds))
        case "look" where rest.isEmpty: return .success(.look)
        default: return invalid
        }
    }
}

/// Only a newline or an explicit completion commits a line. EOF alone discards the tail.
public struct LineAssembler: Sendable {
    private var bytes: [UInt8] = []
    private var received = 0

    public init() {}

    public mutating func push(_ chunk: String) throws -> [String] {
        try chunk.utf8.compactMap { try append($0) }
    }

    mutating func append(_ byte: UInt8) throws -> String? {
        guard received < 65_536 else { throw Rejection.invalid }
        received += 1
        if byte == 10 { return try finish() }
        guard bytes.count < 16_384 else { throw Rejection.invalid }
        bytes.append(byte)
        return nil
    }

    public mutating func finish() throws -> String? {
        defer { bytes.removeAll(keepingCapacity: true) }
        if bytes.last == 13 { bytes.removeLast() }
        let line = String(decoding: bytes, as: UTF8.self)
        guard line.count <= 2000 else { throw Rejection.invalid }
        return line.allSatisfy(\.isWhitespace) ? nil : line
    }
}
