import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// A rehearsal shows one step and ends. The screen never changes, so asking again would only repeat paid requests.
@MainActor final class RehearsalTests: XCTestCase {
    private final class Inputs: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ request: URLRequest) {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let text = (body?["input"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
            lock.withLock { list.append(text) }
        }
        var all: [String] { lock.withLock { list } }
    }

    private let events = Collector(), inputs = Inputs()

    private func brain(_ lines: [[String]], sink: any InputSink, frames: FakeFrames = FakeFrames(makeFrame(id: 1))) -> LiveBrain {
        let events = events, inputs = inputs
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: frames, desktop: FakeDesktop(), sink: sink, log: nil,
                              confirm: { _ in false }, onEvent: { events.add($0) }, reader: { request, _, first, line in
            inputs.add(request)
            first()
            let call = inputs.all.count
            // The same reply over and over, like a model that keeps seeing the same screen.
            for text in lines[min(call, lines.count) - 1] { line(text) }
        })
        brain.start()
        return brain
    }

    private func ended(_ brain: LiveBrain) async -> Bool { await waitUntil { !self.events.events.isEmpty && !brain.isTaskOpen } }

    func testOnePreviewOneRequestWithOrWithoutDone() async {
        for (index, reply) in [["click 100 60"], ["click 100 60", "click 20 20", "type hello"], ["click 100 60", "done Opened"]].enumerated() {
            let sink = RecordingSink(dryRun: true), before = inputs.all.count
            let brain = self.brain([reply], sink: sink)
            brain.submit("Open the report")
            let ok = await ended(brain)
            XCTAssertTrue(ok)
            XCTAssertEqual(inputs.all.count, before + 1, "\(reply)")
            XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)], "\(reply)")
            XCTAssertEqual(events.events.last?.kind, .finished)
            XCTAssertEqual(events.events.last?.note, "Would click.")
            XCTAssertEqual(events.kinds().filter { $0 == .dryRun }.count, index + 1)
            XCTAssertFalse(events.kinds().contains(.posted))
        }
    }

    func testTheNextTaskIsToldTheStepWasNotDone() async {
        let brain = self.brain([["click 100 60"]], sink: RecordingSink(dryRun: true))
        brain.submit("Open the report")
        _ = await ended(brain)
        brain.submit("Now close it")
        _ = await waitUntil { self.inputs.all.count == 2 && !brain.isTaskOpen }
        XCTAssertTrue(inputs.all[1].contains("click: only previewed in rehearsal; it was not done"))
        XCTAssertFalse(inputs.all[1].contains("click: ok"))
    }

    func testAWaitRunsAndTheStepAfterItIsPreviewed() async {
        let sink = RecordingSink(dryRun: true)
        let brain = self.brain([["wait 20"], ["wait 20", "key cmd+s", "key return"]], sink: sink)
        brain.submit("Save it when ready")
        let ok = await ended(brain)
        XCTAssertTrue(ok)
        XCTAssertEqual(inputs.all.count, 2)
        XCTAssertTrue(inputs.all[1].contains("wait: ok"))
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+s")!)])
        XCTAssertEqual(events.kinds().filter { $0 == .dryRun }.count, 1, "a wait is real, not a preview")
    }

    func testARefusedStepStillLooksAgain() async {
        let sink = RecordingSink(dryRun: true)
        let brain = self.brain([["click 500 60"], ["click 20 20"]], sink: sink)
        brain.submit("Open the report")
        let ok = await ended(brain)
        XCTAssertTrue(ok)
        XCTAssertEqual(inputs.all.count, 2)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(events.events.last?.kind, .finished)
    }

    func testAPreviewOfHalfASentenceWaitsForItsEnd() async {
        for corrected in [false, true] {
            let sink = RecordingSink(dryRun: true), before = inputs.all.count
            let frames = FakeFrames(makeFrame(id: 1, signature: [UInt8](repeating: 100, count: 2560)))
            let brain = self.brain([["click 100 60"]], sink: sink, frames: frames)
            let ticket = brain.gate.advance()
            brain.hear(text: "Open the report", utterance: ticket, final: false, ticket: ticket)
            _ = await waitUntil { sink.actions.count == 1 }
            try? await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertTrue(brain.isTaskOpen)
            XCTAssertEqual(inputs.all.count, before + 1)
            if corrected {
                let next = brain.gate.advance()
                brain.hear(text: "Open the report folder", utterance: ticket, final: true, ticket: next)
            } else {
                brain.confirmSpeech(ticket: ticket)
            }
            let ok = await waitUntil { !brain.isTaskOpen }
            XCTAssertTrue(ok)
            XCTAssertEqual(sink.actions.count, corrected ? 2 : 1)
            XCTAssertEqual(inputs.all.count, before + (corrected ? 2 : 1))
            XCTAssertEqual(events.events.last?.kind, .finished)
        }
    }

    func testStopBeforeThePreviewShowsNothing() async {
        let sink = RecordingSink(dryRun: true)
        let brain = self.brain([["wait 2000", "click 100 60"]], sink: sink)
        brain.submit("Open the report")
        _ = await waitUntil { self.events.kinds().contains(.command) }
        brain.stopTask(.cancelled)
        let ok = await ended(brain)
        XCTAssertTrue(ok)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.events.last?.kind, .stopped)
    }

    func testExecuteStillGoesOnWhenTheScreenLooksTheSame() async {
        let sink = RecordingSink()
        let brain = self.brain([["click 100 60", "click 20 20"], ["click 40 20"], ["done Opened"]], sink: sink)
        brain.submit("Open the report")
        let ok = await ended(brain)
        XCTAssertTrue(ok)
        XCTAssertEqual(sink.actions.count, 3)
        XCTAssertEqual(inputs.all.count, 3)
        XCTAssertTrue(inputs.all[1].contains("click: ok"))
        XCTAssertEqual(events.events.last?.note, "Opened")
    }
}
