import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SkySteerCore

/// Read only identity, role and descriptive metadata. Never request a field's value.
final class Accessibility: @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [(AXUIElement, String)] = []
    private static let unknown = TargetInfo(label: nil, isSecure: nil, element: nil)

    static func windows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return [] }
        var apps: [pid_t: String] = [:]
        return list.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? Int,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary), !bounds.isEmpty,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            if apps[pid] == nil {
                apps[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            }
            return WindowInfo(id: id, app: apps[pid] ?? "", bounds: bounds, isOwn: pid == getpid(), pid: pid)
        }
    }

    func scene(panelIsKey: Bool) -> DesktopScene {
        let windows = Self.windows()
        let element = lookup(nil)
        let focused = element.map(describe) ?? Self.unknown
        let pid = element.flatMap(owner) ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = windows.first { $0.pid == pid }
        let app = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        let focus = Focus(app: app ?? window?.app ?? "", windowID: window?.id, element: focused.element,
                          isSecure: IsSecureEventInputEnabled() ? true : focused.isSecure,
                          isOwn: panelIsKey || pid == getpid())
        return DesktopScene(windows: windows, focus: focus)
    }

    func target(at point: CGPoint?) -> TargetInfo {
        if IsSecureEventInputEnabled() { return TargetInfo(label: nil, isSecure: true, element: nil) }
        guard let element = lookup(point), let pid = owner(element), pid != getpid() else { return Self.unknown }
        if let point, Self.windows().first(where: { $0.bounds.contains(point) })?.pid != pid {
            return Self.unknown
        }
        return describe(element)
    }

    private func owner(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private func lookup(_ point: CGPoint?) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.025)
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

    private func describe(_ element: AXUIElement) -> TargetInfo {
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                          kAXHelpAttribute, "AXProtectedContent"]
        AXUIElementSetMessagingTimeout(element, 0.025)
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &result) == .success,
              let values = result as? [Any], values.count == attributes.count,
              let role = values[0] as? String else { return Self.unknown }
        let subrole = values[1] as? String
        let secure = IsSecureEventInputEnabled() || subrole == kAXSecureTextFieldSubrole ||
            (values[5] as? Bool == true) || role.localizedCaseInsensitiveContains("secure")
        let labels = values[2...4].compactMap { $0 as? String }.filter { !$0.isEmpty }
        let label = labels.isEmpty ? nil : (labels + [role]).joined(separator: " ")
        let identity: String = lock.withLock {
            if let existing = identities.first(where: { CFEqual($0.0, element) }) { return existing.1 }
            let token = UUID().uuidString
            if identities.count == 32 { identities.removeFirst() }
            identities.append((element, token))
            return token
        }
        return TargetInfo(label: label, isSecure: secure, element: identity)
    }
}
