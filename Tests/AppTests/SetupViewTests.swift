import Providers
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The one setup view in the states a new user meets.
@MainActor final class SetupViewTests: XCTestCase {
    private func draw(_ model: AppModel, _ name: String, height: CGFloat = 560) throws {
        let view = ConnectView(model: model, start: {})
        XCTAssertEqual(NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 480, height: height)).width, 480)
        for dark in [false, true] {
            try render(view, size: CGSize(width: 480, height: height), dark: dark, name: "setup-\(name)-\(dark ? "dark" : "light")")
        }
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

        let ready = await connectedModel(FakeBackend(grants: [.screen: true]))
        await ready.refreshPermissions()
        try draw(ready, "3b-ready-to-start")

        backend.grants[.screen] = true
        await model.refreshPermissions()
        await model.startRehearsal()
        try draw(model, "4-running")

        model.executeArmed = true
        await model.confirmExecute()
        try draw(model, "5-execute-needs-access", height: 700)
        try checkScrollsToTheEnd(model)
        XCTAssertFalse(backend.permissionCalls.contains { $0.0 == .microphone && $0.1 })
    }

    func testDrawsTheModelOptions() async throws {
        let backend = FakeBackend()
        let model = await connectedModel(backend)
        func draw(_ name: String) throws {
            for dark in [false, true] {
                let form = Form { ModelOptions(model: model) }.formStyle(.grouped)
                try render(form, size: CGSize(width: 480, height: 220), dark: dark, name: "model-\(name)-\(dark ? "dark" : "light")")
            }
        }
        try draw("1-standard")
        model.draft.executeSpeed = .quick
        try draw("2-quick")
        try self.draw(model, "6-quick-folded")
        backend.holdVision = true
        let check = Task { await model.verifyModel() }
        while backend.heldVisionChecks < 1 { await Task.yield() }
        try draw("3-checking")
        backend.releaseVision()
        await check.value
    }

    /// The longest setup in the smallest window: the last permission can be scrolled into view.
    private func checkScrollsToTheEnd(_ model: AppModel) throws {
        let host = NSHostingView(rootView: ConnectView(model: model, start: {}))
        // The list only lays out its rows in a window. This one is never shown.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 560), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        let scroll = try XCTUnwrap(find(host)), content = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(content.frame.height, scroll.contentView.bounds.height)
        XCTAssertLessThanOrEqual(scroll.convert(scroll.bounds, to: host).maxY, 560, "the list ends inside the window")
        content.scroll(CGPoint(x: 0, y: content.isFlipped ? content.frame.height : 0))
        XCTAssertEqual(content.isFlipped ? content.visibleRect.maxY : content.frame.height - content.visibleRect.minY,
                       content.frame.height, accuracy: 1)
        XCTAssertFalse(window.isVisible)
    }

    /// Screen Recording looks like the first thing to do, but Return still checks the model before and after it is allowed.
    func testReturnChecksTheModelWhateverIsAllowed() async throws {
        for allowed in [false, true] {
            let backend = FakeBackend(grants: [.screen: allowed])
            let model = AppModel(backend: backend)
            // With a key there, the password field does not take the keyboard.
            model.draft.key = "test-key"
            await model.refreshPermissions()
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 560), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ConnectView(model: model, start: { XCTFail("Return never starts a rehearsal") }))
            window.contentView?.layoutSubtreeIfNeeded()
            await drainMain()
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                       charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            XCTAssertTrue(window.performKeyEquivalent(with: enter), "allowed: \(allowed)")
            await drainMain()
            XCTAssertEqual(backend.visionCalls, 1, "allowed: \(allowed)")
            XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
            XCTAssertFalse(window.isVisible)
        }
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
