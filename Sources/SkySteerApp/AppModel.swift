import AppKit
import LiveBrain
import Providers
import SkySteerCore

/// App state. A session is always Execute: it starts only when the user presses Start Execute, and every start or end
/// begins a new generation, so anything from an older one is dropped.
@MainActor final class AppModel: ObservableObject {
    enum Mode: Equatable { case idle, live }
    enum Vision: Equatable { case unchecked, checking, passed, failed(String) }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var hud = HUDState()
    @Published var draft = ProviderDraft() { didSet { if draft != oldValue { draftChanged(from: oldValue) } } }
    @Published private(set) var permissions: [Permission: Bool] = [:]
    @Published private(set) var vision: Vision = .unchecked
    @Published private(set) var notice: String?
    /// Hands-free: the microphone stays open.
    @Published private(set) var talking = false
    /// The talk key is held, and the microphone open only for as long.
    @Published private(set) var holding = false
    /// The user is giving an instruction by voice that no task has yet. It ends when the words are delivered or come to
    /// nothing.
    @Published private(set) var instructing = false
    /// The last hold had no words in it.
    @Published private(set) var unheard = false
    /// Talk was pressed and macOS has not answered the microphone question yet. The microphone is still closed.
    @Published private(set) var talkPending = false
    @Published private(set) var starting = false
    /// Off at every launch; records subsequent tasks locally while turned on.
    @Published private(set) var isRecording = false

    let recording = RecordingSwitch()

    private(set) var generation = 0
    /// The latest request to start a session. One still waiting for a permission is dropped when this moves on.
    private var attempt = 0
    /// The latest model check. Editing the key or model voids an older one, even if the old text comes back.
    private var visionCheck = 0
    /// The latest press of Talk, on or off. Whatever an older one still delivers is dropped.
    private var talkRequest = 0
    private var live: LiveRun?
    /// The permission the last try to start Execute stopped at.
    private var missingForExecute: Permission?
    /// Asked for since launch and still off. macOS shows its question only once.
    @Published private var refused: Set<Permission> = []
    private let backend: Backend

    /// Launching never asks for a permission, reads a keychain or opens a connection.
    init(backend: Backend) { self.backend = backend }

