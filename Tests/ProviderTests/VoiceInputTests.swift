import Foundation
import XCTest
@testable import Providers
import SkySteerCore

final class VoiceInputTests: XCTestCase {
    private var socket: FakeSocket!
    private var audio: FakeAudio!
    private var target: RecordingTarget!
    private var clock: ManualClock!
    private var statuses: Recorder<VoiceStatus>!
    private var events: Recorder<VoiceEvent>!

    override func setUp() { resetFakes() }

    private func resetFakes() {
        socket = FakeSocket()
        audio = FakeAudio()
        target = RecordingTarget()
        clock = ManualClock()
        statuses = Recorder()
        events = Recorder()
    }

    /// Ticks are driven by hand so every test is deterministic.
    private func makeVoice(_ configure: (inout VoiceOptions) -> Void = { _ in }) -> VoiceInput {
        var options = VoiceOptions()
        options.tick = 3600
        options.readyTimeout = 3600
        configure(&options)
        let (socket, clock, statuses, events) = (self.socket!, self.clock!, self.statuses!, self.events!)
        return VoiceInput(target: target, options: options, audio: audio, connect: { socket },
                          clock: { clock.now }, onStatus: { statuses.add($0) }, onEvent: { events.add($0) })
    }

    private func tick(_ voice: VoiceInput) async { await voice.currentEngine?.tick() }

    private func speak(_ seconds: Double = 0.3) { audio.feed(loud: true, seconds: seconds) }
    private func pause() { audio.feed(loud: false, seconds: 0.5) }

    private var submits: [RecordingTarget.Call] { target.calls.filter { if case .submit = $0 { return true } else { return false } } }

