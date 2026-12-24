import AppKit
import LiveBrain
import MacDesktop
import Providers
import CueCore

/// Connects the takeover monitor and voice input to the live brain. Both call in from their own threads,
/// so every call first advances the brain's gate under its lock, which voids older posts at once, and then
/// hands the rest to the brain on the main actor. Words are tied to the ticket taken here; when anything
/// newer has happened by the time they arrive, the brain drops them.
final class LiveBridge: TakeoverTarget, SpeechTarget, @unchecked Sendable {
    let gate: LiveGate
    private let lock = NSLock()
    private var hearing = true
    private var stopReason = Rejection.cancelled
    private var onTalk: (@Sendable (TalkGesture) -> Void)?
    private let main: @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void

    /// Work goes on while the user speaks, and each part of what they say is done as soon as it is clear. Otherwise speech
    /// holds everything until the sentence is over.
    private let worksAlong: Bool

    init(gate: LiveGate, worksAlong: Bool = false, main: @escaping @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void) {
        self.worksAlong = worksAlong
        self.gate = gate
        self.main = main
    }

    /// Off once the session ends: nothing hands-free hears then can act any more. The talk key has its own microphone.
    func setHearing(_ on: Bool) {
        lock.withLock { hearing = on }
        // The end of a sentence cut off with the microphone never comes.
        if !on, worksAlong { main { $0.endTalk() } }
    }

    var lastStop: Rejection { lock.withLock { stopReason } }
    func note(_ reason: Rejection) { lock.withLock { stopReason = reason } }

    func setTalk(_ take: (@Sendable (TalkGesture) -> Void)?) { lock.withLock { onTalk = take } }
    func talk(_ gesture: TalkGesture) { lock.withLock { onTalk }?(gesture) }

    // MARK: Takeover

    /// Speech that could not be understood. Typed words, Continue or a stop since then have already replaced it, and a
    /// microphone that has been closed has nothing more to say.
    func stop(_ reason: String, ticket: Int?) { stop(reason, ticket: ticket, byKey: false) }
    func stop(_ reason: String, ticket: Int?, byKey: Bool) {
        halt(.speechLost) { byKey || hearing ? ticket.flatMap(gate.stop(losing:)) : nil }
    }

    /// Sound without words. What it held goes on, unless a stop, newer words or a closed microphone came first.
    func heardNothing(ticket: Int?) { heardNothing(ticket: ticket, byKey: false) }
    func heardNothing(ticket: Int?, byKey: Bool) {
        if worksAlong { _ = tell("", isOver: true, ticket: ticket, byKey: byKey); return }
        let released = lock.withLock { byKey || hearing ? ticket.flatMap(gate.release(holding:)) : nil }
        if let released { main { $0.resumeAfterNoise(ticket: released) } }
    }

    /// The user takes over, or the monitor is lost. While nothing is said or runs there is nothing to take over.
    func stop(_ reason: String) {
        let rejection = Rejection(rawValue: reason) ?? .cancelled
        halt(rejection) { rejection.isTakeover ? gate.takeOver(escape: rejection == .takeoverEscape) : gate.advance(stop: true) }
    }

    /// The gate decides and moves in one step of its own. This lock is always taken before the gate's, never inside it.
    private func halt(_ reason: Rejection, _ move: () -> Int?) {
        let stopped = lock.withLock { () -> Int? in
            guard let next = move() else { return nil }
            stopReason = reason
            return next
        }
        if let stopped { main { $0.stopTask(reason, advance: false, ticket: stopped) } }
    }

    // MARK: Speech

    var speechTicket: Int { gate.ticket }

    func holdForSpeech() -> Int? { holdForSpeech(byKey: false) }
    func holdForSpeech(byKey: Bool) -> Int? { worksAlong ? listen(byKey: byKey) : hold(byKey: byKey) { gate.advance(held: true) } }
    func holdAgain(ticket: Int?) -> Int? { holdAgain(ticket: ticket, byKey: false) }
    func holdAgain(ticket: Int?, byKey: Bool) -> Int? { worksAlong ? ticket : hold(byKey: byKey) { ticket.flatMap(gate.hold(again:)) } }

    private func hold(byKey: Bool, _ move: () -> Int?) -> Int? {
        let held = lock.withLock { () -> Int? in
            guard byKey || hearing, let next = move() else { return nil }
            return next
        }
        guard let next = held else { return nil }
        main { $0.holdForSpeech(ticket: next) }
        return next
    }

