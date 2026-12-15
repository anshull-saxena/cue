import CoreGraphics
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

@MainActor final class AppModelTests: XCTestCase {
    func testLaunchWithoutKeyAsksForNothing() async {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)

        XCTAssertEqual(model.mode, .idle)
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(model.hud.phase, .ready)
        XCTAssertTrue(backend.permissionCalls.isEmpty)
        XCTAssertEqual(backend.visionCalls, 0)
        XCTAssertTrue(backend.liveRequests.isEmpty)
        XCTAssertTrue(model.draft.config(environment: model.environment) == .failure(.missingKey))

        model.submitTask("Export this report as a PDF.")
        XCTAssertNotNil(model.notice)
        XCTAssertTrue(backend.liveRequests.isEmpty)

        await model.verifyModel()
        XCTAssertEqual(backend.visionCalls, 0, "No key means no request at all")
        if case .failed = model.vision {} else { XCTFail("Missing key should fail the check locally") }
    }

    func testOfflineDemoNeedsNoPermissionKeyOrModel() {
        let backend = FakeBackend()
        let model = AppModel(backend: backend)
        model.startOfflineDemo(.popup)

        XCTAssertEqual(model.mode, .offline)
        XCTAssertEqual(backend.demos.count, 1)
        XCTAssertEqual(backend.demos[0].started, 1)
        XCTAssertTrue(backend.permissionCalls.isEmpty)
        XCTAssertTrue(backend.liveRequests.isEmpty)
        XCTAssertFalse(model.execute)
    }

    func testDeniedScreenRecordingStartsNothing() async {
        let backend = FakeBackend(grants: [.screen: false])
        let model = await connectedModel(backend)
        XCTAssertEqual(model.vision, .passed)

        await model.startRehearsal()
        XCTAssertTrue(backend.liveRequests.isEmpty)
        XCTAssertEqual(model.mode, .idle)
        XCTAssertTrue(model.notice?.contains("Screen Recording") == true)
        XCTAssertTrue(model.wasRefused(.screen))
        XCTAssertFalse(model.wasRefused(.microphone), "never asked for")
        backend.grants[.screen] = true
        await model.refreshPermissions()
        XCTAssertFalse(model.wasRefused(.screen))
    }

    func testDeniedAccessibilityKeepsRehearsal() async {
        let backend = FakeBackend(grants: [.screen: true, .accessibility: false, .inputMonitoring: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        XCTAssertEqual(model.mode, .live)
        XCTAssertEqual(backend.liveRequests.map(\.execute), [false])

        model.executeArmed = true
        await model.confirmExecute()
        XCTAssertFalse(model.execute)
        XCTAssertFalse(model.executeArmed)
        XCTAssertEqual(backend.liveRequests.count, 1, "The rehearsal session keeps running")
        XCTAssertTrue(model.hasLive)
        XCTAssertTrue(model.notice?.contains("rehearsal") == true)
    }

    func testExecuteAsksForOneMissingPermissionPerPressAndNamesIt() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        func press() async -> [Permission] {
            let before = backend.permissionCalls.count
            model.executeArmed = true
            await model.confirmExecute()
            return backend.permissionCalls.dropFirst(before).filter(\.1).map(\.0)
        }
        var asked = await press()
        XCTAssertEqual(asked, [.accessibility])
        XCTAssertEqual(model.notice, AppModel.executeNeeds(.accessibility))

        // Back from System Settings: shown at once, but Execute stays a choice.
        backend.grants[.accessibility] = true
        await model.refreshPermissions()
        XCTAssertEqual(model.permissions[.accessibility], true)
        XCTAssertTrue(model.notice?.hasPrefix("Accessibility is on.") == true)
        XCTAssertFalse(model.execute)
        XCTAssertFalse(model.executeArmed)

        asked = await press()
        XCTAssertEqual(asked, [.inputMonitoring])
        XCTAssertEqual(model.notice, AppModel.executeNeeds(.inputMonitoring))
        XCTAssertFalse(model.execute)

        backend.grants[.inputMonitoring] = true
        asked = await press()
        XCTAssertFalse(asked.contains(.accessibility) || asked.contains(.inputMonitoring))
        XCTAssertTrue(model.execute)
    }

    func testRefreshingPermissionsNeverPromptsAndSeesRevokedOnes() async {
        let backend = FakeBackend(grants: [.screen: true, .microphone: true])
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        backend.grants[.microphone] = false
        await model.refreshPermissions()
        XCTAssertEqual(model.permissions[.microphone], false)
        XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
        XCTAssertNil(model.notice)
    }

    func testDeniedMicrophoneKeepsTyping() async {
        let backend = FakeBackend(grants: [.screen: true, .microphone: false])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        await model.toggleTalk()

        XCTAssertFalse(model.talking)
        XCTAssertEqual(backend.runs[0].voiceStarts, 0)
        XCTAssertTrue(model.notice?.contains("type") == true)

        model.submitTask("Open the Downloads folder.")
        await drainMain()
        XCTAssertEqual(backend.runs[0].submits, ["Open the Downloads folder."])
    }

    func testPrimingFollowsVerificationAndLiveInputOnly() async {
        let backend = FakeBackend(grants: [.screen: true, .microphone: true])
        let model = await connectedModel(backend)
        XCTAssertEqual(backend.primedModels, [model.draft.model])
        await model.startRehearsal()
        model.primeForTask()
        await model.toggleTalk()
        XCTAssertEqual(backend.primedModels, Array(repeating: model.draft.model, count: 3))
        await model.toggleTalk()
        model.draft.model = "another-model"
        model.primeForTask()
        model.startOfflineDemo(.popup)
        model.primeForTask()
        XCTAssertEqual(backend.primedModels.count, 3)
    }

    func testFailedVisionCheckKeepsRealControlOff() async {
        let backend = FakeBackend(grants: [.screen: true])
        backend.visionError = ProviderError.unauthorized
        let model = await connectedModel(backend)
        XCTAssertEqual(model.vision, .failed("The provider rejected the API key (401)."))
        XCTAssertTrue(backend.primedModels.isEmpty)

        await model.startRehearsal()
        XCTAssertTrue(backend.liveRequests.isEmpty)
    }

    func testChangingModelVoidsVisionCheck() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        XCTAssertEqual(model.vision, .passed)
        model.draft.model = "gpt-other-vision"
        XCTAssertEqual(model.vision, .unchecked)
    }

    func testExecuteSwitchStartsFreshSessionAndAsksForFirstInput() async {
        let backend = FakeBackend(grants: [.screen: true, .accessibility: true, .inputMonitoring: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        model.executeArmed = true
        await model.confirmExecute()
        await drainMain()

        XCTAssertTrue(model.execute)
        XCTAssertEqual(backend.liveRequests.map(\.execute), [false, true])
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertEqual(model.notice, AppModel.executeReadyNotice)

        await model.turnOffExecute()
        await drainMain()
        XCTAssertFalse(model.execute)
        XCTAssertEqual(backend.runs[1].shutdowns, 1)
    }

    func testStopWordsStopInsteadOfSubmitting() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        model.submitTask("Stop now.")
        await drainMain()
        XCTAssertTrue(backend.runs[0].submits.isEmpty)
        XCTAssertEqual(backend.runs[0].stops.count, 1)
        XCTAssertEqual(model.hud.phase, .stopped)
    }

    func testResumeReplansLastTaskOnlyAfterPause() async {
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        model.submitTask("Export this report as a PDF.")
        model.receive(LabEvent(.instruction, run: 1), generation: model.generation)
        XCTAssertFalse(model.canResume)

        model.receive(LabEvent(.stopped, run: 1, reason: .takeover), generation: model.generation)
        XCTAssertTrue(model.canResume)
        model.resume()
        await drainMain()
        XCTAssertEqual(backend.runs[0].submits, ["Export this report as a PDF.", "Export this report as a PDF."])
    }
}