    func testSessionUpdateOmitsLanguageAndUsesClientCommits() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        await waitUntil { !self.socket.sent.isEmpty }
        let raw = socket.sent[0]
        XCTAssertFalse(raw.contains("\"languages\""))
        XCTAssertFalse(raw.contains("\"language\""))
        let update = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(update["type"] as? String, "session.update")
        let session = update["session"] as? [String: Any]
        XCTAssertEqual(session?["type"] as? String, "transcription")
        let input = (session?["audio"] as? [String: Any])?["input"] as? [String: Any]
        let transcription = input?["transcription"] as? [String: Any]
        XCTAssertEqual(transcription?["model"] as? String, "gpt-live-transcribe")
        XCTAssertNil(transcription?["languages"])
        XCTAssertNil(transcription?["language"])
        XCTAssertNil(transcription?["prompt"])
        XCTAssertEqual(transcription?["delay"] as? String, "low")
        XCTAssertTrue(input?["turn_detection"] is NSNull)
        XCTAssertEqual((input?["format"] as? [String: Any])?["rate"] as? Int, 24_000)
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    func testStablePausePreparesThenFinalCarriesThePreparedTicket() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        await waitUntil { self.events.all.contains(.connected) }
        speak()
        await waitUntil { self.target.calls.first == .hold }
        let held = target.speechTicket
        socket.push(Server.delta("i1", "Open the "))
        socket.push(Server.delta("i1", "report"))
        await waitUntil { self.events.all.contains(.partial("Open the report")) }
        clock.advance(1)
        await tick(voice)
        XCTAssertFalse(target.calls.contains { if case .prepare = $0 { return true } else { return false } },
                       "no execution while the user is still speaking")
        pause()
        await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
        await waitUntil { self.target.calls.count >= 2 }
        XCTAssertEqual(target.calls[1], .prepare("Open the report", ticket: held))
        let prepared = target.speechTicket
        socket.push(Server.committed("i1"))
        socket.push(Server.completed("i1", "Open the report."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open the report.", stillSpeaking: false, ticket: prepared)])
        XCTAssertTrue(events.all.contains(.final("Open the report.", accepted: true)))
        XCTAssertEqual(statuses.all, [.listening, .speaking, .transcribing, .listening])
        let types = socket.sentTypes
        XCTAssertEqual(types.first, "session.update")
        XCTAssertEqual(types.last, "input_audio_buffer.commit")
        XCTAssertTrue(types.dropFirst().dropLast().allSatisfy { $0 == "input_audio_buffer.append" })
        await voice.abort()
    }

    func testPartialThatArrivesAfterThePauseIsPreparedOnceStable() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak()
        pause()
        await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
        socket.push(Server.committed("i1"))
        socket.push(Server.delta("i1", "scroll down"))
        await waitUntil { self.events.all.contains(.partial("scroll down")) }
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold], "not stable yet")
        clock.advance(0.3)
        await tick(voice)
        await tick(voice)
        XCTAssertEqual(target.calls.filter { if case .prepare = $0 { return true } else { return false } }.count, 1)
        await voice.abort()
    }

    func testCancelLikeUtterancesHoldAtSpeechStartAndSubmitUnchanged() async throws {
        for phrase in ["Stop", "取消", "Para", "Cancela"] {
            resetFakes()
            let voice = makeVoice()
            try await voice.start(continuous: true)
            socket.push(Server.updated)
            await waitUntil { self.events.all.contains(.connected) }
            speak()
            await waitUntil { self.target.calls == [.hold] }
            socket.push(Server.delta("i1", phrase))
            await waitUntil { self.events.all.contains(.partial(phrase)) }
            clock.advance(0.1)
            pause()
            await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
            await waitUntil { self.prepares == [phrase] }
            let prepared = target.speechTicket
            socket.push(Server.committed("i1"))
            socket.push(Server.completed("i1", phrase))
            await waitUntil { self.submits.count == 1 }
            XCTAssertEqual(submits, [.submit(phrase, stillSpeaking: false, ticket: prepared)], phrase)
            XCTAssertFalse(target.calls.contains(.stop), phrase)
            await voice.abort()
        }
    }

    func testParaContinuingToFullSentenceArrivesWhole() async throws {
        let voice = makeVoice()
        try await prepareAtShortPause(voice, "Para")
        let firstPreparedTicket = target.speechTicket
        audio.feed(loud: true, seconds: 0.05)
        await waitUntil { self.target.calls.last == .hold }
        XCTAssertGreaterThan(target.speechTicket, firstPreparedTicket)
        socket.push(Server.delta("i1", " Juan escribe hola"))
        await waitUntil { self.events.all.contains(.partial("Para Juan escribe hola")) }
        clock.advance(0.1)
        pause()
        await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
        await waitUntil { self.prepares == ["Para", "Para Juan escribe hola"] }
        let finalTicket = target.speechTicket
        socket.push(Server.committed("i1"))
        socket.push(Server.completed("i1", "Para Juan escribe hola"))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Para Juan escribe hola", stillSpeaking: false, ticket: finalTicket)])
        XCTAssertFalse(target.calls.contains(.stop))
        await voice.abort()
    }

    func testMultilingualFinalsReachSubmitByteForByte() async throws {
        let samples = [
            "打开报告，导出第3页。",
            "打開檔案，然後 save 3 次！",
            "¿Listo para enviar el informe a José?",
            "¡Abre el archivo café_2026!",
            "Open 预算表 2026（终版）.",
        ]
        for expected in samples {
            resetFakes()
            let voice = makeVoice { $0.prepareAtPause = false }
            try await voice.start(continuous: true)
            socket.push(Server.updated)
            speak(); pause()
            await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
            socket.push(Server.committed("m1"))
            socket.push(Server.completed("m1", expected))
            await waitUntil { self.submits.count == 1 }
            guard case .submit(let actual, stillSpeaking: false, ticket: _) = submits[0] else {
                return XCTFail("expected submit for \(expected)")
            }
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(Data(actual.utf8), Data(expected.utf8))
            await voice.abort()
        }
    }

    func testFinalsAreDeliveredInSpokenOrderWhateverTheArrivalOrder() async throws {
        let voice = makeVoice { $0.prepareAtPause = false }
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak(); pause()
        speak(); pause()
        await waitUntil { self.socket.sentTypes.filter { $0 == "input_audio_buffer.commit" }.count == 2 }
        socket.push(Server.committed("a"))
        socket.push(Server.committed("b"))
        socket.push(Server.completed("b", "Then save it."))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(submits, [], "a newer sentence waits for the older one")
        socket.push(Server.completed("a", "Open the report."))
        await waitUntil { self.submits.count == 2 }
        XCTAssertEqual(submits.map { if case .submit(let t, _, _) = $0 { return t } else { return "" } },
                       ["Open the report.", "Then save it."])
        socket.push(Server.completed("a", "Duplicate late final."))
        await waitUntil { self.events.all.contains(.droppedLate) }
        XCTAssertEqual(submits.count, 2)
        await voice.abort()
    }

    func testNothingArrivesAfterAbort() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak(); pause()
        await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
        await voice.abort()
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(statuses.all.last, .off)
        let sentBefore = socket.sent.count
        socket.push(Server.committed("i1"))
        socket.push(Server.completed("i1", "Delete everything."))
        speak()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(submits, [])
        XCTAssertEqual(socket.sent.count, sentBefore)
        XCTAssertEqual(target.calls, [.hold])
    }

    func testDroppedConnectionStopsAHeldSessionAndFails() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak()
        await waitUntil { self.target.calls == [.hold] }
        socket.drop()
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertTrue(events.all.contains(.failed(.streamEnded)))
        XCTAssertTrue(socket.closed)
    }

    func testRefusedHintsAreDroppedOnceThenErrorsFail() async throws {
        let voice = makeVoice { $0.prompt = "macOS" }
        try await voice.start(continuous: true)
        await waitUntil { self.socket.sentTypes == ["session.update"] }
        let first = socket.sent[0]
        XCTAssertFalse(first.contains("\"languages\""))
        XCTAssertFalse(first.contains("\"language\""))
        XCTAssertTrue(first.contains("\"delay\":\"low\""))
        XCTAssertTrue(first.contains("\"prompt\":\"macOS\""))
        socket.push(Server.error("unknown_parameter"))
        await waitUntil { self.socket.sentTypes.filter { $0 == "session.update" }.count == 2 }
        let retry = socket.sent.last ?? ""
        XCTAssertTrue(retry.contains("\"model\":\"gpt-live-transcribe\""))
        XCTAssertFalse(retry.contains("\"languages\""))
        XCTAssertFalse(retry.contains("\"language\""))
        XCTAssertFalse(retry.contains("delay"))
        XCTAssertFalse(retry.contains("prompt"))
        socket.push(Server.error("unknown_parameter"))
        await waitUntil { self.statuses.all.last == .failed }
    }

    func testPushToTalkHoldsAtOnceAndClosesAfterTheLastFinal() async throws {
        let voice = makeVoice { $0.prepareAtPause = false }
        try await voice.start(continuous: false)
        XCTAssertEqual(target.calls, [.hold], "held before any network round trip")
        speak(0.4)
        socket.push(Server.updated)
        await waitUntil { self.socket.sentTypes.filter { $0 == "input_audio_buffer.append" }.count >= 8 }
        await voice.finishSpeaking()
        XCTAssertGreaterThan(audio.stops, 0, "the microphone is released on finish")
        await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Export the report instead."))
        await waitUntil { self.statuses.all.last == .off }
        XCTAssertEqual(submits, [.submit("Export the report instead.", stillSpeaking: false, ticket: 2)])
        XCTAssertTrue(socket.closed)
    }

    func testAudioBeforeTheServiceIsReadyIsSentInOrder() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        speak(); pause()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        socket.push(Server.updated)
        await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
        let types = socket.sentTypes
        XCTAssertGreaterThan(types.filter { $0 == "input_audio_buffer.append" }.count, 5)
        XCTAssertEqual(types.filter { $0 == "input_audio_buffer.commit" }.count, 1)
        await voice.abort()
    }

    func testSpeakingAgainIsABargeInWithAFreshHold() async throws {
        let voice = makeVoice { $0.prepareAtPause = false }
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak(); pause()
        socket.push(Server.committed("a"))
        socket.push(Server.completed("a", "Zoom in."))
        await waitUntil { self.submits.count == 1 }
        speak()
        await waitUntil { self.events.all.contains(.bargeIn) }
        XCTAssertEqual(target.calls.filter { $0 == .hold }.count, 2)
        await voice.abort()
    }

    func testMissingFinalTimesOutIntoAStop() async throws {
        let voice = makeVoice { $0.prepareAtPause = false }
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak(); pause()
        await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
        clock.advance(6)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertEqual(submits, [])
        await voice.abort()
    }

    // MARK: Short pauses and corrections

    private var prepares: [String] { target.calls.compactMap { if case .prepare(let text, _) = $0 { return text } else { return nil } } }

    /// Speech, a live partial, then 250 ms of quiet: long enough to prepare, too short to end the sentence.
    private func prepareAtShortPause(_ voice: VoiceInput, _ text: String) async throws {
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak()
        await waitUntil { self.target.calls == [.hold] }
        socket.push(Server.delta("i1", text))
        await waitUntil { self.events.all.contains(.partial(text)) }
        clock.advance(0.1)
        audio.feed(loud: false, seconds: 0.25)
        await waitUntil { self.prepares == [text] }
    }

    func testShortPausePreparesBeforeTheSentenceIsCommitted() async throws {
        let voice = makeVoice()
        try await prepareAtShortPause(voice, "Open the report")
        XCTAssertFalse(socket.sentTypes.contains("input_audio_buffer.commit"))
        audio.feed(loud: false, seconds: 0.05)
        await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
        XCTAssertEqual(prepares.count, 1)
        await voice.abort()
    }

    func testSpeakingOnWithinTheShortPauseHoldsAtOnce() async throws {
        let voice = makeVoice()
        try await prepareAtShortPause(voice, "Open the report")
        let ticket = target.speechTicket
        audio.feed(loud: true, seconds: 0.05)
        await waitUntil { self.target.calls.last == .hold }
        XCTAssertGreaterThan(target.speechTicket, ticket, "the prepared plan is void before any new transcript")
        XCTAssertFalse(socket.sentTypes.contains("input_audio_buffer.commit"), "still the same sentence")

        socket.push(Server.delta("i1", " from Friday"))
        await waitUntil { self.events.all.contains(.partial("Open the report from Friday")) }
        clock.advance(0.1)
        audio.feed(loud: false, seconds: 0.3)
        await waitUntil { self.prepares.count == 2 }
        XCTAssertEqual(prepares.last, "Open the report from Friday")
        let prepared = target.speechTicket
        socket.push(Server.committed("i1"))
        socket.push(Server.completed("i1", "Open the report from Friday."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open the report from Friday.", stillSpeaking: false, ticket: prepared)])
        await voice.abort()
    }

    func testNewWordsInTheTranscriptHoldAPreparedPlanAtOnce() async throws {
        let voice = makeVoice()
        try await prepareAtShortPause(voice, "Type ALPHA-4")
        socket.push(Server.delta("i1", "3"))
        await waitUntil { self.target.calls.last == .hold }
        await voice.abort()
    }

    func testClosingPunctuationDoesNotHoldAPreparedPlan() async throws {
        for (base, closing) in [("Open the report", "."), ("打开报告", "。")] {
            resetFakes()
            let voice = makeVoice()
            try await prepareAtShortPause(voice, base)
            socket.push(Server.delta("i1", closing))
            await waitUntil { self.events.all.contains(.partial(base + closing)) }
            XCTAssertEqual(target.calls.filter { $0 == .hold }.count, 1, base + closing)
            await voice.abort()
        }
    }

    func testStopByTheUserIsNotUndoneBySpeakingOn() async throws {
        let voice = makeVoice()
        try await prepareAtShortPause(voice, "Open the report")
        target.stop("takeover", ticket: nil)
        audio.feed(loud: true, seconds: 0.05)
        socket.push(Server.delta("i1", " now"))
        await waitUntil { self.events.all.contains(.partial("Open the report now")) }
        XCTAssertEqual(target.calls.last, .stop)
        await voice.abort()
    }

    func testPreparedPlanStopsWhenItsFinalIsEmptyFailedOrMissing() async throws {
        for ending in ["empty", "failed", "missing", "dropped"] {
            resetFakes()
            let voice = makeVoice()
            try await prepareAtShortPause(voice, "Open the report")
            audio.feed(loud: false, seconds: 0.05)
            await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
            switch ending {
            case "empty": socket.push(Server.completed("i1", " "))
            case "failed": socket.push(Server.failed("i1"))
            case "missing": clock.advance(6); await tick(voice)
            default: socket.drop()
            }
            await waitUntil { self.target.calls.last == .stop }
            XCTAssertEqual(submits, [], ending)
            await voice.abort()
        }
    }

    func testNoiseBeforeANewSentenceDoesNotStopThatSentence() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak(); pause()
        speak()
        await waitUntil { self.target.calls.filter { $0 == .hold }.count == 2 }
        socket.push(Server.committed("a"))
        socket.push(Server.completed("a", ""))
        await waitUntil { self.events.all.contains(.empty) }
        XCTAssertFalse(target.calls.contains(.stop))
        await voice.abort()
    }

    func testTranscriptComparisonKeepsDigitsSignsAndCase() {
        for (a, b) in [
            ("Open the report", "open  the report."),
            ("Open the report", "Open the report,"),
            ("Open the report", "Open the report…"),
            ("打开报告", "打开报告。"),
            ("打开报告", "打开报告，"),
            ("打开报告", "打开报告、"),
            ("打开报告", "打开报告……"),
            ("Abre el informe", "abre  el informe."),
            ("فتح التقرير", "فتح التقرير۔"),
            ("रिपोर्ट खोलो", "रिपोर्ट खोलो।"),
        ] {
            XCTAssertTrue(Transcript.isSame(a, b), "\(a) / \(b)")
        }
        for (a, b) in [
            ("¿Listo", "¿Listo?"),
            ("Listo", "Listo!"),
            ("打开报告", "打开报告？"),
            ("打开报告", "打开报告！"),
            ("فتح التقرير", "فتح التقرير؟"),
            ("café", "cafe"),
            ("Type ALPHA-42", "Type ALPHA-43"),
            ("Type 1.5", "Type 15"),
            ("Type -3", "Type 3"),
            ("Type 50%", "Type 50"),
            ("Type alpha", "Type Alpha"),
            ("Type a@b.com", "Type ab.com"),
            ("Scroll down", "Scroll down twice"),
            ("打开第3页", "打开第4页"),
        ] {
            XCTAssertFalse(Transcript.isSame(a, b), "\(a) / \(b)")
        }
    }

    func testEnergyVAD() {
        var vad = EnergyVAD()
        XCTAssertNil(vad.feed(pcm(loud: false, seconds: 0.5)))
        XCTAssertNil(vad.feed(pcm(loud: true, seconds: 0.05)))
        XCTAssertEqual(vad.feed(pcm(loud: true, seconds: 0.1)), .started)
        XCTAssertTrue(vad.speaking)
        XCTAssertNil(vad.feed(pcm(loud: false, seconds: 0.2)))
        XCTAssertEqual(vad.feed(pcm(loud: false, seconds: 0.3)), .paused)
        XCTAssertGreaterThan(EnergyVAD.rms(pcm(loud: true, seconds: 0.05)), 0.1)
        XCTAssertEqual(EnergyVAD.rms(pcm(loud: false, seconds: 0.05)), 0)
    }
}
