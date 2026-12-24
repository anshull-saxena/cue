import CoreGraphics
import CueCore
import LiveBrain
import Providers
import XCTest
@testable import CueApp

/// From letting go of the talk key to the first action, for BENCHMARKS.md. Real sound in real time, real speech
/// recognition, bridge, brain and checks; the model waits a fixed time and the Mac is made up.
/// `CUE_SPEECH=folder` holds helper, model.bin, vad.bin and short-scroll.pcm, short-type.pcm and short-click.pcm;
/// `CUE_THINKS` is the wait to the first word of the model in ms, `CUE_ROUNDS` the number of runs. With `CUE_INSTANT` the words
/// are there at once, as in the benchmark of Freefall, and only the rest is measured. The cases called "taught" come after
/// another command of the same session, with which the model has taught Cue what the usual words mean, and in another window.
/// `CUE_NAMES` is how long Accessibility takes to list a window, in ms.
@MainActor final class ReleaseToActionTests: XCTestCase {
    private final class TimedSink: InputSink, @unchecked Sendable {
        private let lock = NSLock()
        private var times: [Double] = []
        var first: Double? { lock.withLock { times.first } }
        var count: Int { lock.withLock { times.count } }
        func forget() { lock.withLock { times = [] } }
        func perform(_ action: InputAction) throws { lock.withLock { times.append(nowMs()) } }
    }

    /// The words without the work: speech recognition that takes no time.
    private actor InstantEngine: SpeechEngine {
        /// Known once all of the voice is there, not before it was said.
        var words = "", length = 0
        func say(_ words: String, length: Int) { (self.words, self.length) = (words, length) }
        func retain() {}
        func release() {}
        func prepare() {}
        func transcribe(_ samples: [Int16], _ request: SpeechRequest) -> String? { samples.count >= length ? words : nil }
        func speech(in samples: [Int16], stream: UInt32) -> [Float] {
            stride(from: 0, to: samples.count - 511, by: 512).map { at in samples[at..<(at + 512)].contains { abs(Int($0)) > 300 } ? 0.95 : 0.02 }
        }
    }
    /// A page that moves when it is scrolled.
    private final class Page: LiveFrameSource, @unchecked Sendable {
        let sink: TimedSink
        init(_ sink: TimedSink) { self.sink = sink }
        var checkedAt: Double { nowMs() }
        var latest: LiveFrame? {
            let count = sink.count
            return LiveFrame(id: count + 1, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                             geometry: LiveGeometry(display: CGRect(x: 0, y: 0, width: 200, height: 120), pixels: CGSize(width: 200, height: 120)),
                             capturedAt: nowMs(), signature: [UInt8](repeating: UInt8(count * 20 % 250), count: 2560))
        }
    }

    /// Its window can change, and it has a search button.
    @MainActor private final class Mac: LiveDesktop {
        private let plain = PlainDesktop(), field = ElementRef(pid: 42, role: "AXTextField", object: NSObject()), button = ElementRef(pid: 42, role: "AXButton", object: NSObject())
        var window = 1
        let reading: Double
        init(reading: Double) { self.reading = reading }
        func names() async -> [NamedPlace] {
            try? await Task.sleep(nanoseconds: UInt64(reading * 1e6))
            return [NamedPlace(name: "Search", kind: "button", frame: CGRect(x: 80, y: 50, width: 40, height: 20)), NamedPlace(name: "Back", kind: "button", frame: CGRect(x: 5, y: 5, width: 20, height: 20))]
        }
        func target(at point: CGPoint) -> LiveTarget { LiveTarget(label: "Search", isPassword: false, pid: 42, element: button) }
        func focus() -> LiveTarget { plain.focus() }
        func focusedElement() -> ElementRef? { plain.focusedElement() }
        func display() -> CGRect { plain.display() }
        func frontApp() -> (pid: Int32, bundleID: String?)? { plain.frontApp() }
        func bundleID(pid: Int32) -> String? { plain.bundleID(pid: pid) }
        func windows() -> [WindowStamp] { [WindowStamp(id: window, pid: 42, bounds: display(), isOwn: false)] }
        var secureInput: Bool { false }
        var ownsKeyboard: Bool { false }
        func text(of field: ElementRef) -> String? { nil }
        func apps() -> [String] { [] }
        /// Something was opened.
        var onOpen: () -> Void = {}
        func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws { try commit(onOpen) }
        func openURL(_ url: URL, commit: (() -> Void) throws -> Void) async throws { try commit(onOpen) }
    }

