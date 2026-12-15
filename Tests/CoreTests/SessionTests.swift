import XCTest
@testable import SkySteerCore

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { storage = initial }
    var value: Value { lock.withLock { storage } }
    func change(_ body: (inout Value) -> Void) { lock.withLock { body(&storage) } }
}

private final class Desktop: ScreenSource, InputSink, @unchecked Sendable {
    struct State {
        var window = WindowInfo(id: 1, app: "editor", bounds: CGRect(x: 0, y: 0, width: 240, height: 120), pid: 3)
        var focus = Focus(app: "editor", windowID: 1, element: "field", isSecure: false)
        var target = TargetInfo(label: "Details", isSecure: false, element: "field")
        var frame = Frame(id: 1, width: 240, height: 120, pixels: .init(repeating: 0, count: 240 * 120 * 4),
                          capturedAt: labNow())
        var sent: [InputAction] = []
        var fresh = true

        mutating func changePixels(nearTarget: Bool) {
            var pixels = frame.pixels
            let x = nearTarget ? 15 : 150
            for y in 10..<30 {
                for i in x..<(x + 24) { pixels[4 * (y * 240 + i)] = 100 }
            }
            frame = Frame(id: frame.id + 1, width: 240, height: 120, pixels: pixels, capturedAt: labNow())
        }
    }

    let state = Box(State())
    let isDryRun = false
    func latestFrame() -> Frame? { state.value.frame }
    func confirmFresh(since: TimeInterval, timeout: TimeInterval) async -> Bool { state.value.fresh }
    func scene() -> DesktopScene {
        let current = state.value
        return DesktopScene(windows: [current.window], focus: current.focus)
    }
    func target(at point: CGPoint?) -> TargetInfo { state.value.target }
    func perform(_ action: InputAction) throws { state.change { $0.sent.append(action) } }
}

private struct Script: ModelClient {
    let requests = Box<[TurnRequest]>([])
    let cancellations = Box(0)
    let reply: @Sendable (TurnRequest) -> [ModelEvent]

    func stream(_ request: TurnRequest) -> ModelStream {
        requests.change { $0.append(request) }
        let events = reply(request)
        return ModelStream(events: AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }, cancel: { cancellations.change { $0 += 1 } })
    }
}

