import CryptoKit
import Foundation
import XCTest
@testable import Providers
import CueCore

/// Whisper without Whisper: says what it is told to, and hears speech wherever the sound is loud.
actor FakeEngine: SpeechEngine {
    private(set) var users = 0, heard: [(samples: Int, request: SpeechRequest)] = [], cancelled = 0
    private var words: [String?] = [], loadError: WhisperError?, isHeld = false
    func say(_ words: [String?]) { self.words = words }
    func failLoading(_ error: WhisperError) { loadError = error }
    func hold(_ on: Bool) { isHeld = on }
    func retain() { users += 1 }
    func release() { users -= 1 }
    func prepare() throws { if let loadError { throw loadError } }
    func transcribe(_ samples: [Int16], _ request: SpeechRequest) async throws -> String? {
        heard.append((samples.count, request))
        let next = words.isEmpty ? nil : words.removeFirst()
        while isHeld {
            do { try await Task.sleep(nanoseconds: 2_000_000) } catch { cancelled += 1; throw error }
        }
        if next == "crash" { throw WhisperError.stopped }
        return next
    }
    func speech(in samples: [Int16], stream: UInt32) -> [Float] {
        stride(from: 0, to: samples.count - 511, by: 512).map { at in
            samples[at..<(at + 512)].contains { abs(Int($0)) > 2000 } ? 0.95 : 0.02
        }
    }
}

final class LocalSpeechTests: XCTestCase {
    private let engine = FakeEngine(), audio = FakeAudio(), target = RecordingTarget(), statuses = Recorder<VoiceStatus>()

    private func voice(_ speech: LocalSpeechOptions = .init(), keywords: [String] = [], tail: TimeInterval = 0.02) -> VoiceInput {
        var options = VoiceOptions()
        (options.holdAfter, options.releaseTail, options.tick) = (0, tail, 0.01)
        options.keywords = { keywords }
        let statuses = statuses
        return VoiceInput(target: target, engine: engine, speech: speech, options: options, audio: audio, onStatus: { statuses.add($0) })
    }

    private var submitted: [String] { target.calls.compactMap { if case .submit(let text, _, _) = $0 { return text } else { return nil } } }

    private func wait(_ line: UInt = #line, _ condition: () async -> Bool) async {
        for _ in 0..<600 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("did not happen", line: line)
    }

    // MARK: Sound

