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
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let first = try draw(model, "1-ready")
        try draw(model, "2-typing", typing: "Click File in the menu bar.")
        try draw(model, "2b-typing-empty", typing: "")
        model.submitTask("Click File in the menu bar.")
        model.receive(LabEvent(.instruction, run: 1, note: "Click File in the menu bar."), generation: model.generation)
        try draw(model, "3-planning")
        model.receive(LabEvent(.finishedWithoutAction, run: 1, note: "No action was taken. The model replied: “Already open”"),
                      generation: model.generation)
        XCTAssertLessThanOrEqual(try draw(model, "4-no-action"), first, "no taller between tasks than at the start")
    }

    /// Every other state a real task passes through, with the longest fixed reasons.
    func testDrawsEachStateOfExecute() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        model.submitTask("Export this report as a PDF.")
        let states: [(String, LabEvent)] = [
            ("running", LabEvent(.instruction, run: 1, note: "Export this report as a PDF.")),
            ("checking", LabEvent(.command, run: 1, verb: "click")),
            ("blocked", LabEvent(.rejected, run: 1, reason: .ownWindow)),
            ("paused", LabEvent(.stopped, run: 1, reason: .takeoverClick)),
            ("failed", LabEvent(.failed, run: 2, reason: .listeningLost)),
            ("done", LabEvent(.finished, run: 3, note: "Saved Report.pdf.")),
            ("unverified", LabEvent(.finishedUnverified, run: 4, note: "Everything was sent, but the screen does not show whether it worked.")),
            ("asking", LabEvent(.asked, run: 5, note: "¿Cuál de los dos informes?")),
            ("stopped", LabEvent(.stopped, run: 6, reason: .cancelledByUser)),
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
        await model.toggleTalk()
        let key = try XCTUnwrap(backend.callbacks.last).onTalkKey
        key(.voice(.speaking))
        await drainMain()
        try draw(model, "execute-holding")
        key(.voice(.unheard))
        key(.voice(.listening))
        await drainMain()
        try draw(model, "execute-unheard")
    }

    func testAnAnswerIsAsTallAsItNeedsUpToALimit() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        model.submitTask("Summarize this")
        let empty = try draw(model, "answer-none")
        var heights: [CGFloat] = []
        for (run, count) in [1, 8, 60, 200].enumerated() {
            let text = (1...count).map { "\($0). 这一行说明 what changed in this part of the page, and why." }.joined(separator: "\n")
            model.receive(LabEvent(.answered, run: run + 1, note: text), generation: model.generation)
            heights.append(try draw(model, "answer-\(count)"))
        }
        XCTAssertGreaterThan(heights[0], empty)
        XCTAssertGreaterThan(heights[1], heights[0] + 100)
        XCTAssertGreaterThan(heights[2], heights[1])
        XCTAssertEqual(heights[3], heights[2], "the rest scrolls")
        XCTAssertLessThan(heights[3], empty + HUDLayout.answerHeight + 60)
    }

    func testReturnSendsAndEscapeClosesTheField() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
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

    func testDrawsRecordingBadgeWithoutChangingCapsuleWidth() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let off = try draw(model, "recording-off")
        model.toggleRecording()
        XCTAssertTrue(model.isRecording)
        let on = try draw(model, "recording-on")
        XCTAssertEqual(on, off, "REC pill fits on the existing mode row")
    }
}
