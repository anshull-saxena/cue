import AppKit
import LiveBrain
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// The capsule button and the menu item both call `typeTask`. No panel here reaches the screen.
@MainActor final class TypeTaskTests: XCTestCase {
    private var connects = 0

    private var panel: FakePanel!

    private func makeController(_ model: AppModel) -> HUDPanelController {
        HUDPanelController(model: model, connect: { [unowned self] in connects += 1 }, makePanel: { [unowned self] in
            panel = FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
            return panel
        })
    }

    func testOpensConnectWithoutASession() {
        let backend = FakeBackend()
        let controller = makeController(AppModel(backend: backend))
        controller.typeTask()
        XCTAssertEqual(connects, 1)
        XCTAssertFalse(controller.state.typing)
        XCTAssertTrue(backend.primedModels.isEmpty)
    }

    func testOpensTheFieldAndWarmsUpOnceWithoutSendingATask() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        let before = backend.primedModels.count

        controller.typeTask()
        controller.state.text = "Open No"
        controller.typeTask()
        await drainMain()
        XCTAssertTrue(controller.state.typing)
        XCTAssertEqual(controller.state.text, "Open No")
        XCTAssertEqual(backend.primedModels.count, before + 1)
        XCTAssertEqual(backend.runs[0].submits, [])
        XCTAssertEqual(connects, 0)
    }

    func testWritingDuringATaskPausesItAndSendingAddsToIt() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model), run = backend.runs[0]
        controller.typeTask()
        XCTAssertEqual(run.pauses, 0, "nothing runs yet")
        controller.cancelTyping()
        model.receive(LabEvent(.instruction, run: 1, note: "Write a letter"), generation: model.generation)
        controller.typeTask()
        XCTAssertEqual(run.pauses, 1)
        model.receive(LabEvent(.stopped, run: 1, reason: .typing), generation: model.generation)
        XCTAssertEqual(model.hud.phase, .paused)
        controller.cancelTyping()
        XCTAssertEqual(run.continues, 0, "closing the field does not take control back")
        XCTAssertTrue(model.canContinue)
        controller.typeTask()
        controller.state.text = "in Spanish"
        controller.submit()
        XCTAssertEqual(run.submits, ["in Spanish"])
        XCTAssertEqual([run.stops, run.continues], [0, 0])
    }

    func testEndingTheSessionDiscardsTheDraftAndReleasesTheKeyboard() async {
        for end in [{ $0.endSession() }, { $0.forgetKey() }, { $0.draft.key = "other-key" }] as [@MainActor (AppModel) -> Void] {
            let backend = FakeBackend(grants: .execute)
            let model = await connectedModel(backend)
            await model.startExecute()
            let controller = makeController(model)
            controller.typeTask()
            controller.state.text = "Reply to Sam"
            XCTAssertTrue(panel.hasKeyboard)

            end(model)
            XCTAssertEqual(controller.state.text, "")
            XCTAssertFalse(controller.state.typing)
            XCTAssertFalse(panel.hasKeyboard)
            XCTAssertFalse(panel.allowsKey)
            await drainMain()
            XCTAssertFalse(panel.shown, "no idle panel is left behind")
        }
    }

    func testTwoTasksInARowEachGiveTheKeyboardBack() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        XCTAssertEqual(model.notice, AppModel.readyNotice)
        for task in ["Click File", "Click Edit"] {
            controller.typeTask()
            controller.state.text = task
            controller.submit()
            XCTAssertFalse(controller.state.typing)
            XCTAssertFalse(panel.hasKeyboard)
            XCTAssertFalse(panel.allowsKey)
            XCTAssertTrue(panel.shown, "the capsule stays for Stop")
            XCTAssertNil(model.notice, "advice for the first task is gone")
        }
        XCTAssertEqual(backend.runs[0].submits, ["Click File", "Click Edit"])
    }

    /// Selected text can be copied with the keyboard, and the next task finds the keyboard back with the user's app.
    func testOnlyAnAnswerMayHaveTheKeyboardUntilTheNextTask() async {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let controller = makeController(model)
        let ends: [@MainActor () -> Void] = [{ model.receive(LabEvent(.instruction, run: 2), generation: model.generation) },
                                             { model.closeAnswer() }]
        for (run, end) in ends.enumerated() {
            XCTAssertFalse(panel.allowsKey)
            model.receive(LabEvent(.answered, run: run * 2 + 1, note: "One"), generation: model.generation)
            XCTAssertTrue(panel.allowsKey)
            XCTAssertFalse(panel.hasKeyboard, "an answer does not take it by itself")
            controller.typeTask()
            controller.cancelTyping()
            XCTAssertTrue(panel.allowsKey)
            panel.makeKeyAndOrderFront(nil)
            end()
            XCTAssertFalse(panel.hasKeyboard)
            XCTAssertTrue(panel.shown)
        }
        XCTAssertFalse(panel.allowsKey)
    }

    func testSendingATaskTakesTheAnswerAndItsKeyboardAwayAtOnce() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        await drainMain()
        let small = panel.frame.height
        model.receive(LabEvent(.answered, run: 1, note: String(repeating: "Line\n", count: 30)), generation: model.generation)
        await drainMain()
        XCTAssertGreaterThan(panel.frame.height, small + 100)
        panel.makeKeyAndOrderFront(nil)
        controller.typeTask()
        controller.state.text = "Open Notes"
        controller.submit()
        XCTAssertEqual(backend.runs[0].submits, ["Open Notes"])
        XCTAssertFalse(panel.hasKeyboard)
        XCTAssertFalse(panel.allowsKey, "a click on the capsule no longer takes it")
        XCTAssertNil(model.hud.answer)
        XCTAssertLessThan(panel.frame.height, small + 100, "nothing waits for a later turn of the main loop")
    }

    func testClosingTheFieldKeepsTheDraftAndSendsNothing() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        controller.typeTask()
        controller.state.text = "Reply to"
        controller.cancelTyping()
        XCTAssertFalse(panel.hasKeyboard)
        XCTAssertEqual(backend.runs[0].submits, [])
        controller.typeTask()
        XCTAssertEqual(controller.state.text, "Reply to")
    }

    func testSwitchingWindowsKeepsTheDraft() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        controller.typeTask()
        controller.state.text = "Open No"
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        await drainMain()
        XCTAssertTrue(controller.state.typing)
        XCTAssertEqual(controller.state.text, "Open No")
        XCTAssertTrue(panel.shown)
    }
}

final class FakePanel: HUDPanel {
    private(set) var hasKeyboard = false
    private(set) var shown = false
    private(set) var gaveKeyboardBackAt = 0.0

    override var isKeyWindow: Bool { hasKeyboard }
    override func makeKeyAndOrderFront(_ sender: Any?) { (hasKeyboard, shown) = (true, true) }
    override func orderFrontRegardless() { shown = true }
    override func orderOut(_ sender: Any?) {
        if hasKeyboard { gaveKeyboardBackAt = nowMs() }
        (hasKeyboard, shown) = (false, false)
    }
}
