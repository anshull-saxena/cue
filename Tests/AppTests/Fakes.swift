import CoreGraphics
import Foundation
import Providers
import SkySteerCore
import SkySteerSim
@testable import SkySteerApp

@MainActor final class FakeLiveRun: LiveRun {
    var submits: [String] = []
    var stops: [String] = []
    var voiceStarts = 0
    var voiceStops = 0
    var shutdowns = 0
    var keyChanges: [Bool] = []
    /// The status callback of each start, in order.
    var statuses: [@Sendable (VoiceStatus) -> Void] = []
    var holdVoice = false
    var heldVoices: [CheckedContinuation<Void, Never>] = []
    var voiceError: Error?

    func submit(_ text: String, sentAt: Double) { submits.append(text) }
    func stop(_ reason: String) { stops.append(reason) }
    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        voiceStarts += 1
        statuses.append(onStatus)
        if holdVoice { await withCheckedContinuation { heldVoices.append($0) } }
        if let voiceError { throw voiceError }
    }
    func stopVoice() { voiceStops += 1 }
    func panelIsKey(_ value: Bool) { keyChanges.append(value) }
    func shutdown() async { shutdowns += 1 }
}

final class FakeDemoRun: DemoRun, @unchecked Sendable {
    let onEvent: @Sendable (LabEvent) -> Void
    var started = 0
    var stopped = 0
    var popups = 0

    init(onEvent: @escaping @Sendable (LabEvent) -> Void) { self.onEvent = onEvent }
    func start() { started += 1 }
    func stop() { stopped += 1 }
    func showPopup() { popups += 1 }
    func latestFrame() -> Frame? { nil }
    func summary() async -> String { "Passed · 1.2 s" }
}

@MainActor final class FakeBackend: Backend {
    var environment: [String: String]
    var grants: [Permission: Bool]
    var visionError: Error?
    var liveError: Error?
    var holdLive = false
    var holdPermission: Permission?
    var holdVision = false

    private(set) var permissionCalls: [(Permission, Bool)] = []
    private(set) var settingsOpened: [Permission] = []
    private(set) var visionCalls = 0
    private(set) var primedModels: [String] = []
    private(set) var liveRequests: [LiveRequest] = []
    private(set) var callbacks: [LiveCallbacks] = []
    private(set) var runs: [FakeLiveRun] = []
    /// Replaces the fake session with one built by the test.
    var makeRun: (() -> LiveRun)?
    private(set) var demos: [FakeDemoRun] = []
    private var pending: CheckedContinuation<Void, Never>?
    private var pendingPermission: CheckedContinuation<Void, Never>?
    private var pendingVision: [CheckedContinuation<Error?, Never>] = []

    init(environment: [String: String] = [:], grants: [Permission: Bool] = [:]) {
        self.environment = environment
        self.grants = grants
    }

    var isHoldingLive: Bool { pending != nil }

    func releaseLive() {
        pending?.resume()
        pending = nil
    }

    var isHoldingPermission: Bool { pendingPermission != nil }
    var heldVisionChecks: Int { pendingVision.count }

    func releasePermission() {
        holdPermission = nil
        pendingPermission?.resume()
        pendingPermission = nil
    }

    /// Answers the oldest held check.
    func releaseVision(_ error: Error? = nil) {
        pendingVision.removeFirst().resume(returning: error)
    }

    func check(_ permission: Permission, request: Bool) async -> Bool {
        permissionCalls.append((permission, request))
        if holdPermission == permission { await withCheckedContinuation { pendingPermission = $0 } }
        return grants[permission] ?? false
    }

    func openSettings(for permission: Permission) { settingsOpened.append(permission) }

    func checkVision(_ config: ProviderConfig) async throws {
        visionCalls += 1
        if holdVision, let error = await withCheckedContinuation({ pendingVision.append($0) }) { throw error }
        if let visionError { throw visionError }
    }

    func prime(_ config: ProviderConfig) { primedModels.append(config.model) }

    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun {
        liveRequests.append(request)
        self.callbacks.append(callbacks)
        if holdLive { await withCheckedContinuation { pending = $0 } }
        if let liveError { throw liveError }
        if let makeRun { return makeRun() }
        let run = FakeLiveRun()
        runs.append(run)
        return run
    }

    func makeDemo(_ scenario: Scenario, seed: UInt64, onEvent: @escaping @Sendable (LabEvent) -> Void) -> DemoRun {
        let run = FakeDemoRun(onEvent: onEvent)
        demos.append(run)
        return run
    }
}

/// Lets queued main-queue work, such as session callbacks, run before checking results.
@MainActor func drainMain() async {
    for _ in 0..<3 {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        await Task.yield()
    }
}

/// A model already through Connect a Model and the vision check, with screen access granted.
@MainActor func connectedModel(_ backend: FakeBackend) async -> AppModel {
    let model = AppModel(backend: backend)
    model.draft.key = "test-key"
    await model.verifyModel()
    return model
}