    func testResamplingKeepsSpeechAndDropsWhatWouldFoldBack() {
        func tone(_ hertz: Double, seconds: Double = 0.5) -> Data {
            let samples = (0..<Int(24_000 * seconds)).map { Int16(10_000 * sin(2 * .pi * hertz * Double($0) / 24_000)) }
            return samples.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        func loudness(_ samples: [Int16]) -> Double { (samples.dropFirst(200).dropLast(200).map { Double($0) * Double($0) }.reduce(0, +) / Double(samples.count - 400)).squareRoot() }
        func all(_ pcm: Data) -> [Int16] { var one = Resampler(); return one.process(pcm) + one.finish() }
        for hertz in [200.0, 1000, 3000, 6000] { XCTAssertEqual(loudness(all(tone(hertz))), 7071, accuracy: 200, "\(hertz) Hz stays") }
        XCTAssertLessThan(loudness(all(tone(10_500))), 60, "it would sound as 5500 Hz")
        XCTAssertEqual(Double(all(tone(440)).count), 8000, accuracy: 12)
        // The pitch is right too: 1000 Hz crosses zero upwards 500 times in half a second.
        let samples = all(tone(1000))
        XCTAssertEqual(Double(zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count), 500, accuracy: 2)
    }

    func testPiecesOfAnySizeGiveTheSameSound() {
        let pcm = pcm(loud: true, seconds: 0.4)
        var whole = Resampler(), pieces = Resampler(), out: [Int16] = [], at = 0
        for size in Array(repeating: [1, 7, 960, 2, 333, 4801], count: 40).flatMap({ $0 }) where at < pcm.count {
            out += pieces.process(pcm.subdata(in: at..<min(pcm.count, at + size)))
            at += size
        }
        XCTAssertGreaterThanOrEqual(at, pcm.count)
        XCTAssertEqual(out + pieces.finish(), whole.process(pcm) + whole.finish())
        var silent = Resampler()
        XCTAssertTrue(silent.process(self.silence).allSatisfy { $0 == 0 })
    }
    private var silence: Data { pcm(loud: false, seconds: 0.2) }

    // MARK: The talk key

    func testASentenceHeldIsTranscribedHere() async throws {
        await engine.say(["VS Code खोलो और login function में bug fix करो"])
        var speech = LocalSpeechOptions()
        (speech.request.languages, speech.request.mode) = (["en", "hi"], .accurate)
        let voice = voice(speech, keywords: ["TextEdit", "Safari"])
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        await voice.finishSpeaking()
        await wait { self.submitted.count == 1 }
        XCTAssertEqual(submitted, ["VS Code खोलो और login function में bug fix करो"])
        XCTAssertEqual(target.calls.first, .hold, "input is held before a word is known")
        let heard = await engine.heard
        XCTAssertEqual(Double(heard[0].samples), 16_000, accuracy: 100, "a second at 16 kHz")
        XCTAssertEqual(heard[0].request.languages, ["en", "hi"])
        XCTAssertEqual(heard[0].request.mode, .accurate)
        XCTAssertEqual(heard[0].request.prompt, "I am using TextEdit and Safari.")
        XCTAssertEqual(audio.stops, 1)
        await voice.abort()
    }

    /// Whisper sometimes writes down the hint it was given instead of what was said.
    func testTheHintIsNeverTakenForWords() async throws {
        var request = SpeechRequest()
        request.prompt = "I am using TextEdit and Safari."
        await engine.say(["I am using TextEdit.", "Scroll down.", "Scroll up."])
        let first = try await LocalListener.transcribe([1, 2, 3], request, engine), second = try await LocalListener.transcribe([1, 2, 3], request, engine)
        XCTAssertEqual([first, second], ["Scroll down.", "Scroll up."])
        let prompts = await engine.heard.map(\.request.prompt)
        XCTAssertEqual(prompts, [request.prompt, "", request.prompt])
    }

    /// The words are ready before the key is let go of, yet nobody hears of them until then.
    func testAPauseBeforeTheKeyIsLetGoOfIsUsedToTranscribe() async throws {
        await engine.say(["Open Notes", "second"])
        let voice = voice()
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 1)
        audio.feed(loud: false, seconds: 0.3)
        await wait { await self.engine.heard.count == 1 }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(submitted, [], "the key is still held")
        await voice.finishSpeaking()
        await wait { self.submitted.count == 1 }
        XCTAssertEqual(submitted, ["Open Notes"])
        let heard = await engine.heard.count
        XCTAssertEqual(heard, 1, "not transcribed again")
        await voice.abort()
    }

