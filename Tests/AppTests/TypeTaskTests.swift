import AppKit
import XCTest
@testable import SkySteerApp

/// The capsule button and the menu item both call `typeTask`. No panel here reaches the screen.
@MainActor final class TypeTaskTests: XCTestCase {
    private var connects = 0

    private func makeController(_ model: AppModel) -> HUDPanelController {
        HUDPanelController(model: model, connect: { [unowned self] in connects += 1 }, makePanel: {
            FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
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
        let backend = FakeBackend(grants: [.screen: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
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
}

private final class FakePanel: HUDPanel {
    override func makeKeyAndOrderFront(_ sender: Any?) {}
    override func orderFrontRegardless() {}
    override func orderOut(_ sender: Any?) {}
}
