import AppKit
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
    private let board = NSPasteboard(name: .init("cue-test-\(UUID().uuidString)"))
    private let notes = FileManager.default.temporaryDirectory.appendingPathComponent("cue-\(UUID().uuidString)/Notes.md").path

    override func setUp() async throws {
        let model = model, events = events
        brain = LiveBrain(options: LiveOptions(), key: "k", frames: frames, desktop: desktop, sink: sink, log: nil,
                          onEvent: { events.add($0) }, reader: { try await model.reply($0, first: $2, line: $3) }, notebook: Notebook(file: notes), shelf: Shelf(board: board))
        brain.findLines = { _ in
            [.init(text: "Water boils at 100 degrees", box: .zero, words: ["water", "boils", "at", "100", "degrees"].enumerated().map { ($1, CGRect(x: 10 + $0 * 30, y: 20, width: 28, height: 10)) })]
        }
        brain.start()
    }
    override func tearDown() async throws {
        brain.shutdown()
        board.releaseGlobally()
        try? FileManager.default.removeItem(atPath: (notes as NSString).deletingLastPathComponent)
    }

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

    func testADrawingStaysForTheNextSentenceAndIsToldToTheModel() async throws {
        model.answer = { words, number in number == 1 ? ["pen blue M 10 10 L 90 90", "stamp heart 40 40 20", "done"] : words.contains("away") ? ["clear_marks", "done"] : ["stamp cross 60 60 20", "done"] }
        brain.hear(soFar: "Draw a board", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let first = await waitUntil { self.desktop.drawings.count == 2 && !self.brain.isTaskOpen }
        XCTAssertTrue(first)
        brain.hear(soFar: "I take five", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let second = await waitUntil { self.desktop.drawings.count == 3 && !self.brain.isTaskOpen }
        XCTAssertTrue(second, "the board is still there")
        brain.hear(soFar: "Take it away", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let gone = await waitUntil { self.desktop.drawings.isEmpty }
        XCTAssertTrue(gone)
        XCTAssertEqual(sink.actions, [], "nothing is sent to any app")
    }

    func testATranslationLiesOverItsPiece() async throws {
        brain.readLines = { _ in [.init(text: "Water boils", box: CGRect(x: 10, y: 20, width: 80, height: 10), words: [])] }
        model.answer = { _, number in number == 1 ? ["read_text"] : ["over 1 Wasser kocht", "over 7 Nichts", "done"] }
        brain.hear(soFar: "Translate this to German", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let shown = await waitUntil { !self.desktop.patches.isEmpty && !self.brain.isTaskOpen }
        XCTAssertTrue(shown)
        XCTAssertEqual(desktop.patches.map(\.text), ["Wasser kocht"])
        XCTAssertEqual(desktop.patches.first?.place, CGRect(x: 10, y: 20, width: 80, height: 10))
        XCTAssertEqual(sink.actions, [])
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

    /// Says a whole sentence and lets go of the key.
    private func say(_ text: String) throws {
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: text, isOver: false, ticket: ticket)
        brain.gate.endListening()
        brain.hear(soFar: text, isOver: true, ticket: ticket)
    }
    /// The page moves a moment after each scroll, unless it is at its end.
    private func movePage(at count: Int) async {
        _ = await waitUntil { self.sink.actions.count == count }
        frames.latest = makeFrame(id: count + 1, signature: [UInt8](repeating: UInt8(count * 60), count: 2560))
    }
    private func learnToScroll() async throws {
        frames.latest = makeFrame(id: 1, signature: [UInt8](repeating: 200, count: 2560))
        model.answer = { words, _ in words.lowercased().contains("scroll down") ? ["scroll 100 60 down 8", "always_said scroll down | scroll 100 60 down 8", "done"] : ["done"] }
        try say("Scroll down")
        await movePage(at: 1)
        let ended = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertTrue(ended)
    }

    /// The model has said once what these words always mean here. After that nobody has to ask it.
    func testAScrollTheModelKnowsForThisWindowNeedsNoRequest() async throws {
        try await learnToScroll()
        let asked = model.requests.count
        let said = nowMs()
        try say("scroll down.")
        _ = await waitUntil { self.sink.actions.count == 2 }
        XCTAssertLessThan(nowMs() - said, 100)
        await movePage(at: 2)
        let ended = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertEqual(model.requests.count, asked, "no request")
        XCTAssertEqual(events.kinds().last, .finished)
    }

    /// The key is still down: the scroll is done, and the model hears the rest.
    func testMoreWordsAfterAKnownScrollGoToTheModel() async throws {
        try await learnToScroll()
        model.answer = { words, _ in words.contains("comments") ? ["click 20 20", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Scroll down", isOver: false, ticket: ticket)
        await movePage(at: 2)
        await pause(300)
        XCTAssertTrue(brain.isTaskOpen, "more may come")
        brain.gate.endListening()
        brain.hear(soFar: "Scroll down to the comments", isOver: true, ticket: ticket)
        let clicked = await waitUntil { self.sink.actions.count == 3 }
        XCTAssertTrue(clicked)
        guard case .click = sink.actions[2] else { return XCTFail("\(sink.actions)") }
    }

    func testAnythingElseThanTheKnownWordsGoesToTheModel() async throws {
        try await learnToScroll()
        model.answer = { _, _ in ["done"] }
        for text in ["Don't scroll down", "Scroll down to the comments", "Scroll", "Again"] {
            let asked = model.requests.count
            try say(text)
            let heard = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
            XCTAssertTrue(heard, text)
            XCTAssertEqual(sink.actions.count, 1, text)
        }
    }

    /// The words mean the same everywhere. Where the model aimed says nothing about another window, so the pointer decides,
    /// or the middle.
    func testAKnownScrollWorksInAnotherWindowToo() async throws {
        try await learnToScroll()
        let asked = model.requests.count
        desktop.windowList = [WindowStamp(id: 7, pid: 42, bounds: CGRect(x: 20, y: 10, width: 100, height: 60), isOwn: false)]
        for (index, pointer) in [nil, CGPoint(x: 30, y: 20), CGPoint(x: 190, y: 110)].enumerated() {
            desktop.pointerAt = pointer
            let before = sink.actions.count
            try say("Scroll down")
            _ = await waitUntil { self.sink.actions.count > before }
            frames.latest = makeFrame(id: index + 2, signature: [UInt8](repeating: UInt8(index * 60), count: 2560))
            _ = await waitUntil { !self.brain.isTaskOpen }
            let points = sink.actions.dropFirst(before).compactMap { action -> CGPoint? in if case .scroll(let point, _) = action { return point } else { return nil } }
            XCTAssertEqual(points.first, index == 1 ? CGPoint(x: 30, y: 20) : CGPoint(x: 70, y: 40), "\(index)")
        }
        XCTAssertEqual(model.requests.count, asked, "no request")
    }

    func testAKnownScrollDoesNotGoWhereSomethingElseIsInFront() async throws {
        try await learnToScroll()
        model.answer = { _, _ in ["done"] }
        let old = desktop.windowList
        let changes: [(String, [WindowStamp])] = [
            ("another app", [WindowStamp(id: 2, pid: 43, bounds: old[0].bounds, isOwn: false)]),
            ("a dialog over it", [WindowStamp(id: 9, pid: 42, bounds: CGRect(x: 50, y: 30, width: 100, height: 60), isOwn: false, layer: 8)] + old),
        ]
        for (name, windows) in changes {
            desktop.windowList = windows
            let asked = model.requests.count
            try say("Scroll down")
            let heard = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
            XCTAssertTrue(heard, name)
            XCTAssertEqual(sink.actions.count, 1, name)
        }
    }

    /// At the end of a page nothing moves, and that is for the model to say.
    func testAKnownScrollThatMovesNothingAsksTheModel() async throws {
        try await learnToScroll()
        let asked = model.requests.count
        model.answer = { _, _ in ["answer You are at the end."] }
        try say("Scroll down")
        let told = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
        XCTAssertTrue(told)
        XCTAssertEqual(sink.actions.count, 2)
    }

    func testAKnownScrollKeepsToBlockedAppsAndStop() async throws {
        try await learnToScroll()
        model.answer = { _, _ in ["done"] }
        desktop.front = (42, "com.1password.1password")
        desktop.bundles = [42: "com.1password.1password"]
        try say("Scroll down")
        _ = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertEqual(sink.actions.count, 1, "off limits")
        desktop.front = (42, "com.example.editor")
        desktop.bundles = [42: "com.example.editor"]
        let ticket = try XCTUnwrap(brain.gate.listen())
        let stop = brain.gate.takeOver(escape: true)
        brain.stopTask(.takeoverEscape, advance: false, ticket: stop)
        brain.hear(soFar: "Scroll down", isOver: true, ticket: ticket)
        await pause()
        XCTAssertEqual(sink.actions.count, 1, "said before the stop")
    }

    func testOnlyWhatIsEasyToUndoCanAlwaysBeReady() {
        for line in ["scroll 1 1 down", "open_app Mail", "open_url x.com", "volume up", "media next", "key cmd+t", "key ctrl+tab", "key pagedown"] {
            XCTAssertNoThrow(try Step(line: "always_said go | " + line), line)
        }
        for line in ["click 1 1", "drag 1 1 9 9", "type hello", "key return", "key cmd+return", "key cmd+delete", "key cmd+q", "key escape", "key a", "key space",
                     "answer Hello", "cancel_current_task", "save_note Hello"] {
            XCTAssertThrowsError(try Step(line: "always_said go | " + line), line)
        }
    }

    // MARK: Words that need no request

    private static let lessons = ["always_said can you * | *", "always_said * please | *", "always_said scroll down | scroll 100 60 down 8", "always_said volume up | volume up",
                                  "always_said next song | media next", "always_said pause | media playpause", "always_said new tab | key cmd+t",
                                  "always_said open * | open_app *", "always_said open youtube | open_url youtube.com", "always_said click * | click *"]
    private func learnAll() async throws {
        frames.latest = makeFrame(id: 1, signature: [UInt8](repeating: 200, count: 2560))
        model.answer = { _, _ in Self.lessons + ["done"] }
        try say("Hello")
        let ended = await waitUntil { !self.brain.isTaskOpen && self.model.requests.count > 0 }
        XCTAssertTrue(ended)
        desktop.installed = ["notes", "google chrome"]
        model.answer = { _, _ in ["done"] }
    }

    func testTaughtWordsRunWithoutARequest() async throws {
        try await learnAll()
        let asked = model.requests.count
        for text in ["Next song", "Can you pause, please?", "Volume up.", "Open Notes", "Can you open Google Chrome please", "Open YouTube"] {
            let said = nowMs()
            try say(text)
            let ended = await waitUntil { !self.brain.isTaskOpen }
            XCTAssertTrue(ended, text)
            XCTAssertLessThan(nowMs() - said, 100, text)
        }
        XCTAssertEqual(desktop.pressed, [.next, .playpause])
        XCTAssertEqual(desktop.volumes, [.up])
        XCTAssertEqual(desktop.opened, ["notes", "google chrome", "https://youtube.com"])
        XCTAssertEqual(model.requests.count, asked, "no request")
        XCTAssertEqual(events.kinds().last, .finished)
    }

    func testAShortcutIsKnownOnlyInItsApp() async throws {
        try await learnAll()
        let asked = model.requests.count
        try say("New tab")
        let pressed = await waitUntil { self.sink.actions.count == 1 }
        XCTAssertTrue(pressed)
        frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 40, count: 2560))
        _ = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertEqual(model.requests.count, asked)
        (desktop.front, desktop.bundles) = ((42, "com.example.other"), [42: "com.example.other"])
        try say("New tab")
        let heard = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
        XCTAssertTrue(heard)
        XCTAssertEqual(sink.actions.count, 1)
    }

    /// More, fewer or other words are for the model, as is an app that is not there.
    func testOtherWordsStillGoToTheModel() async throws {
        try await learnAll()
        for text in ["Don't pause", "Pause the video in five minutes", "Can you", "Please", "Open the second one", "Next", "Can you not open Notes"] {
            let asked = model.requests.count
            try say(text)
            let heard = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
            XCTAssertTrue(heard, text)
        }
        XCTAssertEqual(desktop.pressed, [])
        XCTAssertEqual(desktop.opened, [])
        XCTAssertEqual(sink.actions, [])
    }

    /// The key is held down all the while.
    func testKnownWordsRunOneAfterAnotherWhileSpeaking() async throws {
        try await learnAll()
        let asked = model.requests.count, ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Can you scroll down", isOver: false, ticket: ticket)
        let scrolled = await waitUntil { self.sink.actions.count == 1 }
        XCTAssertTrue(scrolled)
        frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 40, count: 2560))
        await pause(200)
        brain.hear(soFar: "Can you scroll down, volume up", isOver: false, ticket: ticket)
        let louder = await waitUntil(0.1) { self.desktop.volumes == [.up] }
        XCTAssertTrue(louder)
        brain.gate.endListening()
        brain.hear(soFar: "Can you scroll down, volume up, next song", isOver: true, ticket: ticket)
        let ended = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertTrue(ended)
        XCTAssertEqual(desktop.pressed, [.next])
        XCTAssertEqual(sink.actions.count, 1, "nothing twice")
        XCTAssertEqual(model.requests.count, asked)
    }

    /// The model still looks whether the click before has worked. That look can wait.
    func testKnownWordsDoNotWaitForAFinalLook() async throws {
        try await learnAll()
        model.answer = { words, _ in words.contains("second") ? ["click 20 20", "done"] : ["done"] }
        try say("Choose the second one")
        _ = await waitUntil { self.sink.actions.count == 1 }
        model.delay = 600_000_000
        let asked = model.requests.count
        let looking = await waitUntil { self.model.requests.count > asked }
        XCTAssertTrue(looking)
        let said = nowMs()
        try say("Next song")
        let pressed = await waitUntil { self.desktop.pressed == [.next] }
        XCTAssertTrue(pressed)
        XCTAssertLessThan(nowMs() - said, 100)
        let ended = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions.count, 1, "nothing twice")
        XCTAssertEqual(desktop.pressed, [.next])
    }

    /// What was asked first has not happened yet, so what comes after it has to wait.
    func testKnownWordsDoNotOvertakeWorkUnderWay() async throws {
        try await learnAll()
        model.delay = 300_000_000
        model.answer = { words, _ in words.contains("second") ? ["click 20 20", "done"] : ["done"] }
        let asked = model.requests.count
        try say("Choose the second one")
        _ = await waitUntil { self.model.requests.count > asked }
        try say("Next song")
        await pause(100)
        XCTAssertEqual(desktop.pressed, [])
    }

    func testEscStopsKnownWords() async throws {
        try await learnAll()
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Next", isOver: false, ticket: ticket)
        let stop = brain.gate.takeOver(escape: true)
        brain.stopTask(.takeoverEscape, advance: false, ticket: stop)
        brain.hear(soFar: "Next song", isOver: true, ticket: ticket)
        await pause(200)
        XCTAssertEqual(desktop.pressed, [])
    }

    /// One request for each app, beside the task, and another session knows the words as well.
    func testTheModelTeachesBesideTheWork() async throws {
        let model = model, memory = PhraseMemory()
        func session() -> LiveBrain {
            let brain = LiveBrain(options: LiveOptions(), key: "k", frames: frames, desktop: desktop, sink: sink, log: nil, onEvent: { _ in },
                                  reader: { try await model.reply($0, first: $2, line: $3) }, memory: memory, teaches: true)
            brain.start()
            return brain
        }
        model.answer = { words, _ in words.contains("Teach Cue") ? Self.lessons + ["click 20 20", "key return", "done"] : ["done"] }
        brain.shutdown()
        brain = session()
        try say("Hello")
        let taught = await waitUntil { !self.brain.isTaskOpen && !memory.phrases.known.isEmpty && memory.phrases.patterns.count == 4 }
        XCTAssertTrue(taught)
        await pause()
        XCTAssertEqual(sink.actions, [], "a lesson does nothing")
        XCTAssertEqual(model.requests.filter { $0.contains("Teach Cue") }.count, 2, "once for all apps and once for this one")
        brain.shutdown()
        brain = session()
        let asked = model.requests.count
        try say("Next song")
        _ = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertEqual(desktop.pressed, [.next])
        XCTAssertEqual(model.requests.count, asked)
    }

    // MARK: Before the sentence is over

    /// The key is down all the while, and nobody waits for the model or for the end.
    func testOpeningRunsWithTheNameItself() async throws {
        try await learnAll()
        desktop.installed = ["google", "google chrome", "notes"]
        let asked = model.requests.count
        for (text, opened) in [("Can you open YouTube", "https://youtube.com"), ("open notes", "notes")] {
            let ticket = try XCTUnwrap(brain.gate.listen()), before = desktop.opened.count
            brain.hear(guess: "Can you", ticket: ticket)
            brain.hear(guess: "Can you open", ticket: ticket)
            await pause(20)
            XCTAssertEqual(desktop.opened.count, before)
            let said = nowMs()
            brain.hear(guess: text, ticket: ticket)
            let isOpen = await waitUntil { self.desktop.opened.count == before + 1 }
            XCTAssertTrue(isOpen, text)
            XCTAssertLessThan(nowMs() - said, 50, text)
            XCTAssertEqual(desktop.opened.last, opened)
            brain.gate.endListening()
            brain.hear(soFar: text, isOver: true, ticket: ticket)
            let ended = await waitUntil { !self.brain.isTaskOpen }
            XCTAssertTrue(ended)
            XCTAssertEqual(desktop.opened.count, before + 1, "once")
        }
        XCTAssertEqual(model.requests.count, asked)
    }

    /// The model still thinks about the first half. Opening something does not wait for that, and the first half is not lost.
    func testOpeningDoesNotWaitForTheTalkBeforeIt() async throws {
        try await learnAll()
        model.delay = 500_000_000
        let asked = model.requests.count, ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Okay, so you can see my screen,", isOver: false, ticket: ticket)
        _ = await waitUntil { self.model.requests.count > asked }
        await pause(50)
        let said = nowMs()
        brain.hear(guess: "Okay, so you can see my screen, can you open YouTube", ticket: ticket)
        let opened = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(opened)
        XCTAssertLessThan(nowMs() - said, 60)
        brain.gate.endListening()
        brain.hear(soFar: "Okay, so you can see my screen, can you open YouTube", isOver: true, ticket: ticket)
        let ended = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertTrue(ended)
        XCTAssertEqual(desktop.opened, ["https://youtube.com"], "once")
        XCTAssertTrue(model.requests.dropFirst(asked + 1).contains { $0.contains("see my screen") }, "the model still hears all of it: \(model.requests)")
    }

    /// Only opening goes ahead, and only for a request of its own.
    func testNothingElseGoesBeforeEarlierWords() async throws {
        try await learnAll()
        model.delay = 400_000_000
        for rest in ["can you pause", "can you click send", "can you new tab", "but don't open YouTube", "and never open YouTube"] {
            let asked = model.requests.count, ticket = try XCTUnwrap(brain.gate.listen())
            brain.hear(soFar: "Choose the second one", isOver: false, ticket: ticket)
            _ = await waitUntil { self.model.requests.count > asked }
            brain.hear(guess: "Choose the second one " + rest, ticket: ticket)
            brain.hear(soFar: "Choose the second one " + rest, isOver: false, ticket: ticket)
            await pause(100)
            XCTAssertEqual(desktop.pressed, [], rest)
            XCTAssertEqual(desktop.opened, [], rest)
            XCTAssertEqual(sink.actions, [], rest)
            brain.gate.endListening()
            brain.stopTask(.takeoverEscape, advance: false, ticket: brain.gate.takeOver(escape: true))
            _ = await waitUntil { !self.brain.isTaskOpen }
        }
    }

    /// "Google" may still become "Google Chrome".
    func testANameThatMayGoOnWaitsAMoment() async throws {
        try await learnAll()
        desktop.installed = ["google", "google chrome"]
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(guess: "Open Google", ticket: ticket)
        brain.hear(soFar: "Open Google", isOver: false, ticket: ticket)
        await pause(150)
        XCTAssertEqual(desktop.opened, [])
        brain.hear(soFar: "Open Google Chrome", isOver: false, ticket: ticket)
        let opened = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(opened)
        XCTAssertEqual(desktop.opened, ["google chrome"])
    }

    /// Everything that is not known and easy to undo waits for certain words.
    func testAGuessDoesNothingElse() async throws {
        try await learnAll()
        desktop.places = [place("Send", 90)]
        let asked = model.requests.count
        for text in ["Click send", "New tab", "Pause", "Don't open YouTube", "Open the second one", "Hello there, how are you"] {
            let ticket = try XCTUnwrap(brain.gate.listen())
            brain.hear(guess: text, ticket: ticket)
            await pause(30)
            XCTAssertFalse(brain.isTaskOpen, text)
            brain.gate.endListening()
        }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.stopTask(.takeoverEscape, advance: false, ticket: brain.gate.takeOver(escape: true))
        brain.hear(guess: "Open YouTube", ticket: ticket)
        await pause(30)
        XCTAssertEqual(desktop.opened, [], "stopped")
        XCTAssertEqual(sink.actions, [])
        XCTAssertEqual(model.requests.count, asked)
    }

    func testFillersAndOtherWaysToAskChangeNothing() async throws {
        try await learnAll()
        model.answer = { _, _ in ["always_said * um * | *", "always_said open up * | open_app *", "done"] }
        try say("Hello again")
        _ = await waitUntil { self.model.requests.count > 1 && !self.brain.isTaskOpen }
        let asked = model.requests.count
        for text in ["Open um YouTube", "Can you um open up YouTube please"] {
            try say(text)
            _ = await waitUntil { !self.brain.isTaskOpen }
        }
        XCTAssertEqual(desktop.opened, ["https://youtube.com", "https://youtube.com"])
        XCTAssertEqual(model.requests.count, asked)
    }

    // MARK: Going on after a pause

    /// "Open Claude and", a breath, "then type" and "then type hello": the first words stay when the later ones grow.
    func testAPauseDoesNotLoseTheWordsBeforeIt() async throws {
        model.delay = 150_000_000
        model.answer = { _, _ in ["done"] }
        try say("Open Claude and")
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "then type", isOver: false, ticket: ticket)
        brain.hear(soFar: "then type hello", isOver: false, ticket: ticket)
        brain.gate.endListening()
        brain.hear(soFar: "then type hello", isOver: true, ticket: ticket)
        let told = await waitUntil { self.model.requests.contains { $0.contains("Open Claude and then type hello") } }
        XCTAssertTrue(told, "\(model.requests)")
        _ = await waitUntil { !self.brain.isTaskOpen }
        try say("and send it")
        let linked = await waitUntil { self.model.requests.last?.contains("after a short pause") == true }
        XCTAssertTrue(linked, "\(model.requests)")
    }

    /// Text for half a sentence is never typed.
    func testNothingIsTypedForHalfASentence() async throws {
        model.answer = { words, _ in words.contains("in capitals") ? ["type HELLO", "done"] : words.contains("type hello") ? ["type hello", "key return", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "type hello", isOver: false, ticket: ticket)
        await pause(300)
        XCTAssertEqual(sink.actions, [], "more may come")
        brain.hear(soFar: "type hello in capitals", isOver: false, ticket: ticket)
        await pause(300)
        XCTAssertEqual(sink.actions, [])
        brain.gate.endListening()
        brain.hear(soFar: "type hello in capitals", isOver: true, ticket: ticket)
        let typed = await waitUntil { !self.sink.actions.isEmpty }
        XCTAssertTrue(typed)
        _ = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertFalse(sink.actions.contains { "\($0)".contains("hello") }, "\(sink.actions)")
    }

    // MARK: Clicks by name

    private func learnToClick(_ places: [NamedPlace]) async throws {
        model.answer = { _, _ in ["always_said click * | click *", "always_said click the * | click *", "always_said * par click karo | click *", "done"] }
        try say("Hello")
        let ended = await waitUntil { !self.brain.isTaskOpen && self.model.requests.count > 0 }
        XCTAssertTrue(ended)
        desktop.places = places
        model.answer = { _, _ in ["done"] }
    }
    private func place(_ name: String, _ x: Double, kind: String = "button") -> NamedPlace {
        NamedPlace(name: name, kind: kind, frame: CGRect(x: x, y: 40, width: 30, height: 20))
    }

    func testAClickOnANameNeedsNoRequest() async throws {
        try await learnToClick([place("Search", 20), place("Send", 90)])
        desktop.targets = Array(repeating: known("Search"), count: 6)
        let asked = model.requests.count
        for (index, text) in ["Click the search button.", "Click search", "Search par click karo"].enumerated() {
            let said = nowMs()
            desktop.targets = Array(repeating: known("Search"), count: 6)
            try say(text)
            let clicked = await waitUntil { self.sink.actions.count == index + 1 }
            XCTAssertTrue(clicked, text)
            XCTAssertLessThan(nowMs() - said, 100)
            guard case .click(let point, _) = try XCTUnwrap(sink.actions.last) else { return XCTFail(text) }
            XCTAssertEqual(point, CGPoint(x: 35, y: 50))
            frames.latest = makeFrame(id: index + 2, signature: [UInt8](repeating: UInt8(40 + index * 60), count: 2560))
            _ = await waitUntil { !self.brain.isTaskOpen }
        }
        XCTAssertEqual(sink.actions.count, 3)
        XCTAssertEqual(asked, 1)
    }

    /// Each of these is for the model: other words, a name that is not there or there twice, or something lying over it.
    func testAnythingButOneClearNameGoesToTheModel() async throws {
        try await learnToClick([place("Search", 20), place("Send", 90), place("Reply", 20), place("Reply", 90)])
        for text in ["Don't click send", "Never mind, don't click the send button", "She clicked send", "Click send in five minutes", "Click send and close it",
                     "Should I click send", "Send", "Click", "Click the", "Click reply", "Click delete", "How do I click send"] {
            desktop.targets = Array(repeating: known("Send"), count: 6)
            let asked = model.requests.count
            try say(text)
            let heard = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
            XCTAssertTrue(heard, text)
            XCTAssertEqual(sink.actions.count, 0, text)
        }
        desktop.targets = Array(repeating: known("Buy now"), count: 6)
        let asked = model.requests.count
        try say("Click send")
        _ = await waitUntil { self.model.requests.count > asked && !self.brain.isTaskOpen }
        XCTAssertEqual(sink.actions.count, 0, "something else is there")
    }

    /// Unlike a scroll, a click waits until the user has finished: more words may change it.
    func testAClickOnANameWaitsForTheEndOfTheSentence() async throws {
        try await learnToClick([place("Send", 90)])
        desktop.targets = Array(repeating: known("Send"), count: 6)
        model.delay = 400_000_000
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Click send", isOver: false, ticket: ticket)
        await pause(150)
        XCTAssertEqual(sink.actions.count, 0)
        brain.gate.endListening()
        brain.hear(soFar: "Click send", isOver: true, ticket: ticket)
        let clicked = await waitUntil { self.sink.actions.count == 1 }
        XCTAssertTrue(clicked)
        frames.latest = makeFrame(id: 9, signature: [UInt8](repeating: 220, count: 2560))
        _ = await waitUntil { !self.brain.isTaskOpen }
        await pause(500)
        XCTAssertEqual(sink.actions.count, 1, "the request asked meanwhile does nothing")
    }

    func testAPatternNeedsAWordBesideTheName() {
        XCTAssertNoThrow(try Step(line: "always_said click * | click *"))
        for line in ["always_said * | click *", "always_said click | click *", "always_said * and * | click *"] {
            XCTAssertThrowsError(try Step(line: line), line)
        }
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

    func testEveryKindOfActionIsShown() async throws {
        desktop.pointerAt = CGPoint(x: 5, y: 5)
        model.answer = { _, number in number == 1 ? ["open_app Editor", "open_url https://a.example", "type hello", "key return", "done"] : ["done"] }
        brain.hear(soFar: "Do it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(desktop.openedShown, 2)
        XCTAssertGreaterThanOrEqual(desktop.keysShown, 2, "typing and the key")
    }

    /// A tooltip under the pointer is no reason to look again when the same button is still what gets the click.
    func testATooltipDuringTheGlideDoesNotStopTheClick() async throws {
        desktop.pointerAt = CGPoint(x: 5, y: 5)
        let button = known("Open")
        desktop.targets = [button, button]
        model.answer = { _, number in number == 1 ? ["click 150 100", "done"] : ["done"] }
        brain.hear(soFar: "Click it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { !self.desktop.shown.isEmpty }
        desktop.windowList.insert(WindowStamp(id: 9, pid: 42, bounds: CGRect(x: 140, y: 90, width: 40, height: 20), isOwn: false), at: 0)
        let clicked = await waitUntil { self.sink.actions.contains(.click(CGPoint(x: 150, y: 100), count: 1)) }
        XCTAssertTrue(clicked)
    }

    func testTheLightGoesOutWhenAGlideIsCalledOff() async throws {
        desktop.pointerAt = CGPoint(x: 5, y: 5)
        model.answer = { _, _ in ["click 150 100"] }
        brain.hear(soFar: "Click it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { !self.desktop.shown.isEmpty }
        let stop = try XCTUnwrap(brain.gate.takeOver(escape: true))
        brain.stopTask(.takeoverEscape, advance: false, ticket: stop)
        let out = await waitUntil { self.desktop.arrivals == [false] }
        XCTAssertTrue(out)
        XCTAssertFalse(sink.actions.contains(.click(CGPoint(x: 150, y: 100), count: 1)))
    }

    func testANoteKeepsWhatWasAskedAhead() async throws {
        model.delay = 600_000_000
        model.answer = { _, number in number == 1 ? ["note a price", "done"] : number == 2 ? ["note a price", "open_app Mail", "done"] : ["done"] }
        let ticket = try XCTUnwrap(brain.gate.listen()), began = nowMs()
        brain.hear(soFar: "Look at the price", isOver: false, ticket: ticket)
        await pause(100)
        brain.hear(soFar: "Look at the price and open Mail", isOver: false, ticket: ticket)
        let opened = await waitUntil(4) { self.desktop.opened == ["Mail"] }
        XCTAssertTrue(opened)
        XCTAssertLessThan(nowMs() - began, 1_150)
    }

    /// "Log this" used to go to the notes of the task, which are gone with it.
    func testWhatTheUserAsksToLogIsWrittenDownForGood() async throws {
        model.answer = { words, number in
            number == 1 ? ["save_note The pointer should also move when typing", "done"] : number == 2 ? ["save_note Add window snapping\\nand volume", "done"] : ["done"]
        }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Log this, the pointer should also move when typing", isOver: false, ticket: ticket)
        let first = await waitUntil { (try? String(contentsOfFile: self.notes, encoding: .utf8))?.contains("when typing") == true }
        XCTAssertTrue(first, "while the user goes on")
        brain.hear(soFar: "Log this, the pointer should also move when typing. And add window snapping and volume", isOver: true, ticket: ticket)
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(events.events.last?.kind, .finished)
        XCTAssertEqual(events.events.last?.note, "Saved to your Cue notes")
        let text = try String(contentsOfFile: notes, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "- **").count, 3, text)
        XCTAssertTrue(text.contains("Add window snapping\n  and volume"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: notes)[.posixPermissions] as? Int, 0o600)
    }

    // MARK: Answers, drawings and the shelf

    /// The answer came while the key was still down, and was lost when it was let go of.
    func testAnAnswerThatIsReadyBeforeTheKeyIsLetGoOfIsShown() async throws {
        model.answer = { _, _ in ["mark highlight boils at 100 degrees", "draw arrow 100 60 20 10 Here", "answer 100 60 At 100 degrees"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "When does water boil", isOver: false, ticket: ticket)
        let drawn = await waitUntil { self.desktop.marks.count == 2 }
        XCTAssertTrue(drawn, "\(desktop.marks)")
        await pause()
        XCTAssertFalse(events.kinds().contains(.answered), "more may still come")
        brain.hear(soFar: "When does water boil", isOver: true, ticket: ticket)
        let answered = await waitUntil { self.events.kinds().contains(.answered) }
        XCTAssertTrue(answered)
        XCTAssertEqual(events.events.last?.note, "At 100 degrees")
        XCTAssertEqual(model.requests.count, 1, "it is not asked for again")
        XCTAssertEqual(desktop.marks.first, Mark(style: .highlight, places: [CGRect(x: 40, y: 20, width: 118, height: 10)]), "on the very words")
        XCTAssertEqual(desktop.marks.last?.text, "Here")
        XCTAssertEqual(sink.actions, [], "nothing in the app is touched")
    }

    func testDrawingsGoWhenCueActsOrIsStopped() async throws {
        model.answer = { _, number in number == 1 ? ["draw circle 100 60 20 10", "click 20 20", "done"] : ["done"] }
        brain.hear(soFar: "Show and click", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(desktop.marks, [])
        XCTAssertGreaterThan(desktop.cleared, 0)
    }

    /// "Take a screenshot and send it": no file is made, and what the user had copied is theirs again.
    func testAPictureGoesFromTheScreenIntoAChatWithoutAFile() async throws {
        board.clearContents()
        board.setString("mine", forType: .string)
        frames.latest = realFrame()
        let board = board, seen = Collected()
        sink.onKey = { seen.add(board.pasteboardItems?.first?.types.contains(.png) == true && board.string(forType: .string) == nil) }
        model.answer = { _, number in number == 1 ? ["keep_picture 10 10 50 40 shot", "put shot", "done"] : ["done"] }
        brain.hear(soFar: "Send a screenshot", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+v")!)])
        XCTAssertEqual(seen.all, [true], "the picture was on the clipboard at that moment")
        XCTAssertEqual(brain.shelf.items.map(\.name), ["shot"], "still there for the next chat")
        let back = await waitUntil { board.string(forType: .string) == "mine" }
        XCTAssertTrue(back)
        brain.shutdown()
        XCTAssertEqual(brain.shelf.items.count, 0, "gone with the session")
    }

    func testASelectionIsKeptAndTheClipboardGivenBack() async throws {
        board.clearContents()
        board.setString("mine", forType: .string)
        let board = board
        sink.onKey = { board.clearContents(); board.setString("the quote", forType: .string) }
        model.answer = { _, number in number == 1 ? ["keep_selection quote", "done"] : ["done"] }
        brain.hear(soFar: "Remember this quote", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        let ended = await waitUntil { self.events.saidDone() }
        XCTAssertTrue(ended)
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+c")!)])
        XCTAssertEqual(brain.shelf.item("quote")?.about, "text, 9 characters")
        XCTAssertEqual(board.string(forType: .string), "mine")
        XCTAssertTrue(brain.shelf.block?.contains("- quote: text, 9 characters") == true)
    }

    func testSecretsAndUnknownThingsStayAway() async throws {
        let shelf = Shelf(board: board), before = board.changeCount
        shelf.borrow()
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString("hunter2", forType: .string)
        item.setData(Data(), forType: Shelf.concealed)
        board.writeObjects([item])
        let copied = await shelf.keepCopied(since: before, as: "x")
        XCTAssertEqual(copied, .secret)
        XCTAssertTrue(shelf.items.isEmpty)
        model.answer = { _, number in number == 1 ? ["put nothing", "click 20 20"] : ["done"] }
        brain.hear(soFar: "Paste it", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { self.model.requests.count >= 2 }
        XCTAssertEqual(sink.actions, [], "what follows would have needed it")
    }

    func testWhatTheUserCopiesMeanwhileIsNotOverwritten() async throws {
        board.clearContents()
        board.setString("old", forType: .string)
        let shelf = Shelf(board: board)
        XCTAssertTrue(shelf.keep(text: "long text", as: "a"))
        shelf.load(try XCTUnwrap(shelf.item("A")))
        XCTAssertEqual(board.string(forType: .string), "long text")
        board.clearContents()
        board.setString("newer", forType: .string)
        shelf.restore()
        XCTAssertEqual(board.string(forType: .string), "newer")
        let file = try XCTUnwrap(shelf.file(of: XCTUnwrap(shelf.item("a"))))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "long text")
        shelf.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testDrawingCommandsAreRead() throws {
        XCTAssertEqual(try Step(line: "draw arrow 400 300 80 30 Click here").command, .draw(.arrow, CGRect(x: 400, y: 300, width: 80, height: 30), text: "Click here"))
        XCTAssertEqual(try Step(line: "mark underline \"the last line\"").command, .mark(.underline, words: "the last line"))
        XCTAssertEqual(try Step(line: "keep_picture").command, .keepPicture(nil, name: ""))
        XCTAssertEqual(try Step(line: "keep_picture 1 2 30 40 chart").command, .keepPicture(CGRect(x: 1, y: 2, width: 30, height: 40), name: "chart"))
        XCTAssertEqual(try Step(line: "keep_text reply | Hi | there").command, .keepText("Hi | there", name: "reply"))
        for line in ["draw bubble 1 2 3 4", "draw star 1 2 3 4", "draw circle 1 2 0 4", "mark arrow here", "mark highlight", "keep_text only"] {
            XCTAssertThrowsError(try Step(line: line), line)
        }
    }

    /// Marks for the first half of a sentence stood behind those for the whole of it.
    func testNewWordsReplaceTheOldMarks() async throws {
        model.answer = { _, number in number == 1 ? ["draw box 10 10 50 50 First", "done"] : ["draw circle 100 60 20 10 Second", "draw circle 60 60 20 10 Third", "done"] }
        let ticket = try XCTUnwrap(brain.gate.listen())
        brain.hear(soFar: "Show me the search", isOver: false, ticket: ticket)
        let first = await waitUntil { self.desktop.marks.map(\.text) == ["First"] }
        XCTAssertTrue(first)
        brain.hear(soFar: "Show me the search and the library", isOver: true, ticket: ticket)
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(desktop.marks.map(\.text), ["Second", "Third"])
    }

    func testTheVolumeIsSetWithoutTheMouse() async throws {
        model.answer = { _, number in number == 1 ? ["volume 100", "volume down", "done"] : ["done"] }
        brain.hear(soFar: "Volume to maximum", isOver: true, ticket: try XCTUnwrap(brain.gate.listen()))
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(desktop.volumes, [.to(100), .down])
        XCTAssertEqual(sink.actions, [])
        XCTAssertEqual(try Step(line: "volume 40%").command, .volume(.to(40)))
        for line in ["volume 101", "volume", "volume loud"] { XCTAssertThrowsError(try Step(line: line), line) }
        XCTAssertEqual(VolumeChange.up.applied(to: 0.95), 1)
        XCTAssertEqual(VolumeChange.to(30).applied(to: 0.9), 0.3, accuracy: 0.001)
    }

    private func realFrame() -> LiveFrame {
        let context = CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let jpeg = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .jpeg, properties: [:])!, plain = makeFrame(id: 1)
        return LiveFrame(id: 1, jpeg: jpeg, geometry: plain.geometry, capturedAt: 1, pixels: plain.pixels, width: 200, height: 120)
    }
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Bool] = []
        func add(_ value: Bool) { lock.withLock { list.append(value) } }
        var all: [Bool] { lock.withLock { list } }
    }
}
