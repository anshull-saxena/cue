import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore
import SkySteerSim

/// System permissions SkySteer can ask for, in the order the checklist shows them.
enum Permission: String, CaseIterable, Identifiable {
    case screen, accessibility, inputMonitoring, microphone

    var id: String { rawValue }

    var access: Access {
        switch self {
        case .screen: return .screen
        case .accessibility: return .accessibility
        case .inputMonitoring: return .listen
        case .microphone: return .microphone
        }
    }

    var title: String {
        switch self {
        case .screen: return "Screen Recording"
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        case .microphone: return "Microphone"
        }
    }

    var purpose: String {
        switch self {
        case .screen: return "Lets SkySteer see your main display. Allow it first: macOS may reopen SkySteer, which clears the key."
        case .accessibility: return "For Execute. Sends real clicks and keys and checks targets."
        case .inputMonitoring: return "For Execute. Notices when you take over the mouse or keyboard."
        case .microphone: return "For Talk. Typing always works."
        }
    }
}

/// Where a rehearsal would have acted, in global Quartz points from the top left of the main display.
struct GhostMark: Equatable, Sendable {
    let point: CGPoint?
    let verb: String

    init?(_ action: InputAction) {
        switch action {
        case let .click(p, count): point = p; verb = count == 2 ? "double-click" : "click"
        case let .rightClick(p): point = p; verb = "right-click"
        case let .dragDown(p): point = p; verb = "start a drag"
        case let .dragMove(p): point = p; verb = "drag"
        case let .dragUp(p): point = p; verb = "drop"
        case let .scroll(p, lines): point = p; verb = "scroll \(lines) lines"
        case let .key(chord): point = nil; verb = "press \(chord)"
        case .text: point = nil; verb = "type text"
        }
    }
}

/// Rehearsal sink: records where an action would land and sends nothing to macOS.
final class GhostSink: InputSink {
    let isDryRun = true
    private let onGhost: @Sendable (GhostMark) -> Void

    init(onGhost: @escaping @Sendable (GhostMark) -> Void) { self.onGhost = onGhost }

    func perform(_ action: InputAction) throws {
        if let mark = GhostMark(action) { onGhost(mark) }
    }
}

/// One live connection: capture, session and, in Execute, the takeover monitor.
@MainActor protocol LiveRun: AnyObject {
    /// `sentAt` is when the user pressed Send, before the keyboard went back to their app.
    func submit(_ text: String, sentAt: Double)
    func stop(_ reason: String)
    /// Replaces any earlier voice. Throws when it was closed or replaced before the microphone opened.
    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws
    /// Takes effect before it returns, so a later start is never closed by an earlier stop.
    func stopVoice()
    func panelIsKey(_ value: Bool)
    /// Stops the task and releases capture, input monitoring, audio and network.
    func shutdown() async
}

protocol DemoRun: AnyObject {
    func start()
    func stop()
    func showPopup()
    func latestFrame() -> Frame?
    /// One line describing the judged result, produced once the run has ended.
    func summary() async -> String
}

extension ScenarioRun: DemoRun {
    func summary() async -> String { DemoController.describe(await result()) }
}

struct LiveRequest {
    let config: ProviderConfig
    let execute: Bool
}

struct LiveCallbacks {
    let confirm: @Sendable (ConfirmRequest) async -> Bool
    let onEvent: @Sendable (LabEvent) -> Void
    let onGhost: @Sendable (GhostMark) -> Void
    let onCaptureStopped: @Sendable () -> Void
}

/// Everything the app touches outside its own windows. Tests swap in a fake.
@MainActor protocol Backend: AnyObject {
    var environment: [String: String] { get }
    func check(_ permission: Permission, request: Bool) async -> Bool
    func openSettings(for permission: Permission)
    func checkVision(_ config: ProviderConfig) async throws
    func prime(_ config: ProviderConfig)
    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun
    func makeDemo(_ scenario: Scenario, seed: UInt64, onEvent: @escaping @Sendable (LabEvent) -> Void) -> DemoRun
}

/// Every warm-up image the app sends goes through here. Each one costs money, so checking the model, starting a
/// session and opening the task field in a row send only one. The key is never part of the name.
enum WarmUp {
    static let interval: TimeInterval = 20

    static func run(_ config: ProviderConfig, now: TimeInterval = labNow(), send: () -> Void) {
        guard PrimeThrottle.claim("\(config.destinationHost)|\(config.model)", minInterval: interval, now: now) else { return }
        send()
    }
}

@MainActor final class SystemBackend: Backend {
    let environment: [String: String]

    init() {
        let name = ProviderDraft.environmentName
        environment = ProcessInfo.processInfo.environment.filter { $0.key == name }
        // Keep the key in this process only; nothing it starts should inherit it.
        unsetenv(name)
    }

    func check(_ permission: Permission, request: Bool) async -> Bool {
        await Permissions.check(permission.access, request: request)
    }

    func openSettings(for permission: Permission) {
        NSWorkspace.shared.open(Permissions.settingsURL(for: permission.access))
    }

    func checkVision(_ config: ProviderConfig) async throws {
        try await ProviderFactory.checkVision(config)
    }

    /// Warms the live brain's own connection with a synthetic image. No screen is sent.
    func prime(_ config: ProviderConfig) {
        guard let key = config.apiKey, !key.isEmpty else { return }
        WarmUp.run(config) { LiveBrain.prime(options: LiveOptions(model: config.model), key: key) }
    }

    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun {
        try await LiveBrainRun.make(config: request.config, execute: request.execute, callbacks: callbacks)
    }

    func makeDemo(_ scenario: Scenario, seed: UInt64, onEvent: @escaping @Sendable (LabEvent) -> Void) -> DemoRun {
        // Scripted model, simulated desktop: no permission, key or network. Kept for offline tests.
        ScenarioRun(scenario: scenario, seed: seed, model: nil, onEvent: onEvent)
    }
}