    /// The user speaks while the work goes on.
    private func listen(byKey: Bool) -> Int? {
        let ticket = lock.withLock { byKey || hearing ? gate.listen() : nil }
        if ticket != nil { main { $0.openConnection() } }
        return ticket
    }

    func hear(soFar text: String, ticket: Int?) { hear(soFar: text, ticket: ticket, byKey: false) }
    func hear(soFar text: String, ticket: Int?, byKey: Bool) {
        if worksAlong { tell(text, isOver: false, ticket: ticket, byKey: byKey) }
    }

    func hear(guess text: String, ticket: Int?) { hear(guess: text, ticket: ticket, byKey: false) }
    func hear(guess text: String, ticket: Int?, byKey: Bool) {
        guard worksAlong, let ticket, lock.withLock({ (byKey || hearing) && !gate.isDiscarded(ticket) }) else { return }
        main { $0.hear(guess: text, ticket: ticket) }
    }

    /// False when a stop or typed words have replaced what was said.
    @discardableResult
    private func tell(_ text: String, isOver: Bool, ticket: Int?, byKey: Bool) -> Bool {
        let counts = lock.withLock { () -> Bool in
            if isOver { gate.endListening() }
            return (byKey || hearing) && ticket.map { !gate.isDiscarded($0) } ?? false
        }
        guard counts, let ticket else { return false }
        main { $0.hear(soFar: text, isOver: isOver, ticket: ticket) }
        return true
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool { submit(text, ticket: ticket, byKey: false) }
    func submit(_ text: String, ticket: Int?, byKey: Bool) -> Bool {
        if worksAlong { return tell(text, isOver: true, ticket: ticket, byKey: byKey) }
        enum Action { case ignore, earlier(Int), words(Int) }
        let action: Action = lock.withLock {
            guard byKey || hearing, let ticket else { return .ignore }
            if let next = gate.advance(from: ticket, accept: true) { return .words(next) }
            // Stopped or replaced since: gone, and the user has been told then. Otherwise the user is already saying the
            // next sentence, and both count.
            return gate.isDiscarded(ticket) ? .ignore : .earlier(ticket)
        }
        switch action {
        case .ignore: return false
        case .earlier(let ticket): main { $0.hearEarlier(text: text, ticket: ticket) }
        case .words(let next): main { $0.hear(text: text, ticket: next) }
        }
        return true
    }
}

/// A live session: local screen capture, the live brain, the takeover monitor and real input.
@MainActor final class LiveBrainRun: LiveRun {
    private let brain: LiveBrain
    private let bridge: LiveBridge
    private let screen: LiveScreen
    private let takeover: Takeover?
    private let makeVoice: MakeVoice
    private let supportsVoice: Bool
    /// Hands-free.
    private var voice: VoiceInput?
    private var hold: HoldToTalk?
    /// The latest start or close of voice. A start that finds a newer one gives up.
    private var voiceRequest = 0
    /// Hands-free turned off, with sentences still on their way. Kept until it is over, so they arrive.
    private var finishing: [VoiceInput] = []
    /// Closes every microphone taken away so far, in order, and waits for what they still deliver.
    private var closing: Task<Void, Never>?
    private var closed = false
    /// Typed words that are still waiting for the keyboard to be back with the user's app.
    private var sending = 0

