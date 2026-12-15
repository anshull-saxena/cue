import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SkySteerCore

/// Read only identity, role and descriptive metadata. Never request a field's value.
final class Accessibility: @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [(AXUIElement, String)] = []
    private static let timeout: TimeInterval = 0.15

    private static func windowList() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                   kCGNullWindowID) as? [[String: Any]] ?? []
    }

    private static func bounds(_ entry: [String: Any]) -> CGRect? {
        guard let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dictionary), !rect.isEmpty,
              (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
        return rect
    }

    // Approval panels live above the ordinary windows used by the stale check.
    static func isOverOwnWindow(_ point: CGPoint) -> Bool {
        for entry in windowList() {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  bounds(entry)?.contains(point) == true else { continue }
            if pid == getpid() { return true }
            if entry[kCGWindowLayer as String] as? Int == 0 { return false }
        }
        return false
    }

    static func windows(_ entries: [[String: Any]], display: CGRect, frontPID: pid_t?,
                        bundle: (pid_t) -> String?) -> [WindowInfo] {
        var apps: [pid_t: String] = [:]
        var windows: [WindowInfo] = []
        var menu: WindowInfo?
        for entry in entries {
            guard let layer = entry[kCGWindowLayer as String] as? Int,
                  let id = entry[kCGWindowNumber as String] as? Int,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let rect = bounds(entry) else { continue }
            if layer == CGWindowLevelForKey(.mainMenuWindow), let frontPID,
               rect.minY == display.minY, rect.width >= display.width, rect.intersects(display) {
                // The server draws the bar, but its menus belong to the front application.
                menu = WindowInfo(id: -1, app: bundle(frontPID) ?? "", bounds: rect,
                                  isOwn: frontPID == getpid(), pid: frontPID, isMenuBar: true)
            } else if layer == 0, rect.intersects(display) {
                if apps[pid] == nil { apps[pid] = bundle(pid) ?? "" }
                windows.append(WindowInfo(id: id, app: apps[pid] ?? "", bounds: rect,
                                          isOwn: pid == getpid(), pid: pid))
            }
        }
        if let menu { windows.insert(menu, at: 0) }
        return windows
    }

    private func bundle(_ pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    func scene(panelIsKey: Bool) -> DesktopScene {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windows = Self.windows(Self.windowList(), display: CGDisplayBounds(CGMainDisplayID()),
                                   frontPID: frontPID, bundle: bundle)
        let focused = target(at: nil)
        let pid = focused.ownerPID ?? frontPID
        let window = windows.first { !$0.isMenuBar && $0.pid == pid }
        let app = focused.ownerApp ?? window?.app ?? pid.flatMap(bundle) ?? ""
        let focus = Focus(app: app, windowID: window?.id, element: focused.element,
                          isSecure: focused.isSecure, isOwn: panelIsKey || pid == getpid())
        return DesktopScene(windows: windows, focus: focus)
    }

    func target(at point: CGPoint?) -> TargetInfo {
        if IsSecureEventInputEnabled() { return TargetInfo(label: nil, isSecure: true, element: nil) }
        let deadline = labNow() + Self.timeout
        guard let element = lookup(point), let pid = owner(element) else {
            return TargetInfo(label: nil, isSecure: point == nil ? nil : false, element: nil)
        }
        // An AX hit may belong to a different process than the surface under it.
        // Keep this identity even when the application cannot supply a label.
        let app = bundle(pid)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                          kAXHelpAttribute, "AXProtectedContent"]
        var result: CFArray?
        let remaining = deadline - labNow()
        guard remaining > 0,
              AXUIElementSetMessagingTimeout(element, Float(remaining)) == .success,
              AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &result) == .success,
              let values = result as? [Any], values.count == attributes.count else {
            return TargetInfo(label: nil, isSecure: point == nil ? nil : false, element: nil,
                              ownerPID: pid, ownerApp: app)
        }
        let role = values[0] as? String
        let secure = IsSecureEventInputEnabled() || values[1] as? String == kAXSecureTextFieldSubrole ||
            (values[5] as? Bool == true) || role?.localizedCaseInsensitiveContains("secure") == true
        let labels = values[2...4].compactMap { $0 as? String }.filter { !$0.isEmpty }
        let label = labels.isEmpty ? nil : (labels + [role].compactMap { $0 }).joined(separator: " ")
        let identity: String = lock.withLock {
            if let existing = identities.first(where: { CFEqual($0.0, element) }) { return existing.1 }
            let token = UUID().uuidString
            if identities.count == 32 { identities.removeFirst() }
            identities.append((element, token))
            return token
        }
        let knownSecure: Bool? = !secure && role == nil && point == nil ? nil : secure
        return TargetInfo(label: label, isSecure: knownSecure, element: identity, ownerPID: pid, ownerApp: app)
    }

    private func owner(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private func lookup(_ point: CGPoint?) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, Float(Self.timeout))
        if let point {
            var result: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &result) == .success
            else { return nil }
            return result
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
