import Foundation
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// What the talk key means for the app.
enum TalkKeyEvent: Sendable {
    /// Of the microphone that is open while the key is held.
    case voice(VoiceStatus)
    case toggleHandsFree
    /// The user held the key, but macOS has not allowed the microphone.
    case needsMicrophone
    case failed(Error)
}

/// Speaks for the talk key: the microphone is open only while it is held. Works off the main thread, so that pressing
/// the key holds input and opens the microphone also while the main thread is busy.
final class HoldToTalk: @unchecked Sendable {
    private let input: VoiceInput
    private let mayListen: @Sendable () -> Bool
    private let log: LiveRunLog?
    private let notify: @Sendable (TalkKeyEvent) -> Void
    private let gestures = AsyncStream<(TalkGesture, Double)>.makeStream()
    private let lock = NSLock()
    /// The request that turned hands-free on. Its microphone hears everything, so the key opens no second one.
    private var handsFree: Int?
    private var worker: Task<Void, Never>?

    init(input: VoiceInput, mayListen: @escaping @Sendable () -> Bool, log: LiveRunLog?,
         notify: @escaping @Sendable (TalkKeyEvent) -> Void) {
        (self.input, self.mayListen, self.log, self.notify) = (input, mayListen, log, notify)
        let stream = gestures.stream
        worker = Task.detached { [weak self] in
            var isOpen = false
            for await (gesture, at) in stream {
                guard let self else { return }
                isOpen = await self.handle(gesture, at: at, isOpen: isOpen)
            }
        }
    }

    /// Called on the thread of the input monitor.
    func take(_ gesture: TalkGesture) { gestures.continuation.yield((gesture, nowMs())) }

    func handsFreeStarts(_ request: Int) { lock.withLock { handsFree = request } }
    /// Without a request, whichever it is.
    func handsFreeEnded(_ request: Int? = nil) {
        lock.withLock { if request == nil || request == handsFree { handsFree = nil } }
    }
    private var isHandsFree: Bool { lock.withLock { handsFree != nil } }

    /// Returns whether the microphone is open for the key.
    private func handle(_ gesture: TalkGesture, at time: Double, isOpen: Bool) async -> Bool {
        switch gesture {
        case .pressed:
            guard !isHandsFree, mayListen() else { return false }
            log?.write("talk_pressed", at: time)
            do { try await input.start(continuous: false) } catch {
                notify(.failed(error))
                return false
            }
            // Turned on while this microphone was opening.
            guard isHandsFree else { return true }
            await input.cancelSpeaking()
        case .released:
            if isOpen {
                log?.write("talk_released", at: time)
                await input.finishSpeaking()
            } else if !isHandsFree, !mayListen() {
                // Only a real hold asks: the key is also part of everyday shortcuts.
                notify(.needsMicrophone)
            }
        case .tapped, .doubleTapped, .cancelled:
            if isOpen {
                log?.write("talk_cancelled", at: time)
                await input.cancelSpeaking()
            }
            if gesture == .doubleTapped { notify(.toggleHandsFree) }
        }
        return false
    }

    func close() async {
        gestures.continuation.finish()
        worker?.cancel()
        await worker?.value
        await input.abort()
    }
}

/// The way of held speech to the brain. Closing hands-free closes only its own microphone's way.
final class HeldSpeech: SpeechTarget {
    private let bridge: LiveBridge
    private let log: LiveRunLog?
    init(bridge: LiveBridge, log: LiveRunLog?) { (self.bridge, self.log) = (bridge, log) }

    var speechTicket: Int { bridge.speechTicket }
    func holdForSpeech() -> Int? { bridge.holdForSpeech(byKey: true) }
    func stop(_ reason: String, ticket: Int?) { bridge.stop(reason, ticket: ticket, byKey: true) }
    func release(ticket: Int?) { bridge.release(ticket: ticket, byKey: true) }
    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
        log?.write("talk_final")
        return bridge.submit(text, ticket: ticket, byKey: true)
    }
}