    /// Someone who goes on after a pause is transcribed as a whole, also when the last word is short.
    func testWordsAfterAPauseAreNeverLost() async throws {
        await engine.say(["Open Notes", "Open Notes, no, Mail"])
        let voice = voice()
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 1)
        audio.feed(loud: false, seconds: 0.3)
        await wait { await self.engine.heard.count == 1 }
        audio.feed(loud: true, seconds: 0.05)
        try await Task.sleep(nanoseconds: 40_000_000)
        await voice.finishSpeaking()
        await wait { self.submitted.count == 1 }
        XCTAssertEqual(submitted, ["Open Notes, no, Mail"])
        let heard = await engine.heard
        XCTAssertEqual(heard.count, 2)
        XCTAssertGreaterThan(heard[1].samples, heard[0].samples)
        await voice.abort()
    }

    /// It has been quiet since the key was let go of, so the microphone need not wait for a last word.
    func testQuietAfterTheKeyEndsTheSentenceAtOnce() async throws {
        await engine.say(["Open Notes", "again"])
        let voice = voice(tail: 1.5)
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 1)
        try await Task.sleep(nanoseconds: 60_000_000)
        await voice.finishSpeaking()
        // Transcribed while the microphone is still open.
        await wait { await self.engine.heard.count == 1 }
        XCTAssertEqual(audio.stops, 0)
        XCTAssertEqual(submitted, [])
        let quietSince = Date()
        audio.feed(loud: false, seconds: 0.15)
        await wait { self.submitted.count == 1 }
        XCTAssertLessThan(Date().timeIntervalSince(quietSince), 0.7, "not the whole tail")
        XCTAssertEqual(submitted, ["Open Notes"])
        let heard = await engine.heard.count
        XCTAssertEqual(heard, 1, "not transcribed again")
        await voice.abort()
    }

    /// A pause before the release is not enough: the piece of sound under way may hold a last word.
    func testAWordThatEndsAfterTheKeyIsWhole() async throws {
        await engine.say(["Scroll", "Scroll up", "Scroll up"])
        let voice = voice(tail: 1.5)
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 0.6)
        audio.feed(loud: false, seconds: 0.2)
        await wait { await self.engine.heard.count == 1 }
        await voice.finishSpeaking()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(submitted, [], "nothing has been heard since the release")
        audio.feed(loud: true, seconds: 0.2)
        audio.feed(loud: false, seconds: 0.2)
        await wait { self.submitted.count == 1 }
        let last = await engine.heard.last!.samples
        XCTAssertGreaterThan(last, 15_900, "with the last word")
        XCTAssertEqual(submitted, ["Scroll up"])
        await voice.abort()
    }

    func testAnAnswerAboutAnEarlierReleaseEndsNothing() async throws {
        await engine.say(["one", "two", "two", "two"])
        let voice = voice(tail: 0.3)
        try await voice.start(continuous: false)
        for text in ["one", "two"] {
            if text == "two" { try await voice.start(continuous: false) }
            audio.feed(loud: true, seconds: 0.5)
            try await Task.sleep(nanoseconds: 40_000_000)
            await voice.finishSpeaking()
            audio.feed(loud: false, seconds: 0.15)
        }
        await wait { self.submitted.count == 2 }
        XCTAssertEqual(submitted, ["one", "two"])
        await voice.abort()
    }

    func testSilenceIsNoSentence() async throws {
        await engine.say([nil])
        let voice = voice()
        try await voice.start(continuous: false)
        audio.feed(loud: false, seconds: 0.5)
        try await Task.sleep(nanoseconds: 60_000_000)
        await voice.finishSpeaking()
        await wait { self.target.calls.contains { if case .nothing = $0 { return true } else { return false } } }
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertTrue(statuses.all.contains(.unheard))
        await voice.abort()
    }

    func testAShortcutIsNeverTranscribed() async throws {
        let voice = voice()
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 0.3)
        await voice.cancelSpeaking()
        try await Task.sleep(nanoseconds: 80_000_000)
        let heard = await engine.heard
        XCTAssertTrue(heard.isEmpty)
        XCTAssertTrue(submitted.isEmpty)
        await voice.abort()
    }

    func testAnEndedSessionTakesNothingThatComesLate() async throws {
        await engine.say(["too late"])
        await engine.hold(true)
        let voice = voice()
        try await voice.start(continuous: false)
        audio.feed(loud: true, seconds: 0.5)
        try await Task.sleep(nanoseconds: 60_000_000)
        await voice.finishSpeaking()
        await wait { await self.engine.heard.count == 1 }
        await voice.abort()
        await wait { await self.engine.cancelled == 1 }
        await engine.hold(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(submitted.isEmpty)
        await wait { await self.engine.users == 0 }
    }

    // MARK: Hands-free

    /// Sound comes at once here, so the order of the pieces stands for time.
    func testHandsFreeFindsTheSentencesByItself() async throws {
        // The breath gets a look of its own, which the rest of the sentence replaces.
        await engine.say(["open", "open the file", "no, the other one"])
        let voice = voice()
        try await voice.start(continuous: true)
        audio.feed(loud: false, seconds: 1)
        audio.feed(loud: true, seconds: 0.9)
        // A breath inside a sentence does not end it.
        audio.feed(loud: false, seconds: 0.4)
        audio.feed(loud: true, seconds: 0.5)
        audio.feed(loud: false, seconds: 1.2)
        await wait { self.submitted.count == 1 }
        XCTAssertEqual(target.calls.first, .hold)
        audio.feed(loud: true, seconds: 0.6)
        audio.feed(loud: false, seconds: 1.2)
        await wait { self.submitted.count == 2 }
        XCTAssertEqual(submitted, ["open the file", "no, the other one"])
        let heard = await engine.heard
        // Half a second before it was noticed, the sentence with its breath, and the start of the quiet after it.
        XCTAssertEqual(Double(heard[1].samples) / 16_000, 2.4, accuracy: 0.2)
        await voice.abort()
    }

    /// The words so far come while the key is down, and only the certain ones.
    func testTheWordsSoFarAreToldWhileTheKeyIsHeld() async throws {
        await engine.say(["open up tea", "open up the", "open up the notes in", "open up the notes and write", "open up the notes and write milk"])
        var speech = LocalSpeechOptions()
        speech.tellsAlong = true
        let voice = voice(speech)
        try await voice.start(continuous: false)
        for _ in 0..<4 {
            audio.feed(loud: true, seconds: 0.35)
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        XCTAssertEqual(submitted, [], "the key is still held")
        // Two looks in a row agree on these. The last words of each could still have become others.
        XCTAssertEqual(target.soFar, ["open up the", "open up the notes"])
        await voice.finishSpeaking()
        await wait { self.submitted.count == 1 }
        XCTAssertEqual(submitted, ["open up the notes and write milk"])
        await voice.abort()
    }

    /// A comma that comes and goes is no other word, so it holds nothing back.
    func testCommasDoNotHoldTheWordsBack() async throws {
        await engine.say(["Open up my Chrome", "open up my Chrome, and", "Open up my Chrome and then", "x"])
        var speech = LocalSpeechOptions()
        speech.tellsAlong = true
        let voice = voice(speech)
        try await voice.start(continuous: false)
        for _ in 0..<3 {
            audio.feed(loud: true, seconds: 0.35)
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        XCTAssertEqual(target.soFar, ["open up my Chrome,", "Open up my Chrome and"])
        await voice.abort()
    }

    func testOneWordThatKeepsChangingHoldsNothingBack() {
        func agreed(_ now: String, _ before: String) -> String {
            let words = now.split(separator: " ").map(String.init)
            return words.prefix(LocalListener.agreed(words, before.split(separator: " ").map(String.init))).joined(separator: " ")
        }
        XCTAssertEqual(agreed("open five tabs and on those", "open 5 tabs and on"), "open five tabs and on")
        XCTAssertEqual(agreed("open you tube and then the", "open youtube and then the"), "open you tube and then the")
        XCTAssertEqual(agreed("open youtube and then the", "open you tube and then the"), "open youtube and then the")
        // The end may still change, and so may a word with too little after it.
        XCTAssertEqual(agreed("open five tabs and", "open 5 tabs and"), "open")
        XCTAssertEqual(agreed("open the notes", "open the note"), "open the")
        XCTAssertEqual(agreed("send it to sam", "delete all of it"), "")
        XCTAssertEqual(agreed("", "open"), "")
    }

    func testAClickOrQuietNeverStartsASentence() async throws {
        let voice = voice()
        try await voice.start(continuous: true)
        for _ in 0..<5 {
            audio.feed(loud: true, seconds: 0.05)
            audio.feed(loud: false, seconds: 0.6)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(target.calls.contains(.hold))
        let heard = await engine.heard
        XCTAssertTrue(heard.isEmpty)
        await voice.abort()
    }

    func testNewWordsWhileTheLastAreTranscribedHoldAtOnceAndKeepTheirOrder() async throws {
        await engine.say(["first", "second"])
        await engine.hold(true)
        let voice = voice()
        try await voice.start(continuous: true)
        audio.feed(loud: true, seconds: 0.6)
        audio.feed(loud: false, seconds: 1)
        await wait { await self.engine.heard.count == 1 }
        audio.feed(loud: true, seconds: 0.6)
        await wait { self.target.calls.filter { $0 == .hold }.count == 2 }
        XCTAssertTrue(submitted.isEmpty)
        audio.feed(loud: false, seconds: 1)
        await engine.hold(false)
        await wait { self.submitted.count == 2 }
        XCTAssertEqual(submitted, ["first", "second"])
        await voice.abort()
    }

    func testTurningHandsFreeOffStillDeliversTheSentenceUnderWay() async throws {
        await engine.say(["save it"])
        let voice = voice()
        try await voice.start(continuous: true)
        audio.feed(loud: true, seconds: 0.8)
        await wait { self.target.calls.contains(.hold) }
        await voice.finishSpeaking()
        await wait { self.submitted == ["save it"] }
        await voice.untilOver()
        await wait { await self.engine.users == 0 }
    }

    func testPickupDecidesHowSureItHasToBe() async throws {
        var speech = LocalSpeechOptions()
        speech.request.threshold = 0.96
        let voice = voice(speech)
        try await voice.start(continuous: true)
        audio.feed(loud: true, seconds: 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(target.calls.contains(.hold))
        await voice.abort()
    }

    // MARK: Trouble

    func testAMissingModelIsSaidAndACrashLosesOnlyItsSentence() async throws {
        await engine.failLoading(.notInstalled)
        let first = voice()
        try await first.start(continuous: true)
        await wait { self.statuses.all.contains(.failed) }

        let engine = FakeEngine(), target = RecordingTarget(), audio = FakeAudio()
        // The early look can crash as well as the last one.
        await engine.say(["crash", "crash", "open Safari"])
        let voice = VoiceInput(target: target, engine: engine, speech: .init(), audio: audio, onStatus: { _ in })
        for expected in [RecordingTarget.Call.stop, .submit("open Safari", stillSpeaking: false, ticket: nil)] {
            try await voice.start(continuous: false)
            audio.feed(loud: true, seconds: 0.5)
            try await Task.sleep(nanoseconds: 350_000_000)
            await voice.finishSpeaking()
            await wait {
                target.calls.contains {
                    if case .submit(let text, _, _) = $0, case .submit(let wanted, _, _) = expected { return text == wanted }
                    return $0 == expected
                }
            }
        }
        await voice.abort()
    }

    // MARK: The helper

    /// A stand-in for the helper: a shell script that says the bytes it is told to.
    private func helper(_ script: String) throws -> WhisperEngine.Files {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let files = WhisperEngine.Files(helper: folder.appendingPathComponent("helper"), model: folder.appendingPathComponent("model"),
                                        vad: folder.appendingPathComponent("vad"))
        try Data("#!/bin/bash\n\(script)\n".utf8).write(to: files.helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: files.helper.path)
        for file in [files.model, files.vad] { try Data("x".utf8).write(to: file) }
        return files
    }
    private static let ready = #"printf '\x05\x00\x00\x00r\x01\x00\x00\x00'"#
    private func isRunning(_ id: Int32) -> Bool { kill(id, 0) == 0 }

    func testTheHelperAnswersStaysWarmAndEndsAfterTheLastSession() async throws {
        // Any request is answered as the first one, with "hi" in English.
        let answer = #"/usr/bin/head -c 5 >/dev/null; printf '\x0f\x00\x00\x00t\x01\x00\x00\x00\x00\x09\x00\x00\x00\x02enhi'; /bin/cat >/dev/null"#
        let states = Recorder<WhisperEngine.State>()
        let engine = WhisperEngine(files: try helper(Self.ready + "; " + answer), linger: 0.1) { states.add($0) }
        await engine.retain()
        let text = try await engine.transcribe([1, 2, 3], SpeechRequest()), id = await engine.processID
        XCTAssertEqual(text, "hi")
        XCTAssertEqual(states.all, [.loading, .ready])
        try await engine.prepare()
        let same = await engine.processID
        XCTAssertEqual(id, same, "loaded once")
        await engine.release()
        await wait { !self.isRunning(id!) }
        XCTAssertEqual(states.all.last, .off)
    }

    func testAnotherSessionInTimeKeepsTheHelper() async throws {
        let engine = WhisperEngine(files: try helper(Self.ready + "; /bin/cat >/dev/null"), linger: 0.15)
        await engine.retain()
        try await engine.prepare()
        let id = await engine.processID
        await engine.release()
        await engine.retain()
        try await Task.sleep(nanoseconds: 300_000_000)
        let still = await engine.processID
        XCTAssertEqual(still, id)
        await engine.stop()
        await wait { !self.isRunning(id!) }
    }

    func testACrashEndsWhatWaitsAndTheNextUseStartsAnother() async throws {
        let engine = WhisperEngine(files: try helper(Self.ready + "; /usr/bin/head -c 5 >/dev/null; exit 3"))
        for _ in 0..<2 {
            do { _ = try await engine.transcribe([0], SpeechRequest()); XCTFail("answered") } catch { XCTAssertEqual(error as? WhisperError, .stopped) }
            let state = await engine.state
            XCTAssertEqual(state, .failed(.stopped))
        }
    }

    func testAHelperThatHangsIsKilled() async throws {
        let engine = WhisperEngine(files: try helper(Self.ready + "; trap '' TERM; while true; do /bin/sleep 0.2; done"), answerLimit: 0.2)
        try await engine.prepare()
        let id = await engine.processID
        do { _ = try await engine.transcribe([0], SpeechRequest()); XCTFail("answered") } catch { XCTAssertEqual(error as? WhisperError, .stopped) }
        await wait { !self.isRunning(id!) }
    }

    func testADamagedModelIsNamed() async throws {
        let engine = WhisperEngine(files: try helper(#"printf '\x06\x00\x00\x00emodel'"#))
        do { try await engine.prepare(); XCTFail("ready") } catch { XCTAssertEqual(error as? WhisperError, .damaged) }
        let files = try helper(Self.ready)
        try FileManager.default.removeItem(at: files.model)
        do { try await WhisperEngine(files: files).prepare(); XCTFail("ready") } catch { XCTAssertEqual(error as? WhisperError, .notInstalled) }
        try FileManager.default.removeItem(at: files.helper)
        do { try await WhisperEngine(files: files).prepare(); XCTFail("ready") } catch { XCTAssertEqual(error as? WhisperError, .noHelper) }
    }

    func testTheHelperInheritsNoSecrets() async throws {
        setenv("OPENAI_API_KEY", "sk-secret", 1)
        defer { unsetenv("OPENAI_API_KEY") }
        let engine = WhisperEngine(files: try helper("[ -z \"$OPENAI_API_KEY\" ] && \(Self.ready); /bin/cat >/dev/null"), loadLimit: 3)
        try await engine.prepare()
        await engine.stop()
    }

    // MARK: Models

    func testOnlyAFileWithTheRightChecksumIsInstalled() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = WhisperLibrary(folder: folder), data = Data("weights".utf8), partial = folder.appendingPathComponent("p")
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        func model(_ hash: String) -> WhisperModel { WhisperModel(id: "m", name: "", detail: "", file: "m.bin", bytes: 7, sha256: hash, memoryMB: 0) }
        try data.write(to: partial)
        XCTAssertThrowsError(try library.install(model("00"), from: partial)) { XCTAssertEqual($0 as? WhisperError, .checksum) }
        XCTAssertFalse(library.isInstalled(model(hash)))
        try library.install(model(hash), from: partial)
        XCTAssertTrue(library.isInstalled(model(hash)))
        try Data("cut".utf8).write(to: library.path(model(hash)))
        XCTAssertFalse(library.isInstalled(model(hash)), "a file of the wrong size is not the model")
        library.remove(model(hash))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.path(model(hash)).path))
    }

    func testEachModelIsPinned() {
        for model in WhisperModel.offered {
            XCTAssertEqual(model.sha256.count, 64)
            XCTAssertTrue(model.url.absoluteString.hasPrefix("https://huggingface.co/ggerganov/whisper.cpp/resolve/\(WhisperModel.revision)/"))
        }
        XCTAssertEqual(WhisperModel.recommended(memory: 24 << 30), .turbo)
        XCTAssertEqual(WhisperModel.recommended(memory: 4 << 30), .small)
    }

    /// When each word is handed over while somebody speaks: `CUE_SPEECH=folder CUE_SPEECH_LONG=file.pcm`.
    func testWhenTheWordsArriveWhileSomebodySpeaks() async throws {
        let all = ProcessInfo.processInfo.environment
        guard let folder = all["CUE_SPEECH"].map(URL.init(fileURLWithPath:)), let file = all["CUE_SPEECH_LONG"] else { throw XCTSkip("needs a model") }
        let engine = WhisperEngine(files: .init(helper: folder.appendingPathComponent("helper"), model: folder.appendingPathComponent("model.bin"),
                                                vad: folder.appendingPathComponent("vad.bin")))
        try await engine.prepare()
        let samples = try Data(contentsOf: URL(fileURLWithPath: file)).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        var options = LocalSpeechOptions()
        options.request.languages = ["en", "hi"]
        options.tellsAlong = true
        let whole = try await engine.transcribe(samples, options.request) ?? ""
        let inbox = LocalTranscriptionSocket.Inbox(), listener = LocalListener(engine: engine, options: options, inbox: inbox)
        let started = Date(), length = Double(samples.count) / 16_000
        let reader = Task {
            while let message = try? await inbox.next() {
                guard let event = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any], let text = event["transcript"] as? String else { continue }
                print(String(format: "ALONG %5.2f s of %.2f  %@", Date().timeIntervalSince(started), length, text))
                if (event["type"] as? String)?.hasSuffix("completed") == true { break }
            }
        }
        for start in stride(from: 0, to: samples.count, by: 800) {
            await listener.hearNow(Array(samples[start..<min(start + 800, samples.count)]))
            let due = Double(start + 800) / 16_000 - Date().timeIntervalSince(started)
            if due > 0 { try await Task.sleep(nanoseconds: UInt64(due * 1e9)) }
        }
        await listener.take(#"{"type":"input_audio_buffer.commit"}"#)
        try await reader.value
        print("ALONG at once: \(whole)")
        await engine.stop()
    }

    /// Lets go of the key 0.2 s after the last word, with recordings played as fast as they were said:
    /// `CUE_SPEECH=folder` holds `helper`, `model.bin`, `vad.bin` and 16 kHz `.pcm` files. Prints what the user waits for.
    func testHowLongTheUserWaitsForTheWords() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CUE_SPEECH"].map(URL.init(fileURLWithPath:)) else { throw XCTSkip("needs a model") }
        let engine = WhisperEngine(files: .init(helper: folder.appendingPathComponent("helper"), model: folder.appendingPathComponent("model.bin"),
                                                vad: folder.appendingPathComponent("vad.bin")))
        try await engine.prepare()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".pcm") }.sorted()
        for name in names {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name))
            var samples = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            // The recordings end in silence of their own.
            while let last = samples.last, abs(Int(last)) < 300 { samples.removeLast() }
            samples += [Int16](repeating: 0, count: 16_000 * 35 / 100)
            var options = LocalSpeechOptions()
            options.request.languages = ["en", "hi"]
            let whole = try await engine.transcribe(samples, options.request) ?? ""
            let inbox = LocalTranscriptionSocket.Inbox(), listener = LocalListener(engine: engine, options: options, inbox: inbox)
            for start in stride(from: 0, to: samples.count, by: 800) {
                await listener.hearNow(Array(samples[start..<min(start + 800, samples.count)]))
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let started = Date()
            await listener.take(#"{"type":"input_audio_buffer.commit"}"#)
            var text = ""
            while true {
                let message = try await inbox.next()
                guard message.contains("completed") else { continue }
                text = (try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any])?["transcript"] as? String ?? ""
                break
            }
            print(String(format: "WAIT %@ %.0f ms %@ | %@", name, Date().timeIntervalSince(started) * 1000, text == whole ? "same" : "DIFFERENT", text + (text == whole ? "" : "  <> " + whole)))
        }
        await engine.stop()
    }

    /// The real helper and model, only when asked for: CUE_WHISPER_HELPER, _MODEL, _VAD and _PCM (16 kHz PCM16) name files.
    func testHalfALetterAtTheEndLeavesNoMark() {
        let hindi = Array("अपनो".utf8)
        XCTAssertEqual(WhisperEngine.clean(hindi.dropLast(1) + Array(" body".utf8)).unicodeScalars.contains("\u{FFFD}"), false)
        XCTAssertEqual(WhisperEngine.clean(Array("\u{200E}WhatsApp".utf8)), "WhatsApp")
        XCTAssertEqual(WhisperEngine.clean(hindi), "अपनो")
    }

    func testRealWhisper() async throws {
        let all = ProcessInfo.processInfo.environment
        guard let helper = all["CUE_WHISPER_HELPER"], let model = all["CUE_WHISPER_MODEL"], let vad = all["CUE_WHISPER_VAD"],
              let pcm = all["CUE_WHISPER_PCM"] else { throw XCTSkip("no helper named") }
        let engine = WhisperEngine(files: .init(helper: URL(fileURLWithPath: helper), model: URL(fileURLWithPath: model), vad: URL(fileURLWithPath: vad)))
        let samples = try Data(contentsOf: URL(fileURLWithPath: pcm)).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let text = try await engine.transcribe(samples, SpeechRequest())
        XCTAssertFalse((text ?? "").isEmpty)
        let speech = try await engine.speech(in: samples, stream: 1), quiet = try await engine.speech(in: [Int16](repeating: 0, count: 5120), stream: 2)
        XCTAssertGreaterThan(speech.max() ?? 0, 0.8)
        XCTAssertLessThan(quiet.max() ?? 1, 0.2)
        let task = Task { try await engine.transcribe(samples, SpeechRequest()) }
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("not cancelled") } catch { XCTAssertTrue(error is CancellationError) }
        let id = await engine.processID!
        await engine.stop()
        await wait { !self.isRunning(id) }
    }
}
