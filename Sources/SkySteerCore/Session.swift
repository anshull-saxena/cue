import Foundation

public final class Gate: Sendable {
    public var ticket: Int { 0 }
    public var isHeld: Bool { true }
    public func isCurrent(_ ticket: Int) -> Bool { false }
}

public final class Session: Sendable {
    public struct Config: Sendable {
        public let maxTurns: Int
        public let maxSetbacks: Int

        public init(maxTurns: Int = 16, maxSetbacks: Int = 3) {
            self.maxTurns = maxTurns
            self.maxSetbacks = maxSetbacks
        }
    }

    public let gate = Gate()
    private let onEvent: @Sendable (LabEvent) -> Void

    public init(source: any ScreenSource, sink: any InputSink, model: any ModelClient,
                config: Config = .init(),
                confirm: @escaping @Sendable (ConfirmRequest) async -> Bool,
                onEvent: @escaping @Sendable (LabEvent) -> Void) {
        self.onEvent = onEvent
    }

    public func holdForSpeech() {}
    @discardableResult public func prepare(_ text: String, ticket: Int? = nil) -> Int? { nil }

    @discardableResult
    public func submit(_ text: String, stillSpeaking: Bool = false, ticket: Int? = nil) -> Bool {
        onEvent(LabEvent(.failed, run: gate.ticket, reason: .unavailable))
        return false
    }

    public func stop(_ reason: String) {}
}
