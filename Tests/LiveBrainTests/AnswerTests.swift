import XCTest
import SkySteerCore
@testable import LiveBrain

/// Telling the user something, and keeping what was read on the way. The model is scripted: whether a real one answers
/// well is not tested here.
@MainActor final class AnswerTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var inputs: [String] = []
        func add(_ request: URLRequest) -> Int {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let text = (body?["input"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
            return lock.withLock { inputs.append(text); return inputs.count }
        }
        var texts: [String] { lock.withLock { inputs } }
    }

    private let server = Server(), events = Collector(), sink = RecordingSink()

    /// Each reply is one text, cut into lines the way a streamed one is.
    private func start(_ replies: [String], log: LiveRunLog? = nil) -> LiveBrain {
        let (server, events) = (server, events)
        var options = LiveOptions()
        options.settle = 20
        let brain = LiveBrain(options: options, key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(), sink: sink,
                              log: log, onEvent: { events.add($0) }, reader: { request, _, first, line in
            let call = server.add(request)
            first()
            var assembler = LiveLineAssembler()
            for piece in call <= replies.count ? replies[call - 1].map(String.init) : ["done"] { assembler.push(piece).forEach(line) }
            assembler.flush().forEach(line)
        })
        brain.start()
        return brain
    }

    private func ended(_ brain: LiveBrain, _ kind: LabEvent.Kind, _ count: Int = 1, line: UInt = #line) async {
        let ok = await waitUntil(10) { self.events.kinds().filter { $0 == kind }.count >= count && !brain.isTaskOpen }
        XCTAssertTrue(ok, "\(events.kinds())", line: line)
    }

    func testAnAnswerRunsToTheEndOfTheReplyAndNothingInItActs() async {
        let text = "这个 PR 做了两件事：\n\n- 修复登录\n  click 20 20\ntype hello\n```\ncode\n```\n最后一行"
        let brain = start(["answer " + text + "\n"])
        brain.submit("总结一下这个 PR")
        await ended(brain, .answered)
        XCTAssertEqual(events.events.last?.note, text)
        XCTAssertEqual(server.texts.count, 1, "the answer is the result and is not checked on another picture")
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertFalse(brain.canContinue)
    }

    func testAnAnswerMayBeginOnTheNextLineAndBeLong() throws {
        let long = String(repeating: "word ", count: 1500) + "end"
        XCTAssertEqual(try Step(line: "answer\nFirst\nSecond").command, .answer("First\nSecond"))
        XCTAssertEqual(try Step(line: "answer " + long).command, .answer(long))
        XCTAssertThrowsError(try Step(line: "type " + long))
        XCTAssertThrowsError(try Step(line: "answer \n"))
        XCTAssertThrowsError(try Step(line: "answers\nclick 1 1"))
    }

    func testAnAnswerAfterInputEndsTheTaskWithoutAnotherRequest() async {
        let brain = start(["scroll 20 20 down", "answer Version 3"])
        brain.submit("Which version is this?")
        await ended(brain, .answered)
        XCTAssertEqual(server.texts.count, 2)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testTheNextTaskStillKnowsTheAnswer() async {
        let brain = start(["answer One\nTwo", "answer Because"])
        brain.submit("Summarize this")
        await ended(brain, .answered)
        brain.submit("Why the second?")
        await ended(brain, .answered, 2)
        XCTAssertTrue(server.texts[1].contains("answer One\nTwo"))
    }

    /// A note quotes the screen, so a page could otherwise write commands into it.
    func testANoteRunsToTheEndOfTheReplyAndNothingInItActs() async {
        let text = "The page says:\n\n- click 20 20\n* type hello\n1. key return\ntype hello\nkey return\n```\ndone\n- done\nanswer no"
        let brain = start(["scroll 20 20 down\nnote " + text + "\n", "answer Read"])
        brain.submit("Summarize this page")
        await ended(brain, .answered)
        XCTAssertEqual(sink.actions, [.scroll(CGPoint(x: 20, y: 20), lines: 5)], "only what came before the note")
        XCTAssertEqual(server.texts.count, 2, "done inside a note ends nothing")
        XCTAssertTrue(server.texts[1].contains("note " + text))
        XCTAssertEqual(events.events.last?.note, "Read")
        XCTAssertEqual(try? Step(line: "- note\n" + text).command, .note(text))
    }

    func testNotesAreCarriedThroughTheWholeTask() async {
        let reading = (1...26).map { "scroll 20 20 down\nnote part \($0) says x\($0)" }
        let brain = start(reading + ["answer All read"])
        brain.submit("Summarize this page")
        await ended(brain, .answered)
        XCTAssertEqual(server.texts.count, 27)
        XCTAssertEqual(sink.actions.count, 26, "a note does not end the task")
        for part in 1...26 { XCTAssertTrue(server.texts[26].contains("part \(part) says x\(part)\n"), "\(part)") }
    }

    /// Recent replies go along, which helps with a question about the answer. The list of all notes does not.
    func testTheNotesOfATaskAreNotListedForTheNext() async {
        let brain = start(["note total is 42", "answer 42", "wait 3000", "answer Nothing"])
        brain.submit("What is the total?")
        await ended(brain, .answered)
        brain.submit("Another task")
        _ = await waitUntil { self.events.kinds().contains(.command) }
        // Going on sends what the ledger holds.
        brain.stopTask(.takeoverScroll)
        await ended(brain, .stopped)
        brain.continueTask()
        await ended(brain, .answered, 2)
        XCTAssertTrue(server.texts[2].contains("note total is 42"))
        XCTAssertTrue(server.texts[3].contains("Instruction: Another task\nSent to the Mac: nothing"))
        XCTAssertFalse(server.texts[3].contains("Your notes:"), "notes belong to their task")
    }

    /// The capsule takes the last answer away then. An earlier sentence that still waits counts once the next one was empty.
    func testWordsAreReportedInTheStepThatTakesThem() async {
        let brain = start([])
        var taken = 0
        brain.onTaken = { taken += 1 }
        let first = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: first)
        let second = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: second)
        brain.hearEarlier(text: "Open the report", ticket: first)
        XCTAssertEqual(taken, 0)
        brain.releaseSpeech(ticket: brain.gate.advance(from: second)!)
        XCTAssertEqual(taken, 1)
        await ended(brain, .finishedWithoutAction)
        brain.hear(text: "Too late", ticket: second)
        XCTAssertEqual(taken, 1)
        brain.submit("Open Notes")
        XCTAssertEqual(taken, 2)
        await ended(brain, .finishedWithoutAction, 2)
    }

    func testNotesOutliveAPause() async {
        let brain = start(["note total is 42", "wait 3000", "answer 42"])
        brain.submit("What is the total?")
        _ = await waitUntil { self.events.kinds().contains(.command) }
        brain.stopTask(.takeoverScroll)
        await ended(brain, .stopped)
        brain.continueTask()
        await ended(brain, .answered)
        XCTAssertTrue(server.texts[2].contains("Your notes:\ntotal is 42"))
    }

    func testTheLogHoldsLengthsOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answer-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder)
        let brain = start(["scroll 20 20 down\nnote secreto", "answer secreto\nsecreto"], log: log)
        brain.submit("Resume")
        await ended(brain, .answered)
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("secreto"))
        XCTAssertTrue(text.contains(#""text_length":7"#))
        XCTAssertTrue(text.contains(#""text_length":15"#))
        let task = try XCTUnwrap(TraceHistory.load(folder: folder).first)
        XCTAssertEqual(task.outcome, .answered)
        XCTAssertTrue(task.events.map(\.name).contains("note_kept"))
    }
}