    var environment: [String: String] { backend.environment }
    var hasLive: Bool { live != nil }
    var canTakeTask: Bool { hasLive }
    /// A session that still works is ended first, so its start is never pressed twice by accident.
    var canStart: Bool { vision == .passed && !starting && !canTakeTask }
    var hasRequiredAccess: Bool { Permission.required.allSatisfy { permissions[$0] == true } }
    /// The user is busy with SkySteer, by task or by voice, so nothing may take the keyboard.
    var isBusy: Bool { hud.isActive || talking || talkPending || holding }
    /// Also a paused task can be dropped for good.
    var canStop: Bool { hud.isActive || hud.phase == .paused }
    var canContinue: Bool { canTakeTask && hud.isResumable }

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
        if mode == .live, let lost = Permission.required.first(where: { permissions[$0] != true }) {
            // Giving it back later must not bring a session back that the user has not started again.
            endSession()
            notice = "\(lost.title) was turned off, so Execute ended."
        } else if let missing = missingForExecute, permissions[missing] == true, notice == Self.executeNeeds(missing) {
            notice = "\(missing.title) is on. Choose Start Execute when you are ready."
        }
    }

    func openSettings(for permission: Permission) {
        backend.openSettings(for: permission)
    }

    /// A session keeps the key, model and speed it started with, so changing any of them ends it at once.
    private func draftChanged(from old: ProviderDraft) {
        visionCheck += 1
        attempt += 1
        // The check does not use the speed, so its result still counts and is not paid for twice. One under way is dropped.
        let speedOnly = draft.key == old.key && draft.model == old.model
        if !speedOnly || vision == .checking { vision = .unchecked }
        guard mode == .live else { return }
        endSession()
        notice = (speedOnly ? "The Execute speed changed" : "The key or model changed") + ", so the session ended. "
            + (vision == .passed ? "Choose Start Execute to go on." : "Press Check Model, then Start Execute.")
    }

    /// Changing the speed would throw away a check or a start that is under way, which may have cost money already.
    var canChangeSpeed: Bool { vision != .checking && !starting }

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
            } else if mode == .live {
                endSession()
                notice = "The model check failed, so Execute ended."
            }
        }
    }

    // MARK: Session

    /// The one way to real input, and always the user's own press. Whether Execute is now running because of this call.
    @discardableResult
    func startExecute() async -> Bool {
        guard !starting, !canTakeTask else { return false }
        attempt += 1
        let request = attempt
        guard case .success(let config) = draft.config(environment: backend.environment) else {
            notice = "Connect OpenAI first."
            return false
        }
        guard visionPassed() else { return false }
        // One question per press: macOS shows each in its own window, and two at once hide each other.
        for permission in Permission.required {
            let granted = await check(permission, request: false)
            guard request == attempt else { return false }
            if granted { continue }
            await check(permission, request: true)
            guard request == attempt else { return false }
            missingForExecute = permission
            notice = Self.executeNeeds(permission)
            return false
        }
        // Another check may have started while macOS was asking.
        guard visionPassed() else { return false }
        let current = beginGeneration(.live)
        starting = true
        let callbacks = LiveCallbacks(
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(event, generation: current) } }
            },
            onTaken: { [weak self] in
                guard let self, current == generation else { return }
                closeAnswer()
            },
            onCaptureStopped: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.captureStopped(generation: current) } }
            },
            onTalkKey: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.talkKey(event, generation: current) } }
            })
        do {
            let run = try await backend.makeLive(LiveRequest(config: config, recording: recording), callbacks: callbacks)
            guard current == generation else {
                await run.shutdown()
                return false
            }
            live = run
            starting = false
            // Real input stays locked until the takeover monitor has seen one event from the user.
            notice = Self.readyNotice
            return true
        } catch {
            guard current == generation else { return false }
            starting = false
            mode = .idle
            notice = "Could not start: \(Self.describe(error))."
            return false
        }
    }

    private func visionPassed() -> Bool {
        if vision == .passed { return true }
        notice = "Choose Check Model first."
        return false
    }

    /// Stops the old session and voids its callbacks and voice.
    private func beginGeneration(_ next: Mode) -> Int {
        generation += 1
        attempt += 1
        closeTalk()
        if let old = live {
            live = nil
            old.stop()
            Task { await old.shutdown() }
        }
        hud = HUDState()
        (holding, unheard, instructing) = (false, false, false)
        starting = false
        missingForExecute = nil
        notice = nil
        mode = next
        return generation
    }

    func endSession() {
        _ = beginGeneration(.idle)
    }

    func toggleRecording() {
        isRecording.toggle()
        recording.isOn = isRecording
    }

    // MARK: Tasks

    static let readyNotice =
        "Execute is on. SkySteer clicks and types without asking first. Move the mouse or press a key once before your first "
        + "task. Esc, typing, clicking, dragging or scrolling pauses it."

    static let captureNotice = "Screen capture stopped. Choose Start Execute in Settings."

    static func executeNeeds(_ permission: Permission) -> String {
        "Execute needs \(permission.title). Allow SkySteer in System Settings > Privacy & Security, then choose Start Execute again."
    }

    func primeForTask() {
        guard hasLive, vision == .passed,
              case .success(let config) = draft.config(environment: backend.environment) else { return }
        backend.prime(config)
    }

    func submitTask(_ raw: String, sentAt: Double = nowMs()) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        unheard = false
        guard let live, mode == .live else {
            notice = "Choose Start Execute in Settings first."
            return
        }
        // Advice for before the first task. Anything that still needs the user stays.
        if notice == Self.readyNotice { notice = nil }
        // The keyboard and the screen below the answer belong to the user's app from here on.
        closeAnswer()
        live.submit(text, sentAt: sentAt)
    }

    /// Ends the task. The microphone and the session have their own buttons.
    func stop() {
        // Also drops a start that is still waiting for a permission.
        attempt += 1
        unheard = false
        guard live != nil else { return }
        live?.stop()
        hud.stoppedByUser()
    }

    /// Set by the capsule, which has shrunk when this returns.
    var onAnswerClosed: () -> Void = {}

    func closeAnswer() {
        guard hud.answer != nil else { return }
        hud.closeAnswer()
        onAnswerClosed()
    }

    /// Only ever the user's own press. The task goes on from a new picture and from what it has done; nothing queued
    /// before is restored and nothing is sent twice.
    func continueTask() {
        guard canContinue else { return }
        unheard = false
        live?.continueTask()
    }

    /// The task field opens while a task runs: the keyboard and mouse are the user's until they send or continue.
    func pauseForTyping() {
        unheard = false
        if hud.isActive { live?.pauseForTyping() }
    }

    func toggleTalk() async {
        if talking || talkPending { return closeTalk() }
        guard let live, mode == .live else {
            notice = "Choose Start Execute in Settings first. Talk needs a running session."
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
        // A second press or the end of the session while macOS was asking keeps the microphone closed.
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
        (talking, instructing) = (false, false)
        hud.voice(listening: false)
    }

    /// Follows a microphone. The words of a sentence are delivered before the microphone says that it listens again.
    private func follow(_ status: VoiceStatus, from start: VoiceStatus) {
        if status == start { instructing = true } else if [.listening, .off, .failed].contains(status) { instructing = false }
    }

    // MARK: Talk key

    private func talkKey(_ event: TalkKeyEvent, generation: Int) {
        guard generation == self.generation, hasLive else { return }
        switch event {
        case .voice(let status): held(status)
        case .toggleHandsFree: Task { await toggleTalk() }
        case .needsMicrophone: Task { await askForMicrophone() }
        case .failed(let error): notice = "The microphone could not start: \(Self.describe(error)). You can still type."
        }
    }

    private func held(_ status: VoiceStatus) {
        // Until the key is let go it may still turn out to be part of a shortcut, such as one that copies the answer.
        follow(status, from: .transcribing)
        if status == .unheard {
            unheard = true
            return
        }
        let wasHolding = holding
        holding = status == .speaking
        if holding {
            unheard = false
            if !hud.isActive { primeForTask() }
            hud.voice(listening: true)
        } else if wasHolding {
            hud.voice(listening: false)
        }
        if status == .failed { notice = "Voice stopped. Hold \(TalkKey.name) to try again, or type." }
    }

    private func askForMicrophone() async {
        let current = generation
        let granted = await check(.microphone, request: true)
        guard current == generation else { return }
        notice = granted ? "Microphone access is on. Hold \(TalkKey.name) and speak."
            : "Microphone access is off. You can still type a task."
    }

    /// How to talk right now, in one line.
    var talkHint: String {
        if holding { return "Listening while you hold \(TalkKey.name)" }
        if talking { return "Hands-free is on · Press \(TalkKey.name) twice to turn it off" }
        if unheard { return "No words heard · Hold \(TalkKey.name) and say it again" }
        return "Hold \(TalkKey.name) to talk · Press twice for hands-free"
    }

    func forgetKey() {
        draft.key = ""
    }

    // MARK: Callbacks

    func receive(_ event: LabEvent, generation: Int) {
        guard generation == self.generation else { return }
        hud.apply(event)
        // Taking over or stopping a task leaves the microphone as it is. Without the monitor no words can act any more.
        if event.reason == .listeningLost, talking { closeTalk() }
    }

    private func voice(_ status: VoiceStatus, request: Int) {
        guard request == talkRequest else { return }
        follow(status, from: .speaking)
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
        case .unheard: break
        }
    }

    /// The user has gone to Settings, where the notice says the same.
    func dismissFailure() { if mode == .idle { hud = HUDState() } }

    func captureStopped(generation: Int) {
        guard generation == self.generation, mode == .live else { return }
        // The whole session ends, with Talk and whatever still waits to start, so nothing can work on the last picture.
        endSession()
        hud.fail(Self.captureNotice)
        notice = Self.captureNotice
    }

    static func describe(_ error: Error) -> String {
        if let rejection = error as? Rejection { return rejection.userText.trimmingCharacters(in: .punctuationCharacters) }
        return (error as NSError).localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}
