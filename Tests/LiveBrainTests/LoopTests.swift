import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// The live pacing: lines run as they arrive, at most six per turn, a refusal drops the rest and looks again.
@MainActor final class LoopTests: XCTestCase {
    private func brain(lines: [[String]], frames: FakeFrames, sink: RecordingSink, events: Collector,
                       log: LiveRunLog? = nil, desktop: FakeDesktop? = nil,
                       beforeLines: (@Sendable (Int) -> Void)? = nil) -> (LiveBrain, Counter) {
        let calls = Counter()
        let reader: LiveReader = { _, log, first, onLine in
            let call = calls.next()
            log?.write("request_sent")
            beforeLines?(call)
            first()
            for line in call <= lines.count ? lines[call - 1] : ["done"] { onLine(line) }
        }
        let brain = LiveBrain(options: LiveOptions(), key: "sk-test-secret", frames: frames, desktop: desktop ?? FakeDesktop(), sink: sink,
                              log: log, confirm: { _ in false }, onEvent: { events.add($0) }, reader: reader)
        brain.start()
        return (brain, calls)
    }

    func testRunsLinesAndFinishes() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, calls) = self.brain(lines: [["click 100 60", "click 20 20", "done Opened"]], frames: FakeFrames(makeFrame(id: 1)),
                                        sink: sink, events: events)
        brain.submit("Open the File menu")
        let finished = await waitUntil { events.kinds().contains(.finished) }
        XCTAssertTrue(finished)
        XCTAssertEqual(calls.count, 1, "Commands run from one response without waiting for another frame")
        XCTAssertEqual(sink.actions.count, 2)
        let kinds = events.kinds()
        XCTAssertEqual(kinds.first, .instruction)
        XCTAssertTrue(kinds.contains(.request))
        XCTAssertTrue(kinds.contains(.firstDelta))
        XCTAssertEqual(kinds.filter { $0 == .posted }.count, 2)
        XCTAssertEqual(events.events.last?.note, "Opened")
        XCTAssertEqual(Set(events.events.map(\.run)).count, 1)
    }

    func testAtMostSixCommandsPerTurn() async {
        let sink = RecordingSink(), events = Collector()
        let eight = (0..<8).map { "click \(10 + $0 * 10) 20" }
        let (brain, calls) = self.brain(lines: [eight, ["done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Click everything")
        let finished = await waitUntil { events.kinds().contains(.finished) }
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.actions.count, 6)
        XCTAssertEqual(calls.count, 2)
    }

    func testStaleRefusalDropsRestOfTurnAndLooksAgain() async {
        let sink = RecordingSink(), events = Collector()
        let frames = FakeFrames(makeFrame(id: 1))
        let (brain, calls) = self.brain(lines: [["click 100 60", "click 20 20"], ["click 20 20", "done"]], frames: frames,
                                        sink: sink, events: events, beforeLines: { call in
            // A popup lands on the target while the first response streams in.
            if call == 1 { frames.latest = makeFrame(id: 2, mark: CGRect(x: 80, y: 50, width: 40, height: 20)) }
        })
        brain.submit("Export the PDF")
        let finished = await waitUntil { events.kinds().contains(.finished) }
        XCTAssertTrue(finished)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], "Only the replanned click ran")
        let rejected = events.events.filter { $0.kind == .rejected }
        XCTAssertEqual(rejected.map(\.reason), [.staleTarget])
        XCTAssertGreaterThan(rejected.first?.changed ?? 0, 0.08)
    }

    func testStopEndsTaskOnceAndVoidsPosts() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, _) = self.brain(lines: [["wait 2000", "click 100 60"]], frames: FakeFrames(makeFrame(id: 1)),
                                    sink: sink, events: events)
        brain.submit("Wait then click")
        _ = await waitUntil { events.kinds().contains(.command) }
        brain.stopTask(.takeover)
        brain.stopTask(.cancelled)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        let terminal = events.events.filter { [.stopped, .finished, .failed].contains($0.kind) }
        XCTAssertEqual(terminal.count, 1)
        XCTAssertEqual(terminal.first?.reason, .takeover)
    }

    func testNewWordsReplanAndAdvanceTheRun() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, _) = self.brain(lines: [["wait 1500"], ["done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Zoom in")
        _ = await waitUntil { events.kinds().contains(.command) }
        let first = brain.run
        brain.submit("No, export the report instead")
        XCTAssertGreaterThan(brain.run, first)
        let finished = await waitUntil { events.kinds().contains(.finished) }
        XCTAssertTrue(finished)
        XCTAssertEqual(events.events.last?.run, brain.run)
    }

    func testRepliesWithoutACommandNeverCountAsDone() async {
        for reply in [[], ["I would click the File menu."], ["I cannot do that.", "done"], ["click here now please"]] as [[String]] {
            let sink = RecordingSink(), events = Collector()
            let (brain, calls) = self.brain(lines: Array(repeating: reply, count: 10), frames: FakeFrames(makeFrame(id: 1)),
                                            sink: sink, events: events)
            brain.submit("Open the File menu")
            let failed = await waitUntil { events.kinds().contains(.failed) }
            XCTAssertTrue(failed)
            XCTAssertFalse(events.kinds().contains(.finished), "\(reply)")
            XCTAssertEqual(events.events.last?.reason, .invalid)
            XCTAssertEqual(calls.count, LiveBrain.maxEmptyReplies)
            XCTAssertTrue(sink.actions.isEmpty)
        }
    }

    func testDoneAfterOnlyRefusalsFailsWithTheReason() async {
        let sink = RecordingSink(), events = Collector(), desktop = FakeDesktop()
        desktop.windowList.insert(WindowStamp(id: 8, pid: getpid(), bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: true), at: 0)
        let (brain, _) = self.brain(lines: [["click 100 60"], ["wait 1", "click 20 20"], ["done"]], frames: FakeFrames(makeFrame(id: 1)),
                                    sink: sink, events: events, desktop: desktop)
        brain.submit("Click the blue target")
        let failed = await waitUntil { events.kinds().contains(.failed) }
        XCTAssertTrue(failed)
        XCTAssertFalse(events.kinds().contains(.finished))
        XCTAssertEqual(events.events.last?.reason, .ownWindow)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testDoneStillCountsWhenNothingWasNeededOrSomethingRan() async {
        for lines in [[["done Already open"]], [["click 500 60"], ["click 20 20", "done"]]] as [[[String]]] {
            let events = Collector()
            let (brain, _) = self.brain(lines: lines, frames: FakeFrames(makeFrame(id: 1)), sink: RecordingSink(), events: events)
            brain.submit("Open the File menu")
            let finished = await waitUntil { events.kinds().contains(.finished) }
            XCTAssertTrue(finished)
        }
    }

    func testUnusableReplyIsLoggedByReasonOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-log-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder), events = Collector()
        let (brain, _) = self.brain(lines: [["The secret plan"], ["click one two"], ["click 20 20", "done"]], frames: FakeFrames(makeFrame(id: 1)),
                                    sink: RecordingSink(), events: events, log: log)
        brain.submit("Open the File menu")
        _ = await waitUntil { events.kinds().contains(.finished) }
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        for reason in ["not_a_command", "text_only", "bad_arguments"] { XCTAssertTrue(text.contains(reason), reason) }
        XCTAssertFalse(text.contains("secret plan"))
        XCTAssertFalse(text.contains("one two"))
    }

    // MARK: Unfinished sentences

    private func hear(_ brain: LiveBrain, _ text: String, _ utterance: Int?, final: Bool) -> Int {
        let ticket = brain.gate.advance()
        brain.hear(text: text, utterance: utterance ?? ticket, final: final, ticket: ticket)
        return utterance ?? ticket
    }

    func testPartialActsEarlyWaitsForTheEndAndIsNotRedone() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, calls) = self.brain(lines: [["click 100 60", "done"], ["done"]], frames: FakeFrames(makeFrame(id: 1)),
                                        sink: sink, events: events)
        _ = hear(brain, "Open the report", nil, final: false)
        let acted = await waitUntil { sink.actions.count == 1 }
        XCTAssertTrue(acted, "starts on the partial")
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(events.kinds().contains(.finished), "done means nothing while the sentence is open")
        XCTAssertEqual(calls.count, 1)
        brain.confirmSpeech()
        let finished = await waitUntil { events.kinds().contains(.finished) }
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testEmptyReplyToAPartialWaitsInsteadOfFailing() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, calls) = self.brain(lines: [[], ["click 100 60", "done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        let sentence = hear(brain, "Open the", nil, final: false)
        _ = await waitUntil { calls.count == 1 }
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(events.kinds().contains(.rejected))
        _ = hear(brain, "Open the report", sentence, final: true)
        let finished = await waitUntil { events.kinds().contains(.finished) }
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testStopAfterAPartialEndsItAndLateWordsStayDropped() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, _) = self.brain(lines: [["wait 2000", "click 100 60"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        let sentence = hear(brain, "Open the report", nil, final: false)
        let late = brain.gate.ticket
        _ = await waitUntil { events.kinds().contains(.command) }
        brain.gate.advance(stop: true)
        brain.stopTask(.takeover, advance: false)
        brain.hear(text: "Open the report now", utterance: sentence, final: true, ticket: late)
        brain.hearEarlier(text: "Open the report now", utterance: sentence, ticket: late)
        let closed = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(closed)
        XCTAssertFalse(brain.isAwaitingSpeech)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.kinds().filter { $0 == .stopped }.count, 1)
    }

    func testModelErrorFailsTheRun() async {
        let events = Collector()
        let reader: LiveReader = { _, _, _, _ in throw CommandError(message: "HTTP 401 invalid key") }
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(),
                              sink: RecordingSink(), log: nil, confirm: { _ in false }, onEvent: { events.add($0) }, reader: reader)
        brain.start()
        brain.submit("Open the File menu")
        let failed = await waitUntil { events.kinds().contains(.failed) }
        XCTAssertTrue(failed)
        XCTAssertEqual(events.events.last?.reason, .modelFailed)
    }

    func testLogKeepsNoKeyNoTextAndMarksBrain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-log-\(UUID().uuidString)").path
        let log = try LiveRunLog(folder: folder)
        let sink = RecordingSink(), events = Collector()
        let frames = FakeFrames(makeFrame(id: 1))
        let (brain, _) = self.brain(lines: [["type secret words", "click 100 60", "done"]], frames: frames, sink: sink,
                                    events: events, log: log)
        brain.submit("Type the secret words")
        _ = await waitUntil { events.kinds().contains(.finished) }
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("sk-test-secret"))
        XCTAssertFalse(text.contains("secret words"))
        XCTAssertFalse(text.contains("Type the secret"))
        let records = text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        XCTAssertTrue(records.allSatisfy { $0["brain"] as? String == "live" })
        let names = Set(records.compactMap { $0["event"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["text_submitted", "request_sent", "command_ready", "command_executed"]))
        let typed = try XCTUnwrap(records.first { $0["name"] as? String == "type" && $0["event"] as? String == "command_executed" })
        XCTAssertEqual(typed["text_length"] as? Int, 12)
        XCTAssertNotNil(typed["changed_cells"])
        XCTAssertNotNil(typed["position"])
        XCTAssertNotNil(typed["stale"])
        try? FileManager.default.removeItem(atPath: folder)
    }
}
