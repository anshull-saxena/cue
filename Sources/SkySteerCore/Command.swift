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
    Output one plain command line. Use integer pixel coordinates in the current image from the top left.
    Quote labels, text and results as JSON strings. Choose one:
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
        .failure(ParseError(reason: "Command parsing is unavailable."))
    }
}
