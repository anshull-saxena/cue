import SkySteerCore
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The capsule in the states of a typed session, drawn in memory.
@MainActor final class CapsuleViewTests: XCTestCase {
    @discardableResult
    private func draw(_ model: AppModel, _ name: String, typing: String? = nil) throws -> CGFloat {
        let hud = HUDController()
        hud.typing = typing != nil
        hud.text = typing ?? ""
        let size = try render(HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {}), name: "capsule-\(name)")
        XCTAssertEqual(size.width, HUDLayout.width, name)
        return size.height
    }

    func testDrawsATypedSession() async throws {
        let backend = FakeBackend(grants: [.screen: true, .accessibility: true, .inputMonitoring: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        let first = try draw(model, "1-ready")
        try draw(model, "2-typing", typing: "Click File in the menu bar.")
        model.submitTask("Click File in the menu bar.")
        model.receive(LabEvent(.instruction, run: 1, note: "Click File in the menu bar."), generation: model.generation)
        try draw(model, "3-planning")
        model.receive(LabEvent(.dryRun, run: 1, verb: "click", note: "Would click."), generation: model.generation)
        model.receive(LabEvent(.finished, run: 1), generation: model.generation)
        XCTAssertLessThanOrEqual(try draw(model, "4-preview"), first, "no taller between tasks than at the start")
        model.executeArmed = true
        try draw(model, "5-execute-question")
        await model.confirmExecute()
        try draw(model, "6-execute")
    }

    func testReturnSendsAndEscapeClosesTheField() async throws {
        let model = await connectedModel(FakeBackend(grants: [.screen: true]))
        await model.startRehearsal()
        let hud = HUDController()
        hud.typing = true
        hud.text = "Click File"
        var sent = 0, cancelled = 0
        let field = try focusedEditor(of: HUDView(model: model, hud: hud, type: {}, submit: { sent += 1 }, cancel: { cancelled += 1 }))
        field.editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual([sent, cancelled], [0, 1])
        field.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual([sent, cancelled], [1, 1])
    }
}
