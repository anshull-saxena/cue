import AppKit
import ApplicationServices
import Carbon
import SkySteerCore

/// What the Accessibility API says about the place a command would act on.
public struct LiveTarget: Equatable, Sendable {
    public var label = ""
    public var isPassword = false

    public init(label: String = "", isPassword: Bool = false) {
        self.label = label
        self.isPassword = isPassword
    }
}

/// The topmost normal (layer 0) window under a point.
public struct WindowStamp: Equatable, Sendable {
    public let id: Int
    public let pid: Int32
    public let bounds: CGRect
    public let isOwn: Bool

    public init(id: Int, pid: Int32, bounds: CGRect, isOwn: Bool) {
        (self.id, self.pid, self.bounds, self.isOwn) = (id, pid, bounds, isOwn)
    }
}

public enum WindowList {
    /// Front to back, layer 0 only, including SkySteer's own windows so a click on them can be refused.
    public static func snapshot() -> [WindowStamp] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return parse(list, ownPID: getpid())
    }

    static func parse(_ list: [[String: Any]], ownPID: Int32) -> [WindowStamp] {
        list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary) else { return nil }
            return WindowStamp(id: id, pid: pid, bounds: bounds, isOwn: pid == ownPID)
        }
    }

    public static func top(at point: CGPoint, in windows: [WindowStamp]) -> WindowStamp? {
        windows.first { $0.bounds.contains(point) }
    }
}

/// Cheap pre-click check against the newest frame already in memory. Never waits for a new frame.
public struct QuickGuard: Sendable {
    public static let patch = CGSize(width: 72, height: 32)
    public static let maxChangedFraction = 0.08
    public static let channelThreshold = 22

    public enum Verdict: Equatable, Sendable {
        case clear(changed: Double)
        case stale(changed: Double)
        case windowChanged
        case ownWindow
    }

    public init() {}

    /// Fraction of pixels in the 72 x 32 image-pixel patch around `pixel` where any channel moved by more than 22.
    /// Nil when the frames cannot be compared pixel for pixel.
    public static func changedFraction(_ old: LiveFrame, _ new: LiveFrame, at pixel: CGPoint) -> Double? {
        guard old.width == new.width, old.height == new.height, old.width > 0, old.height > 0,
              old.pixels.count == old.width * old.height * 4, new.pixels.count == old.pixels.count else { return nil }
        if old.id == new.id && old.capturedAt == new.capturedAt { return 0 }
        let x0 = max(0, Int((pixel.x - patch.width / 2).rounded(.down)))
        let y0 = max(0, Int((pixel.y - patch.height / 2).rounded(.down)))
        let x1 = min(old.width, Int((pixel.x + patch.width / 2).rounded(.up)))
        let y1 = min(old.height, Int((pixel.y + patch.height / 2).rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }
        var changed = 0
        old.pixels.withUnsafeBufferPointer { a in
            new.pixels.withUnsafeBufferPointer { b in
                for y in y0..<y1 {
                    var index = (y * old.width + x0) * 4
                    for _ in x0..<x1 {
                        if abs(Int(a[index]) - Int(b[index])) > channelThreshold
                            || abs(Int(a[index + 1]) - Int(b[index + 1])) > channelThreshold
                            || abs(Int(a[index + 2]) - Int(b[index + 2])) > channelThreshold { changed += 1 }
                        index += 4
                    }
                }
            }
        }
        return Double(changed) / Double((x1 - x0) * (y1 - y0))
    }

    /// `seen` is the frame the model planned on, `latest` the newest one in memory.
    /// `windowThen` / `windowNow` are the topmost layer-0 windows at the point when the plan was made and now.
    public func check(seen: LiveFrame, latest: LiveFrame?, pixel: CGPoint,
                      windowThen: WindowStamp?, windowNow: WindowStamp?) -> Verdict {
        if windowNow?.isOwn == true { return .ownWindow }
        guard windowThen == windowNow else { return .windowChanged }
        guard let latest else { return .clear(changed: 0) }
        guard latest.geometry == seen.geometry else { return .windowChanged }
        guard let fraction = Self.changedFraction(seen, latest, at: pixel) else { return .clear(changed: 0) }
        return fraction > Self.maxChangedFraction ? .stale(changed: fraction) : .clear(changed: fraction)
    }
}

public enum LiveRisk {
    private static let words = [
        "send", "submit", "buy", "purchase", "order", "pay", "checkout", "check out", "charge", "transfer", "withdraw",
        "delete", "remove", "trash", "erase", "empty", "discard", "post", "publish", "share", "upload", "install",
        "uninstall", "restart", "shut down", "shutdown", "authorize", "approve", "grant", "allow", "sign in", "sign out",
        "log in", "log out", "subscribe", "unsubscribe", "invite", "accept", "agree", "overwrite", "replace", "reset",
    ]
    private static let pattern = try! NSRegularExpression(
        pattern: "\\b(" + words.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\b",
        options: .caseInsensitive)
    private static let chatApps: Set = [
        "com.apple.mobilesms", "com.tinyspeck.slackmacgap", "ru.keepcoder.telegram", "com.hnc.discord",
        "net.whatsapp.whatsapp", "com.microsoft.teams2",
    ]

