import Foundation
import CoreGraphics

public struct StaleGuard: Sendable {
    public let patch = CGSize(width: 72, height: 32)
    public let maxChangedFraction = 0.08

    public init() {}

    public func patchRect(at point: CGPoint) -> CGRect {
        CGRect(x: point.x - patch.width / 2, y: point.y - patch.height / 2,
               width: patch.width, height: patch.height)
    }

    public func checkPoint(_ point: CGPoint, observed: Observation, frame: Frame,
                           scene: DesktopScene) -> (rejection: Rejection?, changed: Double) {
        let original = observed.frame
        guard original.contains(point) else { return (.outOfBounds, 0) }
        guard original.geometry == frame.geometry, original.width == frame.width,
              original.height == frame.height else { return (.displayChanged, 0) }
        let screen = original.screenPoint(point)
        guard let expected = observed.scene.topWindow(at: screen),
              let current = scene.topWindow(at: screen) else { return (.windowChanged, 0) }
        guard !expected.isOwn && !current.isOwn else { return (.ownWindow, 0) }
        guard expected == current else { return (.windowChanged, 0) }
        let fraction = FrameDiff.changedFraction(original, frame, in: patchRect(at: point))
        return (fraction > maxChangedFraction ? .staleTarget : nil, fraction)
    }

    public func checkFocus(expected: Focus, now: Focus) -> Rejection? {
        if now.isSecure == true || expected.isSecure == true { return .secureField }
        if now.isOwn || expected.isOwn { return .ownWindow }
        guard expected.isSecure == false, now.isSecure == false, expected.windowID != nil,
              let element = expected.element, !element.isEmpty else { return .unknownTarget }
        return expected == now ? nil : .focusChanged
    }
}

public enum SafetyPolicy {
    private static let blockedApps: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "org.tabby",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.keychainaccess", "com.apple.passwords",
        "com.1password.1password", "com.bitwarden.desktop", "com.apple.securityagent", "com.apple.loginwindow",
        "com.apple.localauthentication.uiagent", "com.agilebits.onepassword7", "com.1password.1password-launcher",
        "com.apple.shortcuts", "com.apple.security.authorizationhost", "com.lastpass.lastpassmacdesktop",
    ]

    private static let highRisk = [
        "send", "submit", "pay", "purchase", "buy", "order", "charge", "transfer", "withdraw",
        "delete", "remove", "trash", "erase", "discard", "install", "restart", "shutdown", "shut down",
        "publish", "post", "share", "upload", "allow", "authorize", "approve", "grant", "confirm",
        "sign in", "sign out", "log in", "log out", "execute", "run script", "subscribe", "unsubscribe",
        "invite", "accept", "agree", "overwrite", "replace", "reset", "uninstall", "paste",
    ]

    private static let allowedChords: Set<String> = [
        "cmd+a", "cmd+c", "cmd+v", "cmd+x", "cmd+z", "cmd+shift+z", "cmd+f", "cmd+s", "cmd+l",
        "cmd+q", "cmd+w", "cmd+delete", "cmd+shift+delete", "cmd+opt+delete", "cmd+shift+d",
        "shift+tab", "cmd+left", "cmd+right", "cmd+up", "cmd+down", "opt+left", "opt+right",
        "shift+left", "shift+right", "shift+up", "shift+down",
    ]

    public static func isBlocked(app: String) -> Bool {
        blockedApps.contains(app.lowercased())
    }

    public static func isBlocked(_ chord: KeyChord) -> Bool {
        !chord.modifiers.isEmpty && !allowedChords.contains(chord.description)
    }

    static func checkContext(_ focus: Focus) throws {
        if focus.isSecure == true { throw Rejection.secureField }
        if focus.isOwn { throw Rejection.ownWindow }
        if isBlocked(app: focus.app) { throw Rejection.blockedApp }
    }

    static func check(window: WindowInfo, target: TargetInfo) throws {
        if window.isOwn || target.ownerPID == ProcessInfo.processInfo.processIdentifier { throw Rejection.ownWindow }
        if target.isSecure == true { throw Rejection.secureField }
        if isBlocked(app: window.app) || target.ownerApp.map(isBlocked(app:)) == true { throw Rejection.blockedApp }
        guard !target.application(in: window).isEmpty else { throw Rejection.unknownTarget }
    }

    static func confirmationReason(_ command: Command, app: String, targets: [TargetInfo]) throws -> String? {
        if case let .key(chord) = command {
            if isBlocked(chord) { throw Rejection.blockedKey }
            if ["return", "delete", "space", "cmd+q", "cmd+w", "cmd+v", "cmd+x", "cmd+delete",
                "cmd+shift+delete", "cmd+opt+delete", "cmd+shift+d", "cmd+s"].contains(chord.description) {
                return "This key may submit, change or remove content."
            }
        }
        if case .drag = command { return "Releasing a drag may move or drop an item." }
        if app.lowercased() == "com.apple.systempreferences" { return "This may change system settings." }
        var labels = targets.compactMap(\.label)
        switch command {
        case let .click(_, _, label), let .rightClick(_, label): labels.append(label)
        default: break
        }
        if labels.contains(where: { label in highRisk.contains(where: { label.lowercased().contains($0) }) }) {
            return "This action may have external or irreversible consequences."
        }
        // Unlabeled canvases rely on the window and pixel checks. Preserve the
        // separate confirmation for an ambiguous label that AX actually reports.
        if command.point != nil, let label = targets.first?.label, !label.isEmpty {
            let name = label.split(whereSeparator: \.isWhitespace).filter { !$0.hasPrefix("AX") }
                .joined(separator: " ").lowercased()
            if ["ok", "yes", "continue", "next", "button", "unknown"].contains(name) ||
                !name.allSatisfy(\.isASCII) || !name.contains(where: { $0.isLetter || $0.isNumber }) {
                return "Unverified target"
            }
        }
        return nil
    }
}