private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = labNow() + 2
    while !predicate() {
        if labNow() > deadline {
            XCTFail("Timed out waiting for the session", file: file, line: line)
            return
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}

private final class Fixture: Sendable {
    let desktop = Desktop()
    let events = Box<[LabEvent]>([])
    let approvals = Box<[ConfirmRequest]>([])

    func session(_ first: String, dryRun: Bool = false, config: Session.Config = .init(),
                 approve: @escaping @Sendable () async -> Bool = { false },
                 at: @escaping @Sendable (LabEvent) -> Void = { _ in }) -> Session {
        let model = Script { request in
            [.delta(request.turn == 1 ? first : "done \"OK\""), .completed]
        }
        return Session(source: desktop, sink: dryRun ? DryRunSink() : desktop, model: model, config: config,
                       confirm: { [approvals] request in
                           approvals.change { $0.append(request) }
                           return await approve()
                       }, onEvent: { [events] event in
                           events.change { $0.append(event) }
                           at(event)
                       })
    }

    func ended() async throws {
        try await eventually { self.events.value.contains { [.failed, .finished, .stopped].contains($0.kind) } }
    }
}

final class SessionTests: XCTestCase {
    func testWindowSwapOwnerSwapAndButtonSwapDiscardBatch() async throws {
        for change in 0...3 {
            let f = Fixture()
            let model = Script { request in
                if request.turn > 1 { return [.delta("done \"Inspected\""), .completed] }
                f.desktop.state.change {
                    switch change {
                    case 0: $0.window.id += 1
                    case 1: $0.window.pid = 4
                    case 2: $0.changePixels(nearTarget: true)
                    default: $0.changePixels(nearTarget: false)
                    }
                }
                return [.delta("cli"), .delta("ck 24 18 \"Details\"\nkey return\n"), .completed]
            }
            let session = Session(source: f.desktop, sink: f.desktop, model: model, confirm: { _ in true },
                                  onEvent: { event in f.events.change { $0.append(event) } })
            session.submit("Open")
            try await f.ended()
            XCTAssertEqual(model.requests.value.count, 2)
            XCTAssertEqual(model.cancellations.value, 2)
            XCTAssertEqual(f.desktop.state.value.sent.count, change == 3 ? 2 : 0)
            let rejection = f.events.value.first { $0.kind == .rejected }
            if change == 3 { XCTAssertNil(rejection) }
            else {
                XCTAssertEqual(rejection?.reason, change == 2 ? .staleTarget : .windowChanged)
                XCTAssertTrue(model.requests.value.last?.results.first?.contains("Not posted") == true)
            }
        }
    }

    func testPasswordAndBlockedAppStopBeforeUploadOrInput() async throws {
        for mode in 0...3 {
            let f = Fixture()
            f.desktop.state.change {
                switch mode {
                case 0: $0.focus.isSecure = true
                case 1: $0.focus.app = "com.apple.Terminal"
                case 2: $0.target = TargetInfo(label: "Password", isSecure: true, element: "field")
                default: $0.window.app = "com.apple.Passwords"
                }
            }
            let session = f.session("right_click 24 18 \"Details\"", approve: { true })
            session.submit("Inspect")
            try await f.ended()
            XCTAssertTrue(f.approvals.value.isEmpty)
            XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
            XCTAssertEqual(f.events.value.last?.reason, mode.isMultiple(of: 2) ? .secureField : .blockedApp)
            if mode < 2 { XCTAssertFalse(f.events.value.contains { $0.kind == .request }) }
        }
    }

    func testChangedApprovalFingerprintCannotBeUsed() async throws {
        let f = Fixture()
        f.desktop.state.change { $0.target = TargetInfo(label: "Send", isSecure: false, element: "A") }
        let session = f.session("click 24 18 \"Details\"", approve: {
            f.desktop.state.change { $0.target = TargetInfo(label: "Send", isSecure: false, element: "B") }
            return true
        })
        session.submit("Open")
        try await f.ended()
        XCTAssertEqual(f.approvals.value.count, 1)
        XCTAssertTrue(f.events.value.contains { $0.reason == .staleTarget })
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
    }

    func testCorrectionDuringConfirmationCancelsOldRun() async throws {
        let f = Fixture()
        let stream = AsyncStream<Bool>.makeStream()
        let model = Script { request in
            [.delta(request.instructions.last == "Replace" ? "done \"OK\"" : "key return"), .completed]
        }
        let session = Session(source: f.desktop, sink: f.desktop, model: model, confirm: { _ in
            for await answer in stream.stream { return answer }
            return false
        }, onEvent: { event in f.events.change { $0.append(event) } })
        session.submit("Send")
        try await eventually { session.gate.isConfirming }
        let old = session.gate.ticket
        session.submit("Replace")
        stream.continuation.yield(true)
        stream.continuation.finish()
        try await eventually { f.events.value.last?.kind == .finished }
        XCTAssertEqual(f.events.value.filter { $0.run == old && $0.kind == .stopped }.map(\.reason), [.superseded])
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        XCTAssertFalse(session.submit("Late", ticket: old))
    }

    func testStopRejectsLateModelAndSpeechCallbacks() async throws {
        let f = Fixture()
        let events = AsyncThrowingStream<ModelEvent, Error>.makeStream()
        let cancelled = Box(false)
        struct Late: ModelClient {
            let stream: ModelStream
            func stream(_ request: TurnRequest) -> ModelStream { stream }
        }
        let model = Late(stream: ModelStream(events: events.stream, cancel: { cancelled.change { $0 = true } }))
        let session = Session(source: f.desktop, sink: f.desktop, model: model, confirm: { _ in true },
                              onEvent: { event in f.events.change { $0.append(event) } })
        session.submit("Click")
        try await eventually { f.events.value.contains { $0.kind == .request } }
        let old = session.gate.ticket
        session.stop("Cancel")
        XCTAssertNil(session.prepare("Click", ticket: old))
        XCTAssertFalse(session.submit("Click", ticket: old))
        events.continuation.yield(.delta("click 24 18 \"Details\"\n"))
        events.continuation.finish()
        try await eventually { cancelled.value }
        XCTAssertEqual(f.events.value.last?.kind, .stopped)
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
    }

    func testStablePauseStartsImmediatelyAndMatchingFinalNeverRepeats() async throws {
        let f = Fixture()
        let session = f.session("click 24 18 \"Details\"")
        session.holdForSpeech()
        let ticket = try XCTUnwrap(session.prepare("Click", ticket: session.gate.ticket))
        try await f.ended()
        XCTAssertEqual(f.desktop.state.value.sent.count, 1)
        XCTAssertTrue(session.submit("Click!", ticket: ticket))
        XCTAssertEqual(session.gate.ticket, ticket)
        XCTAssertEqual(f.events.value.filter { $0.kind == .request }.count, 2)
        XCTAssertEqual(f.desktop.state.value.sent.count, 1)
    }

    func testNewSpeechRevokesInFlightBatchAndLateFinal() async throws {
        let f = Fixture()
        let session = f.session("click 24 18 \"Details\"\nwait 1\nkey tab\ndone \"Too late\"")
        session.holdForSpeech()
        let ticket = try XCTUnwrap(session.prepare("Click", ticket: session.gate.ticket))
        try await eventually { f.events.value.contains { $0.kind == .waitStarted } }
        session.holdForSpeech()
        XCTAssertNotEqual(session.gate.ticket, ticket)
        XCTAssertTrue(session.gate.isHeld)
        XCTAssertFalse(session.submit("Click.", ticket: ticket))
        XCTAssertEqual(f.desktop.state.value.sent.count, 1)
        XCTAssertEqual(f.events.value.first { $0.kind == .stopped }?.reason, .superseded)
        session.stop("Cancel")
    }

    func testChangedFinalReplacesActiveSpeechPlan() async throws {
        let f = Fixture()
        let model = Script { request in
            [.delta(request.instructions.last == "Inspect" ? "done \"Changed\"" : "wait 1\nkey tab"), .completed]
        }
        let session = Session(source: f.desktop, sink: f.desktop, model: model, confirm: { _ in false },
                              onEvent: { event in f.events.change { $0.append(event) } })
        session.holdForSpeech()
        let ticket = try XCTUnwrap(session.prepare("Select", ticket: session.gate.ticket))
        try await eventually { f.events.value.contains { $0.kind == .waitStarted } }
        XCTAssertTrue(session.submit("Inspect", ticket: ticket))
        try await eventually { f.events.value.last?.kind == .finished }
        XCTAssertEqual(f.events.value.last?.note, "Changed")
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        XCTAssertFalse(session.submit("Select", ticket: ticket))
    }

    func testEachCompleteLineRunsBeforeNextDeltaOrCompletion() async throws {
        let f = Fixture()
        let pipe = AsyncThrowingStream<ModelEvent, Error>.makeStream()
        let cancelled = Box(false)
        struct Live: ModelClient {
            let response: ModelStream
            func stream(_ request: TurnRequest) -> ModelStream { response }
        }
        let response = ModelStream(events: pipe.stream, cancel: { cancelled.change { $0 = true } })
        let session = Session(source: f.desktop, sink: f.desktop, model: Live(response: response),
                              confirm: { _ in false }, onEvent: { event in f.events.change { $0.append(event) } })
        session.submit("Run several actions")
        pipe.continuation.yield(.delta("click 24 18 \"Details\"\nright_"))
        try await eventually { f.desktop.state.value.sent.count == 1 }
        XCTAssertFalse(cancelled.value)
        pipe.continuation.yield(.delta("click 70 42 \"Options\"\nscroll 90 66 2\ndone \"OK\""))
        try await eventually { f.desktop.state.value.sent.count == 3 }
        XCTAssertFalse(cancelled.value)
        XCTAssertEqual(f.desktop.state.value.sent, [.click(CGPoint(x: 24.5, y: 18.5), count: 1),
                                                    .rightClick(CGPoint(x: 70.5, y: 42.5)),
                                                    .scroll(CGPoint(x: 90.5, y: 66.5), lines: 2)])
        pipe.continuation.yield(.completed)
        pipe.continuation.finish()
        try await f.ended()
        XCTAssertTrue(cancelled.value)
        XCTAssertEqual(f.events.value.last?.kind, .finished)
        XCTAssertEqual(f.events.value.filter { $0.kind == .request }.count, 1)
        XCTAssertEqual(f.events.value.filter { $0.kind == .posted }.map(\.turn), [1, 1, 1])
    }

    func testMidBatchPopupOrButtonChangeCancelsRemainderAndReplans() async throws {
        for popup in [true, false] {
            let f = Fixture()
            let script = Script { request in
                if request.turn == 1 {
                    return [.delta("click 140 70 \"File\"\nclick 24 18 \"Export PDF\"\nkey tab\n"),
                            .delta("click 200 100 \"Old\"\ndone \"Wrong\""), .completed]
                }
                return [.delta("click 110 32 \"Later\"\ndone \"Recovered\""), .completed]
            }
            let session = Session(source: f.desktop, sink: f.desktop, model: script, confirm: { _ in false },
                                  onEvent: { event in
                f.events.change { $0.append(event) }
                if event.kind == .posted && event.turn == 1 {
                    f.desktop.state.change {
                        if popup { $0.window.id = 9 }
                        $0.changePixels(nearTarget: true)
                    }
                }
            })
            session.submit("Export")
            try await f.ended()
            let blocked = try XCTUnwrap(f.events.value.first { $0.kind == .rejected })
            XCTAssertEqual(blocked.reason, popup ? .windowChanged : .staleTarget)
            if !popup { XCTAssertGreaterThan(try XCTUnwrap(blocked.changed), 0.08) }
            XCTAssertEqual(f.desktop.state.value.sent, [.click(CGPoint(x: 140.5, y: 70.5), count: 1),
                                                       .click(CGPoint(x: 110.5, y: 32.5), count: 1)])
            XCTAssertEqual(script.requests.value.map { $0.observation.frame.id }, [1, 2])
            XCTAssertEqual(script.requests.value.last?.results.count, 2)
            XCTAssertEqual(f.events.value.last?.note, "Recovered")
            XCTAssertEqual(script.cancellations.value, 2)
        }
    }

    func testTypingChecksFocusEveryEightCharactersAndNeverRetriesPartialText() async throws {
        let f = Fixture()
        let session = f.session("type \"12345678abcdefghi\"", at: { event in
            if event.kind == .posted { f.desktop.state.change { $0.focus.element = "other" } }
        })
        session.submit("Type")
        try await f.ended()
        XCTAssertEqual(f.desktop.state.value.sent, [.text("12345678")])
        XCTAssertEqual(f.events.value.last?.reason, .partialInput)
    }

    func testUnlabeledCanvasClickUsesWindowAndPixelsWithoutApproval() async throws {
        for dry in [true, false] {
            let f = Fixture()
            f.desktop.state.change { $0.target = TargetInfo(label: nil, isSecure: nil, element: nil) }
            let session = f.session("click 24 18 \"Grid cell\"", dryRun: dry)
            session.submit("Click")
            try await f.ended()
            XCTAssertEqual(f.desktop.state.value.sent, dry ? [] : [.click(CGPoint(x: 24.5, y: 18.5), count: 1)])
            XCTAssertTrue(f.approvals.value.isEmpty)
            XCTAssertEqual(f.events.value.last?.kind, .finished)
            XCTAssertEqual(f.events.value.contains { $0.kind == .dryRun }, dry)
            if !dry {
                let posted = try XCTUnwrap(f.events.value.first { $0.kind == .posted })
                XCTAssertEqual(posted.changed, 0)
                XCTAssertEqual(posted.frameID, 1)
            }
        }
    }

    func testHighRiskLabelsAndDragStillRequireApprovalWithoutAnElement() async throws {
        for (line, label) in [("click 24 18 \"Pay now\"", nil), ("click 24 18 \"Details\"", "Send"),
                              ("right_click 24 18 \"Delete\"", nil), ("drag 24 18 72 24 \"Move\"", nil)] {
            let f = Fixture()
            f.desktop.state.change { $0.target = TargetInfo(label: label, isSecure: nil, element: nil) }
            let session = f.session(line)
            session.submit("Try action")
            try await f.ended()
            XCTAssertEqual(f.approvals.value.count, 1, line)
            XCTAssertEqual(f.events.value.last?.reason, .declined)
            XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        }
    }

    func testUnlabeledApprovalRechecksPixels() async throws {
        let f = Fixture()
        f.desktop.state.change { $0.target = TargetInfo(label: nil, isSecure: false, element: nil) }
        let session = f.session("click 24 18 \"Send\"", approve: {
            f.desktop.state.change { $0.changePixels(nearTarget: true) }
            return true
        })
        session.submit("Try action")
        try await f.ended()
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        let blocked = try XCTUnwrap(f.events.value.first { $0.kind == .rejected })
        XCTAssertEqual(blocked.reason, .staleTarget)
        XCTAssertEqual(blocked.frameID, 2)
        XCTAssertGreaterThan(try XCTUnwrap(blocked.changed), 0.08)
    }

    func testAXOwnerControlsPreviewAndCannotBypassAppDenyList() async throws {
        for app in ["browser", "com.apple.Terminal", "com.apple.Passwords"] {
            let f = Fixture()
            f.desktop.state.change { $0.target = TargetInfo(label: nil, isSecure: false, element: nil,
                                                            ownerPID: 72, ownerApp: app) }
            let session = f.session("click 24 18 \"File\"", dryRun: app == "browser")
            session.submit("Open")
            try await f.ended()
            if app == "browser" {
                XCTAssertTrue(f.events.value.last?.note?.contains("in browser") == true)
            } else {
                XCTAssertEqual(f.events.value.last?.reason, .blockedApp)
            }
            XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        }
    }

    func testMenuBelongsToFrontAppEvenWhenAXReportsSystemProcess() async throws {
        let f = Fixture()
        f.desktop.state.change {
            $0.window.isMenuBar = true
            $0.target = TargetInfo(label: "File", isSecure: false, element: "File", ownerPID: 15, ownerApp: "system")
        }
        let session = f.session("click 24 18 \"File\"", dryRun: true)
        session.submit("Open")
        try await f.ended()
        XCTAssertTrue(f.events.value.last?.note?.contains("in editor") == true)
    }

    func testUnlabeledSecureTargetAndUnverifiedTypingRemainBlocked() async throws {
        for typing in [false, true] {
            let f = Fixture()
            f.desktop.state.change {
                $0.target = TargetInfo(label: nil, isSecure: typing ? nil : true, element: nil)
                if typing { $0.focus.isSecure = nil }
            }
            let session = f.session(typing ? "type \"Example\"" : "click 24 18 \"Field\"", approve: { true })
            session.submit("Try action")
            try await f.ended()
            XCTAssertEqual(f.events.value.last?.reason, typing ? .unknownTarget : .secureField)
            XCTAssertTrue(f.approvals.value.isEmpty)
            XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        }
    }

    func testStopDuringDragReleasesExactlyOnceAtLastPosition() async throws {
        let f = Fixture()
        let session = f.session("drag 14 18 214 18 \"Move\"", approve: { true })
        session.submit("Move")
        try await eventually { f.desktop.state.value.sent.count >= 2 }
        session.stop("takeover")
        let actions = f.desktop.state.value.sent
        guard case let .dragMove(position) = actions.dropLast().last else { return XCTFail("Missing move") }
        XCTAssertEqual(actions.last, .dragUp(position))
        XCTAssertNotEqual(position, CGPoint(x: 214.5, y: 18.5))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(f.desktop.state.value.sent, actions)
        XCTAssertEqual(f.events.value.last?.reason, .takeover)
    }

    func testStreamTailAndTruncationCannotPost() async throws {
        for events: [ModelEvent] in [[.delta("key tab")], [.delta("key tab"), .truncated("incomplete")]] {
            let f = Fixture()
            let session = Session(source: f.desktop, sink: f.desktop, model: Script { _ in events },
                                  confirm: { _ in true }, onEvent: { event in f.events.change { $0.append(event) } })
            session.submit("Tab")
            try await f.ended()
            XCTAssertEqual(f.events.value.last?.reason, .modelFailed)
            XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        }
    }

    func testSecondClickRevalidatesAndCancelsRemainingSteps() async throws {
        let f = Fixture()
        let session = f.session("double_click 24 18 \"Details\"\nkey tab", at: { event in
            if event.kind == .posted { f.desktop.state.change { $0.changePixels(nearTarget: true) } }
        })
        session.submit("Open")
        try await f.ended()
        XCTAssertEqual(f.desktop.state.value.sent, [.click(CGPoint(x: 24.5, y: 18.5), count: 1)])
        XCTAssertEqual(f.events.value.last?.reason, .partialInput)
    }

    func testEachRiskyCommandNeedsItsOwnApproval() async throws {
        let f = Fixture()
        let session = f.session("click 24 18 \"Send\"\nkey return\nkey tab", approve: {
            f.approvals.value.count == 1
        })
        session.submit("Submit")
        try await f.ended()
        XCTAssertEqual(f.approvals.value.count, 2)
        XCTAssertEqual(f.desktop.state.value.sent, [.click(CGPoint(x: 24.5, y: 18.5), count: 1)])
        XCTAssertEqual(f.events.value.last?.reason, .declined)
    }

    func testDryRunOnlyPreviewsFirstActionOfBatch() async throws {
        let f = Fixture()
        let sink = DryRunSink()
        let model = Script { _ in [.delta("right_click 24 18 \"Details\"\nkey return"), .completed] }
        let session = Session(source: f.desktop, sink: sink, model: model, confirm: { _ in false },
                              onEvent: { event in f.events.change { $0.append(event) } })
        session.submit("Inspect")
        try await f.ended()
        XCTAssertEqual(sink.lastAction, .rightClick(CGPoint(x: 24.5, y: 18.5)))
        XCTAssertEqual(f.events.value.filter { $0.kind == .dryRun }.count, 1)
        XCTAssertFalse(f.events.value.contains { $0.kind == .posted })
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
    }

    func testWaitWithinBatchAndStalledScreen() async throws {
        let f = Fixture()
        let session = f.session("wait 0.04\nclick 24 18 \"Details\"\nkey tab", at: { event in
            if event.kind == .waitEnded { f.desktop.state.change { $0.fresh = false } }
        })
        session.submit("Wait")
        try await f.ended()
        let wait = try XCTUnwrap(f.events.value.first { $0.kind == .waitEnded })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(wait.ms), 40)
        XCTAssertTrue(f.desktop.state.value.sent.isEmpty)
        XCTAssertEqual(f.events.value.last?.reason, .streamStalled)
    }

    func testStopInsidePostedCallbackInvalidatesBufferedActions() async throws {
        let f = Fixture()
        let reference = Box<Session?>(nil)
        defer { reference.change { $0 = nil } }
        let session = f.session("click 24 18 \"Details\"\nkey tab\nkey tab\ndone \"Wrong\"", at: { event in
            if event.kind == .posted { reference.value?.stop("takeover") }
        })
        reference.change { $0 = session }
        session.submit("Navigate")
        try await f.ended()
        XCTAssertEqual(f.desktop.state.value.sent.count, 1)
        XCTAssertEqual(f.events.value.last?.reason, .takeover)
        XCTAssertEqual(f.events.value.filter { [.failed, .finished, .stopped].contains($0.kind) }.count, 1)
    }
}
