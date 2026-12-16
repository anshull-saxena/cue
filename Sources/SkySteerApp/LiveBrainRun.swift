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

    /// Off while voice is being closed: nothing said then can act any more.
    func setHearing(_ on: Bool) {
        lock.withLock {
            hearing = on
            prepared = nil
            sentences = [:]
        }
    }

    var lastStop: Rejection { lock.withLock { stopReason } }
    func note(_ reason: Rejection) { lock.withLock { stopReason = reason } }

    // MARK: Takeover

    /// Speech that could not be understood. Typed words or a stop since then have already replaced it.
    func stop(_ reason: String, ticket: Int?) {
        if let ticket, gate.isDiscarded(ticket) { return }
        stop(reason)
    }

    /// Takeover, lost monitoring and failed speech all stop the task. While nothing runs there is nothing to take over,
    /// and the user's own clicks must not swallow the words they are saying.
    func stop(_ reason: String) {
        let rejection = Rejection(rawValue: reason) ?? .speechLost
        if rejection.isTakeover, !gate.isWorking { return }
        let ticket = gate.advance(stop: true)
        lock.withLock {
            prepared = nil
            stopReason = rejection
        }
        main { $0.stopTask(rejection, advance: false, ticket: ticket) }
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
            guard hearing, let ticket, let next = gate.advance(from: ticket) else { return nil }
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
        enum Action { case ignore, dropped, same(Int), earlier(Int, Int), words(Int, Int) }
        let action: Action = lock.withLock {
            guard hearing, let ticket else { return .ignore }
            let sentence = sentences[ticket] ?? ticket
            // The same words as the partial the plan already started on: nothing is redone.
            if gate.isCurrent(ticket), let earlier = prepared, earlier.ticket == ticket, Transcript.isSame(earlier.text, text) {
                prepared = nil
                return .same(ticket)
            }
            if let next = gate.advance(from: ticket) {
                prepared = nil
                return .words(sentence, next)
            }
            // Stopped since: gone. Otherwise the user is already saying the next sentence, and both count.
            return gate.wasStopped(since: ticket) ? .dropped : .earlier(sentence, ticket)
        }
        switch action {
        case .ignore: return false
        case .dropped:
            let reason = lastStop
            main { $0.reportDropped(reason) }
            return false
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

    typealias MakeVoice = @MainActor (any SpeechTarget, String, @escaping @Sendable (VoiceStatus) -> Void) -> VoiceInput

    static func make(config: ProviderConfig, callbacks: LiveCallbacks) async throws -> LiveBrainRun {
        guard let key = config.apiKey, !key.isEmpty else { throw Rejection.unavailable }
        let screen = LiveScreen(onFailure: callbacks.onCaptureStopped)
        do { try await screen.start() } catch {
            await screen.stop()
            throw error
        }
        let sink = EventSink()
        let brain = LiveBrain(options: LiveOptions(config: config), key: key, frames: screen, desktop: SystemDesktop(),
                              sink: sink, log: try? LiveRunLog(), onEvent: callbacks.onEvent,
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
        Task {
            let ready = await focus.value
            let sent = Sent(at: sentAt, waitMs: nowMs() - sentAt, focusReady: ready)
            guard !closed else { return brain.logDropped(sent, .cancelled) }
            guard let next = brain.gate.advance(from: ticket) else {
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
    func continueTask() { if !closed { brain.continueTask() } }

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
        let wasOpen = voice != nil
        closeVoice()
        if wasOpen, brain.isAwaitingSpeech { end(.speechLost) }
    }

    /// Nothing said counts from here on; the microphone itself closes right after.
    private func closeVoice() {
        voiceRequest += 1
        bridge.setHearing(false)
        guard let input = voice else { return }
        voice = nil
        let earlier = closing
        closing = Task {
            await earlier?.value
            await input.abort()
        }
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
