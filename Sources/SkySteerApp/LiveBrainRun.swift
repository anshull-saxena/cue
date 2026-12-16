import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// Connects the takeover monitor and voice input to the live brain. Both call in from their own threads,
/// so every call first advances the brain's gate under its lock, which voids older posts at once, and then
/// hands the rest to the brain on the main actor. Words are tied to the ticket taken here; when anything
/// newer has happened by the time they arrive, the brain drops them.
final class LiveBridge: TakeoverTarget, SpeechTarget, @unchecked Sendable {
    let gate: LiveGate
    private let lock = NSLock()
    private var hearing = true
    private var prepared: (ticket: Int, text: String)?
    /// Which sentence a ticket belongs to, named by the ticket the sentence began with.
    private var sentences: [Int: Int] = [:]
    private var stopReason = Rejection.cancelled
    private let main: @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void

    init(gate: LiveGate, main: @escaping @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void) {
        self.gate = gate
        self.main = main
    }

    /// Off while voice is being closed: nothing said then can act any more. True when a plan has started on a sentence
    /// whose end has not come, also when the brain has not heard of it yet.
    @discardableResult
    func setHearing(_ on: Bool) -> Bool {
        lock.withLock {
            defer { hearing = on }
            let isWaiting = prepared.map { gate.isCurrent($0.ticket) } ?? false
            prepared = nil
            sentences = [:]
            return isWaiting
        }
    }

    var lastStop: Rejection { lock.withLock { stopReason } }
    func note(_ reason: Rejection) { lock.withLock { stopReason = reason } }

    // MARK: Takeover

