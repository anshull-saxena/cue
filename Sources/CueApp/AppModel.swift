import AppKit
import Combine
import LiveBrain
import Providers
import CueCore

/// How loud the microphone is right now.
@MainActor final class AudioMeter: ObservableObject {
    @Published fileprivate(set) var level: Double = 0
}

/// App state. A session is always Execute: it starts only when the user presses Start Now, and every start or end
/// begins a new generation, so anything from an older one is dropped.
@MainActor final class AppModel: ObservableObject {
    enum Mode: Equatable { case idle, live }
    enum Vision: Equatable { case unchecked, checking, passed, failed(String) }
    /// Live capture state of an in-flight spoken utterance, separate from `hud.phase` so noise does not erase status cards.
    enum VoiceActivity: Equatable { case idle, speaking, transcribing }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var hud = HUDState()
    /// Starts from the model and effort kept from the last launch; setting it in `init` changes nothing else.
    @Published var draft: ProviderDraft { didSet { if draft != oldValue { draftChanged(from: oldValue) } } }
    @Published private(set) var permissions: [Permission: Bool] = [:]
    @Published private(set) var vision: Vision = .unchecked
    /// Coordinate unit detected by the last passed local Check Model; nil whenever the check is not passed.
    @Published private(set) var detectedLocalCoordinates: CoordinateSpace?
    @Published private(set) var notice: String?
    /// Hands-free: the microphone stays open. Only ever the user's own choice, so a session starts without it.
    @Published private(set) var talking = false
    /// The talk key is held, and the microphone open only for as long.
    @Published private(set) var holding = false
    /// The last hold had no words in it.
    @Published private(set) var unheard = false
    /// Talk was pressed or the talk key held, and macOS has not answered the microphone question yet. The microphone is
    /// still closed.
    @Published private(set) var talkPending = false
    @Published private(set) var starting = false
    /// Records subsequent tasks locally while turned on. Stays as the user left it, off until then.
    @Published private(set) var isRecording: Bool
    /// Live microphone RMS level (0...1) while listening.
    /// Changes many times a second, so only the bars follow it and nothing else is drawn again.
    let meter = AudioMeter()
    private(set) var audioLevel: Double {
        get { meter.level }
        set { if meter.level != newValue { meter.level = newValue } }
    }
    /// Whether the user is actively speaking or a spoken utterance is being transcribed.
    @Published private(set) var voiceActivity: VoiceActivity = .idle

    /// The ChatGPT sign-in, for the ChatGPT Subscription provider.
    @Published private(set) var chatGPT: ChatGPTStatus = .signedOut(remembered: nil)
    private var registersAnew = false
    @Published private(set) var signingIn = false
    @Published private(set) var signInProblem: String?
    @Published private(set) var chatGPTModels: [ChatGPTModel] = []
    @Published private(set) var loadingModels = false
    @Published private(set) var modelsProblem: String?
    /// Once, after the first sign-in: what using the plan means.
    @Published var showsPlanWelcome = false
    private var signInTask: Task<Void, Never>?, modelsTask: Task<Void, Never>?
    private var isObservingChatGPT = false

    let recording = RecordingSwitch()
    /// Changing it needs no new session: the input monitor reads the setting.
    @Published var talkKey: TalkKey { didSet { (backend.talkKey, talkKeySetting.key) = (talkKey, talkKey) } }
    private let talkKeySetting: TalkKeySetting

    private(set) var generation = 0
    /// The latest request to start a session. One still waiting for a permission is dropped when this moves on.
    private var attempt = 0
    /// The latest model check. Editing the key or model voids an older one, even if the old text comes back.
    private var visionCheck = 0
    /// In-flight Check Model task, cancelled when a new check starts or model settings change.
    private var visionTask: Task<CoordinateSpace, Error>?
    /// The latest press of Talk, on or off. Whatever an older one still delivers is dropped.
    private var talkRequest = 0
    private var live: LiveRun?
    private var handsFreeVoice: VoiceActivity = .idle
    private var heldVoice: VoiceActivity = .idle
    /// The permission the last try to start Execute stopped at.
    private var missingForExecute: Permission?
    /// Asked for since launch and still off. macOS shows its question only once.
    @Published private var refused: Set<Permission> = []
    private let backend: Backend
    private var speechChanges: AnyCancellable?
    /// The status capsule, so a session's model can ask it to move out of the way.
    weak var capsule: LiveCapsule?