    public static func label(_ text: String) -> Bool {
        text.count < 80 && pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Return submits forms and sends messages, also where the app or web page gives no hint of it.
    public static func pressesReturn(_ command: LiveCommand) -> Bool {
        switch command {
        case .type(let text): return text.contains { $0.isNewline }
        case .key(let chord): return chord.key == "return"
        default: return false
        }
    }

    /// Nil when no approval is needed, otherwise the reason shown in the approval panel.
    public static func confirmationReason(_ step: Step, target: LiveTarget, frontApp: String?) -> String? {
        if case .drag = step.command { return "Releasing a drag may move or drop an item." }
        if step.confirm { return "The model marked this as sending, buying or deleting something." }
        let app = frontApp?.lowercased() ?? ""
        if app == "com.apple.systempreferences" || app == "com.apple.systemsettings" {
            if case .click = step.command { return "This may change system settings." }
        }
        switch step.command {
        case .click:
            return label(target.label) ? "The target looks like it sends, pays, deletes or installs something." : nil
        case .type, .key:
            if case .key(let chord) = step.command, chord.modifiers.contains(.cmd),
               ["return", "delete"].contains(chord.key) { return "This shortcut may send or delete." }
            let returnLike: Bool
            if case .key(let chord) = step.command { returnLike = pressesReturn(step.command) || chord.key == "space" }
            else { returnLike = pressesReturn(step.command) }
            guard returnLike else { return nil }
            if label(target.label) { return "Return would press \"\(target.label.prefix(40))\"." }
            if chatApps.contains(app) { return "Return sends the message in this app." }
            return nil
        default:
            return nil
        }
    }
}

/// Bundle identifiers of the apps nothing may act on, shared with the session brain.
public enum LiveHardLines {
    public static func isBlocked(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return SafetyPolicy.isBlocked(app: bundleID)
    }

    public static func isBlocked(_ chord: KeyChord) -> Bool { SafetyPolicy.isBlocked(chord) }
}

public enum LiveAccessibility {
    private static let system: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, 0.25) // a hung app must not stall the loop
        return element
    }()

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let found = value(parent, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    private static func describe(_ start: AXUIElement) -> LiveTarget {
        var current: AXUIElement? = start, target = LiveTarget()
        // A hit inside a button often returns its text or icon, so look a little way up for the control.
        for _ in 0..<3 {
            guard let element = current else { break }
            let role = value(element, kAXRoleAttribute) as? String ?? ""
            if value(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole { target.isPassword = true }
            if ["AXButton", "AXMenuItem", "AXLink", "AXMenuButton", "AXDockItem", "AXImage", "AXStaticText"].contains(role) {
                let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
                             role == "AXStaticText" ? kAXValueAttribute : kAXTitleAttribute]
                target.label = names.compactMap { value(element, $0) as? String }.first { !$0.isEmpty } ?? target.label
                if role != "AXImage", role != "AXStaticText" { break }
            }
            current = Self.element(element, kAXParentAttribute)
        }
        return target
    }

    public static func target(at point: CGPoint) -> LiveTarget {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success,
              let found else { return LiveTarget() }
        return describe(found)
    }

    /// The focused field, plus the button Return would press in the focused window.
    public static func focus() -> LiveTarget {
        var target = element(system, kAXFocusedUIElementAttribute).map(describe) ?? LiveTarget()
        target.isPassword = target.isPassword || IsSecureEventInputEnabled()
        if !LiveRisk.label(target.label), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let window = element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
           let button = element(window, kAXDefaultButtonAttribute) {
            target.label = describe(button).label
        }
        return target
    }
}
