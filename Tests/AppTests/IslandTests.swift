import CueCore
import LiveBrain
import SwiftUI
import XCTest
@testable import CueApp

/// The capsule as an island: when it opens, where it hangs, and how it looks around a notch.
@MainActor final class IslandTests: XCTestCase {
    private let notch = Notch(width: 185, height: 32)

    private func size(_ hud: HUDState, busy: Bool = false, typing: Bool = false, peeking: Bool = false, reached: Bool = false) -> IslandSize {
        let shown = HUDPresentation.make(hud: hud, mode: .live, starting: false, talking: false, holding: false, talkPending: false,
                                         microphoneRefused: false, isRecording: false, notice: nil, talkHint: nil, talkKeyName: "Right Command",
                                         typing: typing, answerOpen: false, canContinue: true, hovered: nil)
        return IslandSize.of(shown, busy: busy, typing: typing, peeking: peeking, reached: reached)
    }

    func testStaysSmallWhileATaskRunsAndOpensWhenItHasSomethingToSay() {
        var hud = HUDState()
        XCTAssertEqual(size(hud), .compact)
        for event in [LabEvent(.instruction, run: 1, note: "Open Notes"), LabEvent(.command, run: 1, verb: "click"), LabEvent(.rejected, run: 1, reason: .ownWindow)] {
            hud.apply(event)
            XCTAssertEqual(size(hud, busy: true), .compact, "\(event.kind)")
            XCTAssertEqual(size(hud, busy: true, peeking: true), .open)
            XCTAssertEqual(size(hud, busy: true, reached: true), .open)
        }
        for event in [LabEvent(.asked, run: 2, note: "Which one?"), LabEvent(.stopped, run: 3, reason: .takeoverClick),
                      LabEvent(.failed, run: 4, reason: .listeningLost), LabEvent(.finished, run: 5, note: "Saved Report.pdf.")] {
            hud.apply(event)
            XCTAssertEqual(size(hud), .open, "\(event.kind)")
        }
        hud.apply(LabEvent(.finished, run: 6, note: "Done"))
        XCTAssertEqual(size(hud), .compact, "a check beside the notch is enough")
        XCTAssertEqual(size(HUDState(), typing: true), .open)
    }

    /// The task moves the real pointer, so passing over the island means nothing while one runs.
    func testThePointerOfATaskDoesNotOpenIt() async throws {
        let state = HUDController()
        state.hover(true, busy: true)
        XCTAssertFalse(state.reached)
        state.reach(true)
        XCTAssertTrue(state.reached)
        state.reach(false)
        state.hover(true, busy: false)
        XCTAssertTrue(state.reached)
        state.hover(false, busy: false)
        XCTAssertTrue(state.reached, "a short slip off the edge does not close it")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(state.reached)
    }

    /// Sound comes many times a second. Only the bars follow it, so the island and the settings are not drawn again.
    func testTheSoundLevelChangesNothingButTheMeter() async {
        let model = await connectedModel(FakeBackend(grants: .executeAndTalk))
        await model.startExecute()
        await model.toggleTalk()
        var drawn = 0, metered = 0
        let watches = [model.objectWillChange.sink { drawn += 1 }, model.meter.objectWillChange.sink { metered += 1 }]
        for step in 1...20 { model.receiveAudioLevel(Double(step) / 40, generation: model.generation) }
        XCTAssertEqual([drawn, metered], [0, 20])
        XCTAssertEqual(model.audioLevel, 0.5)
        withExtendedLifetime(watches) {}
    }

    func testWhatATaskUsedIsKeptWhenItIsPaused() {
        var hud = HUDState(), event = LabEvent(.rejected, run: 1, reason: .takeoverEscape)
        event.usage = TaskUsage(input: 10, dollars: 0.01)
        hud.apply(event)
        XCTAssertEqual(hud.phase, .paused)
        XCTAssertNotNil(hud.usage)
    }

    func testAPeekEndsByItself() async throws {
        let state = HUDController()
        state.peek(for: 0.05)
        XCTAssertTrue(state.peeking)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(state.peeking)
    }