    /// From the end of the last word to the action, with the key still down for two more seconds, as somebody who has not
    /// finished. `CUE_SPOKEN` is a sound file, `CUE_LINE` the command the model would write and `CUE_WORD` the word that asks
    /// for it. With `CUE_TAUGHT` Cue knows the words. Uses real speech recognition.
    func testHowLongFromTheWordToTheActionWhileSpeaking() async throws {
        let all = ProcessInfo.processInfo.environment
        guard let folder = all["CUE_SPEECH"].map(URL.init(fileURLWithPath:)), let file = all["CUE_SPOKEN"], let word = all["CUE_WORD"], let line = all["CUE_LINE"],
              let rounds = all["CUE_ROUNDS"].flatMap(Int.init) else { throw XCTSkip("needs a model") }
        let engine = WhisperEngine(files: .init(helper: folder.appendingPathComponent("helper"), model: folder.appendingPathComponent("model.bin"),
                                                vad: folder.appendingPathComponent("vad.bin")))
        try await engine.prepare()
        let sound = try Data(contentsOf: folder.appendingPathComponent(file)).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let thinks = UInt64((all["CUE_THINKS"].flatMap(Double.init) ?? 1200) * 1e6), isTaught = all["CUE_TAUGHT"] != nil
        let lessons = ["always_said can you * | *", "always_said open * | open_app *", "always_said open up * | open_app *",
                       "always_said open youtube | open_url https://www.youtube.com", "always_said scroll down | scroll 100 60 down 8"]
        var waits: [Double] = [], requests = 0
        for _ in 0..<rounds {
            let model = WorkAlongTests.Opener([(word, line)] + (isTaught ? lessons.map { ("hello", $0) } : []), thinks: thinks), sink = TimedSink(), mac = Mac(reading: 60)
            let brain = LiveBrain(options: LiveOptions(), key: "k", frames: Page(sink), desktop: mac, sink: sink, log: nil,
                                  onEvent: { _ in }, reader: { try await model.reply($0, first: $2, line: $3) })
            mac.onOpen = { try? sink.perform(.key(KeyChord("f1")!)) }
            brain.start()
            let bridge = LiveBridge(gate: brain.gate, worksAlong: true) { work in DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } } }
            if isTaught {
                let ticket = bridge.holdForSpeech(byKey: true)
                _ = bridge.submit("Hello", ticket: ticket, byKey: true)
                let deadline = nowMs() + 10_000
                while model.requests == 0 || brain.isTaskOpen, nowMs() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
                sink.forget()
            }
            let before = model.requests, (end, first) = try await say(sound, to: bridge, engine: engine, sink: sink, holding: 2000)
            if let first { waits.append(first - end) }
            requests += model.requests - before
            brain.shutdown()
        }
        waits.sort()
        print("WORD | \(file)\(isTaught ? ", taught" : "") | done \(waits.count)/\(rounds) | \(waits.map { Int($0.rounded()) }) ms | requests \(requests)")
        await engine.stop()
    }

    func testHowLongFromTheKeyToTheFirstAction() async throws {
        let all = ProcessInfo.processInfo.environment
        guard let folder = all["CUE_SPEECH"].map(URL.init(fileURLWithPath:)), let rounds = all["CUE_ROUNDS"].flatMap(Int.init) else { throw XCTSkip("needs a model") }
        let whisper = WhisperEngine(files: .init(helper: folder.appendingPathComponent("helper"), model: folder.appendingPathComponent("model.bin"),
                                                 vad: folder.appendingPathComponent("vad.bin")))
        let instant = InstantEngine(), isInstant = all["CUE_INSTANT"] != nil
        let engine: any SpeechEngine = isInstant ? instant : whisper
        try await engine.prepare()
        let thinks = UInt64((all["CUE_THINKS"].flatMap(Double.init) ?? 1200) * 1e6)
        let reading = all["CUE_NAMES"].flatMap(Double.init) ?? 60, only = all["CUE_CASE"].flatMap(Int.init)
        let all4 = [("scroll", "down", "scroll 100 60 down 5", false), ("scroll", "down", "scroll 100 60 down 5", true), ("type", "world", "type hello world", false),
                    ("click", "button", "click 100 60", false), ("click", "button", "click 100 60", true)]
        let cases = only.map { [all4[$0]] } ?? all4, lessons = ["always_said scroll down | scroll 100 60 down 5", "always_said click the * | click *"]
        for (name, word, line, again) in cases {
            let sound = try Data(contentsOf: folder.appendingPathComponent("short-\(name).pcm")).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            await instant.say(["scroll": "Scroll down.", "type": "Type hello world.", "click": "Click the search button."][name]!, length: (sound.lastIndex { abs(Int($0)) > 300 } ?? 0) + 1)
            var waits: [Double] = [], requests = 0
            for _ in 0..<rounds {
                let model = WorkAlongTests.Opener(line.split(separator: "\n").map { (word, String($0)) } + (again ? lessons.map { ("hello", $0) } : []), thinks: thinks)
                let sink = TimedSink(), mac = Mac(reading: reading)
                let brain = LiveBrain(options: LiveOptions(), key: "k", frames: Page(sink), desktop: mac, sink: sink, log: nil,
                                      onEvent: { _ in }, reader: { try await model.reply($0, first: $2, line: $3) })
                brain.start()
                let bridge = LiveBridge(gate: brain.gate, worksAlong: true) { work in
                    DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } }
                }
                // An earlier command of the session, in another window. That is where the model teaches the words.
                if again {
                    let ticket = bridge.holdForSpeech(byKey: true)
                    _ = bridge.submit("Hello", ticket: ticket, byKey: true)
                    let deadline = nowMs() + 10_000
                    while model.requests == 0 || brain.isTaskOpen, nowMs() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
                    sink.forget()
                    mac.window = 2
                }
                let before = model.requests
                let (released, first) = try await say(sound, to: bridge, engine: engine, sink: sink)
                if let first { waits.append(first - released) }
                requests += model.requests - before
                brain.shutdown()
            }
            waits.sort()
            func at(_ part: Double) -> Int { waits.isEmpty ? -1 : Int(waits[min(waits.count - 1, Int(part * Double(waits.count)))].rounded()) }
            print("KEY | \(name)\(again ? ", taught" : "") | done \(waits.count)/\(rounds) | median \(at(0.5)) ms | p95 \(at(0.95)) ms | min \(at(0)) | requests \(requests)")
            XCTAssertEqual(waits.count, rounds, name)
        }
        await whisper.stop()
    }

    /// Plays the sound in real time and lets go of the key as it ends. The microphone goes on hearing the quiet room.
    private func say(_ sound: [Int16], to bridge: LiveBridge, engine: any SpeechEngine, sink: TimedSink, holding: Double = 0) async throws -> (Double, Double?) {
        var options = LocalSpeechOptions()
        options.request.languages = ["en"]
        options.tellsAlong = true
        let audio = ScriptedAudio()
        let voice = VoiceInput(target: HeldSpeech(bridge: bridge, log: nil), engine: engine, speech: options, audio: audio, onStatus: { _ in })
        try await voice.start(continuous: false)
        // In pieces of 20 ms.
        let all = sound + (0..<(16_000 + Int(holding * 16))).map { _ in Int16.random(in: -20...20) }, piece = 320, started = nowMs()
        // The voice may end before the sound does.
        let end = started + Double(holding > 0 ? (sound.lastIndex { abs(Int($0)) > 300 } ?? sound.count) : sound.count) / 16
        let feeding = Task { @MainActor in
            for start in stride(from: 0, to: all.count, by: piece) {
                audio.feed(all[start..<min(start + piece, all.count)])
                let due = started + Double(start + piece) / 16 - nowMs()
                if due > 0 { try await Task.sleep(nanoseconds: UInt64(due * 1e6)) }
            }
        }
        try await Task.sleep(nanoseconds: UInt64(max(0, end - nowMs()) * 1e6))
        let released = nowMs()
        if holding > 0 { try await Task.sleep(nanoseconds: UInt64(holding * 1e6)) }
        await voice.finishSpeaking()
        while sink.first == nil, nowMs() < released + 6000 { try await Task.sleep(nanoseconds: 1_000_000) }
        feeding.cancel()
        await voice.abort()
        return (released, sink.first)
    }
}
