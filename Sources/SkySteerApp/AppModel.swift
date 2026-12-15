import AppKit
import LiveBrain
import Providers
import SkySteerCore
import SkySteerSim

/// App state. Each mode switch starts a new generation; anything from an older one is dropped.
@MainActor final class AppModel: ObservableObject {
    enum Mode: Equatable { case idle, offline, live }
    enum Vision: Equatable { case unchecked, checking, passed, failed(String) }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var hud = HUDState()
    @Published var draft = ProviderDraft() { didSet { if draft != oldValue { draftChanged() } } }
    @Published private(set) var permissions: [Permission: Bool] = [:]
    @Published private(set) var vision: Vision = .unchecked
    @Published private(set) var execute = false
    /// First half of the two-step switch to Execute.
    @Published var executeArmed = false
    @Published private(set) var ghost: GhostMark?
    @Published private(set) var notice: String?
    @Published private(set) var lastTask: String?
    @Published private(set) var talking = false
    /// Talk was pressed and macOS has not answered the microphone question yet. The microphone is still closed.
    @Published private(set) var talkPending = false
    @Published private(set) var starting = false
    /// The session can no longer see the screen, so only starting again helps.
    private var captureLost = false

    let confirms: ConfirmBroker
    let demo: DemoController
    private(set) var generation = 0
    /// The latest request to start or switch a session. One still waiting for a permission is dropped when this moves on.
    private var attempt = 0
    /// The latest model check. Editing the key or model voids an older one, even if the old text comes back.
    private var visionCheck = 0
    /// The latest press of Talk, on or off. Whatever an older one still delivers is dropped.
    private var talkRequest = 0
    private var live: LiveRun?
    /// The permission the last try to turn on Execute stopped at.
    private var missingForExecute: Permission?
    /// Asked for since launch and still off. macOS shows its question only once.
    @Published private var refused: Set<Permission> = []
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
    var canTakeTask: Bool { hasLive && !captureLost }
    var isRunning: Bool { hud.isActive || demo.running || talking || talkPending }
    var canResume: Bool {
        switch mode {
        case .live: return hud.isResumable && lastTask != nil
        case .offline: return !demo.running
        case .idle: return false
        }
    }

    // MARK: Permissions and model check

    @discardableResult
    func check(_ permission: Permission, request: Bool) async -> Bool {
        let granted = await backend.check(permission, request: request)
        permissions[permission] = granted
        if granted { refused.remove(permission) } else if request { refused.insert(permission) }
        return granted
    }

    func wasRefused(_ permission: Permission) -> Bool { refused.contains(permission) }

    /// Looks without prompting, also at what was already known: the user may just be back from System Settings.
    func refreshPermissions() async {
        for permission in Permission.allCases { await check(permission, request: false) }
        if let missing = missingForExecute, permissions[missing] == true, notice == Self.executeNeeds(missing) {
            notice = "\(missing.title) is on. Choose Execute… again when you are ready."
        }
    }

    func openSettings(for permission: Permission) {
        backend.openSettings(for: permission)
    }

    /// A session keeps the key and model it started with, so changing either ends it at once.
    private func draftChanged() {
        visionCheck += 1
        attempt += 1
        vision = .unchecked
        guard mode == .live else { return }
        endSession()
        notice = "The key or model changed, so the session ended. Press Check Model, then Start Rehearsal."
    }

    func verifyModel() async {
        visionCheck += 1
        let check = visionCheck
        let current = generation
        switch draft.config(environment: backend.environment) {
        case .failure(let problem):
            vision = .failed(problem.message)
        case .success(let config):
            vision = .checking
            let outcome: Vision
            do {
                try await backend.checkVision(config)
                outcome = .passed
            } catch {
                outcome = .failed("\(Self.describe(error)).")
            }
            guard check == visionCheck else { return }
            vision = outcome
            if outcome == .passed {
                if current == generation { backend.prime(config) }
            } else if execute {
                endSession()
                notice = "The model check failed, so Execute ended."
            }
        }
    }

    // MARK: Modes

    func startOfflineDemo(_ scenario: Scenario? = nil) {
        _ = beginGeneration(.offline)
        execute = false
        demo.start(scenario)
    }

    /// Whether a new rehearsal is now running because of this call.
    @discardableResult
    func startRehearsal() async -> Bool {
        let leaving = execute
        // A rehearsal that is already starting needs no second one.
        guard leaving || !starting else { return false }
        if leaving {
            // Real input ends before anything that can wait or fail.
            _ = beginGeneration(.live)
            execute = false
            starting = true
        }
        attempt += 1
        let request = attempt
        let started = await startLive(execute: false, attempt: request)
        // Still the latest request, so no session was begun.
        if leaving, request == attempt {
            starting = false
            mode = .idle
        }
        return started
    }

    func confirmExecute() async {
        guard executeArmed, hasLive else { return }
        executeArmed = false
        attempt += 1
        let request = attempt
        // One question per press: macOS shows each in its own window, and two at once hide each other.
        for permission in [Permission.accessibility, .inputMonitoring] {
            let granted = await check(permission, request: false)
            guard request == attempt else { return }
            if granted { continue }
            await check(permission, request: true)
            guard request == attempt else { return }
            missingForExecute = permission
            notice = Self.executeNeeds(permission)
            return
        }
        await startLive(execute: true, attempt: request)
    }

