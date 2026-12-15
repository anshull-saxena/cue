import AppKit
import Providers
import SkySteerCore
import SkySteerSim

/// App state. Each mode switch starts a new generation; anything from an older one is dropped.
@MainActor final class AppModel: ObservableObject {
    enum Mode: Equatable { case idle, offline, live }
    enum Vision: Equatable { case unchecked, checking, passed, failed(String) }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var hud = HUDState()
    @Published var draft = ProviderDraft() { didSet { if draft != oldValue { vision = .unchecked } } }
    @Published private(set) var permissions: [Permission: Bool] = [:]
    @Published private(set) var vision: Vision = .unchecked
    @Published private(set) var execute = false
    /// First half of the two-step switch to Execute.
    @Published var executeArmed = false
    @Published private(set) var ghost: GhostMark?
    @Published private(set) var notice: String?
    @Published private(set) var lastTask: String?
    @Published private(set) var talking = false
    @Published private(set) var starting = false

    let confirms: ConfirmBroker
    let demo: DemoController
    private(set) var generation = 0
    private var live: LiveRun?
    private let backend: Backend

    /// Launching never asks for a permission, reads a keychain or opens a connection.
    init(backend: Backend, confirms: ConfirmBroker? = nil) {
        self.backend = backend
        self.confirms = confirms ?? ConfirmBroker()
        demo = DemoController(make: { [unowned backend] scenario, seed, onEvent in
            backend.makeDemo(scenario, seed: seed, onEvent: onEvent)
        })
        demo.onEvent = { [weak self] event in self?.hud.apply(event) }
    }

    var environment: [String: String] { backend.environment }
    var hasLive: Bool { live != nil }
    var isRunning: Bool { hud.isActive || demo.running || talking }
    var canResume: Bool {
        switch mode {
        case .live: return hud.isResumable && lastTask != nil
        case .offline: return !demo.running
        case .idle: return false
        }
    }

    /// Ways in that still work with what the user has allowed.
    var fallbacks: [String] {
        var notes: [String] = []
        if permissions[.screen] == false {
            notes.append("Without Screen Recording SkySteer cannot see the screen, so it cannot plan.")
        }
        if permissions[.accessibility] == false || permissions[.inputMonitoring] == false {
            notes.append("Rehearsal still works; Execute needs Accessibility and Input Monitoring.")
        }
        if permissions[.microphone] == false {
            notes.append("Talk is off; typing a task always works.")
        }
        return notes
    }

    // MARK: Permissions and model check

    @discardableResult
    func check(_ permission: Permission, request: Bool) async -> Bool {
        let granted = await backend.check(permission, request: request)
        permissions[permission] = granted
        return granted
    }

    func openSettings(for permission: Permission) {
        backend.openSettings(for: permission)
    }

    func verifyModel() async {
        let snapshot = draft
        let current = generation
        switch snapshot.config(environment: backend.environment) {
        case .failure(let problem):
            vision = .failed(problem.message)
        case .success(let config):
            vision = .checking
            let outcome: Vision
            do {
                try await backend.checkVision(config)
                outcome = .passed
            } catch {
                outcome = .failed("Vision check failed: \(Self.describe(error)). Real control stays off.")
            }
            // A changed choice voids an answer for the old one.
            guard draft == snapshot else { return }
            vision = outcome
            if outcome == .passed && current == generation { backend.prime(config) }
        }
    }

    // MARK: Modes

    func startOfflineDemo(_ scenario: Scenario? = nil) {
        _ = beginGeneration(.offline)
        execute = false
        demo.start(scenario)
    }

    func startRehearsal() async {
        await startLive(execute: false)
    }

    func confirmExecute() async {
        executeArmed = false
        let accessibility = await check(.accessibility, request: true)
        let monitoring = await check(.inputMonitoring, request: true)
        guard accessibility, monitoring else {
            notice = "Execute needs Accessibility and Input Monitoring. Staying in rehearsal."
            return
        }
        await startLive(execute: true)
    }

    func turnOffExecute() async {
        executeArmed = false
        guard execute else { return }
        await startLive(execute: false)
    }

