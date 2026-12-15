import Providers
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The one setup view in the states a new user meets.
@MainActor final class SetupViewTests: XCTestCase {
    private func draw(_ model: AppModel, _ name: String, height: CGFloat = 560) throws {
        let view = ConnectView(model: model, start: {})
        XCTAssertEqual(NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 480, height: height)).width, 480)
        try render(view, size: CGSize(width: 480, height: height), name: "setup-\(name)")
    }

    func testDrawsEachStep() async throws {
        let backend = FakeBackend()
        try draw(AppModel(backend: backend), "1-first-launch")

        backend.visionError = ProviderError.unauthorized
        try draw(await connectedModel(backend), "2-wrong-key")

        backend.visionError = nil
        let model = await connectedModel(backend)
        await model.startRehearsal()
        try draw(model, "3-screen-refused")

        backend.grants[.screen] = true
        await model.refreshPermissions()
        await model.startRehearsal()
        try draw(model, "4-running")

        model.executeArmed = true
        await model.confirmExecute()
        try draw(model, "5-execute-needs-access", height: 700)
        XCTAssertFalse(backend.permissionCalls.contains { $0.0 == .microphone && $0.1 })
    }

    /// Drawing setup looks at permissions and never asks, checks or sends.
    func testOpeningSetupAsksForNothing() async throws {
        let backend = FakeBackend()
        try draw(AppModel(backend: backend), "opened")
        await drainMain()
        XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
        XCTAssertEqual(backend.visionCalls, 0)
        XCTAssertTrue(backend.primedModels.isEmpty)
    }

    func testTheKeyFieldIsReadyForPaste() throws {
        let setup = try focusedEditor(of: ConnectView(model: AppModel(backend: FakeBackend()), start: {}))
        XCTAssertTrue(setup.editor.delegate is NSSecureTextField)
        XCTAssertEqual(setup.window.contentLayoutRect.size, CGSize(width: 480, height: 560))
    }
}
