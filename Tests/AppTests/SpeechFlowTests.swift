import CoreGraphics
import LiveBrain
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Microphone to input, offline: real voice engine, bridge and brain; scripted transcription, model, screen and sink.
@MainActor final class SpeechFlowTests: XCTestCase {
    private var socket: ScriptedSocket!
    private var audio: ScriptedAudio!
    private var sink: ListSink!
    private var model: ScriptedModel!
    private var events: EventList!
    private var brain: LiveBrain!
    private var bridge: LiveBridge!
    private var voice: VoiceInput!

    override func setUp() async throws {
        socket = ScriptedSocket()
        audio = ScriptedAudio()
        sink = ListSink()
        model = ScriptedModel()
        events = EventList()
        let (model, events, socket) = (self.model!, self.events!, self.socket!)
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: sink, log: nil,
                          onEvent: { events.add($0) },
                          reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        let brain = self.brain!
        bridge = LiveBridge(gate: brain.gate) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } }
        }
        voice = VoiceInput(target: bridge, audio: audio, connect: { socket }, onStatus: { _ in })
        try await voice.start(continuous: true)
        socket.push(#"{"type":"session.updated"}"#)
    }

    override func tearDown() async throws {
        await voice.abort()
        brain.shutdown()
    }

    private func delta(_ id: String, _ text: String) {
        socket.push(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"\#(id)","delta":"\#(text)"}"#)
    }
    private func final(_ id: String, _ text: String) {
        socket.push(#"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"#)
        socket.push(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(id)","transcript":"\#(text)"}"#)
    }

    /// Says `text` and pauses 250 ms. The plan for it starts although the sentence has not ended.
    private func sayWithShortPause(_ id: String, _ text: String) async {
        let before = brain.gate.ticket
        audio.feed(loud: true, chunks: 4)
        await until { self.brain.gate.ticket > before }
        delta(id, text)
        try? await Task.sleep(nanoseconds: 150_000_000)
        audio.feed(loud: false, chunks: 5)
    }

    func testPlansAtAShortPauseAndActsOnAnEqualFinalWithoutPlanningAgain() async {
        model.script = [["click 100 60"], ["done"]]
        await sayWithShortPause("a", "Open the report")
        await until { self.events.kinds.contains(.command) }
        XCTAssertEqual(model.calls, 1)
        XCTAssertTrue(sink.actions.isEmpty)
        audio.feed(loud: false, chunks: 1)
        final("a", "Open the report.")
        await until { self.sink.actions.count == 1 }
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertFalse(events.kinds.contains(.instruction), "the same words are not a new instruction")
    }

    func testChangedDigitInTheFinalIsACorrection() async {
        model.script = [["type ALPHA-42"], ["type ALPHA-43"], ["done"]]
        await sayWithShortPause("a", "Type ALPHA-42")
        await until { self.events.kinds.contains(.command) }
        audio.feed(loud: false, chunks: 1)
        final("a", "Type ALPHA-43")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.text("ALPHA-43")], "the first reading is never typed")
        XCTAssertTrue(model.lastInput.contains("The speaker went on. The whole instruction is now: Type ALPHA-43"))
    }

    func testSpeakingOnVoidsTheOldPlanBeforeItsNextAction() async {
        model.script = [["wait 400", "click 100 60"], ["click 20 20", "done"]]
        await sayWithShortPause("a", "Open the report")
        await until { self.events.kinds.contains(.command) }
        let old = brain.gate.ticket
        audio.feed(loud: true, chunks: 1)
        await until { self.brain.gate.ticket > old }
        XCTAssertTrue(brain.gate.isSpeaking)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(sink.actions.isEmpty, "the old click never lands, with no final yet")
        XCTAssertEqual(model.calls, 1, "and nothing is planned while the user talks")

        delta("a", " folder")
        audio.feed(loud: false, chunks: 6)
        final("a", "Open the report folder")
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)])
    }

    func testEmptyFinalStopsThePreparedPlan() async {
        model.script = [["wait 400", "click 100 60"]]
        await sayWithShortPause("a", "Open the report")
        await until { self.events.kinds.contains(.command) }
        audio.feed(loud: false, chunks: 1)
        final("a", "")
        await until { self.events.kinds.contains(.stopped) && !self.brain.isTaskOpen }
        XCTAssertFalse(brain.isAwaitingSpeech)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testLostConnectionStopsThePreparedPlan() async {
        model.script = [["wait 400", "click 100 60"]]
        await sayWithShortPause("a", "Open the report")
        await until { self.events.kinds.contains(.command) }
        socket.drop()
        await until { self.events.kinds.contains(.stopped) && !self.brain.isTaskOpen }
        XCTAssertFalse(brain.isAwaitingSpeech)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testTakeoverDropsTheFinalThatFollows() async {
        model.script = [["wait 400", "click 100 60"]]
        await sayWithShortPause("a", "Open the report")
        await until { self.events.kinds.contains(.command) }
        bridge.stop(Rejection.takeoverClick.rawValue)
        audio.feed(loud: false, chunks: 1)
        final("a", "Open the report from Friday")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertFalse(brain.isTaskOpen)
        XCTAssertEqual(model.calls, 1)
        XCTAssertTrue(events.all.filter { $0.kind == .stopped }.allSatisfy { $0.reason == .noInstruction }, "half a sentence is nothing to continue")
    }

    func testTwoSentencesInARowAreBothHeard() async {
        model.script = [["done"]]
        audio.feed(loud: true, chunks: 4)
        audio.feed(loud: false, chunks: 6)
        await until { self.brain.gate.ticket == 1 }
        audio.feed(loud: true, chunks: 4)
        await until { self.brain.gate.ticket == 2 }
        final("a", "Open the report")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.calls, 0, "nothing runs while the second sentence is being said")
        audio.feed(loud: false, chunks: 6)
        final("b", "Then save it")
        await until { self.events.kinds.contains(.finishedWithoutAction) }
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
        XCTAssertTrue(model.lastInput.contains("New words from the user: Then save it"))
    }

    func testTypedWordsReplaceSpeechThatNoRequestUsed() async {
        model.script = [["done"]]
        audio.feed(loud: true, chunks: 4)
        audio.feed(loud: false, chunks: 6)
        await until { self.brain.gate.ticket == 1 }
        audio.feed(loud: true, chunks: 4)
        await until { self.brain.gate.ticket == 2 }
        final("a", "Open the report")
        await until { self.brain.isTaskOpen }
        let typed = brain.holdForTyping()
        brain.hearEarlier(text: "Then delete it", utterance: 2, ticket: 2)
        let next = brain.gate.advance(from: typed)
        brain.hear(text: "Open Notes", utterance: nil, final: true, ticket: next)
        await until { self.events.kinds.contains(.finishedWithoutAction) }
        XCTAssertEqual(model.lastInput, "Instruction: Open Notes")
    }

    /// Typed words replace a sentence that is still being said. Whatever its end turns out to be changes nothing.
    func testTheLateEndOfAReplacedSentenceDoesNotTouchTheTypedTask() async {
        for ending in ["Open the report", ""] {
            model.script = Array(repeating: ["done"], count: model.calls) + [["wait 200", "click 100 60"], ["done"]]
            let before = sink.actions.count, finals = events.kinds.filter { $0 == .finished }.count, ticket = brain.gate.ticket
            audio.feed(loud: true, chunks: 4)
            await until { self.brain.gate.ticket > ticket }
            let typed = brain.holdForTyping()
            brain.hear(text: "Open Notes", utterance: nil, final: true, ticket: brain.gate.advance(from: typed))
            audio.feed(loud: false, chunks: 6)
            final("late\(ending.count)", ending)
            await until { self.events.kinds.filter { $0 == .finished }.count == finals + 1 }
            XCTAssertEqual(sink.actions.count, before + 1)
            XCTAssertFalse(events.kinds.contains(.stopped))
            XCTAssertFalse(model.lastInput.contains("Open the report"))
        }
    }

    func testTheUsersClicksDoNotSwallowWordsWhileNothingRuns() async {
        model.script = [["done"]]
        audio.feed(loud: true, chunks: 4)
        await until { self.brain.gate.ticket == 1 }
        bridge.stop(Rejection.takeoverClick.rawValue)
        audio.feed(loud: false, chunks: 6)
        final("a", "Open the report")
        await until { self.model.calls == 1 }
        XCTAssertTrue(model.lastInput.contains("Instruction: Open the report"))
    }

    func testLosingTheMonitorWhileIdleIsReported() async {
        bridge.stop(Rejection.listeningLost.rawValue)
        await until { self.events.all.last?.reason == .listeningLost }
    }

    func testClosedHearingIgnoresLateSpeech() async {
        bridge.setHearing(false)
        XCTAssertNil(bridge.holdForSpeech(ticket: nil))
        XCTAssertNil(bridge.prepare("Open the report", ticket: nil))
        XCTAssertFalse(bridge.submit("Open the report", stillSpeaking: false, ticket: brain.gate.ticket))
        XCTAssertEqual(brain.gate.ticket, 0)
    }

    private func until(_ timeout: Double = 3, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

// MARK: Scripted parts

final class ScriptedSocket: TranscriptionSocket, @unchecked Sendable {
    private let stream: AsyncThrowingStream<String, Error>
    private let input: AsyncThrowingStream<String, Error>.Continuation
    init() { (stream, input) = AsyncThrowingStream<String, Error>.makeStream() }
    func push(_ text: String) { input.yield(text) }
    func drop() { input.finish(throwing: URLError(.networkConnectionLost)) }
    func send(_ text: String) async throws {}
    func receive() async throws -> String {
        for try await text in stream { return text }
        throw URLError(.cancelled)
    }
    func close() { input.finish() }
}

private final class ScriptedAudio: AudioSource, @unchecked Sendable {
    private let stream: AsyncStream<Data>
    private let input: AsyncStream<Data>.Continuation
    init() { (stream, input) = AsyncStream<Data>.makeStream() }
    func start() throws -> AsyncStream<Data> { stream }
    func stop() { input.finish() }
    /// 50 ms chunks of 24 kHz PCM.
    func feed(loud: Bool, chunks: Int) {
        let samples = (0..<1200).map { Int16(loud ? 8000 * sin(Double($0) / 17) : 0) }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        for _ in 0..<chunks { input.yield(data) }
    }
}

final class ScriptedModel: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [[String]] = [], count = 0, input = ""
    var script: [[String]] {
        get { lock.withLock { replies } }
        set { lock.withLock { replies = newValue } }
    }
    var calls: Int { lock.withLock { count } }
    var lastInput: String { lock.withLock { input } }

    func reply(to request: URLRequest, first: () -> Void, line: (String) -> Void) async throws {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let words = (body?["input"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
        let lines: [String] = lock.withLock {
            count += 1
            input = words
            return count <= replies.count ? replies[count - 1] : ["done"]
        }
        first()
        lines.forEach(line)
    }
}

final class ListSink: InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [InputAction] = []
    var actions: [InputAction] { lock.withLock { list } }
    func perform(_ action: InputAction) throws { lock.withLock { list.append(action) } }
}

final class EventList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [LabEvent] = []
    func add(_ event: LabEvent) { lock.withLock { list.append(event) } }
    var all: [LabEvent] { lock.withLock { list } }
    var kinds: [LabEvent.Kind] { all.map(\.kind) }
}

final class StillScreen: LiveFrameSource, @unchecked Sendable {
    let latest: LiveFrame? = LiveFrame(id: 1, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                                       geometry: LiveGeometry(display: CGRect(x: 0, y: 0, width: 200, height: 120),
                                                              pixels: CGSize(width: 200, height: 120)), capturedAt: 1)
    var checkedAt: Double { nowMs() }
}

@MainActor final class PlainDesktop: LiveDesktop {
    private let field = ElementRef(pid: 42, role: "AXTextField", object: NSObject())
    func target(at point: CGPoint) -> LiveTarget { LiveTarget(isPassword: false, pid: 42, element: field) }
    func focus() -> LiveTarget { LiveTarget(isPassword: false, pid: 42, element: field) }
    func focusedElement() -> ElementRef? { field }
    func display() -> CGRect { CGRect(x: 0, y: 0, width: 200, height: 120) }
    func frontApp() -> (pid: Int32, bundleID: String?)? { (42, "com.example.editor") }
    func bundleID(pid: Int32) -> String? { "com.example.editor" }
    func windows() -> [WindowStamp] { [WindowStamp(id: 1, pid: 42, bounds: display(), isOwn: false)] }
    var secureInput: Bool { false }
    var ownsKeyboard: Bool { false }
    func text(of field: ElementRef) -> String? { nil }
    func apps() -> [String] { [] }
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {}
}