    /// The user wants to see what is done, not what they have just said.
    func testItShowsWhatIsDoneAndNeverTheWords() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 1, note: "Open Notes"))
        XCTAssertNil(hud.detail)
        XCTAssertNil(hud.doing)
        hud.apply(LabEvent(.command, run: 1, verb: "open_app", note: "Opening Notes"))
        hud.apply(LabEvent(.posted, run: 1, verb: "open_app"))
        XCTAssertEqual([hud.doing, hud.detail], ["Opening Notes", "Opening Notes"])
        hud.apply(LabEvent(.command, run: 1, verb: "scroll"))
        XCTAssertEqual(hud.detail, "Scrolling")
        hud.apply(LabEvent(.request, run: 1))
        XCTAssertNil(hud.doing)
    }

    /// The look follows the screen: from the edge with a wide notch, around the camera where that is a small pill.
    func testAPillCameraGetsAPillAroundIt() async throws {
        let pill = Notch(width: 59, height: 40)
        XCTAssertTrue(pill.isPill)
        XCTAssertFalse(notch.isPill)
        XCTAssertEqual([notch.gap, notch.strip], [0, 32])
        // As far above the camera, which begins 6 points below the edge, as below it.
        XCTAssertEqual(6 - pill.gap, pill.gap + pill.strip - 40)
        XCTAssertLessThan(pill.compactWidth(live: false), 115)
        XCTAssertGreaterThan(pill.compactWidth(live: true) - 2 * pill.ear, 150, "clear of the island of macOS")
        XCTAssertEqual(notch.compactWidth(live: true), notch.compactWidth(live: false))
        let model = await connectedModel(FakeBackend(grants: .execute)), hud = HUDController()
        hud.notch = pill
        let view = HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {})
        XCTAssertEqual(try render(view, name: "pill-off").width, pill.compactWidth(live: false) + 36, accuracy: 1)
        await model.startExecute()
        XCTAssertEqual(try render(view, name: "pill-ready").width, pill.compactWidth(live: true) + 36, accuracy: 1)
    }

    func testHangsFromTheTopEdgeOfAScreenWithANotch() {
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 949), top: CGFloat = 982
        for height in [32.0, 180] {
            let frame = HUDLayout.frame(for: CGSize(width: 380, height: height), in: visible, edge: top)
            XCTAssertEqual(frame.maxY, top)
            XCTAssertEqual(frame.midX, visible.midX, accuracy: 1)
        }
        let aside = HUDLayout.frame(for: CGSize(width: 380, height: 60), in: visible, atBottom: true, edge: top)
        XCTAssertEqual(aside.minY, HUDLayout.margin)
    }

    /// The window takes room at once, never changes during a movement, and ends at the size of the island.
    func testTheWindowKeepsStillWhileTheIslandMoves() async throws {
        let panel = HUDPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.place = { CGRect(x: 200 - $0.width / 2, y: 500 - $0.height, width: $0.width, height: $0.height) }
        var rest = CGSize(width: 100, height: 40)
        panel.rest = { rest }
        panel.trim()
        XCTAssertEqual(panel.frame, CGRect(x: 150, y: 460, width: 100, height: 40))
        panel.makeRoom(CGSize(width: 300, height: 200))
        let room = CGRect(x: 50, y: 300, width: 300, height: 200)
        rest = CGSize(width: 260, height: 90)
        for _ in 0..<3 {
            XCTAssertEqual(panel.frame, room)
            panel.trim()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        // Another movement in the middle of the first starts from the same room, also when it needs less.
        panel.makeRoom(CGSize(width: 100, height: 40))
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(panel.frame, room)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(panel.frame, CGRect(x: 70, y: 410, width: 260, height: 90))
    }

    func testDrawsAroundTheNotch() async throws {
        let model = await connectedModel(FakeBackend(grants: .executeAndTalk))
        func draw(_ name: String, _ change: (HUDController) -> Void = { _ in }) throws -> CGSize {
            let hud = HUDController()
            hud.notch = notch
            change(hud)
            let view = HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {}).environment(\.controlActiveState, .inactive)
            let camera = RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.25)).frame(width: notch.width, height: notch.height)
            _ = try render(view.overlay(alignment: .top) { camera }, name: "island-\(name)")
            return try render(view, name: "island-\(name)-plain")
        }
        let off = try draw("off")
        XCTAssertEqual(off.width, notch.compactWidth(live: false) + 2 * IslandShape.flare + 36, accuracy: 1)
        XCTAssertGreaterThan(try draw("off-reached") { $0.reach(true) }.height, off.height)
        await model.startExecute()
        XCTAssertEqual(try draw("ready"), off, "it does not move when a session starts")
        _ = try draw("ready-reached") { $0.reach(true) }
        _ = try draw("typing") { $0.typing = true; $0.text = "Export this report as a PDF" }
        model.submitTask("Export this report as a PDF.")
        model.receive(LabEvent(.instruction, run: 1, note: "Export this report as a PDF."), generation: model.generation)
        XCTAssertEqual(try draw("working"), off)
        _ = try draw("heard") { $0.peek(for: 60) }
        model.receive(LabEvent(.asked, run: 2, note: "Which report, the one from May or the one from June?"), generation: model.generation)
        XCTAssertGreaterThan(try draw("question").height, off.height)
        model.receive(LabEvent(.finished, run: 3, note: "Done"), generation: model.generation)
        XCTAssertEqual(try draw("done"), off)
    }
}
