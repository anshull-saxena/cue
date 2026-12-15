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
        let view = HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {})
        // The panel rarely has the keyboard, so it is drawn the way a window without it looks.
        let size = try render(view.environment(\.controlActiveState, .inactive), name: "capsule-\(name)-light")
        try render(view.environment(\.controlActiveState, .inactive), dark: true, name: "capsule-\(name)-dark")
        XCTAssertEqual(size.width, HUDLayout.width, name)
        return size.height
    }

    func testDrawsATypedSession() async throws {
        let backend = FakeBackend(grants: [.screen: true, .accessibility: true, .inputMonitoring: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        let first = try draw(model, "1-ready")
        try draw(model, "2-typing", typing: "Click File in the menu bar.")
        try draw(model, "2b-typing-empty", typing: "")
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

    /// Every other state a real task passes through, with the longest fixed reasons.
    func testDrawsEachStateOfExecute() async throws {
        let backend = FakeBackend(grants: [.screen: true, .accessibility: true, .inputMonitoring: true, .microphone: true])
        let model = await connectedModel(backend)
        await model.startRehearsal()
        model.executeArmed = true
        await model.confirmExecute()
        model.submitTask("Export this report as a PDF.")
        let states: [(String, LabEvent)] = [
            ("running", LabEvent(.instruction, run: 1, note: "Export this report as a PDF.")),
            ("checking", LabEvent(.command, run: 1, verb: "click")),
            ("blocked", LabEvent(.rejected, run: 1, reason: .ownWindow)),
            ("approval", LabEvent(.confirmAsked, run: 1)),
            ("paused", LabEvent(.stopped, run: 1, reason: .takeover)),
            ("failed", LabEvent(.failed, run: 2, reason: .listeningLost)),
            ("done", LabEvent(.finished, run: 3, note: "Saved Report.pdf.")),
        ]
        for (name, event) in states {
            model.receive(event, generation: model.generation)
            try draw(model, "execute-\(name)")
        }
        await model.toggleTalk()
        backend.runs.last?.statuses.last?(.listening)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .listening)
        try draw(model, "execute-listening")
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
