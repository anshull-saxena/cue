import CoreGraphics
import CueCore
import Providers
import XCTest
@testable import LiveBrain

/// Work goes on while the user speaks: each part of what they say is done as soon as it is clear, nothing twice, and Esc
/// ends it all.
@MainActor final class TalkTests: XCTestCase {
    /// Answers by the newest words of a request, and remembers what each request said.
    private final class Model: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var delay: UInt64 = 20_000_000
        var answer: @Sendable (String, Int) -> [String] = { _, _ in ["done"] }
        var requests: [String] { lock.withLock { asked } }
        func reply(_ request: URLRequest, first: () -> Void, line: (String) -> Void) async throws {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let texts = (body["input"] as! [[String: Any]]).filter { $0["role"] as? String == "user" }.compactMap { $0["content"] as? String }
            let words = texts.last { !$0.hasPrefix("Results:") } ?? ""
            let number = lock.withLock { () -> Int in
                asked.append(words)
                return asked.count
            }
            try await Task.sleep(nanoseconds: delay)
            first()
            answer(words, number).forEach(line)
        }
    }

    private let model = Model(), sink = RecordingSink(), events = Collector(), desktop = FakeDesktop(), frames = FakeFrames(makeFrame(id: 1))
    private var brain: LiveBrain!

    override func setUp() async throws {
        let model = model, events = events
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: frames, desktop: desktop, sink: sink, log: nil,
                          onEvent: { events.add($0) }, reader: { try await model.reply($0, first: $2, line: $3) })
        brain.start()
    }
    override func tearDown() async throws { brain.shutdown() }

    private func pause(_ ms: UInt64 = 80) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    func testEachPartIsDoneWhileTheUserIsStillSpeaking() async throws {
        model.answer = { words, _ in
            if words.contains("finished speaking") { return ["done"] }
            return words.contains("YouTube") ? ["open_url youtube.com", "open_url https://x.com", "done"] : ["open_app Google Chrome", "done"]
        }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Open Google Chrome and", isOver: false, ticket: ticket)
        let opened = await waitUntil { self.desktop.opened == ["Google Chrome"] }
        XCTAssertTrue(opened, "the user has not finished")
        await pause()
        XCTAssertTrue(brain.isTaskOpen, "more is still to come")
        XCTAssertFalse(events.saidDone())
        XCTAssertEqual(model.requests.count, 1, "nothing is asked while nothing new is said")

        brain.hear(soFar: "Open Google Chrome and there YouTube and Twitter", isOver: false, ticket: ticket)
        let sites = await waitUntil { self.desktop.opened.count == 3 }
        XCTAssertTrue(sites)
        XCTAssertEqual(desktop.opened, ["Google Chrome", "https://youtube.com", "https://x.com"])
        brain.hear(soFar: "Open Google Chrome and there YouTube and Twitter", isOver: true, ticket: ticket)
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(desktop.opened.count, 3, "nothing twice")
        XCTAssertEqual(model.requests, ["Instruction, still being spoken: Open Google Chrome and",
                                        "The user went on. All of it, still being spoken: Open Google Chrome and there YouTube and Twitter",
                                        "The user has finished speaking and added nothing."])
    }

    /// Before, every new word threw the running reply away, so a long speech would never get anything done.
    func testNewWordsDoNotStopTheReplyUnderWay() async throws {
        model.delay = 120_000_000
        model.answer = { words, number in number == 1 ? ["click 20 20", "click 60 60", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Click the first", isOver: false, ticket: ticket)
        for words in ["Click the first two", "Click the first two and wait", "Click the first two and wait then"] {
            await pause(30)
            brain.hear(soFar: words, isOver: false, ticket: ticket)
        }
        let clicked = await waitUntil { self.sink.actions.count == 2 }
        XCTAssertTrue(clicked)
        let asked = await waitUntil { self.model.requests.count == 2 }
        XCTAssertTrue(asked)
        XCTAssertEqual(model.requests.last, "The user went on. All of it, still being spoken: Click the first two and wait then", "only the newest")
    }

    func testEscapeEndsItAndTheRestOfTheSentenceIsVoid() async throws {
        model.answer = { _, _ in ["wait 300", "click 20 20"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Click the button", isOver: false, ticket: ticket)
        _ = await waitUntil { self.events.kinds().contains(.command) }
        let stop = try XCTUnwrap(brain.gate.takeOver(escape: true))
        brain.stopTask(.takeoverEscape, advance: false, ticket: stop)
        brain.hear(soFar: "Click the button and the next one", isOver: false, ticket: ticket)
        brain.hear(soFar: "Click the button and the next one", isOver: true, ticket: ticket)
        await pause(400)
        XCTAssertEqual(sink.actions, [])
        XCTAssertFalse(brain.isTaskOpen)
        XCTAssertEqual(model.requests.count, 1)
    }

    /// Esc also counts between the first word and the first command.
    func testEscapeVoidsWordsThatHaveStartedNothingYet() throws {
        let ticket = try XCTUnwrap(brain.gate.listen())
        XCTAssertNil(brain.gate.takeOver(escape: false), "the user may click around while dictating")
        XCTAssertNotNil(brain.gate.takeOver(escape: true))
        brain.hear(soFar: "Open Mail", isOver: true, ticket: ticket)
        XCTAssertFalse(brain.isTaskOpen)
    }

    func testAnotherSentenceDuringTheWorkJoinsIt() async throws {
        model.delay = 100_000_000
        model.answer = { words, _ in words.contains("Notes") ? ["open_app Notes", "done"] : ["open_app Mail", "done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Open Mail", isOver: true, ticket: ticket)
        await pause(30)
        brain.hear(soFar: "And open Notes", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let both = await waitUntil { self.desktop.opened.count == 2 && !self.brain.isTaskOpen }
        XCTAssertTrue(both)
        XCTAssertEqual(desktop.opened, ["Mail", "Notes"])
    }

    func testAFailureIsNotStartedAgainByTheRestOfTheSentence() async throws {
        let events = events, failing = LiveBrain(options: LiveOptions(), key: "k", frames: frames, desktop: desktop, sink: sink, log: nil,
                                                 onEvent: { events.add($0) }, reader: { _, _, _, _ in throw ProviderError.unauthorized })
        failing.start()
        defer { failing.shutdown() }
        let ticket = try XCTUnwrap(failing.gate.listen())
        failing.hear(soFar: "Open Mail and", isOver: false, ticket: ticket)
        let failed = await waitUntil { events.kinds().contains(.failed) && !failing.isTaskOpen }
        XCTAssertTrue(failed)
        failing.hear(soFar: "Open Mail and write to Sam", isOver: false, ticket: ticket)
        failing.hear(soFar: "Open Mail and write to Sam", isOver: true, ticket: ticket)
        await pause()
        XCTAssertFalse(failing.isTaskOpen)
        XCTAssertEqual(events.kinds().filter { $0 == .failed }.count, 1)
    }

    /// `CUE_PROMPT=file` writes the instructions there, to try them on a model by hand.
    func testWritesTheInstructionsWhenAsked() throws {
        guard let file = ProcessInfo.processInfo.environment["CUE_PROMPT"] else { throw XCTSkip("asked for by hand") }
        try LivePrompt.instructions.write(toFile: file, atomically: true, encoding: .utf8)
    }

    func testOnlyWebAddressesAreOpened() throws {
        for (text, url) in [("youtube.com", "https://youtube.com"), ("http://localhost:3000/a", "http://localhost:3000/a"),
                            ("https://www.google.com/search?q=flights+to+goa", "https://www.google.com/search?q=flights+to+goa")] {
            XCTAssertEqual(try Step(line: "open_url " + text).command, .openURL(URL(string: url)!))
        }
        for text in ["file:///etc/passwd", "javascript:alert(1)", "x-apple.systempreferences:", "https://google.com@evil.example", "you tube", "youtube", ""] {
            XCTAssertThrowsError(try Step(line: "open_url " + text), text)
        }
    }

    /// "Can you … scroll": the step is there before the word, and the Mac itself hears that it was said.
    func testAStepMadeReadyRunsTheMomentItsWordsAreSaid() async throws {
        model.delay = 200_000_000
        model.answer = { _, number in number == 1 ? ["if_said scroll down | scroll 100 60 down 8", "if_said play the first video | click 20 20", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "I have YouTube open, can you", isOver: false, ticket: ticket)
        await pause(400)
        XCTAssertEqual(sink.actions, [], "a guess alone does nothing")
        let said = nowMs()
        brain.hear(soFar: "I have YouTube open. Can you scroll down", isOver: false, ticket: ticket)
        let ran = await waitUntil { self.sink.actions.count == 1 }
        XCTAssertTrue(ran)
        XCTAssertLessThan(nowMs() - said, 150, "faster than the model could answer")
        XCTAssertEqual(sink.actions.count, 1)
        guard case .scroll = sink.actions[0] else { return XCTFail("\(sink.actions)") }
        brain.hear(soFar: "I have YouTube open. Can you scroll down", isOver: true, ticket: ticket)
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions.count, 1, "not again")
    }

    func testReadyWordsMayComeOneAfterAnother() async throws {
        model.answer = { _, number in number == 1 ? ["if_said drag the first clip | drag 20 20 100 60", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Now", isOver: false, ticket: ticket)
        await pause()
        for words in ["Now drag", "Now drag the first", "Now drag the first clip"] {
            brain.hear(soFar: words, isOver: false, ticket: ticket)
            XCTAssertEqual(sink.actions, [])
            await pause(60)
        }
        let dragged = await waitUntil { !self.sink.actions.isEmpty }
        XCTAssertTrue(dragged)
        let told = await waitUntil { self.model.requests.contains { $0.contains("drag") } }
        XCTAssertTrue(told)
        XCTAssertEqual(model.requests.filter { $0.contains("drag") }.first, "The user went on. All of it, still being spoken: Now drag the first clip")
    }

    func testOnlyTheVeryWordsConfirmAStep() throws {
        func ready(_ words: String, _ line: String = "scroll 1 1 down") throws -> Prepared {
            Prepared(words: Talking.words(words), step: try Step(line: line), context: StepContext(run: 1, turn: 1, frame: makeFrame(id: 1), windows: []))
        }
        let some = try [ready("scroll"), ready("scroll up"), ready("drag the first video", "drag 1 1 9 9")]
        func hit(_ now: String) -> [String]? { Talking.confirmed(some, used: "Can you", now: now)?.words }
        XCTAssertNil(hit("Can you"))
        XCTAssertNil(hit("Can you scroll"), "it may still become scroll up")
        XCTAssertEqual(hit("can you, scroll up."), ["scroll", "up"])
        XCTAssertEqual(hit("Can you drag the first video"), ["drag", "the", "first", "video"])
        for other in ["Can you not scroll up", "Can you drag the first", "Could you scroll up", "Can you drag the first video away"] {
            XCTAssertNil(hit(other), other)
        }
        XCTAssertEqual(hit("Can you scroll up to the top"), ["scroll", "up"], "harmless, and the model hears the rest")
        XCTAssertThrowsError(try Step(line: "if_said yes | key return"), "only what is easy to undo or see")
        XCTAssertThrowsError(try Step(line: "if_said yes | type hello"))
        XCTAssertThrowsError(try Step(line: "if_said | scroll 1 1 down"))
    }

    func testAWrongGuessDoesNothingAndIsForgotten() async throws {
        model.answer = { words, number in number == 1 ? ["if_said scroll down | scroll 100 60 down 8", "done"] : words.contains("finished") || number > 2 ? ["done"] : ["click 20 20", "done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Can you please", isOver: false, ticket: ticket)
        await pause()
        brain.hear(soFar: "Can you please open the second one", isOver: false, ticket: ticket)
        let clicked = await waitUntil { self.sink.actions.count == 1 }
        XCTAssertTrue(clicked)
        await pause()
        brain.hear(soFar: "Can you please open the second one scroll down", isOver: true, ticket: ticket)
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(sink.actions.count, 1, "that guess was for another moment")
    }

    // MARK: Asked ahead

    /// A request that has nothing to do yet no longer keeps the next words waiting.
    func testNewWordsAreAskedAboutWhileTheRequestBeforeIsStillAnswered() async throws {
        model.delay = 600_000_000
        model.answer = { words, _ in words.contains("Mail") ? ["open_app Mail", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen()), began = nowMs()
        brain.hear(soFar: "Please go and", isOver: false, ticket: ticket)
        await pause(100)
        brain.hear(soFar: "Please go and open Mail", isOver: false, ticket: ticket)
        let opened = await waitUntil { self.desktop.opened == ["Mail"] }
        XCTAssertTrue(opened)
        XCTAssertLessThan(nowMs() - began, 1_150, "one after another would take 1200 at least")
        brain.hear(soFar: "Please go and open Mail", isOver: true, ticket: ticket)
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(desktop.opened, ["Mail"])
    }

    /// The one asked ahead does not know what the one before opened, so it wants it again. It is opened once.
    func testWhatWasOpenedMeanwhileIsNotOpenedAgain() async throws {
        model.delay = 600_000_000
        model.answer = { words, number in
            number == 1 ? ["open_app Mail", "open_url https://google.com", "wait 1000"]
                : number == 2 ? ["open_app mail", "open_url https://www.google.com/", "open_url https://google.com", "open_app Notes", "done"] : ["done"]
        }
        let ticket = try XCTUnwrap(brain.gate.listen()), began = nowMs()
        brain.hear(soFar: "Open Mail and Google", isOver: false, ticket: ticket)
        await pause(100)
        brain.hear(soFar: "Open Mail and Google twice and Notes", isOver: false, ticket: ticket)
        let all = await waitUntil(4) { self.desktop.opened.last == "Notes" }
        XCTAssertTrue(all)
        XCTAssertLessThan(nowMs() - began, 1_300, "the second was not asked anew")
        XCTAssertEqual(desktop.opened, ["Mail", "https://google.com", "https://google.com", "Notes"], "twice only what was said twice")
    }

    /// It saw the screen before the click, and may want the same click again.
    func testAClickVoidsWhatWasAskedAhead() async throws {
        model.delay = 500_000_000
        model.answer = { _, number in number <= 2 ? ["click 20 20", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Click the first", isOver: false, ticket: ticket)
        await pause(100)
        brain.hear(soFar: "Click the first one now", isOver: true, ticket: ticket)
        let ended = await waitUntil(5) { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions.count, 1)
    }

    /// A point from before an app opened means nothing after it.
    func testAskedAheadNothingIsClickedOnAScreenFromBeforeSomethingOpened() async throws {
        model.delay = 500_000_000
        model.answer = { _, number in number == 1 ? ["open_app Mail", "done"] : number == 2 ? ["open_app Mail", "click 20 20"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Open Mail", isOver: false, ticket: ticket)
        await pause(100)
        brain.hear(soFar: "Open Mail and click the first", isOver: true, ticket: ticket)
        let ended = await waitUntil(5) { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions, [])
        XCTAssertGreaterThanOrEqual(model.requests.count, 3, "it looks again")
    }

    func testEscapeAlsoVoidsWhatWasAskedAhead() async throws {
        model.delay = 500_000_000
        model.answer = { _, _ in ["open_app Mail"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Open", isOver: false, ticket: ticket)
        await pause(50)
        brain.hear(soFar: "Open Mail", isOver: false, ticket: ticket)
        let asked = await waitUntil { self.model.requests.count == 2 }
        XCTAssertTrue(asked)
        let stop = try XCTUnwrap(brain.gate.takeOver(escape: true))
        brain.stopTask(.takeoverEscape, advance: false, ticket: stop)
        await pause(700)
        XCTAssertEqual(desktop.opened, [])
        XCTAssertFalse(brain.isTaskOpen)
    }

    // MARK: The pointer

    func testThePointerGlidesToWhatIsClickedAndQuickly() async throws {
        desktop.pointerAt = CGPoint(x: 5, y: 5)
        model.answer = { _, number in number == 1 ? ["click 150 100", "done"] : ["done"] }
        brain.hear(soFar: "Click it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        let moves = sink.actions.compactMap { action -> CGPoint? in if case .move(let point) = action { return point } else { return nil } }
        XCTAssertGreaterThan(moves.count, 4)
        XCTAssertEqual(moves.last, CGPoint(x: 150, y: 100))
        XCTAssertEqual(sink.actions.last, .click(CGPoint(x: 150, y: 100), count: 1), "only once it is there")
        XCTAssertEqual(desktop.shown, moves)
        XCTAssertEqual(desktop.arrivals, [true])
        XCTAssertLessThanOrEqual(Glide(from: .zero, to: CGPoint(x: 5000, y: 5000)).seconds, 0.2)
    }

    func testARefusedClickDoesNotMoveThePointer() async throws {
        desktop.pointerAt = CGPoint(x: 5, y: 5)
        desktop.targets = [known("Password", role: "AXSecureTextField", isPassword: true)]
        model.answer = { _, number in number == 1 ? ["click 150 100"] : ["done"] }
        brain.hear(soFar: "Click it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { self.model.requests.count >= 2 }
        XCTAssertEqual(sink.actions, [])
    }

    /// Something opens over the target while the pointer is on its way.
    func testAWindowThatOpensDuringTheGlideStopsTheClick() async throws {
        desktop.pointerAt = CGPoint(x: 5, y: 5)
        model.answer = { _, number in number == 1 ? ["click 150 100"] : ["done"] }
        brain.hear(soFar: "Click it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let moving = await waitUntil { !self.desktop.shown.isEmpty }
        XCTAssertTrue(moving)
        desktop.windowList.insert(WindowStamp(id: 9, pid: 77, bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: false), at: 0)
        _ = await waitUntil { self.model.requests.count >= 2 }
        XCTAssertFalse(sink.actions.contains { if case .click = $0 { return true } else { return false } })
    }

    func testAScrollIsSpreadOutAndAddsUp() async throws {
        desktop.pointerAt = CGPoint(x: 100, y: 60)
        model.answer = { _, number in number == 1 ? ["scroll 100 60 down 8", "done"] : ["done"] }
        brain.hear(soFar: "Scroll", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { self.events.saidDone() }
        let lines = sink.actions.compactMap { action -> Int? in if case .scroll(_, let lines) = action { return lines } else { return nil } }
        XCTAssertGreaterThan(lines.count, 4)
        XCTAssertEqual(lines.reduce(0, +), 8)
        XCTAssertTrue(lines.allSatisfy { $0 > 0 })
    }
}