    private func startLive(execute wantsExecute: Bool) async {
        guard case .success(let config) = draft.config(environment: backend.environment) else {
            notice = "Connect OpenAI first."
            return
        }
        guard vision == .passed else {
            notice = "Run the vision check first. Real control stays off until it passes."
            return
        }
        guard await check(.screen, request: true) else {
            notice = "Screen Recording is off. SkySteer needs it to see the screen."
            return
        }
        let current = beginGeneration(.live)
        execute = wantsExecute
        starting = true
        let callbacks = LiveCallbacks(
            confirm: { [weak self] request in
                await self?.ask(request, generation: current) ?? false
            },
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(event, generation: current) } }
            },
            onGhost: { [weak self] mark in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(mark, generation: current) } }
            },
            onCaptureStopped: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.captureStopped(generation: current) } }
            })
        do {
            let run = try await backend.makeLive(LiveRequest(config: config, execute: wantsExecute), callbacks: callbacks)
            guard current == generation else {
                await run.shutdown()
                return
            }
            live = run
            starting = false
            // Real input stays locked until the takeover monitor has seen one event from the user.
            notice = wantsExecute ? Self.executeReadyNotice : Self.rehearsalNotice
        } catch {
            guard current == generation else { return }
            starting = false
            mode = .idle
            self.execute = false
            notice = "Could not start: \(Self.describe(error))."
        }
    }

    /// Stops the old session or demo and voids its callbacks, questions and voice.
    private func beginGeneration(_ next: Mode) -> Int {
        generation += 1
        if let old = live {
            live = nil
            old.stop("Switched mode")
            Task { await old.shutdown() }
        }
        demo.stop()
        confirms.cancelAll()
        hud = HUDState()
        ghost = nil
        talking = false
        starting = false
        executeArmed = false
        notice = nil
        mode = next
        return generation
    }

    func endSession() {
        _ = beginGeneration(.idle)
        execute = false
        lastTask = nil
    }

    // MARK: Tasks

    static let rehearsalNotice =
        "Rehearsal: screenshots and your task still go to OpenAI to plan, but no clicks or keys are sent to your Mac."
    static let executeReadyNotice =
        "Execute is on. Move the mouse or press a key once before sending a task. Moving the mouse later pauses SkySteer."

    func primeForTask() {
        guard hasLive, vision == .passed,
              case .success(let config) = draft.config(environment: backend.environment) else { return }
        backend.prime(config)
    }

    func submitTask(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if StopWords.matches(text) { return stop() }
        guard let live, mode == .live else {
            notice = "Connect OpenAI first, then start a rehearsal."
            return
        }
        confirms.cancelAll()
        lastTask = text
        ghost = nil
        live.submit(text)
    }

    func stop() {
        live?.stop("You pressed Stop")
        confirms.cancelAll()
        if mode == .offline { demo.stop() }
        ghost = nil
        if talking { toggleTalkOff() }
        hud.stoppedByUser()
    }

    /// Plans again from a fresh look. Old queues, questions and speech are never restored.
    func resume() {
        switch mode {
        case .live:
            if let lastTask, hud.isResumable { submitTask(lastTask) }
        case .offline:
            startOfflineDemo(demo.scenario)
        case .idle:
            break
        }
    }

    func toggleTalk() async {
        if talking { return toggleTalkOff() }
        guard let live, mode == .live else {
            notice = "Connect a model first. Talk needs a live session."
            return
        }
        guard let key = draft.resolvedKey(environment: backend.environment) else {
            notice = "Talk sends audio to api.openai.com and needs OPENAI_API_KEY. You can still type."
            return
        }
        let current = generation
        guard await check(.microphone, request: true) else {
            notice = "Microphone access is off. You can still type a task."
            return
        }
        guard current == generation else { return }
        primeForTask()
        talking = true
        do {
            try await live.startVoice(apiKey: key) { [weak self] status in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.voice(status, generation: current) } }
            }
        } catch {
            guard current == generation else { return }
            talking = false
            notice = "Talk could not start: \(Self.describe(error)). You can still type."
        }
    }

    private func toggleTalkOff() {
        talking = false
        hud.voice(listening: false)
        guard let live else { return }
        Task { await live.stopVoice() }
    }

    func forgetKey() {
        draft.key = ""
    }

    // MARK: Callbacks

    func receive(_ event: LabEvent, generation: Int) {
        guard generation == self.generation else { return }
        let before = hud.run
        hud.apply(event)
        // The rehearsal preview stays up after .finished; only a new task clears it.
        if hud.run != before { ghost = nil }
        // Spoken tasks can be resumed too.
        if event.kind == .instruction, let text = event.note { lastTask = text }
        if Self.endsAttention(event) {
            // A stop or takeover voids the open question and ends continuous listening at once,
            // so later speech cannot quietly start something new.
            confirms.cancelAll()
            if talking { toggleTalkOff() }
        }
    }

    static func endsAttention(_ event: LabEvent) -> Bool {
        // Denying one action is an answer, not a takeover: the user may go on talking.
        if event.kind == .stopped { return event.reason != .superseded && event.reason != .declined }
        return event.reason == .takeover || event.reason == .listeningLost
    }

    func show(_ mark: GhostMark, generation: Int) {
        guard generation == self.generation, !execute else { return }
        ghost = mark
    }

    func ask(_ request: ConfirmRequest, generation: Int) async -> Bool {
        guard generation == self.generation else { return false }
        return await confirms.ask(request)
    }

    func voice(_ status: VoiceStatus, generation: Int) {
        guard generation == self.generation else { return }
        switch status {
        case .listening, .speaking: hud.voice(listening: true)
        case .transcribing: hud.voice(listening: false)
        case .off:
            talking = false
            hud.voice(listening: false)
        case .failed:
            talking = false
            hud.voice(listening: false)
            notice = "Voice stopped. You can type instead."
        }
    }

    func captureStopped(generation: Int) {
        guard generation == self.generation, mode == .live else { return }
        live?.stop("Screen capture stopped")
        confirms.cancelAll()
        hud.fail("Screen capture stopped. Start again from Connect OpenAI.")
    }

    func panelKeyChanged(_ isKey: Bool) {
        live?.panelIsKey(isKey)
    }

    static func describe(_ error: Error) -> String {
        if let rejection = error as? Rejection { return rejection.userText.trimmingCharacters(in: .punctuationCharacters) }
        return (error as NSError).localizedDescription
    }
}
