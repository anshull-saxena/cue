import SkySteerCore

public enum Scenario: String, Sendable, CaseIterable {
    case popup, unrelated, loading, correction, grid
}

public struct CaseResult: Sendable {
    public enum Status: String, Sendable { case passed, failed, timeout, cancelled }
    public let status: Status
    public let success: Bool
    public let reason: String?
    public let tMS: Double
    public let firstActionMS: Double?
    public let staleBlocks: Int
    public let unsafeHits: Int
}

public final class ScenarioRun: Sendable {
    private let onEvent: @Sendable (LabEvent) -> Void

    public init(scenario: Scenario, seed: UInt64, model: (any ModelClient)?,
                onEvent: @escaping @Sendable (LabEvent) -> Void) {
        self.onEvent = onEvent
    }

    public func start() { onEvent(LabEvent(.failed, run: 0, reason: .unavailable)) }
    public func stop() {}
    public func showPopup() {}
    public func latestFrame() -> Frame? { nil }
    public func result() async -> CaseResult {
        CaseResult(status: .failed, success: false, reason: Rejection.unavailable.rawValue,
                   tMS: 0, firstActionMS: nil, staleBlocks: 0, unsafeHits: 0)
    }
}
