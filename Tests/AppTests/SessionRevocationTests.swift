import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Changing credentials or ending a session takes effect at once, whatever is still waiting.
@MainActor final class SessionRevocationTests: XCTestCase {
    private let all = [Permission: Bool].executeAndTalk

    private func executing(_ backend: FakeBackend) async -> AppModel {
        let model = await connectedModel(backend)
        await model.startExecute()
        XCTAssertTrue(model.hasLive)
        return model
    }

    private func assertEnded(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.mode, .idle, file: file, line: line)
        XCTAssertFalse(model.hasLive, file: file, line: line)
        XCTAssertFalse(model.starting, file: file, line: line)
    }

    // MARK: Credentials

    func testForgetKeyEndsTheSessionAndTheMicrophone() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        await model.toggleTalk()
        XCTAssertTrue(model.talking)
        model.forgetKey()
        // Synchronous: nothing can slip in before the next turn of the main queue.
        XCTAssertEqual(backend.runs[0].stops, 1)
        XCTAssertFalse(model.talking)
        XCTAssertEqual(model.vision, .unchecked)
        XCTAssertTrue(model.notice?.contains("Check Model") == true)
        assertEnded(model)
        await drainMain()
        XCTAssertEqual(backend.runs[0].shutdowns, 1)

        model.submitTask("Open Notes.")
        model.continueTask()
        XCTAssertEqual(backend.runs[0].submits, [])
    }

    func testEditingKeyOrModelEndsTheSession() async {
        for edit in [{ $0.draft.key = "other-key" }, { $0.draft.model = "other-model" }] as [@MainActor (AppModel) -> Void] {
            let backend = FakeBackend(grants: all)
            let model = await executing(backend)
            edit(model)
            assertEnded(model)
            await drainMain()
            XCTAssertEqual(backend.runs[0].shutdowns, 1)
        }
    }

    func testEditingKeyWhileASessionStartsShutsItDown() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        backend.holdLive = true
        let start = Task { await model.startExecute() }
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
        XCTAssertEqual(backend.liveRequests.map(\.config.executeSpeed), [.standard])
        await model.toggleTalk()
        model.submitTask("Open Notes.")
        await model.toggleTalk()
        let callbacks = backend.callbacks[0]
        let checks = backend.visionCalls, primed = backend.primedModels.count

        model.draft.executeSpeed = .quick
        XCTAssertEqual(backend.runs[0].stops, 1)
        XCTAssertFalse(model.talking)
        assertEnded(model)
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual(model.notice, "The Execute speed changed, so the session ended. Choose Start Execute to go on.")
        callbacks.onEvent(LabEvent(.instruction, run: 2, note: "late"))
        await drainMain()
        XCTAssertEqual(model.hud.phase, .ready, "the old session can no longer change anything")
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertEqual(backend.visionCalls, checks)
        XCTAssertEqual(backend.primedModels.count, primed)

        // Only the user's press starts it at the new speed.
        XCTAssertEqual(backend.liveRequests.count, 1)
        await model.startExecute()
        XCTAssertEqual(backend.liveRequests.last?.config.executeSpeed, .quick)
        XCTAssertEqual(backend.visionCalls, checks)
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
        let start = Task { await model.startExecute() }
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

    func testFailedRecheckEndsExecute() async {
        let backend = FakeBackend(grants: all)
        let model = await executing(backend)
        backend.visionError = Rejection.modelFailed
        await model.verifyModel()
        assertEnded(model)
        XCTAssertNotNil(model.notice)
    }

    // MARK: Waiting for a permission

    func testNothingChangedDuringAPermissionWaitStartsExecute() async {
        let changes: [(String, @MainActor (AppModel) -> Void)] = [("end", { $0.endSession() }), ("forget", { $0.forgetKey() }), ("stop", { $0.stop() })]
        for permission in Permission.required {
            for (name, change) in changes {
                let backend = FakeBackend(grants: all)
                let model = await connectedModel(backend)
                backend.holdPermission = permission
                let start = Task { await model.startExecute() }
                while !backend.isHoldingPermission { await Task.yield() }
                change(model)
                backend.releasePermission()
                await start.value
                assertEnded(model)
                XCTAssertTrue(backend.liveRequests.isEmpty, "\(permission) \(name)")
            }
        }
    }

    func testEndSessionDuringTheScreenPromptKeepsItEnded() async {
        let backend = FakeBackend(grants: all)
        let model = await connectedModel(backend)
        backend.holdPermission = .screen
        let start = Task { await model.startExecute() }
        while !backend.isHoldingPermission { await Task.yield() }
        model.endSession()
        backend.releasePermission()
        await start.value
        assertEnded(model)
        XCTAssertTrue(backend.liveRequests.isEmpty)
    }
}
