import LiveBrain
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// What speech and the input monitor do while the main thread is still busy. Here it runs only when a test says so.
@MainActor final class InterruptionRaceTests: XCTestCase {
    private final class MainQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var work: [@MainActor (LiveBrain) -> Void] = []
        func add(_ item: @escaping @MainActor (LiveBrain) -> Void) { lock.withLock { work.append(item) } }
        @MainActor func run(_ brain: LiveBrain) {
            lock.withLock { defer { work = [] }; return work }.forEach { $0(brain) }
        }
    }

    private static let takeovers: [Rejection] = [.takeoverEscape, .takeoverKey, .takeoverClick, .takeoverDrag, .takeoverScroll]
    private var model: ScriptedModel!, events: EventList!, sink: ListSink!, main: MainQueue!, brain: LiveBrain!, bridge: LiveBridge!

    override func setUp() async throws { start() }
    override func tearDown() async throws { brain.shutdown() }

    private func start() {
        brain?.shutdown()
        let (model, events, main) = (ScriptedModel(), EventList(), MainQueue())
        (self.model, self.events, self.main, sink) = (model, events, main, ListSink())
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: StillScreen(), desktop: PlainDesktop(), sink: sink, log: nil,
                          onEvent: { events.add($0) },
                          reader: { request, _, first, line in try await model.reply(to: request, first: first, line: line) })
        brain.start()
        bridge = LiveBridge(gate: brain.gate) { main.add($0) }
    }

    private func deliver() { main.run(brain) }
    private func pause(_ ms: UInt64 = 60) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
    private func until(line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            if Date() > deadline { return XCTFail("Condition not met in time", line: line) }
            await pause(5)
        }
    }

    // MARK: Taking over before anything runs

    func testEscapeDropsWordsThatAreStillBeingSaidOrTranscribed() async throws {
        let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
        bridge.stop(Rejection.takeoverEscape.rawValue)
        XCTAssertFalse(brain.gate.isSpeaking, "at once, on the thread of the monitor")
        XCTAssertNil(bridge.prepare("Open", ticket: sentence))
        XCTAssertFalse(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence))
        deliver()
        await pause()
        XCTAssertEqual(model.calls, 0)
        XCTAssertFalse(brain.isTaskOpen || brain.isAwaitingSpeech)
        XCTAssertEqual(events.all.last?.kind, .stopped)
        XCTAssertFalse(events.all.last?.reason?.isPause == true, "there is nothing to continue")
    }

    func testUsingTheMacWhileDictatingIntoAnIdleSessionDropsNothing() async throws {
        for reason in Self.takeovers.dropFirst() {
            start()
            let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
            bridge.stop(reason.rawValue)
            XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence), "\(reason)")
            deliver()
            await until { self.model.calls == 1 }
        }
        start()
        let ticket = brain.gate.ticket
        Self.takeovers.forEach { bridge.stop($0.rawValue) }
        XCTAssertEqual(brain.gate.ticket, ticket, "nothing is said and nothing runs")
    }

    func testEveryTakeoverCountsFromTheMomentWordsAreAccepted() async throws {
        for reason in Self.takeovers {
            for final in [false, true] {
                start()
                let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
                if final { XCTAssertTrue(bridge.submit("Open the report", stillSpeaking: false, ticket: sentence)) }
                else { XCTAssertNotNil(bridge.prepare("Open the report", ticket: sentence)) }
                // The main thread has not heard of the words yet.
                bridge.stop(reason.rawValue)
                deliver()
                await pause()
                XCTAssertEqual(model.calls, 0, "\(reason) \(final)")
                XCTAssertFalse(brain.isTaskOpen)
                XCTAssertFalse(brain.gate.isWorking)

                model.script = [["click 100 60"], ["done"]]
                let next = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
                XCTAssertTrue(bridge.submit("Open Notes", stillSpeaking: false, ticket: next))
                deliver()
                await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
                XCTAssertEqual(sink.actions.count, 1)
                let ticket = brain.gate.ticket
                bridge.stop(Rejection.takeoverClick.rawValue)
                XCTAssertEqual(brain.gate.ticket, ticket, "the task is over, so a click is just a click")
            }
        }
    }

    func testTheEndOfAnOldTaskDoesNotHideNewWordsFromATakeover() async throws {
        model.script = [["wait 3000"]]
        brain.submit("Wait")
        await until { self.events.kinds.contains(.command) }
        bridge.stop(Rejection.takeoverClick.rawValue)
        deliver()
        let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
        XCTAssertTrue(bridge.submit("Open Notes", stillSpeaking: false, ticket: sentence))
        await until { !self.brain.isTaskOpen }
        bridge.stop(Rejection.takeoverKey.rawValue)
        deliver()
        await pause()
        XCTAssertEqual(model.calls, 1)
        XCTAssertFalse(brain.isTaskOpen)
    }

    func testClosingTheMicrophoneEndsAPlanWhoseSentenceWillNeverEnd() async throws {
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: LiveScreen(onFailure: {}), takeover: nil) { target, _, status in
            VoiceInput(target: target, audio: SilentMicrophone(), connect: { ScriptedSocket() }, onStatus: status)
        }
        try await run.startVoice(apiKey: "k") { _ in }
        let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
        XCTAssertNotNil(bridge.prepare("Open the", ticket: sentence))
        run.stopVoice()
        deliver()
        await pause()
        XCTAssertEqual(model.calls, 0)
        XCTAssertFalse(brain.isTaskOpen)

        // A half sentence that something newer has replaced is no reason to stop that.
        model.script = [["wait 200", "click 100 60"], ["done"]]
        try await run.startVoice(apiKey: "k") { _ in }
        let half = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
        XCTAssertNotNil(bridge.prepare("Open the", ticket: half))
        run.submit("Open Notes")
        await until { self.events.kinds.contains(.command) }
        run.stopVoice()
        deliver()
        await until { self.events.kinds.contains(.finished) }
        XCTAssertEqual(sink.actions.count, 1)
        await run.shutdown()
    }

    // MARK: Half a sentence

    /// Every way to lose the end of a sentence the model is already planning for.
    private var losses: [(String, (LiveBridge, Int) -> Void)] {
        Self.takeovers.map { reason in ("\(reason)", { bridge, _ in bridge.stop(reason.rawValue) }) }
            + [("empty", { $0.stop("Speech without recognizable words.", ticket: $1) }), ("failed", { $0.stop("Voice input failed.", ticket: $1) })]
    }

    func testHalfASentenceThatLostItsEndIsNeverCarriedOn() async throws {
        for (name, lose) in losses {
            start()
            model.script = [["click 100 60", "done"], ["click 100 60", "done"], ["done"]]
            let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
            let plan = try XCTUnwrap(bridge.prepare("Delete the", ticket: sentence))
            deliver()
            await until { self.events.kinds.contains(.command) }
            XCTAssertTrue(model.lastInput.contains("Delete the"), "planning has begun")
            lose(bridge, plan)
            deliver()
            await until { !self.brain.isTaskOpen }
            XCTAssertFalse(brain.canContinue, name)
            XCTAssertEqual(events.all.last?.reason, .noInstruction, "the user has to say it again: \(name)")

            brain.continueTask()
            XCTAssertFalse(bridge.submit("Delete the", stillSpeaking: false, ticket: plan))
            deliver()
            await pause()
            XCTAssertEqual(model.calls, 1, name)
            XCTAssertTrue(sink.actions.isEmpty, name)

            // Nor does the next task hear of it.
            model.script = [[], ["done"]]
            brain.submit("Open Notes")
            await until { self.model.calls == 2 }
            XCTAssertFalse(model.lastInput.contains("Delete the"), name)
            XCTAssertFalse(model.lastInput.contains("click 100 60"), name)
        }
    }

    func testALostInterjectionLeavesTheTaskAsItWas() async throws {
        for (name, lose) in losses {
            start()
            model.script = [["click 20 20", "wait 3000"], ["click 100 60", "done"], ["done"]]
            brain.submit("Export it")
            await until { self.events.kinds.filter { $0 == .command }.count == 2 }
            let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
            let plan = try XCTUnwrap(bridge.prepare("and delete the", ticket: sentence))
            deliver()
            await until { self.model.calls == 2 }
            XCTAssertTrue(model.lastInput.contains("and delete the"))
            await pause(30)
            lose(bridge, plan)
            deliver()
            await until { !self.brain.isTaskOpen }
            XCTAssertTrue(brain.canContinue, name)
            XCTAssertEqual(sink.actions.count, 1, name)

            brain.continueTask()
            await until { self.events.kinds.contains(.finished) }
            XCTAssertEqual(model.calls, 3, name)
            XCTAssertTrue(model.lastInput.contains("Instruction: Export it"), name)
            XCTAssertTrue(model.lastInput.contains("Sent to the Mac: #1 click."), name)
            XCTAssertFalse(model.lastInput.contains("delete the"), name)
            XCTAssertFalse(model.lastInput.contains("click 100 60"), "nor the plan made for it: \(name)")
            XCTAssertEqual(sink.actions.count, 1, name)
        }
    }

    func testAConfirmedSentenceCountsAlsoAfterAPause() async throws {
        for early in [false, true] {
            start()
            model.script = [["wait 3000", "click 100 60"], ["done"]]
            let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
            let plan = try XCTUnwrap(bridge.prepare("Open the report", ticket: sentence))
            if !early {
                deliver()
                await until { self.events.kinds.contains(.command) }
            }
            XCTAssertTrue(bridge.submit("Open the report.", stillSpeaking: false, ticket: plan))
            deliver()
            await until { self.events.kinds.contains(.command) }
            bridge.stop(Rejection.takeoverClick.rawValue)
            deliver()
            await until { !self.brain.isTaskOpen }
            XCTAssertTrue(brain.canContinue)
            brain.continueTask()
            await until { self.model.calls == 2 }
            XCTAssertTrue(model.lastInput.contains("Open the report"))
        }
    }

    // MARK: Continue

    /// A paused task, and a sentence that began during the pause.
    private func pausedWhileSpeaking() async throws -> Int {
        start()
        model.script = [["click 20 20", "wait 3000"], ["wait 150", "click 100 60"], ["done"]]
        brain.submit("Export it")
        await until { self.events.kinds.filter { $0 == .command }.count == 2 }
        bridge.stop(Rejection.takeoverClick.rawValue)
        deliver()
        await until { !self.brain.isTaskOpen }
        return try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
    }

    func testNothingSaidBeforeContinueReachesTheContinuedTask() async throws {
        let late: [(String, (LiveBridge, Int) -> Void)] = [
            ("final", { XCTAssertFalse($0.submit("Delete it", stillSpeaking: false, ticket: $1)) }),
            ("partial", { XCTAssertNil($0.prepare("Delete it", ticket: $1)) }),
            ("went on", { XCTAssertNil($0.holdForSpeech(ticket: $1)) }),
            ("empty", { $0.stop("Speech without recognizable words.", ticket: $1) }),
            ("failed", { $0.stop("Voice input failed.", ticket: $1) }),
        ]
        for (name, arrive) in late {
            for delivered in [false, true] {
                let sentence = try await pausedWhileSpeaking()
                if delivered { deliver() }
                brain.continueTask()
                XCTAssertFalse(brain.gate.isSpeaking, name)
                arrive(bridge, sentence)
                deliver()
                await until { self.events.kinds.contains(.finished) && !self.brain.isTaskOpen }
                XCTAssertEqual(events.kinds.filter { $0 == .stopped }.count, 1, "only the pause: \(name)")
                XCTAssertEqual(sink.actions.count, 2, name)
                XCTAssertFalse(model.lastInput.contains("Delete it"), name)
                // Later still, when the task is over.
                arrive(bridge, sentence)
                deliver()
                XCTAssertEqual(events.all.last?.kind, .finished, name)
            }
        }
    }

    func testNewWordsAfterContinueStillCorrectTheTask() async throws {
        let old = try await pausedWhileSpeaking()
        brain.continueTask()
        let new = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
        XCTAssertFalse(bridge.submit("Delete it", stillSpeaking: true, ticket: old))
        XCTAssertTrue(bridge.submit("As a PDF", stillSpeaking: false, ticket: new))
        deliver()
        await until { self.events.kinds.contains(.finished) }
        XCTAssertTrue(model.lastInput.contains("New words from the user: As a PDF"))
        XCTAssertFalse(model.lastInput.contains("Delete it"))
    }

    func testALostSentenceStillPausesWhatRuns() async throws {
        model.script = [["wait 3000", "click 100 60"]]
        brain.submit("Export it")
        await until { self.events.kinds.contains(.command) }
        let sentence = try XCTUnwrap(bridge.holdForSpeech(ticket: nil))
        bridge.stop("Speech without recognizable words.", ticket: sentence)
        deliver()
        await until { !self.brain.isTaskOpen }
        XCTAssertEqual(events.all.last?.reason, .speechLost)
        XCTAssertTrue(sink.actions.isEmpty)
    }
}

private final class SilentMicrophone: AudioSource, @unchecked Sendable {
    func start() throws -> AsyncStream<Data> { AsyncStream { _ in } }
    func stop() {}
}