    /// Creating the model never asks for a permission, reads the Keychain or opens a connection; `loadSavedKey` reads it.
    init(backend: Backend) {
        self.backend = backend
        draft = ProviderDraft(provider: backend.savedProvider, model: backend.savedModel, claudeModel: backend.savedClaudeModel,
                              effort: backend.savedEffort, localPort: backend.savedLocalPort, localModel: backend.savedLocalModel,
                              chatGPTModel: backend.savedChatGPT?.model)
        talkKey = backend.talkKey
        talkKeySetting = TalkKeySetting(backend.talkKey)
        isRecording = backend.recordsSessions
        recording.isOn = isRecording
        speechChanges = backend.speech.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        backend.speech.onChange = { [weak self] in self?.speechChanged() }
    }

    // MARK: Speech

    var speech: SpeechSetup { backend.speech }
    /// Whisper on this Mac turns speech into words. Always on a ChatGPT plan, otherwise the user's choice.
    var usesWhisper: Bool { draft.provider == .chatGPT || speech.settings.source == .whisper }

    /// A session keeps the ears it started with.
    private func speechChanged() {
        guard mode == .live else { return }
        endSession()
        notice = "The speech settings changed, so the session ended. Choose Start Now to go on."
    }

    /// The keys saved after an earlier Check Model, once at launch: the one of the chosen provider and, for voice, the
    /// OpenAI key. Never touches the Keychain when Local is selected. A key typed since then wins.
    func loadSavedKey() {
        if draft.provider == .chatGPT { return restoreChatGPT() }
        guard draft.provider != .local else { return }
        var loaded = draft
        if loaded.key.isEmpty, let saved = backend.savedKey(for: .openAI) { loaded.key = saved }
        if loaded.provider == .anthropic, loaded.claudeKey.isEmpty, let saved = backend.savedKey(for: .anthropic) { loaded.claudeKey = saved }
        if loaded != draft { draft = loaded }
    }

    // MARK: ChatGPT

