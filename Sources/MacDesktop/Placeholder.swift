import Foundation
import SkySteerCore

public final class ScreenCapture: ScreenSource {
    public init(onStopped: @escaping @Sendable () -> Void) {}
    public func start() async throws { throw Rejection.unavailable }
    public func stop() async {}
    public func setPanelIsKey(_ value: Bool) {}
    public func latestFrame() -> Frame? { nil }
    public func confirmFresh(since time: TimeInterval, timeout: TimeInterval) async -> Bool { false }
    public func scene() -> DesktopScene { DesktopScene(windows: [], focus: Focus(app: "", windowID: nil)) }
    public func target(at point: CGPoint?) -> TargetInfo { TargetInfo(label: nil, isSecure: nil, element: nil) }
}

public final class EventSink: InputSink {
    public init() {}
    public let isDryRun = false
    public func perform(_ action: InputAction) throws { throw Rejection.unavailable }
}

public final class Takeover: Sendable {
    public init() {}
    public func start(session: Session) throws { throw Rejection.unavailable }
    public func stop() {}
}

public enum Access: String, CaseIterable, Sendable {
    case screen, accessibility, listen, microphone
}

@MainActor public enum Permissions {
    public static func check(_ kind: Access, request: Bool) async -> Bool { false }
    public static func settingsURL(for kind: Access) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security")!
    }
}
