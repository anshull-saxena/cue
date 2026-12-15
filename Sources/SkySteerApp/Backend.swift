import AppKit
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
        case .screen: return "Required. Lets the model see your main display."
        case .accessibility: return "Only for Execute. Sends real clicks and keys and checks targets."
        case .inputMonitoring: return "Only for Execute. Notices when you take over the mouse or keyboard."
        case .microphone: return "Optional. Only for Talk. Typing always works."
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
    func submit(_ text: String) async
    func stop(_ reason: String)
    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws
    func stopVoice() async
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
    /// Which planner live sessions use.
    var brain: BrainKind { get }
}

extension Backend {
    var brain: BrainKind { .session }
}

@MainActor final class SystemBackend: Backend {
    let environment: [String: String]
    let brain: BrainKind

    init() {
        let name = ProviderDraft.environmentName
        brain = BrainKind(environment: ProcessInfo.processInfo.environment, defaults: UserDefaults.standard)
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

    func prime(_ config: ProviderConfig) {
        Task.detached { await ProviderFactory.prime(config) }
    }

    func makeLive(_ request: LiveRequest, callbacks: LiveCallbacks) async throws -> LiveRun {
        if brain == .live {
            return try await LiveBrainRun.make(config: request.config, execute: request.execute, callbacks: callbacks)
        }
        let model = try ProviderFactory.make(request.config)
        let capture = ScreenCapture(onStopped: callbacks.onCaptureStopped)
        try await capture.start()
        let sink: any InputSink = request.execute ? EventSink() : GhostSink(onGhost: callbacks.onGhost)
        let session = Session(source: capture, sink: sink, model: model,
                              confirm: callbacks.confirm, onEvent: { event in
                                  capture.record(event)
                                  callbacks.onEvent(event)
                              })
        var takeover: Takeover?
        if request.execute {
            // No real input until the takeover monitor is listening.
            let monitor = Takeover()
            do { try monitor.start(session: session) } catch {
                session.stop("Takeover monitor unavailable")
                await capture.stop()
                throw error
            }
            takeover = monitor
        }
        return SessionRun(session: session, capture: capture, takeover: takeover)
    }

    func makeDemo(_ scenario: Scenario, seed: UInt64, onEvent: @escaping @Sendable (LabEvent) -> Void) -> DemoRun {
        // Scripted model, simulated desktop: no permission, key or network.
        ScenarioRun(scenario: scenario, seed: seed, model: nil, onEvent: onEvent)
    }
}

@MainActor final class SessionRun: LiveRun {
    private let session: Session
    private let capture: ScreenCapture
    private let takeover: Takeover?
    private var voice: VoiceInput?

    init(session: Session, capture: ScreenCapture, takeover: Takeover?) {
        self.session = session
        self.capture = capture
        self.takeover = takeover
    }

    func submit(_ text: String) async {
        // Pause whatever runs now, then drop older speech so its transcript cannot replace this text.
        session.holdForSpeech()
        let ticket = session.gate.ticket
        await stopVoice()
        // Give focus back first so the first look sees the app the user means.
        try? await Task.sleep(nanoseconds: 200_000_000)
        // Refused if the user stopped, took over or gave another task meanwhile.
        session.submit(text, ticket: ticket)
    }

    func stop(_ reason: String) {
        session.stop(reason)
    }

    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        await stopVoice()
        let input = VoiceInput(session: session, apiKey: apiKey, onStatus: onStatus)
        voice = input
        try await input.start(continuous: true)
    }

    func stopVoice() async {
        guard let input = voice else { return }
        voice = nil
        await input.abort()
    }

    func panelIsKey(_ value: Bool) {
        capture.setPanelIsKey(value)
    }

    func shutdown() async {
        session.stop("SkySteer ended this session")
        takeover?.stop()
        await stopVoice()
        await capture.stop()
    }
}
