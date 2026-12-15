import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Changing credentials, ending a session or leaving Execute takes effect at once, whatever is still waiting.
@MainActor final class SessionRevocationTests: XCTestCase {
    private let all: [Permission: Bool] = [.screen: true, .accessibility: true, .inputMonitoring: true, .microphone: true]

    private func executing(_ backend: FakeBackend) async -> AppModel {
        let model = await connectedModel(backend)
        await model.startRehearsal()
        model.executeArmed = true
        await model.confirmExecute()
        XCTAssertTrue(model.execute)
        return model
    }

    private func assertEnded(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.mode, .idle, file: file, line: line)
        XCTAssertFalse(model.hasLive, file: file, line: line)
        XCTAssertFalse(model.execute, file: file, line: line)
        XCTAssertFalse(model.starting, file: file, line: line)
    }

    // MARK: Credentials

    func testForgetKeyEndsTheSessionItsQuestionAndTheMicrophone() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        await model.toggleTalk()
        XCTAssertTrue(model.talking)
        let callbacks = backend.callbacks[1]
        let answer = Task { await callbacks.confirm(ConfirmRequest(run: 1, turn: 1, reason: "Sends", summary: "Click Send")) }
        while model.confirms.current == nil { await Task.yield() }

        model.forgetKey()
        // Synchronous: nothing can slip in before the next turn of the main queue.
        XCTAssertEqual(backend.runs[1].stops, ["Switched mode"])
        XCTAssertFalse(model.talking)
        XCTAssertNil(model.confirms.current)
        XCTAssertEqual(model.vision, .unchecked)
        XCTAssertTrue(model.notice?.contains("Check Model") == true)
        assertEnded(model)
        let approved = await answer.value
        XCTAssertFalse(approved)
        await drainMain()
        XCTAssertEqual(backend.runs[1].shutdowns, 1)

        model.submitTask("Open Notes.")
        model.resume()
        XCTAssertEqual(backend.runs[1].submits, [])
    }

    func testEditingKeyOrModelEndsTheSession() async {
        for edit in [{ $0.draft.key = "other-key" }, { $0.draft.model = "other-model" }] as [@MainActor (AppModel) -> Void] {
            let backend = FakeBackend(grants: all)
            let model = await executing(backend)
            edit(model)
            assertEnded(model)
            await drainMain()
            XCTAssertEqual(backend.runs[1].shutdowns, 1)
        }
    }

    func testEditingKeyWhileASessionStartsShutsItDown() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        backend.holdLive = true
        let start = Task { await model.startRehearsal() }
        while !backend.isHoldingLive { await Task.yield() }
        model.draft.key = "other-key"
        backend.releaseLive()
        await start.value
        assertEnded(model)
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
    }

    func testLateCheckCannotPassAKeyThatWasForgottenAndPastedAgain() async {
        let backend = FakeBackend(grants: all)
        let model = AppModel(backend: backend)
        model.draft.key = "test-key"
        backend.holdVision = true
        let first = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 1 { await Task.yield() }
        model.forgetKey()
        model.draft.key = "test-key"
        let second = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 2 { await Task.yield() }

        backend.releaseVision()
        await first.value
        XCTAssertEqual(model.vision, .checking)
        XCTAssertTrue(backend.primedModels.isEmpty)
        backend.releaseVision(Rejection.modelFailed)
        await second.value
        if case .failed = model.vision {} else { XCTFail("The newer check decides") }
    }

    // MARK: Execute speed

    func testChangingTheSpeedEndsExecuteButKeepsThePaidCheck() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        XCTAssertEqual(backend.liveRequests.map(\.config.executeSpeed), [.standard, .standard])
        await model.toggleTalk()
        model.submitTask("Open Notes.")
        await model.toggleTalk()
        let callbacks = backend.callbacks[1]
        let answer = Task { await callbacks.confirm(ConfirmRequest(run: 1, turn: 1, reason: "Sends", summary: "Click Send")) }
        while model.confirms.current == nil { await Task.yield() }
        let checks = backend.visionCalls, primed = backend.primedModels.count

        model.draft.executeSpeed = .quick
        XCTAssertEqual(backend.runs[1].stops, ["Switched mode"])
        XCTAssertFalse(model.talking)
        XCTAssertNil(model.confirms.current)
        assertEnded(model)
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(model.notice, "The Execute speed changed, so the session ended. Choose Start Rehearsal, then Execute… again.")
        let approved = await answer.value
        XCTAssertFalse(approved)
        callbacks.onEvent(LabEvent(.instruction, run: 2, note: "late"))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .ready, "the old session can no longer change anything")
        XCTAssertEqual(backend.runs[1].shutdowns, 1)
        XCTAssertEqual(backend.visionCalls, checks)
        XCTAssertEqual(backend.primedModels.count, primed)

        // Execute is asked for again, and only then runs at the new speed.
        await model.startRehearsal()
        XCTAssertFalse(model.execute)
        model.executeArmed = true
        await model.confirmExecute()
        XCTAssertTrue(model.execute)
        XCTAssertEqual(backend.liveRequests.last?.config.executeSpeed, .quick)
        XCTAssertEqual(backend.visionCalls, checks)
        model.stop()
        XCTAssertEqual(backend.runs[3].stops, ["You pressed Stop"])
    }

    func testChangingTheSpeedDropsACheckUnderWay() async {
        let backend = FakeBackend(grants: all)
        let model = AppModel(backend: backend)
        model.draft.key = "test-key"
        XCTAssertTrue(model.canChangeSpeed)
        backend.holdVision = true
        let check = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 1 { await Task.yield() }
        XCTAssertFalse(model.canChangeSpeed, "setup does not offer it now")

        model.draft.executeSpeed = .quick
        XCTAssertEqual(model.vision, .unchecked)
        backend.releaseVision()
        await check.value
        XCTAssertEqual(model.vision, .unchecked, "the late answer does not count")
        XCTAssertTrue(backend.primedModels.isEmpty)
    }

    func testChangingTheSpeedWhileASessionStartsShutsItDown() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        backend.holdLive = true
        let start = Task { await model.startRehearsal() }
        while !backend.isHoldingLive { await Task.yield() }
        XCTAssertFalse(model.canChangeSpeed)
        model.draft.executeSpeed = .quick
        backend.releaseLive()
        await start.value
        assertEnded(model)
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertEqual(model.vision, .passed)
        XCTAssertTrue(model.canChangeSpeed)
    }

    func testAnotherModelGoesBackToStandard() {
        var draft = ProviderDraft()
        XCTAssertEqual(draft.executeSpeed, .standard)
        draft.executeSpeed = .quick
        draft.key = "test-key"
        XCTAssertEqual(draft.executeSpeed, .quick)
        draft.model = "custom-model"
        XCTAssertEqual(draft.executeSpeed, .standard)
        draft.executeSpeed = .quick
        draft.model = ProviderDraft.defaultModel
        XCTAssertEqual(draft.executeSpeed, .standard)

        let model = AppModel(backend: FakeBackend())
        model.draft.executeSpeed = .quick
        model.draft.model = "custom-model"
        XCTAssertEqual(model.draft.executeSpeed, .standard)
    }

    // MARK: Leaving Execute

    func testBackToRehearsalLeavesExecuteDuringAModelCheck() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        backend.holdVision = true
        let check = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 1 { await Task.yield() }
        XCTAssertTrue(model.execute, "Checking the same key again is not a reason to stop")

        await model.turnOffExecute()
        await drainMain()
        assertEnded(model)
        XCTAssertEqual(backend.runs[1].shutdowns, 1)
        XCTAssertEqual(backend.liveRequests.count, 2)
        backend.releaseVision()
        await check.value
        assertEnded(model)
    }

    func testBackToRehearsalLeavesExecuteBeforeAskingForScreenAccess() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        backend.grants[.screen] = false
        backend.holdPermission = .screen
        let back = Task { await model.turnOffExecute() }
        while !backend.isHoldingPermission { await Task.yield() }
        XCTAssertFalse(model.execute)
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(backend.runs[1].stops, ["Switched mode"])

        backend.releasePermission()
        await back.value
        assertEnded(model)
        XCTAssertTrue(model.notice?.contains("Screen Recording") == true)
    }

    func testFailedRecheckEndsExecute() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        backend.visionError = Rejection.modelFailed
        await model.verifyModel()
        assertEnded(model)
        XCTAssertNotNil(model.notice)
    }

    // MARK: Waiting for a permission

    func testNothingChangedDuringAPermissionWaitTurnsExecuteOn() async {
        let changes: [(String, @MainActor (AppModel) -> Void, AppModel.Mode)] = [
            ("end", { $0.endSession() }, .idle),
            ("forget", { $0.forgetKey() }, .idle),
            ("stop", { $0.stop() }, .live),
        ]
        for permission in [Permission.accessibility, .inputMonitoring, .screen] {
            for (name, change, mode) in changes {
                let backend = FakeBackend(grants: all)
                let model = await connectedModel(backend)
                await model.startRehearsal()
                model.executeArmed = true
                backend.holdPermission = permission
                let confirm = Task { await model.confirmExecute() }
                while !backend.isHoldingPermission { await Task.yield() }
                change(model)
                backend.releasePermission()
                await confirm.value
                XCTAssertFalse(model.execute, "\(permission) \(name)")
                XCTAssertEqual(model.mode, mode, "\(permission) \(name)")
                XCTAssertEqual(backend.liveRequests.map(\.execute), [false], "\(permission) \(name)")
            }
        }
    }

    func testEndSessionDuringTheScreenPromptKeepsItEnded() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        backend.holdPermission = .screen
        let start = Task { await model.startRehearsal() }
        while !backend.isHoldingPermission { await Task.yield() }
        model.endSession()
        backend.releasePermission()
        await start.value
        assertEnded(model)
        XCTAssertTrue(backend.liveRequests.isEmpty)
    }

    func testStopDuringTheMicrophonePromptKeepsItClosed() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        await model.startRehearsal()
        backend.holdPermission = .microphone
        let talk = Task { await model.toggleTalk() }
        while !backend.isHoldingPermission { await Task.yield() }
        model.stop()
        backend.releasePermission()
        await talk.value
        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
    }

    func testExecuteNeedsConsentForTheCurrentSession() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        await model.startRehearsal()
        await model.confirmExecute()
        XCTAssertFalse(model.execute, "Not armed")

        model.executeArmed = true
        model.endSession()
        await model.confirmExecute()
        assertEnded(model)
        XCTAssertEqual(backend.liveRequests.count, 1)
    }
}
