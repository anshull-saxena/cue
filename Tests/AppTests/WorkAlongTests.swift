import CoreGraphics
import CueCore
import LiveBrain
import Providers
import XCTest
@testable import CueApp

/// The bridge between speech and the brain while the work goes on under it.
@MainActor final class WorkAlongTests: XCTestCase {
    /// A stand-in for the model: opens what is named in the words it gets and was not named before, after a while.
    final class Opener: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let names: [(word: String, line: String)], thinks: UInt64
        init(_ names: [(String, String)], thinks: UInt64) { (self.names, self.thinks) = (names.map { ($0.0, $0.1) }, thinks) }
        var requests: Int { lock.withLock { count } }
        func reply(_ request: URLRequest, first: () -> Void, line: (String) -> Void) async throws {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let texts = (body["input"] as! [[String: Any]]).filter { $0["role"] as? String == "user" }.compactMap { $0["content"] as? String }
            let words = (texts.last { !$0.hasPrefix("Results:") } ?? "").lowercased()
            // What it has said before is in the request, like for a real one.
            let said = (body["input"] as! [[String: Any]]).filter { $0["role"] as? String == "assistant" }.compactMap { $0["content"] as? String }
                .joined(separator: "\n")
            lock.withLock { count += 1 }
            let lines = names.filter { words.contains($0.word) && !said.contains($0.line) }.map(\.line)
            try await Task.sleep(nanoseconds: thinks)
            first()
            (lines + ["done"]).forEach(line)
        }
    }

    @MainActor final class Openings: LiveDesktop {
        private let plain = PlainDesktop()
        var opened: [(what: String, at: Double)] = []
        func target(at point: CGPoint) -> LiveTarget { plain.target(at: point) }
        func focus() -> LiveTarget { plain.focus() }
        func focusedElement() -> ElementRef? { plain.focusedElement() }
        func display() -> CGRect { plain.display() }
        func frontApp() -> (pid: Int32, bundleID: String?)? { plain.frontApp() }
        func bundleID(pid: Int32) -> String? { plain.bundleID(pid: pid) }
        func windows() -> [WindowStamp] { plain.windows() }
        var secureInput: Bool { false }
        var ownsKeyboard: Bool { false }
        func text(of field: ElementRef) -> String? { nil }
        func apps() -> [String] { [] }
        func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws { try commit { opened.append((name, nowMs())) } }
        func openURL(_ url: URL, commit: (() -> Void) throws -> Void) async throws { try commit { opened.append((url.host ?? "", nowMs())) } }
    }

    private let desktop = Openings(), events = EventList()
    private func start(_ model: Opener, ahead: Int = 2) -> (LiveBrain, LiveBridge) {
        let events = events
        var options = LiveOptions()
        options.mostAhead = ahead
        let brain = LiveBrain(options: options, key: "k", frames: StillScreen(), desktop: desktop, sink: ListSink(), log: nil,
                              onEvent: { events.add($0) }, reader: { try await model.reply($0, first: $2, line: $3) })
        brain.start()
        return (brain, LiveBridge(gate: brain.gate, worksAlong: true) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } }
        })
    }

    func testSpeechHoldsNothingAndEscapeStopsIt() async throws {
        let (brain, bridge) = start(Opener([("mail", "open_app Mail"), ("notes", "open_app Notes")], thinks: 50_000_000))
        defer { brain.shutdown() }
        let ticket = try XCTUnwrap(bridge.holdForSpeech(byKey: true))
        bridge.hear(soFar: "Open Mail and", ticket: ticket, byKey: true)
        await until { self.desktop.opened.map(\.what) == ["Mail"] }
        let run = brain.gate.ticket
        // A second press while the first sentence is still worked on.
        XCTAssertNotNil(bridge.holdForSpeech(byKey: true))
        XCTAssertEqual(brain.gate.ticket, run, "nothing is held")
        let stop = try XCTUnwrap(brain.gate.takeOver(escape: true))
        brain.stopTask(.takeoverEscape, advance: false, ticket: stop)
        bridge.hear(soFar: "Open Mail and Notes", ticket: ticket, byKey: true)
        XCTAssertFalse(bridge.submit("Open Mail and Notes", ticket: ticket, byKey: true))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(desktop.opened.map(\.what), ["Mail"])
    }

    func testATapWithoutWordsChangesNothing() async throws {
        let (brain, bridge) = start(Opener([], thinks: 1_000_000))
        defer { brain.shutdown() }
        bridge.heardNothing(ticket: bridge.holdForSpeech(byKey: true), byKey: true)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(brain.isTaskOpen)
    }

    /// A click while the key is held, a lost connection or the end of hands-free: the end of the sentence never comes.
    func testASentenceCutOffDoesNotLeaveTheTaskWaiting() async throws {
        for cut in ["a click", "the end of hands-free"] {
            let (brain, bridge) = start(Opener([("mail", "open_app Mail")], thinks: 20_000_000)), socket = ScriptedSocket(), audio = ScriptedAudio()
            defer { brain.shutdown() }
            let voice = VoiceInput(target: HeldSpeech(bridge: bridge, log: nil), audio: audio, connect: { socket }, onStatus: { _ in })
            try await voice.start(continuous: false)
            socket.push(#"{"type":"session.updated"}"#)
            audio.feed(loud: true, chunks: 12)
            try await Task.sleep(nanoseconds: 100_000_000)
            let ticket = try XCTUnwrap(brain.gate.listen())
            bridge.hear(soFar: "Open Mail and", ticket: ticket, byKey: true)
            await until { !self.desktop.opened.isEmpty && brain.isTaskOpen }
            if cut == "a click" { await voice.cancelSpeaking() } else { bridge.setHearing(false) }
            await until { !brain.isTaskOpen }
            desktop.opened = []
            await voice.abort()
        }
    }

    /// Real sound in real time, real speech recognition, bridge and brain; the model and the Mac are stand-ins.
    /// `CUE_SPEECH=folder CUE_SPEECH_LONG=file.pcm`, and `CUE_THINKS` for how long the model takes.
    func testWhatIsDoneBeforeTheUserHasFinished() async throws {
        let all = ProcessInfo.processInfo.environment
        guard let folder = all["CUE_SPEECH"].map(URL.init(fileURLWithPath:)), let file = all["CUE_SPEECH_LONG"] else { throw XCTSkip("needs a model") }
        let engine = WhisperEngine(files: .init(helper: folder.appendingPathComponent("helper"), model: folder.appendingPathComponent("model.bin"),
                                                vad: folder.appendingPathComponent("vad.bin")))
        try await engine.prepare()
        let thinks = all["CUE_THINKS"].flatMap(Double.init) ?? 1200
        let model = Opener([("chrome", "open_app Google Chrome"), ("open google", "open_url google.com"), ("youtube", "open_url youtube.com"),
                            ("twitter", "open_url x.com"), ("instagram", "open_url instagram.com"), ("github", "open_url github.com"),
                            ("notes", "open_app Notes")], thinks: UInt64(thinks * 1e6))
        let (brain, bridge) = start(model, ahead: all["CUE_AHEAD"].flatMap(Int.init) ?? 2)
        defer { brain.shutdown() }
        var options = LocalSpeechOptions()
        options.request.languages = ["en", "hi"]
        options.tellsAlong = true
        let audio = ScriptedAudio()
        let voice = VoiceInput(target: HeldSpeech(bridge: bridge, log: nil), engine: engine, speech: options, audio: audio, onStatus: { _ in })
        try await voice.start(continuous: false)
        let samples = try Data(contentsOf: URL(fileURLWithPath: file)).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let started = nowMs()
        for start in stride(from: 0, to: samples.count, by: 800) {
            audio.feed(samples[start..<min(start + 800, samples.count)])
            let due = Double(start + 800) / 16 - (nowMs() - started)
            if due > 0 { try await Task.sleep(nanoseconds: UInt64(due * 1e6)) }
        }
        let released = nowMs()
        await voice.finishSpeaking()
        await until(8) { self.events.kinds.contains(.finished) }
        for (what, at) in desktop.opened {
            print(String(format: "DONE %6.2f s  %@  (%+.2f s from the end of speech)", (at - started) / 1000, what, (at - released) / 1000))
        }
        print("DONE requests:", model.requests, String(format: "speech: %.2f s", (released - started) / 1000))
        XCTAssertEqual(Set(desktop.opened.map(\.what)).count, desktop.opened.count, "nothing twice")
        await voice.abort()
        await engine.stop()
    }

    private func until(_ timeout: Double = 3, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
