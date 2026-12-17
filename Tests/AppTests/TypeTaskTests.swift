import AppKit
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

    /// Steps aside for the model's pointer, stays put while the user types into it, and starts the next session at the top.
    func testCapsuleMovesAsideUntilTheSessionEnds() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        XCTAssertTrue(model.capsule === controller)
        let top = panel.frame
        controller.moveAside()
        XCTAssertTrue(controller.atBottom)
        XCTAssertLessThan(panel.frame.minY, top.minY)
        controller.moveAside()
        XCTAssertEqual(panel.frame.minY, top.minY)
        controller.moveAside()
        controller.typeTask()
        XCTAssertNil(controller.windowID, "the user is typing into it")
        model.endSession()
        XCTAssertFalse(controller.atBottom)
        XCTAssertEqual(panel.frame.minY, top.minY)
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
        XCTAssertEqual(backend.runs[0].connects, 1)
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
            XCTAssertTrue(panel.shown, "the capsule stays, to start again")
        }
    }

    func testTwoTasksInARowEachGiveTheKeyboardBack() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let controller = makeController(model)
        for task in ["Click File", "Click Edit"] {
            controller.typeTask()
            controller.state.text = task
            controller.submit()
            XCTAssertFalse(controller.state.typing)
            XCTAssertFalse(panel.hasKeyboard)
            XCTAssertFalse(panel.allowsKey)
            XCTAssertTrue(panel.shown, "the capsule stays for Stop")
        }
        XCTAssertEqual(backend.runs[0].submits, ["Click File", "Click Edit"])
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

    override var isKeyWindow: Bool { hasKeyboard }
    override func makeKeyAndOrderFront(_ sender: Any?) { (hasKeyboard, shown) = (true, true) }
    override func orderFrontRegardless() { shown = true }
    override func orderOut(_ sender: Any?) { (hasKeyboard, shown) = (false, false) }
}