    /// Speech that could not be understood. Typed words, Continue or a stop since then have already replaced it, and a
    /// microphone that has been closed has nothing more to say.
    func stop(_ reason: String, ticket: Int?) {
        halt(.speechLost) { hearing ? ticket.flatMap(gate.stop(losing:)) : nil }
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
            (prepared, stopReason) = (nil, reason)
            return next
        }
        if let stopped { main { $0.stopTask(reason, advance: false, ticket: stopped) } }
    }

    // MARK: Speech

    var speechTicket: Int { gate.ticket }

    func holdForSpeech(ticket: Int?) -> Int? {
        let next: Int? = lock.withLock {
            guard hearing else { return nil }
            guard let ticket else {
                let next = gate.advance(held: true)
                sentences = sentences.filter { $0.key > next - 100 }
                sentences[next] = next
                prepared = nil
                return next
            }
            guard let next = gate.advance(from: ticket, held: true) else { return nil }
            sentences[next] = sentences[ticket] ?? ticket
            prepared = nil
            return next
        }
        guard let next else { return nil }
        main { $0.holdForSpeech(ticket: next) }
        return next
    }

    /// A steady partial at a pause. The plan may start on it; its final confirms or corrects it.
    func prepare(_ text: String, ticket: Int?) -> Int? {
        let started: (ticket: Int, sentence: Int)? = lock.withLock {
            guard hearing, let ticket, let next = gate.advance(from: ticket, accept: true) else { return nil }
            let sentence = sentences[ticket] ?? ticket
            sentences[next] = sentence
            prepared = (next, text)
            return (next, sentence)
        }
        guard let started else { return nil }
        main { $0.hear(text: text, utterance: started.sentence, final: false, ticket: started.ticket) }
        return started.ticket
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
        enum Action { case ignore, same(Int), earlier(Int, Int), words(Int, Int) }
        let action: Action = lock.withLock {
            guard hearing, let ticket else { return .ignore }
            let sentence = sentences[ticket] ?? ticket
            // The same words as the partial the plan already started on: nothing is redone.
            if gate.isCurrent(ticket), let earlier = prepared, earlier.ticket == ticket, Transcript.isSame(earlier.text, text) {
                prepared = nil
                return .same(ticket)
            }
            if let next = gate.advance(from: ticket, accept: true) {
                prepared = nil
                return .words(sentence, next)
            }
            // Stopped or replaced since: gone, and the user has been told then. Otherwise the user is already saying the
            // next sentence, and both count.
            return gate.isDiscarded(ticket) ? .ignore : .earlier(sentence, ticket)
        }
        switch action {
        case .ignore: return false
        case .same(let ticket): main { $0.confirmSpeech(ticket: ticket) }
        case .earlier(let sentence, let ticket): main { $0.hearEarlier(text: text, utterance: sentence, ticket: ticket) }
        case .words(let sentence, let next): main { $0.hear(text: text, utterance: sentence, final: true, ticket: next) }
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
    private var voice: VoiceInput?
    /// The latest start or close of voice. A start that finds a newer one gives up.
    private var voiceRequest = 0
    /// Closes every microphone taken away so far, in order.
    private var closing: Task<Void, Never>?
    private var closed = false
    /// Typed words that are still waiting for the keyboard to be back with the user's app.
    private var sending = 0

    typealias MakeVoice = @MainActor (any SpeechTarget, String, @escaping @Sendable (VoiceStatus) -> Void) -> VoiceInput

    static func make(config: ProviderConfig, callbacks: LiveCallbacks) async throws -> LiveBrainRun {
        guard let key = config.apiKey, !key.isEmpty else { throw Rejection.unavailable }
        let gate = LiveGate()
        let screen = Self.screen(closing: gate, onFailure: callbacks.onCaptureStopped)
        do { try await screen.start() } catch {
            await screen.stop()
            throw error
        }
        let sink = EventSink()
        let brain = LiveBrain(options: LiveOptions(config: config), key: key, frames: screen, desktop: SystemDesktop(),
                              sink: sink, gate: gate, log: try? LiveRunLog(), onEvent: callbacks.onEvent,
                              connect: { try ResponsesSocket(apiKey: key) })
        let box = WeakBrain(brain)
        let bridge = LiveBridge(gate: brain.gate) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let brain = box.brain { work(brain) } } }
        }
        // No real input until the takeover monitor is listening and has seen the user.
        let takeover = Takeover()
        do { try takeover.start(target: bridge, sink: sink) } catch {
            await screen.stop()
            throw error
        }
        brain.start()
        WarmUp.run(config) { brain.prime() }
        return LiveBrainRun(brain: brain, bridge: bridge, screen: screen, takeover: takeover)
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
    init(brain: LiveBrain, bridge: LiveBridge, screen: LiveScreen, takeover: Takeover?,
         makeVoice: @escaping MakeVoice = { VoiceInput(target: $0, apiKey: $1, onStatus: $2) }) {
        (self.brain, self.bridge, self.screen, self.takeover) = (brain, bridge, screen, takeover)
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
                else { brain.hearEarlier(text: text, utterance: ticket, ticket: ticket, sent: sent) }
                return
            }
            brain.hear(text: text, utterance: nil, final: true, ticket: next, sent: sent)
        }
    }

    func stop() { end(.cancelled) }
    func pauseForTyping() { if brain.isTaskOpen { end(.typing) } }
    /// Words just sent go on with the paused task themselves.
    func continueTask() { if !closed, sending == 0 { brain.continueTask() } }

    private func end(_ reason: Rejection) {
        bridge.note(reason)
        brain.stopTask(reason)
    }

    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        stopVoice()
        let request = voiceRequest
        // The old microphone is closed before the new one opens, and before anything said counts again.
        await closing?.value
        guard request == voiceRequest, !closed else { throw CancellationError() }
        bridge.setHearing(true)
        let input = makeVoice(bridge, apiKey, onStatus)
        voice = input
        do { try await input.start(continuous: true) } catch {
            if voice === input { closeVoice() }
            throw error
        }
        guard voice === input else {
            // Closed while it was opening; the close may have come before there was anything to close.
            await input.abort()
            throw CancellationError()
        }
    }

    /// Closing the microphone in the middle of a sentence loses its end, which may have been a correction,
    /// so the task it would have changed waits until the user goes on.
    func stopVoice() {
        let wasOpen = voice != nil, isWaiting = closeVoice()
        if wasOpen, isWaiting || brain.isAwaitingSpeech { end(.speechLost) }
    }

    /// Nothing said counts from here on; the microphone itself closes right after. True when a plan still waits for the
    /// end of its sentence.
    @discardableResult
    private func closeVoice() -> Bool {
        voiceRequest += 1
        let isWaiting = bridge.setHearing(false)
        guard let input = voice else { return isWaiting }
        voice = nil
        let earlier = closing
        closing = Task {
            await earlier?.value
            await input.abort()
        }
        return isWaiting
    }

    func shutdown() async {
        guard !closed else { return }
        closed = true
        brain.shutdown()
        takeover?.stop()
        stopVoice()
        await closing?.value
        await screen.stop()
    }
}