    /// In English, for the model: what is set for speech, or else what the Mac is set to.
    private static func languages(_ codes: [String]) -> [String] {
        let codes = codes.isEmpty ? Locale.preferredLanguages.prefix(2).map { String($0.prefix { $0 != "-" }) } : codes
        return codes.compactMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) }
    }

    /// The words the model has taught outlast a session.
    private static let memory = PhraseMemory()

    typealias MakeVoice = @MainActor (any SpeechTarget, String, @escaping @Sendable (VoiceStatus) -> Void) -> VoiceInput

    static func make(config: ProviderConfig, voiceKey: String?, recording: RecordingSwitch = RecordingSwitch(),
                     talkKey: TalkKeySetting = TalkKeySetting(), capsule: LiveCapsule? = nil,
                     speech: LocalSpeech? = nil, tokens: (any AccessTokenSource)? = nil,
                     callbacks: LiveCallbacks) async throws -> LiveBrainRun {
        let key = config.apiKey ?? ""
        if config.provider.requiresKey, key.isEmpty { throw Rejection.unavailable }
        if config.provider.usesPlan, tokens == nil { throw ProviderError.signInRequired }
        let gate = LiveGate()
        let screen = Self.screen(closing: gate, onFailure: callbacks.onCaptureStopped)
        // Loading the speech model and starting to capture take longest, and neither needs the other.
        if let engine = speech?.engine, Permissions.mayUseMicrophone {
            Task.detached {
                await engine.retain()
                try? await engine.prepare()
                await engine.release()
            }
        }
        let sink = EventSink(), log = try? LiveRunLog()
        let recorder = SessionRecorder(toggle: recording, trace: log?.path, build: BuildInfo.revision, model: config.model)
        let connect: (@Sendable () throws -> any ResponsesChannel)?
        // A plan's requests are refused there every time, and each session paid for finding that out again.
        if config.provider.usesWebSocket, !config.provider.usesPlan {
            connect = { try ResponsesSocket(apiKey: key) }
        } else {
            connect = nil
        }
        let brain = LiveBrain(options: LiveOptions(config: config), key: key, frames: screen, desktop: SystemDesktop(capsule: capsule),
                              sink: sink, gate: gate, log: log, onEvent: callbacks.onEvent,
                              connect: connect, recorder: recorder, tokens: tokens, memory: memory, teaches: true, languages: languages(speech?.options.request.languages ?? []))
        LiveBrain.getReadyToMark()
        // Sends nothing. It only shakes hands with the provider meanwhile.
        brain.openConnection()
        do { try await screen.start() } catch {
            brain.shutdown()
            await screen.stop()
            throw error
        }
        let box = WeakBrain(brain)
        let bridge = LiveBridge(gate: brain.gate, worksAlong: speech != nil) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let brain = box.brain { work(brain) } } }
        }
        // No real input until the takeover monitor is listening and has seen the user.
        let takeover = Takeover()
        do { try takeover.start(target: bridge, sink: sink, talkKey: talkKey) } catch {
            brain.shutdown()
            await screen.stop()
            throw error
        }
        brain.start()
        if config.provider.supportsWarmUp {
            WarmUp.run(config) { brain.prime() }
        }
        let onLevel = callbacks.onAudioLevel
        let supportsVoice = speech != nil || config.provider.supportsVoice && voiceKey != nil
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: screen, takeover: takeover,
                               supportsVoice: supportsVoice) { target, key, status in
            if let speech {
                var along = speech.options
                along.tellsAlong = true
                return VoiceInput(target: target, engine: speech.engine, speech: along, options: SpeechHints.options(),
                                  audio: Microphone(device: speech.microphone), onStatus: status, onLevel: onLevel)
            }
            return VoiceInput(target: target, apiKey: key, options: SpeechHints.options(), onStatus: status, onLevel: onLevel)
        }
        if supportsVoice {
            run.listenToTalkKey(apiKey: voiceKey ?? "", log: log, mayListen: { Permissions.mayUseMicrophone }, notify: callbacks.onTalkKey)
        } else {
            // Without Whisper or an OpenAI key transcription is never opened; notify only on a real hold release or double tap.
            let notify = callbacks.onTalkKey
            bridge.setTalk { gesture in
                if gesture == .released || gesture == .doubleTapped { notify(.unavailable) }
            }
        }
        return run
    }

    /// Connects to the transcription service at once if the microphone is allowed, but opens none before the key is held.
    func listenToTalkKey(apiKey: String, log: LiveRunLog?, mayListen: @escaping @Sendable () -> Bool,
                         notify: @escaping @Sendable (TalkKeyEvent) -> Void) {
        let speech = HeldSpeech(bridge: bridge, log: log)
        let input = makeVoice(speech, apiKey) { notify(.voice($0)) }
        let hold = HoldToTalk(input: input, speech: speech, mayListen: mayListen, log: log, notify: notify)
        self.hold = hold
        bridge.setTalk { [weak hold] in hold?.take($0) }
    }

    /// A lost capture ends all input on its own thread, before the app hears of it.
    static func screen(closing gate: LiveGate, onFailure: @escaping @Sendable () -> Void) -> LiveScreen {
        LiveScreen {
            gate.close()
            onFailure()
        }
    }

    private final class WeakBrain: @unchecked Sendable {
        weak var brain: LiveBrain?
        init(_ brain: LiveBrain) { self.brain = brain }
    }

    /// Tests pass a voice without a microphone or network.
    init(brain: LiveBrain, bridge: LiveBridge, screen: LiveScreen, takeover: Takeover?, supportsVoice: Bool = true,
         makeVoice: @escaping MakeVoice = { VoiceInput(target: $0, apiKey: $1, onStatus: $2) }) {
        (self.brain, self.bridge, self.screen, self.takeover, self.supportsVoice) = (brain, bridge, screen, takeover, supportsVoice)
        self.makeVoice = makeVoice
    }

    func submit(_ text: String, sentAt: Double = nowMs()) {
        guard !closed else { return }
        // Talk stays as the user left it. What was said before is void by its ticket, also when its end arrives later.
        // Old actions stop here, and a stop or takeover from now on also drops these words.
        let ticket = brain.holdForTyping()
        // The first look has to see the app the user means, with the keyboard back in it.
        let start = nowMs()
        let focus = Task { await brain.waitForFocus(sentAt: start, ticket: ticket) }
        sending += 1
        Task {
            let ready = await focus.value
            sending -= 1
            let sent = Sent(at: sentAt, waitMs: nowMs() - sentAt, focusReady: ready)
            guard !closed else { return brain.logDropped(sent, .cancelled) }
            guard let next = brain.gate.advance(from: ticket, accept: true) else {
                // Newer typed words speak for themselves; a stop has to be shown.
                if brain.gate.wasStopped(since: ticket) { brain.reportDropped(bridge.lastStop, sent: sent) }
                // The user pressed Talk right after Send and is already speaking: both count.
                else { brain.hearEarlier(text: text, ticket: ticket, sent: sent) }
                return
            }
            brain.hear(text: text, ticket: next, sent: sent)
        }
    }

    func stop() { end(.cancelled) }
    func openConnection() { if !closed { brain.openConnection() } }
    func pauseForTyping() { if brain.isTaskOpen { end(.typing) } }
    /// Words just sent go on with the paused task themselves.
    func continueTask() { if !closed, sending == 0 { brain.continueTask() } }

    private func end(_ reason: Rejection) {
        bridge.note(reason)
        brain.stopTask(reason)
    }

    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        guard supportsVoice else { throw ProviderError.invalidConfig("Voice is not available with this model.") }
        stopVoice()
        let request = voiceRequest, hold = hold
        // Every older microphone is closed before the new one opens, and before anything said counts again.
        await hold?.handOver(to: request)
        await closing?.value
        guard request == voiceRequest, !closed else {
            // The close may have come before the key was handed over.
            hold?.handsFreeEnded(request)
            throw CancellationError()
        }
        bridge.setHearing(true)
        let input = makeVoice(bridge, apiKey) { [weak self] status in
            if status == .failed {
                hold?.handsFreeEnded(request)
                // It is over, so a later start or close must not take it for a microphone in the middle of a sentence.
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.voiceRequest == request { self?.voice = nil } } }
            }
            onStatus(status)
        }
        voice = input
        do { try await input.start(continuous: true) } catch {
            if voice === input { closeVoice() }
            throw error
        }
        guard request == voiceRequest else {
            // Closed while it was opening; the close may have come before there was anything to close.
            await input.abort()
            throw CancellationError()
        }
    }

    /// Turning hands-free off closes its microphone at once. A sentence said before, also one still being said then, is
    /// delivered as usual, so the task it changes does not wait for it in vain; nothing said afterwards is heard.
    func stopVoice() { closeVoice(finishing: true) }

    /// `finishing: false`: nothing said counts from here on, and every microphone closes right after, also one that
    /// is still delivering.
    private func closeVoice(finishing: Bool = false) {
        let request = voiceRequest, hold = hold
        voiceRequest += 1
        if !finishing {
            bridge.setHearing(false)
            for input in self.finishing { Task { await input.abort() } }
        }
        guard let input = voice else { return hold?.handsFreeEnded(request) ?? () }
        voice = nil
        if finishing { self.finishing.append(input) }
        let earlier = closing
        closing = Task {
            await earlier?.value
            if finishing { await input.finishSpeaking() } else { await input.abort() }
            // The key may have the microphone back before the last transcript is in.
            hold?.handsFreeEnded(request)
            await input.untilOver()
            self.finishing.removeAll { $0 === input }
        }
    }

    func shutdown() async {
        guard !closed else { return }
        closed = true
        brain.shutdown()
        takeover?.stop()
        closeVoice()
        bridge.setTalk(nil)
        await hold?.close()
        await closing?.value
        await screen.stop()
    }
}
