import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// Which planner drives a live session. Chosen at launch with SKYSTEER_BRAIN; the default is the session brain.
enum BrainKind: String, Equatable {
    case session, live

    static let environmentName = "SKYSTEER_BRAIN"

    init(environment: [String: String], defaults: UserDefaults? = nil) {
        let value = (environment[Self.environmentName] ?? defaults?.string(forKey: Self.environmentName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = BrainKind(rawValue: value) ?? .session
    }

    var label: String {
        switch self {
        case .session: return "session brain"
        case .live: return "live brain"
        }
    }
}

/// A screen source that never produces a frame. It keeps the anchor session's placeholder run waiting forever,
/// so the anchor never plans, captures or posts anything.
final class IdleSource: ScreenSource {
    func latestFrame() -> Frame? { nil }
    func confirmFresh(since time: TimeInterval, timeout: TimeInterval) async -> Bool {
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        return false
    }
    func scene() -> DesktopScene { DesktopScene(windows: [], focus: Focus(app: "", windowID: nil)) }
    func target(at point: CGPoint?) -> TargetInfo { TargetInfo(label: nil, isSecure: nil, element: nil) }
}

/// Never asked: the anchor session's placeholder run waits for a frame that never comes.
struct IdleModel: ModelClient {
    func stream(_ request: TurnRequest) -> ModelStream {
        ModelStream(events: AsyncThrowingStream { $0.finish() }, cancel: {})
    }
}

/// What the anchor session's events mean for the live brain.
enum AnchorSignal: Equatable {
    case ignore, rearm
    case partial(String), final(String), finalUnchanged
    case takeover(Rejection)

    static let placeholder = "SkySteer live brain is idle."

    init(_ event: LabEvent) {
        if event.note == Self.placeholder { self = .ignore; return }
        switch event.kind {
        case .preparing: self = event.note.map(AnchorSignal.partial) ?? .ignore
        case .instruction, .transcriptFinal: self = event.note.map(AnchorSignal.final) ?? .finalUnchanged
        case .stopped:
            switch event.reason {
            case .superseded?: self = .ignore
            case .takeover?: self = .takeover(.takeover)
            case .listeningLost?: self = .takeover(.listeningLost)
            default: self = .rearm
            }
        case .failed, .finished: self = .rearm
        default: self = .ignore
        }
    }
}

/// Runs the live brain inside the same app shell as the session brain: the same capsule, approval panel,
/// voice input, takeover monitor and input sink. Takeover and voice input are built around a `Session`, so an
/// anchor session holds them. It always has a placeholder run that never acts; a takeover stops that run, which
/// is how the live brain hears about it, and voice transcripts arrive as the anchor's instruction events.
@MainActor final class LiveBrainRun: LiveRun {
    private let brain: LiveBrain
    private let screen: LiveScreen
    private let anchor: Session
    private let takeover: Takeover?
    private var voice: VoiceInput?
    private var closed = false

    static func make(config: ProviderConfig, execute: Bool, callbacks: LiveCallbacks) async throws -> LiveBrainRun {
        guard let key = config.apiKey, !key.isEmpty else { throw Rejection.unavailable }
        let screen = LiveScreen(onFailure: callbacks.onCaptureStopped)
        try await screen.start()
        let sink: any InputSink = execute ? EventSink() : GhostSink(onGhost: callbacks.onGhost)
        let box = RunBox()
        let anchor = Session(source: IdleSource(), sink: sink, model: IdleModel(), confirm: { _ in false },
                             onEvent: { event in
                                 DispatchQueue.main.async { MainActor.assumeIsolated { box.run?.anchorEvent(event) } }
                             })
        var takeover: Takeover?
        if execute {
            // No real input until the takeover monitor is listening.
            let monitor = Takeover()
            do { try monitor.start(session: anchor) } catch {
                anchor.stop("Takeover monitor unavailable")
                await screen.stop()
                throw error
            }
            takeover = monitor
        }
        let brain = LiveBrain(options: LiveOptions(model: config.model), key: key, frames: screen, desktop: SystemDesktop(),
                              sink: sink, log: try? LiveRunLog(), confirm: callbacks.confirm, onEvent: callbacks.onEvent)
        let run = LiveBrainRun(brain: brain, screen: screen, anchor: anchor, takeover: takeover)
        box.run = run
        brain.start()
        brain.prime()
        run.arm()
        return run
    }

    private final class RunBox: @unchecked Sendable { weak var run: LiveBrainRun? }

    private init(brain: LiveBrain, screen: LiveScreen, anchor: Session, takeover: Takeover?) {
        (self.brain, self.screen, self.anchor, self.takeover) = (brain, screen, anchor, takeover)
    }

    private func arm() {
        guard !closed else { return }
        anchor.submit(AnchorSignal.placeholder)
    }

    func anchorEvent(_ event: LabEvent) {
        guard !closed else { return }
        switch AnchorSignal(event) {
        case .ignore: break
        case .rearm: DispatchQueue.main.async { [weak self] in self?.arm() }
        case .partial(let text): brain.hear(text: text, utterance: brain.openUtterance, final: false)
        case .final(let text): brain.hear(text: text, utterance: brain.openUtterance, final: true)
        case .finalUnchanged: brain.confirmSpeech()
        case .takeover(let reason):
            // Reaching for the approval panel is not a takeover; the question itself decides.
            if !brain.isConfirming { brain.stopTask(reason) }
            DispatchQueue.main.async { [weak self] in self?.arm() }
        }
    }

    func submit(_ text: String) async {
        let ticket = brain.gate.ticket
        await stopVoice()
        // Give focus back first so the first look sees the app the user means.
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard !closed, brain.gate.isCurrent(ticket) else { return }
        brain.submit(text)
    }

    func stop(_ reason: String) {
        brain.stopTask(.cancelled)
    }

    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        await stopVoice()
        let input = VoiceInput(session: anchor, apiKey: apiKey, onStatus: onStatus)
        voice = input
        try await input.start(continuous: true)
    }

    func stopVoice() async {
        guard let input = voice else { return }
        voice = nil
        await input.abort()
        brain.confirmSpeech(heard: false)
    }

    func panelIsKey(_ value: Bool) {}

    func shutdown() async {
        guard !closed else { return }
        closed = true
        brain.shutdown()
        takeover?.stop()
        anchor.stop("SkySteer ended this session")
        await stopVoice()
        await screen.stop()
    }
}
