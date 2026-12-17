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
    private var levels: Recorder<Double>!

    override func setUp() { resetFakes() }

    private func resetFakes() {
        socket = FakeSocket()
        audio = FakeAudio()
        target = RecordingTarget()
        clock = ManualClock()
        statuses = Recorder()
        events = Recorder()
        levels = Recorder()
    }

    /// Ticks are driven by hand so every test is deterministic.
    private func makeVoice(_ configure: (inout VoiceOptions) -> Void = { _ in }) -> VoiceInput {
        var options = VoiceOptions()
        options.tick = 3600
        options.readyTimeout = 3600
        configure(&options)
        let (socket, clock, statuses, events, levels) = (self.socket!, self.clock!, self.statuses!, self.events!, self.levels!)
        return VoiceInput(target: target, options: options, audio: audio, connect: { socket },
                          clock: { clock.now }, onStatus: { statuses.add($0) }, onEvent: { events.add($0) },
                          onLevel: { levels.add($0) })
    }

    private func tick(_ voice: VoiceInput) async { await voice.currentEngine?.tick() }

    private func speak(_ seconds: Double = 0.3) { audio.feed(loud: true, seconds: seconds) }
    /// Quiet for long enough to end a hands-free sentence.
    private func pause() { audio.feed(loud: false, seconds: VoiceOptions().pauseAfter + 0.2) }

    private var submits: [RecordingTarget.Call] { target.calls.filter { if case .submit = $0 { return true } else { return false } } }

    func testSessionUpdateOmitsHintsByDefaultAndUsesClientCommits() async throws {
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
        XCTAssertNil(transcription?["keywords"])
        XCTAssertEqual(transcription?["delay"] as? String, "low")
        XCTAssertTrue(input?["turn_detection"] is NSNull)
        XCTAssertEqual((input?["format"] as? [String: Any])?["rate"] as? Int, 24_000)
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    func testLanguagesAndKeywordsGoWithTheSessionUntilTheServerRefusesThem() async throws {
        let voice = makeVoice {
            $0.languages = ["en", "zh"]
            $0.keywords = { ["Notes", "a<b", "two\nlines", "", "微信"] }
        }
        try await voice.start(continuous: true)
        await waitUntil { self.socket.sent.count == 1 }
        XCTAssertEqual(try transcription(socket.sent[0])["languages"] as? [String], ["en", "zh"])
        XCTAssertEqual(try transcription(socket.sent[0])["keywords"] as? [String], ["Notes", "微信"])
        // Said before the service has accepted anything.
        speak()
        pause()
        await waitUntil { self.statuses.all.last == .transcribing }
        XCTAssertEqual(socket.sent.count, 1, "the sound waits")
        socket.push(Server.error("invalid_value"))
        await waitUntil { self.socket.sent.count == 2 }
        XCTAssertEqual(try transcription(socket.sent[1]).keys.sorted(), ["model"])
        XCTAssertFalse(socket.closed)

        socket.push(Server.updated)
        await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
        XCTAssertTrue(socket.sentTypes.dropFirst(2).dropLast().contains("input_audio_buffer.append"))
        socket.push(Server.committed("i1"))
        socket.push(Server.completed("i1", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertTrue(events.all.contains(.final("Open Notes.", accepted: true)))
        await voice.abort()
    }

    private func transcription(_ raw: String) throws -> [String: Any] {
        let update = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let input = ((update?["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any]
        return try XCTUnwrap(input?["transcription"] as? [String: Any])
    }

    /// A pause inside a sentence, a partial that stands still, the commit: none of it is handed on before the final.
    func testOnlyTheFinalIsHandedOnWithTheTicketOfItsHold() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        await waitUntil { self.events.all.contains(.connected) }
        speak()
        await waitUntil { self.target.calls == [.hold] }
        let held = target.speechTicket
        socket.push(Server.delta("i1", "Open the report"))
        await waitUntil { self.events.all.contains(.partial("Open the report")) }
        clock.advance(1)
        audio.feed(loud: false, seconds: 0.25)
        await tick(voice)
        speak()
        socket.push(Server.delta("i1", " folder"))
        await waitUntil { self.events.all.contains(.partial("Open the report folder")) }
        pause()
        await waitUntil { self.socket.sentTypes.contains("input_audio_buffer.commit") }
        clock.advance(1)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold], "held from the first sound, and nothing to plan on yet")
        socket.push(Server.committed("i1"))
        socket.push(Server.completed("i1", "Open the report folder."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(target.calls, [.hold, .submit("Open the report folder.", stillSpeaking: false, ticket: held)])
        XCTAssertTrue(events.all.contains(.final("Open the report folder.", accepted: true)))
        XCTAssertEqual(statuses.all, [.listening, .speaking, .transcribing, .listening])
        let types = socket.sentTypes
        XCTAssertEqual(types.first, "session.update")
        XCTAssertEqual(types.last, "input_audio_buffer.commit")
        XCTAssertTrue(types.dropFirst().dropLast().allSatisfy { $0 == "input_audio_buffer.append" })
        await voice.abort()
    }

    func testAShortPauseStaysInOneHandsFreeSentence() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        await waitUntil { self.events.all.contains(.connected) }
        speak(0.3)
        audio.feed(loud: false, seconds: 0.5)
        speak(0.3)
        audio.feed(loud: false, seconds: 0.65)
        // All 35 pieces of sound are out, and a commit for the first pause would have gone out among them.
        await waitUntil { self.count(self.append) == 35 }
        XCTAssertEqual(count(commit), 0)
        audio.feed(loud: false, seconds: 0.05)
        await waitUntil { self.count(self.commit) == 1 }
        XCTAssertEqual(socket.sentTypes.last, commit)
        XCTAssertEqual(count(append), 36)
        XCTAssertEqual(target.calls, [.hold], "one sentence, held once")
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
            XCTAssertEqual(target.calls, [.hold], phrase)
            let held = target.speechTicket
            socket.push(Server.committed("i1"))
            socket.push(Server.completed("i1", phrase))
            await waitUntil { self.submits.count == 1 }
            XCTAssertEqual(submits, [.submit(phrase, stillSpeaking: false, ticket: held)], phrase)
            XCTAssertFalse(target.calls.contains(.stop), phrase)
            await voice.abort()
        }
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
            let voice = makeVoice()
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
        let voice = makeVoice()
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

    // MARK: Push to talk

    private func count(_ type: String) -> Int { socket.sentTypes.filter { $0 == type }.count }
    private let append = "input_audio_buffer.append", commit = "input_audio_buffer.commit", clear = "input_audio_buffer.clear"

    /// Holds the key for `seconds`, and sees every piece of sound uploaded.
    private func hold(_ voice: VoiceInput, _ seconds: Double = 0.4) async throws {
        let before = count(append)
        try await voice.start(continuous: false)
        clock.advance(seconds)
        speak(seconds)
        await waitUntil { self.count(self.append) == before + Int((seconds / 0.05).rounded()) }
    }

    /// Lets go. The pieces of sound that come in right after that still count.
    private func letGo(_ voice: VoiceInput) async {
        let commits = count(commit), before = count(append)
        await voice.finishSpeaking()
        speak(0.1)
        await waitUntil { self.count(self.append) == before + 2 }
        await tick(voice)
        XCTAssertEqual(count(commit), commits, "however much sound was waiting")
        clock.advance(0.16)
        await tick(voice)
        await waitUntil { self.count(self.commit) == commits + 1 }
    }

    func testPushToTalkKeepsItsConnectionButNotItsMicrophone() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: false)
        XCTAssertEqual(target.calls, [.hold], "held before any network round trip")
        clock.advance(0.4)
        speak(0.4)
        socket.push(Server.updated)
        await waitUntil { self.count(self.append) == 8 }
        await letGo(voice)
        XCTAssertEqual(count(append), 10, "the end of the last word")
        XCTAssertEqual(audio.stops, 1)
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Export the report."))
        await waitUntil { self.statuses.all.last == .listening }
        XCTAssertFalse(socket.closed)

        try await hold(voice)
        await letGo(voice)
        socket.push(Server.committed("p2"))
        socket.push(Server.completed("p2", "As a PDF."))
        await waitUntil { self.submits.count == 2 }
        XCTAssertEqual(target.calls, [.hold, .submit("Export the report.", stillSpeaking: false, ticket: 2),
                                      .hold, .submit("As a PDF.", stillSpeaking: false, ticket: 3)])
        XCTAssertEqual(count("session.update"), 1)
        XCTAssertEqual(audio.stops, 2)
        XCTAssertEqual(statuses.all, [.speaking, .transcribing, .listening, .speaking, .transcribing, .listening])
        await voice.abort()
    }

    func testAReleaseDoesNotWaitLongForTheLastSound() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await voice.finishSpeaking()
        await tick(voice)
        XCTAssertEqual(count(commit), 0)
        clock.advance(0.16)
        await tick(voice)
        await waitUntil { self.count(self.commit) == 1 }
        await voice.abort()
    }

    func testTheCommitDoesNotWaitForTheMicrophoneToClose() async throws {
        let voice = makeVoice(), socket = self.socket!, seen = Recorder<Bool>()
        socket.push(Server.updated)
        try await hold(voice)
        audio.onStop = {
            // As slow as it takes, the commit has to get out meanwhile.
            let limit = Date().addingTimeInterval(2)
            while !socket.sentTypes.contains("input_audio_buffer.commit"), Date() < limit { usleep(2000) }
            seen.add(socket.sentTypes.contains("input_audio_buffer.commit"))
        }
        await voice.finishSpeaking()
        clock.advance(0.16)
        await tick(voice)
        XCTAssertEqual(seen.all, [true])
        audio.onStop = nil
        await voice.abort()
    }

    func testATapUploadsNothingAndReleasesTheHold() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await voice.start(continuous: false)
        speak(0.1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        await voice.cancelSpeaking()
        speak()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        XCTAssertEqual(statuses.all, [.listening], "never shown as listening to speech, nor as unheard")
        XCTAssertEqual(audio.stops, 1)
        await voice.abort()
    }

    /// A shortcut is often held longer than a tap. Its sound never becomes part of the next sentence.
    func testACancelledHoldIsClearedAndItsLateFragmentsNameNothing() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await voice.cancelSpeaking()
        await waitUntil { self.socket.sentTypes.last == self.clear }
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        try await hold(voice)
        socket.push(Server.delta("dropped", "Copy"))
        await waitUntil { self.events.all.contains(.partial("Copy")) }
        await letGo(voice)
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 4)])
        XCTAssertEqual(count(commit), 1)
        await voice.abort()
    }

    /// The tap takes the hold over from the sentence before, so it must not end it before that sentence is delivered.
    func testATapWhileTheLastSentenceIsTranscribedWaitsForIt() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await letGo(voice)
        try await voice.start(continuous: false)
        await voice.cancelSpeaking()
        XCTAssertEqual(target.calls, [.hold, .hold])
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.target.calls.count == 4 }
        XCTAssertEqual(target.calls, [.hold, .hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2), .nothing(ticket: 3)])
        await voice.abort()
    }

    func testAHoldWithoutWordsSaysSoAndReleases() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.completed("p1", ""))
        await waitUntil { self.statuses.all.last == .listening }
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertEqual(statuses.all, [.speaking, .transcribing, .unheard, .listening])
        await voice.abort()
    }

    func testAConnectionLostBetweenPressesIsReplacedWithoutAWord() async throws {
        for idle in [false, true] {
            resetFakes()
            let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>()
            var options = VoiceOptions()
            options.tick = 3600
            if idle { options.silenceLimit = 0 }
            let (clock, statuses) = (self.clock!, self.statuses!)
            let voice = VoiceInput(target: target, options: options, audio: audio,
                                   connect: { opened.add(1); return sockets[opened.all.count - 1] },
                                   clock: { clock.now }, onStatus: { statuses.add($0) })
            try await voice.start(continuous: false)
            await voice.cancelSpeaking()
            if !idle {
                sockets[0].drop()
                await waitUntil { statuses.all.last == .off }
            }
            try await voice.start(continuous: false)
            XCTAssertTrue(sockets[0].closed)
            XCTAssertEqual(opened.all.count, 2)
            XCTAssertFalse(statuses.all.contains(.failed))
            XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2), .hold])
            sockets[1].drop()
            await waitUntil { statuses.all.last == .failed }
            XCTAssertEqual(target.calls.last, .stop, "while the key is down words may be lost")
            await voice.abort()
        }
    }

    // MARK: A connection kept ready

    /// The checks are driven by hand, apart from the first.
    private func makeKeptVoice(_ sockets: [FakeSocket], opened: Recorder<Int>,
                               _ configure: (inout VoiceOptions) -> Void = { _ in }) async -> VoiceInput {
        var options = VoiceOptions()
        (options.tick, options.readyTimeout, options.checkEvery, options.reopenAfter) = (3600, 5, 3600, 0)
        configure(&options)
        let (clock, statuses) = (self.clock!, self.statuses!)
        let voice = VoiceInput(target: target, options: options, audio: audio,
                               connect: { opened.add(1); return sockets[opened.all.count - 1] },
                               clock: { clock.now }, onStatus: { statuses.add($0) })
        socket = sockets[0]
        await voice.keepReady()
        await waitUntil { sockets[0].sentTypes == ["session.update"] }
        return voice
    }

    func testAKeptConnectionIsOpenBeforeTheFirstPressWithoutAMicrophone() async throws {
        let opened = Recorder<Int>(), voice = await makeKeptVoice([socket], opened: opened)
        audio.startError = ProviderError.invalidConfig("The microphone is not to be opened.")
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        await tick(voice)
        await voice.checkConnection()
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        XCTAssertTrue(target.calls.isEmpty && statuses.all.isEmpty, "nobody asked for it yet")

        audio.startError = nil
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(opened.all.count, 1)
        XCTAssertEqual(statuses.all, [.speaking, .transcribing, .listening])
        await voice.abort()
        XCTAssertTrue(socket.closed)
        await voice.checkConnection()
        XCTAssertEqual(opened.all.count, 1, "nothing is opened after the end")
    }

    /// It had nearly used up the time to connect when the key went down.
    func testAPressWhileTheKeptConnectionOpensKeepsItsSoundAndItsTime() async throws {
        let opened = Recorder<Int>(), voice = await makeKeptVoice([socket], opened: opened)
        clock.advance(4.9)
        try await voice.start(continuous: false)
        clock.advance(0.4)
        speak(0.4)
        await waitUntil { self.statuses.all == [.speaking] }
        await tick(voice)
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        socket.push(Server.updated)
        await waitUntil { self.count(self.append) == 8 }
        XCTAssertEqual(opened.all.count, 1)
        clock.advance(5)
        await tick(voice)
        XCTAssertFalse(statuses.all.contains(.failed))
        await voice.abort()
    }

    func testALostKeptConnectionIsReplacedButNotAllTheTime() async throws {
        for bounded in [false, true] {
            resetFakes()
            let sockets = [FakeSocket(), FakeSocket(), FakeSocket()], opened = Recorder<Int>()
            let voice = await makeKeptVoice(sockets, opened: opened) { if bounded { $0.reopenAfter = 3600 } }
            sockets[0].push(Server.updated)
            sockets[0].drop()
            await waitUntil { sockets[0].closed }
            await voice.checkConnection()
            XCTAssertEqual(opened.all.count, bounded ? 1 : 2)
            XCTAssertTrue(target.calls.isEmpty)
            XCTAssertFalse(statuses.all.contains(.failed))
            // With or without a new one, a press works.
            socket = sockets[1]
            socket.push(Server.updated)
            try await hold(voice)
            XCTAssertEqual(opened.all.count, 2)
            sockets[0].push(Server.completed("old", "Delete it."))
            await letGo(voice)
            socket.push(Server.committed("p1"))
            socket.push(Server.completed("p1", "Open Notes."))
            await waitUntil { self.submits.count == 1 }
            XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 2)])
            await voice.abort()
        }
    }

    func testASilentOrExpiringConnectionIsReplacedOnlyBetweenSentences() async throws {
        for expires in [false, true] {
            resetFakes()
            let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>()
            let voice = await makeKeptVoice(sockets, opened: opened) { if !expires { $0.silenceLimit = 0.3 } }
            sockets[0].push(Server.updated)
            try await hold(voice)
            if expires {
                sockets[0].push(#"{"type":"session.updated","session":{"expires_at":\#(Int(Date().timeIntervalSince1970) + 60)}}"#)
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            await voice.checkConnection()
            XCTAssertFalse(sockets[0].closed, "the key is down")
            await voice.cancelSpeaking()
            await voice.checkConnection()
            XCTAssertTrue(sockets[0].closed)
            XCTAssertEqual(opened.all.count, 2)
            XCTAssertFalse(statuses.all.contains(.failed))
            await voice.abort()
        }
    }

    func testAnAnsweredPingKeepsASilentConnection() async throws {
        let opened = Recorder<Int>(), voice = await makeKeptVoice([socket], opened: opened) { ($0.pingEvery, $0.silenceLimit) = (0, 0.5) }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        for _ in 0..<8 {
            await voice.checkConnection()
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(socket.pings, 8)
        XCTAssertFalse(socket.closed)
        XCTAssertEqual(opened.all.count, 1)
        await voice.abort()
    }

    func testChangedAppNamesGoOutBeforeTheSoundOfAHoldAndMayBeRefused() async throws {
        let names = Recorder<String>(), opened = Recorder<Int>()
        names.add("Notes")
        let voice = await makeKeptVoice([socket], opened: opened) { $0.keywords = { names.all } }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        names.add("Slack")
        try await voice.start(continuous: false)
        await voice.cancelSpeaking()
        XCTAssertEqual(count("session.update"), 1, "a tap sends nothing")
        try await hold(voice)
        XCTAssertEqual(socket.sentTypes.prefix(3), ["session.update", "session.update", append])
        XCTAssertEqual(try transcription(socket.sent[1])["keywords"] as? [String], ["Notes", "Slack"])
        socket.push(#"{"type":"error","error":{"code":"invalid_value","param":"session.audio.input.transcription.keywords"}}"#)
        await letGo(voice)
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Slack."))
        await waitUntil { self.submits.count == 1 }
        try await hold(voice)
        XCTAssertEqual(count("session.update"), 2, "unchanged names are not sent again")
        XCTAssertFalse(socket.closed)
        await voice.abort()
    }

    func testATimedOutHoldGivesItsConnectionUp() async throws {
        let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>(), (clock, statuses) = (self.clock!, self.statuses!)
        var options = VoiceOptions()
        options.tick = 3600
        let voice = VoiceInput(target: target, options: options, audio: audio,
                               connect: { opened.add(1); return sockets[opened.all.count - 1] },
                               clock: { clock.now }, onStatus: { statuses.add($0) })
        sockets.forEach { $0.push(Server.updated) }
        socket = sockets[0]
        try await hold(voice)
        await letGo(voice)
        clock.advance(6)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertEqual(statuses.all.last, .failed)
        XCTAssertTrue(sockets[0].closed)

        socket = sockets[1]
        try await hold(voice)
        sockets[0].push(Server.committed("old"))
        sockets[0].push(Server.completed("old", "Delete it."))
        await letGo(voice)
        socket.push(Server.committed("new"))
        socket.push(Server.completed("new", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 4)])
        await voice.abort()
    }

    func testAnEmptyCommitDoesNotBlameTheSentenceBeforeIt() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.committed("p1"))
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.error("input_audio_buffer_commit_empty"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.target.calls.count == 4 }
        XCTAssertEqual(target.calls, [.hold, .hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2), .nothing(ticket: 3)])
        await voice.abort()
    }

    /// Hands-free took the microphone while a sentence was transcribed, and the key is pressed again before it is back.
    func testARetiredConnectionLivesUntilItsLastSentenceIsSettled() async throws {
        for lost in [false, true] {
            resetFakes()
            let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>(), (clock, statuses) = (self.clock!, self.statuses!)
            var options = VoiceOptions()
            options.tick = 3600
            let voice = VoiceInput(target: target, options: options, audio: audio,
                                   connect: { opened.add(1); return sockets[opened.all.count - 1] },
                                   clock: { clock.now }, onStatus: { statuses.add($0) })
            sockets.forEach { $0.push(Server.updated) }
            socket = sockets[0]
            try await hold(voice)
            await letGo(voice)
            await voice.retire()
            weak var old = await voice.currentEngine
            XCTAssertFalse(sockets[0].closed)

            socket = sockets[1]
            try await hold(voice)
            XCTAssertEqual(audio.stops, 1)
            let running = await old?.tasks.count
            XCTAssertEqual(running, 3)
            if lost { sockets[0].drop() } else {
                sockets[0].push(Server.committed("p1"))
                sockets[0].push(Server.completed("p1", "Open Notes."))
            }
            await waitUntil { sockets[0].closed }
            let left = await old?.tasks.count ?? 0
            XCTAssertEqual(left, 0)
            XCTAssertEqual(audio.stops, 1, "the new microphone stays open")
            if lost {
                XCTAssertEqual(target.calls, [.hold, .hold, .stop])
                XCTAssertEqual(statuses.all.last, .failed)
            } else {
                XCTAssertEqual(target.calls, [.hold, .hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2)])
                XCTAssertEqual(statuses.all.last, .speaking, "what the old one says does not hide the new one")
                await letGo(voice)
                socket.push(Server.committed("p2"))
                socket.push(Server.completed("p2", "Then save."))
                await waitUntil { self.submits.count == 2 }
                XCTAssertEqual(submits.last, .submit("Then save.", stillSpeaking: false, ticket: 3))
            }
            await voice.abort()
        }
    }

    func testTheEndOfTheSessionAlsoClosesARetiredConnection() async throws {
        let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>(), clock = self.clock!
        let voice = VoiceInput(target: target, audio: audio, connect: { opened.add(1); return sockets[opened.all.count - 1] },
                               clock: { clock.now }, onStatus: { _ in })
        sockets.forEach { $0.push(Server.updated) }
        socket = sockets[0]
        try await hold(voice)
        await voice.finishSpeaking()
        clock.advance(0.16)
        await voice.retire()
        try await voice.start(continuous: false)
        XCTAssertFalse(sockets[0].closed)
        await voice.abort()
        XCTAssertTrue(sockets[0].closed && sockets[1].closed)
    }

    func testAMicrophoneThatCannotOpenReleasesTheHold() async throws {
        audio.startError = ProviderError.invalidConfig("No microphone.")
        let voice = makeVoice()
        do {
            try await voice.start(continuous: false)
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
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
        let voice = makeVoice()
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
        let voice = makeVoice()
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

    func testLostWordsStopWhatWasHeld() async throws {
        for ending in ["empty", "failed", "missing", "dropped"] {
            resetFakes()
            let voice = makeVoice()
            try await voice.start(continuous: true)
            socket.push(Server.updated)
            speak(); pause()
            socket.push(Server.delta("i1", "Open the report"))
            await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
            switch ending {
            case "empty": socket.push(Server.completed("i1", ""))
            case "failed": socket.push(Server.failed("i1"))
            case "missing": clock.advance(6); await tick(voice)
            default: socket.drop()
            }
            await waitUntil { self.target.calls.last == .stop }
            XCTAssertEqual(submits, [], ending)
            await voice.abort()
        }
    }

    func testSoundWithoutAnyWordsLetsGoInsteadOfStopping() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak(); pause()
        await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
        let held = target.speechTicket
        socket.push(Server.completed("i1", " "))
        await waitUntil { self.target.calls.count == 2 }
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: held)])
        XCTAssertEqual(submits, [])
        await voice.abort()
    }

    /// Music: loud all the time, so the sentence never ends by itself.
    func testSoundThatGoesOnWithoutWordsLetsGoAndWordsHoldAgain() async throws {
        for ending in ["words", "words at once", "empty"] {
            resetFakes()
            let voice = makeVoice()
            try await voice.start(continuous: true)
            socket.push(Server.updated)
            speak()
            await waitUntil { self.target.calls == [.hold] && self.events.all.contains(.connected) }
            socket.push(Server.delta("i1", " "))
            await waitUntil { self.events.all.contains(.partial(" ")) }
            clock.advance(4.9)
            await tick(voice)
            XCTAssertEqual(target.calls, [.hold], "not yet")
            clock.advance(0.2)
            await tick(voice)
            XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
            clock.advance(20)
            await tick(voice)
            XCTAssertEqual(target.calls.count, 2, "once for one sound")

            if ending == "words" {
                for part in ["No, the", " folder"] { socket.push(Server.delta("i1", part)) }
                await waitUntil { self.events.all.contains(.partial(" No, the folder")) }
                XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2), .again(ticket: 2)], "with the first word, and once")
                clock.advance(20)
                await tick(voice)
                XCTAssertEqual(target.calls.count, 3, "words hold for as long as they take")
            }
            pause()
            await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
            socket.push(Server.completed("i1", ending == "empty" ? "" : "No, the folder"))
            if ending == "empty" {
                await waitUntil { self.events.all.contains(.empty) }
                XCTAssertFalse(target.calls.contains(.stop))
            } else {
                await waitUntil { !self.submits.isEmpty }
                // Held again before the words are handed over, also when no part of them came first.
                XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2), .again(ticket: 2),
                                              .submit("No, the folder", stillSpeaking: false, ticket: 4)], ending)
            }
            await voice.abort()
        }
    }

    func testWordsHoldHoweverLongTheSentenceIs() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak()
        socket.push(Server.delta("i1", "Open"))
        await waitUntil { self.events.all.contains(.partial("Open")) && self.target.calls == [.hold] }
        clock.advance(60)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold])
        await voice.abort()
    }

    /// The talk key is let go of by hand, and until then the user means to speak.
    func testTheHeldTalkKeyIsNotLetGoOfForSilence() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: false)
        socket.push(Server.updated)
        await waitUntil { self.events.all.contains(.connected) }
        speak()
        clock.advance(30)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold])
        await voice.abort()
    }

    /// The next sentence has begun by the time the words of the sound come. It holds everything by itself.
    func testWordsOfASoundThatWasLetGoOfDoNotHoldAgainUnderANewerSentence() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        speak()
        await waitUntil { self.target.calls == [.hold] && self.events.all.contains(.connected) }
        clock.advance(5.1)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        pause()
        await waitUntil { self.socket.sentTypes.last == "input_audio_buffer.commit" }
        speak()
        await waitUntil { self.target.calls == [.hold, .nothing(ticket: 2), .hold] }
        socket.push(Server.completed("i1", "No, the folder"))
        await waitUntil { !self.submits.isEmpty }
        XCTAssertEqual(target.calls.last, .submit("No, the folder", stillSpeaking: true, ticket: 2))
        await voice.abort()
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
        XCTAssertEqual(target.calls, [.hold, .hold], "the new sentence still holds the task")
        await voice.abort()
    }

    func testEnergyVAD() {
        var vad = EnergyVAD()
        XCTAssertNil(vad.feed(pcm(loud: false, seconds: 0.5)))
        XCTAssertNil(vad.feed(pcm(loud: true, seconds: 0.05)))
        XCTAssertEqual(vad.feed(pcm(loud: true, seconds: 0.1)), .started)
        XCTAssertTrue(vad.speaking)
        XCTAssertNil(vad.feed(pcm(loud: false, seconds: 0.5)), "a short pause does not end speech")
        XCTAssertTrue(vad.speaking)
        XCTAssertEqual(vad.feed(pcm(loud: false, seconds: 0.2)), .paused)
        XCTAssertGreaterThan(EnergyVAD.rms(pcm(loud: true, seconds: 0.05)), 0.1)
        XCTAssertEqual(EnergyVAD.rms(pcm(loud: false, seconds: 0.05)), 0)
    }

    func testAudioLevelsStreamAndResetOnClose() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        speak(0.1)
        await waitUntil { self.levels.all.contains { $0 > 0.1 } }
        await voice.abort()
        XCTAssertEqual(levels.all.last, 0)
    }
}
