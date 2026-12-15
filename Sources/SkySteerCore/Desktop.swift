import Foundation
import CoreGraphics

public protocol ScreenSource: AnyObject, Sendable {
    func latestFrame() -> Frame?
    func confirmFresh(since time: TimeInterval, timeout: TimeInterval) async -> Bool
    func scene() -> DesktopScene
    func target(at point: CGPoint?) -> TargetInfo
}

public struct WindowInfo: Equatable, Sendable {
    public var id: Int
    public var app: String
    public var bounds: CGRect
    public var isOwn: Bool
    public var pid: Int32?
    public var isMenuBar: Bool

    public init(id: Int, app: String, bounds: CGRect, isOwn: Bool = false, pid: Int32? = nil,
                isMenuBar: Bool = false) {
        self.id = id
        self.app = app
        self.bounds = bounds
        self.isOwn = isOwn
        self.pid = pid
        self.isMenuBar = isMenuBar
    }
}

public struct Focus: Equatable, Sendable {
    public var app: String
    public var windowID: Int?
    public var element: String?
    public var isSecure: Bool?
    public var isOwn: Bool

    public init(app: String, windowID: Int?, element: String? = nil, isSecure: Bool? = nil, isOwn: Bool = false) {
        self.app = app
        self.windowID = windowID
        self.element = element
        self.isSecure = isSecure
        self.isOwn = isOwn
    }
}

public struct TargetInfo: Equatable, Sendable {
    public let label: String?
    public let isSecure: Bool?
    public let element: String?
    public let ownerPID: Int32?
    public let ownerApp: String?

    public init(label: String?, isSecure: Bool?, element: String?, ownerPID: Int32? = nil, ownerApp: String? = nil) {
        self.ownerPID = ownerPID
        self.ownerApp = ownerApp
        self.label = label
        self.isSecure = isSecure
        self.element = element
    }

    func application(in window: WindowInfo) -> String {
        window.isMenuBar ? window.app : (ownerApp ?? window.app)
    }
}

public struct DesktopScene: Equatable, Sendable {
    public let windows: [WindowInfo]
    public let focus: Focus

    public init(windows: [WindowInfo], focus: Focus) {
        self.windows = windows
        self.focus = focus
    }

    public func topWindow(at point: CGPoint) -> WindowInfo? {
        windows.first { $0.bounds.contains(point) }
    }
}

public struct Observation: Sendable {
    public let frame: Frame
    public let scene: DesktopScene

    public init(frame: Frame, scene: DesktopScene) {
        self.frame = frame
        self.scene = scene
    }
}

public enum InputAction: Equatable, Sendable {
    case click(CGPoint, count: Int)
    case rightClick(CGPoint)
    case dragDown(CGPoint), dragMove(CGPoint), dragUp(CGPoint)
    case scroll(CGPoint, lines: Int)
    case key(KeyChord)
    case text(String)
}

public protocol InputSink: AnyObject, Sendable {
    var isDryRun: Bool { get }
    func perform(_ action: InputAction) throws
}

public final class DryRunSink: InputSink, @unchecked Sendable {
    public let isDryRun = true
    private let lock = NSLock()
    private var preview: InputAction?

    public init() {}
    public var lastAction: InputAction? { lock.withLock { preview } }
    public func perform(_ action: InputAction) { lock.withLock { preview = action } }
}

public struct TurnRequest: Sendable {
    public let turn: Int
    public let instructions: [String]
    public let results: [String]
    public let observation: Observation

    public init(turn: Int, instructions: [String], results: [String], observation: Observation) {
        self.turn = turn
        self.instructions = instructions
        self.results = results
        self.observation = observation
    }
}

public protocol ModelClient: Sendable {
    func stream(_ request: TurnRequest) -> ModelStream
}

public enum ModelEvent: Sendable, Equatable {
    case delta(String), completed, truncated(String)
}

public struct ModelStream: Sendable {
    public let events: AsyncThrowingStream<ModelEvent, Error>
    public let cancel: @Sendable () -> Void

    public init(events: AsyncThrowingStream<ModelEvent, Error>, cancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.cancel = cancel
    }
}

public struct ConfirmRequest: Sendable {
    public let run: Int
    public let turn: Int
    public let reason: String
    public let summary: String

    public init(run: Int, turn: Int, reason: String, summary: String) {
        self.run = run
        self.turn = turn
        self.reason = reason
        self.summary = summary
    }
}
