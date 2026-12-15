import CoreGraphics
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Switching modes must stop the old session and void anything it still delivers.
@MainActor final class ModeSwitchTests: XCTestCase {
    func testOldLiveCallbacksAreIgnoredAfterSwitchingToDemo() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        let old = backend.callbacks[0]
        let oldGeneration = model.generation

        model.startOfflineDemo(.popup)
        await drainMain()
        XCTAssertEqual(backend.runs[0].stops, ["Switched mode"])
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertFalse(model.hasLive)

        old.onEvent(LabEvent(.failed, run: 9, reason: .modelFailed))
        old.onGhost(GhostMark(.click(CGPoint(x: 10, y: 10), count: 1))!)
        old.onCaptureStopped()
        await drainMain()
        XCTAssertEqual(model.hud.phase, .ready)
        XCTAssertNil(model.ghost)
        XCTAssertEqual(model.mode, .offline)

        let approved = await old.confirm(ConfirmRequest(run: 9, turn: 1, reason: "Sends mail", summary: "Click Send"))
        XCTAssertFalse(approved)
        XCTAssertNil(model.confirms.current)
        XCTAssertNotEqual(oldGeneration, model.generation)
    }

    func testOldDemoCallbacksAreIgnoredAfterSwitchingToLive() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        model.startOfflineDemo(.popup)
        let demo = backend.demos[0]

        await model.startRehearsal()
        XCTAssertEqual(demo.stopped, 1)
        demo.onEvent(LabEvent(.instruction, run: 4, note: "Export the report"))
        demo.onEvent(LabEvent(.failed, run: 4, reason: .timeout))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .ready)
        XCTAssertTrue(model.demo.lines.isEmpty)
    }

    func testSessionThatFinishesStartingAfterSwitchIsShutDown() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        backend.holdLive = true
        let starting = Task { await model.startRehearsal() }
        while !backend.isHoldingLive { await Task.yield() }

        model.startOfflineDemo(.popup)
        backend.releaseLive()
        await starting.value

        XCTAssertEqual(backend.runs.count, 1)
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(model.mode, .offline)
    }

    func testSwitchingRefusesOpenQuestion() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        let callbacks = backend.callbacks[0]
        let answer = Task { await callbacks.confirm(ConfirmRequest(run: 1, turn: 1, reason: "Deletes", summary: "Click Delete")) }
        while model.confirms.current == nil { await Task.yield() }

        model.startOfflineDemo()
        let approved = await answer.value
        XCTAssertFalse(approved)
        XCTAssertEqual(model.confirms.pendingCount, 0)
    }

    func testDemoRestartVoidsPreviousRun() async {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)
        model.startOfflineDemo(.popup)
        let first = backend.demos[0]
        model.startOfflineDemo(.unrelated)
        XCTAssertEqual(first.stopped, 1)

        first.onEvent(LabEvent(.finished, run: 1, note: "Exported"))
        await drainMain()
        XCTAssertTrue(model.demo.lines.isEmpty)
        XCTAssertTrue(model.demo.running)

        backend.demos[1].onEvent(LabEvent(.finished, run: 1, note: "Exported"))
        await drainMain()
        XCTAssertEqual(model.demo.lines.last?.text, "Finished: Exported")
        XCTAssertFalse(model.demo.running)
        XCTAssertEqual(model.hud.phase, .done)
    }

    func testStaleGuardOffExplainsTheCounterfactual() async {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)
        model.startOfflineDemo(.popup)
        model.demo.staleGuard = false
        backend.demos[0].onEvent(LabEvent(.rejected, run: 1, turn: 1, verb: "click", reason: .staleTarget))
        await drainMain()
        XCTAssertTrue(model.demo.lines.last?.text.hasPrefix("Without StaleGuard") == true)

        model.demo.popUpNow()
        XCTAssertEqual(backend.demos[0].popups, 1)
    }

    func testTakeoverCancelsQuestionAndContinuousListening() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "voice-key"],
                                  grants: [.screen: true, .microphone: true])
        let model = AppModel(backend: backend)
        await model.verifyModel()
        await model.startRehearsal()
        await model.toggleTalk()
        XCTAssertTrue(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 1)

        let callbacks = backend.callbacks[0]
        let answer = Task { await callbacks.confirm(ConfirmRequest(run: 1, turn: 2, reason: "Sends", summary: "Click Send")) }
        while model.confirms.current == nil { await Task.yield() }

        model.receive(LabEvent(.stopped, run: 1, reason: .takeover), generation: model.generation)
        let approved = await answer.value
        await drainMain()
        XCTAssertFalse(approved)
        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStops, 1)
        XCTAssertEqual(model.hud.phase, .paused)
    }

    func testDenyShowsAStopAndKeepsListening() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "voice-key"],
                                  grants: [.screen: true, .microphone: true])
        let model = AppModel(backend: backend)
        await model.verifyModel()
        await model.startRehearsal()
        await model.toggleTalk()
        model.receive(LabEvent(.instruction, run: 1, note: "Submit the form"), generation: model.generation)
        model.receive(LabEvent(.stopped, run: 1, reason: .declined), generation: model.generation)
        XCTAssertEqual(model.hud.phase, .stopped)
        XCTAssertEqual(model.hud.detail, "Not approved, so the task stopped. Steps already done are kept.")
        XCTAssertTrue(model.talking)

        model.receive(LabEvent(.instruction, run: 3, note: "Click Cancel"), generation: model.generation)
        model.receive(LabEvent(.stopped, run: 1, reason: .declined), generation: model.generation)
        XCTAssertEqual(model.hud.phase, .planning, "a late refusal does not touch the new task")
    }

    func testSupersededStopKeepsListening() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "voice-key"],
                                  grants: [.screen: true, .microphone: true])
        let model = AppModel(backend: backend)
        await model.verifyModel()
        await model.startRehearsal()
        await model.toggleTalk()
        model.receive(LabEvent(.stopped, run: 1, reason: .superseded), generation: model.generation)
        XCTAssertTrue(model.talking)
    }

    func testGhostStaysAfterFinishUntilNextTask() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        let g = model.generation
        model.receive(LabEvent(.instruction, run: 1), generation: g)
        model.show(GhostMark(.click(CGPoint(x: 400, y: 300), count: 1))!, generation: g)
        model.receive(LabEvent(.dryRun, run: 1, turn: 1, verb: "click"), generation: g)
        model.receive(LabEvent(.finished, run: 1), generation: g)
        XCTAssertEqual(model.ghost?.point, CGPoint(x: 400, y: 300))
        XCTAssertEqual(model.hud.phase, .preview)

        model.submitTask("Now open Settings.")
        XCTAssertNil(model.ghost)
        model.show(GhostMark(.click(CGPoint(x: 1, y: 1), count: 1))!, generation: g)
        model.receive(LabEvent(.instruction, run: 2), generation: g)
        XCTAssertNil(model.ghost, "A new run clears the previous preview")
    }
}