    /// Takes up the sign-in kept in the Keychain. A model that passed its check with this account need not be checked again.
    private func restoreChatGPT() {
        Task {
            if !isObservingChatGPT {
                isObservingChatGPT = true
                await backend.chatGPT.observe { [weak self] _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshChatGPT() } }
                }
            }
            take(await backend.chatGPT.status)
        }
    }

    /// Asks for what is true now, so two changes that come close together end with the later one.
    private func refreshChatGPT() { Task { take(await backend.chatGPT.status) } }

    private func take(_ status: ChatGPTStatus) {
        chatGPT = status
        let account = status.account.flatMap { $0.canUsePlan ? $0.id : nil }
        guard account != draft.account else {
            if account != nil, chatGPTModels.isEmpty, modelsProblem == nil { loadChatGPTModels() }
            return
        }
        modelsTask?.cancel()
        (chatGPTModels, modelsProblem, loadingModels) = ([], nil, false)
        // Another account has models of its own.
        if let kept = backend.savedChatGPT, account != nil, kept.account != account {
            backend.savedChatGPT = nil
            var next = draft
            (next.account, next.chatGPTModel) = (account, nil)
            draft = next
        } else { draft.account = account }
        if account != nil { loadChatGPTModels() }
    }

    /// OpenAI ties a registration to one account and workspace. Any other one has to register anew.
    var canRegisterAnew: Bool {
        guard signingIn, !registersAnew else { return false }
        if case .signedOut(remembered: nil) = chatGPT { return false }
        return true
    }

    /// `another`: an account or workspace that has not been used here before. It also takes over from a sign-in under way.
    func signIn(another: Bool = false) {
        if another { cancelSignIn() }
        guard !signingIn else { return }
        registersAnew = another
        (signingIn, signInProblem) = (true, nil)
        let accounts = backend.chatGPT, isFirst = backend.savedChatGPT == nil
        signInTask = Task { [weak self] in
            var problem: String?
            do {
                let account = try await accounts.signIn(another: another) { url in await MainActor.run { self?.backend.open(url) ?? false } }
                if isFirst, account.canUsePlan { self?.showsPlanWelcome = true }
            } catch ChatGPTSignInError.cancelled {} catch is CancellationError {} catch { problem = Self.describe(error) + "." }
            guard let self, !Task.isCancelled else { return }
            (self.signingIn, self.signInProblem, self.signInTask) = (false, problem, nil)
            self.take(await accounts.status)
            self.backend.comeForward()
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        (signInTask, signingIn) = (nil, false)
    }

    /// Nothing that belongs to the account goes on: the session ends before the tokens are gone.
    func signOut() {
        cancelSignIn()
        signInProblem = nil
        if draft.provider == .chatGPT, mode == .live { endSession() }
        let accounts = backend.chatGPT
        Task {
            let told = await accounts.signOut()
            take(await accounts.status)
            if !told {
                signInProblem = "Signed out on this Mac, but ChatGPT could not be told. You can also disconnect Cue in the settings of ChatGPT."
            }
        }
    }

    /// Asks which models the account can use. Runs none of them.
    func loadChatGPTModels() {
        guard let account = draft.account else { return }
        modelsTask?.cancel()
        (loadingModels, modelsProblem) = (true, nil)
        let backend = backend
        modelsTask = Task { [weak self] in
            let result: Result<[ChatGPTModel], Error>
            do { result = .success(try await backend.chatGPTModels()) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled, self.draft.account == account else { return }
            self.loadingModels = false
            switch result {
            case .success(let models):
                self.chatGPTModels = models
                if models.isEmpty { self.modelsProblem = "This ChatGPT account has no model that Cue can use." }
                // The one kept is gone, or there was none.
                if !models.contains(where: { $0.id == self.draft.chatGPTModel?.id }) { self.draft.chatGPTModel = ChatGPTModel.preferred(models) }
            case .failure(let error):
                self.modelsProblem = (ProviderError.from(error)).hint
            }
        }
    }

    var environment: [String: String] { backend.environment }
    var supportsVoice: Bool { usesWhisper ? speech.isInstalled : draft.supportsVoice(environment: backend.environment) }
    /// Why there is no voice, when there is none.
    var voiceNotice: String { usesWhisper ? Self.whisperNotice : draft.provider == .local ? Self.localVoiceNotice : Self.claudeVoiceNotice }
    var hasLive: Bool { live != nil }
    var canTakeTask: Bool { hasLive }
    /// A session that still works is ended first, so its start is never pressed twice by accident.
    var canStart: Bool { vision == .passed && (draft.provider != .local || detectedLocalCoordinates != nil) && !starting && !canTakeTask }
    var hasRequiredAccess: Bool { Permission.required.allSatisfy { permissions[$0] == true } }
    /// The user is busy with Cue, by task or by voice, so nothing may take the keyboard.
    var isBusy: Bool { hud.isActive || talking || talkPending || holding }
    /// Also a paused task can be dropped for good.
    var canStop: Bool { hud.isActive || hud.phase == .paused }
    var canContinue: Bool { canTakeTask && hud.isResumable }

    // MARK: Permissions and model check

    @discardableResult
    func check(_ permission: Permission, request: Bool) async -> Bool {
        let granted = await backend.check(permission, request: request)
        permissions[permission] = granted
        if granted { refused.remove(permission) } else if request || backend.isRefused(permission) { refused.insert(permission) }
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
            notice = "\(missing.title) is on. Choose Start Now when you are ready."
        }
    }

    func openSettings(for permission: Permission) {
        backend.openSettings(for: permission)
    }

    /// A session keeps the provider, key, model, port, and effort it started with, so changing any ends it.
    private func draftChanged(from old: ProviderDraft) {
        if draft.chatGPTModel != old.chatGPTModel, let account = draft.account, let model = draft.chatGPTModel, backend.savedChatGPT?.model.id != model.id {
            backend.savedChatGPT = ChatGPTChoice(account: account, model: model, isChecked: false)
        }
        // The ChatGPT sign-in is nothing to a session with another provider.
        var same = draft
        (same.account, same.chatGPTModel) = (old.account, old.chatGPTModel)
        if draft.provider != .chatGPT, same == old { return }
        if draft.provider != old.provider { backend.savedProvider = draft.provider.rawValue }
        if draft.claudeModel != old.claudeModel { backend.savedClaudeModel = draft.claudeModel.id }
        if draft.model != old.model || draft.effort != old.effort {
            (backend.savedModel, backend.savedEffort) = (draft.model, draft.effort.rawValue)
        }
        if draft.localPort != old.localPort { backend.savedLocalPort = draft.localPort }
        if draft.localModel != old.localModel { backend.savedLocalModel = draft.localModel }
        if draft.provider != old.provider || draft.localPort != old.localPort || draft.localModel != old.localModel {
            detectedLocalCoordinates = nil
            backend.savedLocalCoordinates = nil
        }
        visionCheck += 1
        attempt += 1
        // The check does not use the effort, so its result still counts and is not paid for twice. One under way is dropped.
        let effortOnly = draft.provider != .local && draft.provider == old.provider
            && draft.key == old.key && draft.claudeKey == old.claudeKey && draft.model == old.model
            && draft.claudeModel == old.claudeModel && draft.account == old.account && draft.chatGPTModel?.id == old.chatGPTModel?.id
        if !effortOnly || vision == .checking {
            visionTask?.cancel()
            visionTask = nil
            vision = isKnownToWork ? .passed : .unchecked
        }
        if mode == .live {
            endSession()
            notice = draft.provider == .chatGPT && draft.account != old.account ? "Your ChatGPT sign-in changed, so the session ended."
                : (effortOnly ? "The reasoning effort changed" : "The model settings changed") + ", so the session ended. "
                + (vision == .passed ? "Choose Start Now to go on." : "Press Check Model, then Start Now.")
        }
        if old.provider != draft.provider { loadSavedKey() }
    }

    /// The chosen model has already passed Check Model with this ChatGPT account, so the plan is not used to find out again.
    private var isKnownToWork: Bool {
        guard draft.provider == .chatGPT, let kept = backend.savedChatGPT, kept.isChecked else { return false }
        return kept.account == draft.account && kept.model.id == draft.chatGPTModel?.id
    }

    /// Changing the effort would throw away a check or a start that is under way, which may have cost money already.
    var canChangeEffort: Bool { vision != .checking && !starting }

    func verifyModel() async {
        visionTask?.cancel()
        visionTask = nil
        visionCheck += 1
        let check = visionCheck
        let current = generation
        switch draft.config(environment: backend.environment) {
        case .failure(let problem):
            if draft.provider == .local {
                detectedLocalCoordinates = nil
                backend.savedLocalCoordinates = nil
            }
            vision = .failed(problem.message)
        case .success(let config):
            if config.provider.isLocal { detectedLocalCoordinates = nil }
            vision = .checking
            let backend = self.backend
            let task = Task { try await backend.checkVision(config) }
            visionTask = task
            let outcome: Vision
            let detected: CoordinateSpace?
            do {
                let coordinates = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                outcome = .passed
                detected = config.provider.isLocal ? coordinates : nil
            } catch {
                outcome = .failed("\(Self.describe(error)).")
                detected = nil
            }
            guard check == visionCheck else { return }
            visionTask = nil
            vision = outcome
            if draft.provider == .chatGPT, let account = draft.account, let model = draft.chatGPTModel {
                backend.savedChatGPT = ChatGPTChoice(account: account, model: model, isChecked: outcome == .passed)
            }
            if outcome == .passed {
                if let detected {
                    detectedLocalCoordinates = detected
                    backend.savedLocalCoordinates = detected.rawValue
                }
                // Only a pasted key that works is kept; one from the launch environment stays there.
                if let owner = draft.keyOwner {
                    let typed = draft.chosenKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !typed.isEmpty, typed == config.apiKey { backend.saveKey(typed, for: owner) }
                }
                if config.provider.supportsWarmUp, current == generation { backend.prime(config) }
            } else {
                if config.provider.isLocal {
                    detectedLocalCoordinates = nil
                    backend.savedLocalCoordinates = nil
                }
                if mode == .live {
                    endSession()
                    notice = "The model check failed, so Execute ended."
                }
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
        guard case .success = draft.config(environment: backend.environment) else {
            notice = "Connect a model first."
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
        guard visionPassed(),
              case .success(let config) = draft.config(environment: backend.environment,
                                                       localCoordinates: detectedLocalCoordinates ?? .standard) else {
            return false
        }
        let current = beginGeneration(.live)
        starting = true
        let callbacks = LiveCallbacks(
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(event, generation: current) } }
            },
            onCaptureStopped: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.captureStopped(generation: current) } }
            },
            onTalkKey: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.talkKey(event, generation: current) } }
            },
            onAudioLevel: { [weak self] level in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receiveAudioLevel(level, generation: current) } }
            })
        do {
            let run = try await backend.makeLive(LiveRequest(
                config: config, voiceKey: draft.voiceKey(environment: backend.environment), recording: recording, talkKey: talkKeySetting,
                capsule: capsule, speech: usesWhisper ? speech.local() : nil,
                tokens: config.provider.usesPlan ? backend.chatGPT : nil), callbacks: callbacks)
            guard current == generation else {
                await run.shutdown()
                return false
            }
            live = run
            starting = false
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
        if vision == .passed, draft.provider != .local || detectedLocalCoordinates != nil { return true }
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
        (holding, unheard) = (false, false)
        (handsFreeVoice, heldVoice, voiceActivity) = (.idle, .idle, .idle)
        audioLevel = 0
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
        (recording.isOn, backend.recordsSessions) = (isRecording, isRecording)
    }

    // MARK: Tasks

    nonisolated static let captureNotice = "Screen capture stopped. Choose Start Now to go on."
    nonisolated static let localVoiceNotice = "Voice is not available with a local model. You can still type."
    nonisolated static let whisperNotice = "Download the speech model under Speech in Settings to talk. You can still type."
    nonisolated static let voiceOffHint = "Voice is off with this model. You can still type."
    nonisolated static let claudeVoiceNotice = "Voice uses OpenAI. Add an OpenAI key under OpenAI in Settings to talk. You can still type."

    static func executeNeeds(_ permission: Permission) -> String {
        "Execute needs \(permission.title). Allow Cue in System Settings > Privacy & Security, then choose Start Now again."
    }

    /// The user is about to type or say a task.
    func primeForTask() {
        live?.openConnection()
        guard hasLive, vision == .passed,
              case .success(let config) = draft.config(environment: backend.environment),
              config.provider.supportsWarmUp else { return }
        backend.prime(config)
    }

    func submitTask(_ raw: String, sentAt: Double = nowMs()) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        unheard = false
        guard let live, mode == .live else {
            notice = "Choose Start Now in Settings first."
            return
        }
        live.submit(text, sentAt: sentAt)
    }

    /// Ends the task. The microphone and the session have their own buttons.
    func stop() {
        // Also drops a start that is still waiting for a permission.
        attempt += 1
        unheard = false
        // A session that is still opening would otherwise run after the user said stop.
        guard !starting else { return endSession() }
        guard live != nil else { return }
        live?.stop()
        hud.stoppedByUser()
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
            notice = "Choose Start Now in Settings first. Talk needs a running session."
            return
        }
        guard supportsVoice else {
            notice = voiceNotice
            return
        }
        guard let key = usesWhisper ? "" : draft.voiceKey(environment: backend.environment) else {
            notice = "Talk sends audio to api.openai.com and needs OPENAI_API_KEY. You can still type."
            return
        }
        let session = attempt
        talkRequest += 1
        let request = talkRequest
        talkPending = true
        var microphone = await check(.microphone, request: false)
        // A second press or the end of the session while macOS was asking keeps the microphone closed.
        guard request == talkRequest else { return }
        if !microphone {
            microphone = await check(.microphone, request: true)
            guard request == talkRequest else { return }
        }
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
        handsFreeVoice = .idle
        syncVoiceActivity()
        guard talking else { return }
        talking = false
        if !holding { audioLevel = 0 }
        hud.voice(listening: false)
    }

    private func syncVoiceActivity() {
        let next: VoiceActivity
        if handsFreeVoice == .speaking || heldVoice == .speaking {
            next = .speaking
        } else if handsFreeVoice == .transcribing || heldVoice == .transcribing {
            next = .transcribing
        } else {
            next = .idle
        }
        if voiceActivity != next { voiceActivity = next }
    }

    // MARK: Talk key

    private func talkKey(_ event: TalkKeyEvent, generation: Int) {
        guard generation == self.generation, hasLive else { return }
        switch event {
        case .voice(let status): held(status)
        case .toggleHandsFree: Task { await toggleTalk() }
        case .needsMicrophone: Task { await askForMicrophone(generation: generation) }
        case .unavailable: notice = voiceNotice
        case .failed(let error): notice = "The microphone could not start: \(Self.describe(error)). You can still type."
        }
    }

    private func held(_ status: VoiceStatus) {
        if status == .unheard {
            unheard = true
            return
        }
        let wasHolding = holding
        let wasHeard = heldVoice != .idle
        holding = status == .speaking
        switch status {
        case .speaking: heldVoice = .speaking
        case .transcribing: heldVoice = .transcribing
        case .listening, .off, .failed: heldVoice = .idle
        case .unheard: break
        }
        syncVoiceActivity()
        if holding {
            // Whatever kept the microphone closed before is over.
            (unheard, notice) = (false, nil)
            refused.remove(.microphone)
            // The question macOS may still show is answered: the microphone works.
            if talkPending { voidTalk() }
            if !hud.isActive { primeForTask() }
            hud.voice(listening: true)
        } else {
            if wasHolding, !talking { audioLevel = 0 }
            // Listening lasts while the words are still being transcribed; a covered card comes back once the voice is over.
            if wasHeard, heldVoice == .idle { hud.voice(listening: false) }
        }
        if status == .failed { notice = "Voice stopped. Hold \(talkKey.name) to try again, or type." }
    }

    /// Shares the pending state of `toggleTalk`, so there is one question at a time and a press of Talk or the end of the
    /// session takes it back.
    private func askForMicrophone(generation: Int) async {
        // The session may have ended between the hold and this.
        guard generation == self.generation, hasLive, !talking, !talkPending else { return }
        talkRequest += 1
        let request = talkRequest
        talkPending = true
        let granted = await check(.microphone, request: true)
        guard request == talkRequest else { return }
        talkPending = false
        // A hold that already has the microphone needs no advice.
        guard !holding else { return }
        notice = granted ? "Microphone access is on. Hold \(talkKey.name) and speak."
            : "Microphone access is off. You can still type a task."
    }

    /// What went wrong with the last hold. How to talk is on the microphone button.
    var talkHint: String? { unheard && !talking ? "No words heard. Try again." : nil }

    /// The only way a saved key is removed.
    func forgetKey() {
        guard let owner = draft.keyOwner else { return }
        draft.chosenKey = ""
        backend.deleteKey(for: owner)
    }

    // MARK: Callbacks

    func receive(_ event: LabEvent, generation: Int) {
        guard generation == self.generation else { return }
        hud.apply(event)
        // Taking over or stopping a task leaves the microphone as it is. Without the monitor no words can act any more.
        if event.reason == .listeningLost, talking { closeTalk() }
    }

    func receiveAudioLevel(_ level: Double, generation: Int) {
        guard generation == self.generation else { return }
        guard talking || holding else {
            if audioLevel != 0 { audioLevel = 0 }
            return
        }
        audioLevel = level.isFinite ? min(max(level, 0), 1) : 0
    }

    private func voice(_ status: VoiceStatus, request: Int) {
        guard request == talkRequest else { return }
        switch status {
        case .listening:
            handsFreeVoice = .idle
            syncVoiceActivity()
            // It follows sound without words too, so a card that sound covered comes back.
            hud.voiceWaiting()
        case .speaking:
            handsFreeVoice = .speaking
            syncVoiceActivity()
            hud.voice(listening: true)
        case .transcribing:
            handsFreeVoice = .transcribing
            syncVoiceActivity()
        case .off:
            talking = false
            handsFreeVoice = .idle
            syncVoiceActivity()
            if !holding { audioLevel = 0 }
            hud.voice(listening: false)
        case .failed:
            talking = false
            handsFreeVoice = .idle
            syncVoiceActivity()
            if !holding { audioLevel = 0 }
            hud.voice(listening: false)
            notice = "Voice stopped. You can type instead."
        case .unheard: break
        }
    }

    func dismissNotice() { notice = nil }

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