    func turnOffExecute() async {
        executeArmed = false
        guard execute else { return }
        await startRehearsal()
    }

    @discardableResult
    private func startLive(execute wantsExecute: Bool, attempt request: Int) async -> Bool {
        guard case .success(let config) = draft.config(environment: backend.environment) else {
            notice = "Connect OpenAI first."
            return false
        }
        guard visionPassed() else { return false }
        let screen = await check(.screen, request: true)
        guard request == attempt else { return false }
        guard screen else {
            notice = "Screen Recording is off. SkySteer needs it to see the screen."
            return false
        }
        // Another check may have started while macOS was asking.
        guard visionPassed() else { return false }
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
                return false
            }
            live = run
            starting = false
            // Real input stays locked until the takeover monitor has seen one event from the user.
            notice = wantsExecute ? Self.executeReadyNotice : Self.rehearsalNotice
            return true
        } catch {
            guard current == generation else { return false }
            starting = false
            mode = .idle
            self.execute = false
            notice = "Could not start: \(Self.describe(error))."
            return false
        }
    }

    private func visionPassed() -> Bool {
        if vision == .passed { return true }
        notice = "Choose Check Model first."
        return false
    }

    /// Stops the old session or demo and voids its callbacks, questions and voice.
    private func beginGeneration(_ next: Mode) -> Int {
        generation += 1
        attempt += 1
        closeTalk()
        if let old = live {
            live = nil
            old.stop("Switched mode")
            Task { await old.shutdown() }
        }
        demo.stop()
        confirms.cancelAll()
        hud = HUDState()
        ghost = nil
        starting = false
        captureLost = false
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
        "Screenshots and your task go to OpenAI. Nothing is clicked or typed. Click the window you want to use, "
        + "then choose Type a Task."
    static let executeReadyNotice =
        "Execute is on. Move the mouse or press a key once before sending a task. Moving the mouse later pauses SkySteer."

    static func executeNeeds(_ permission: Permission) -> String {
        "Execute needs \(permission.title). Allow SkySteer in System Settings > Privacy & Security, then choose Execute… again. "
            + "Staying in rehearsal."
    }

    func primeForTask() {
        guard hasLive, vision == .passed,
              case .success(let config) = draft.config(environment: backend.environment) else { return }
        backend.prime(config)
    }

    func submitTask(_ raw: String, sentAt: Double = nowMs()) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if StopWords.matches(text) { return stop() }
        guard let live, mode == .live else {
            notice = "Connect OpenAI first, then start a rehearsal."
            return
        }
        confirms.cancelAll()
        // Typed words replace Talk. The run closes the microphone itself, so half a sentence does not stop the new task.
        voidTalk()
        lastTask = text
        ghost = nil
        // Advice for before the first task. Anything that still needs the user stays.
        if notice == Self.rehearsalNotice || notice == Self.executeReadyNotice { notice = nil }
        live.submit(text, sentAt: sentAt)
    }

    func stop() {
        if let live {
            // Also drops a switch to Execute that is still waiting for a permission.
            attempt += 1
            live.stop("You pressed Stop")
        }
        confirms.cancelAll()
        if mode == .offline { demo.stop() }
        ghost = nil
        closeTalk()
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
        if talking || talkPending { return closeTalk() }
        guard let live, mode == .live else {
            notice = "Connect a model first. Talk needs a live session."
            return
        }
        guard let key = draft.resolvedKey(environment: backend.environment) else {
            notice = "Talk sends audio to api.openai.com and needs OPENAI_API_KEY. You can still type."
            return
        }
        let session = attempt
        talkRequest += 1
        let request = talkRequest
        talkPending = true
        let microphone = await check(.microphone, request: true)
        // Stop, typed words, a second press or the end of the session while macOS was asking keeps the microphone closed.
        guard request == talkRequest else { return }
        talkPending = false
        guard session == attempt else { return }
        guard microphone else {
            notice = "Microphone access is off. You can still type a task."
            return
        }
        primeForTask()
        talking = true
        do {
            try await live.startVoice(apiKey: key) { [weak self] status in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.voice(status, request: request) } }
            }
        } catch {
            guard request == talkRequest else { return }
            voidTalk()
            notice = "Talk could not start: \(Self.describe(error)). You can still type."
        }
    }

    /// Turns Talk off at once, also while it is still waiting or opening.
    private func closeTalk() {
        guard talking || talkPending else { return }
        voidTalk()
        live?.stopVoice()
    }

    /// Nothing an earlier press of Talk still delivers counts from here on.
    private func voidTalk() {
        talkRequest += 1
        talkPending = false
        guard talking else { return }
        talking = false
        hud.voice(listening: false)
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
            // Answering the microphone question moves the mouse too, so a press still waiting for it goes on.
            if talking { closeTalk() }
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

    private func voice(_ status: VoiceStatus, request: Int) {
        guard request == talkRequest else { return }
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
        captureLost = true
        hud.fail("Screen capture stopped. Choose Start Rehearsal in Settings.")
    }

    func panelKeyChanged(_ isKey: Bool) {
        live?.panelIsKey(isKey)
    }

    static func describe(_ error: Error) -> String {
        if let rejection = error as? Rejection { return rejection.userText.trimmingCharacters(in: .punctuationCharacters) }
        return (error as NSError).localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}
