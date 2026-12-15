import CoreGraphics
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

final class HUDStateTests: XCTestCase {
    func testNormalRunWalksThroughStates() {
        var hud = HUDState()
        XCTAssertEqual(hud.title, "Ready")
        hud.apply(LabEvent(.speechStarted, run: 1))
        XCTAssertEqual(hud.phase, .listening)
        hud.apply(LabEvent(.instruction, run: 1, note: "Open the File menu"))
        XCTAssertEqual(hud.phase, .planning)
        XCTAssertTrue(hud.isActive)
        hud.apply(LabEvent(.request, run: 1, turn: 1))
        XCTAssertEqual(hud.phase, .planning)
        hud.apply(LabEvent(.command, run: 1, turn: 1, verb: "click"))
        XCTAssertEqual(hud.phase, .checking)
        hud.apply(LabEvent(.confirmAsked, run: 1, turn: 1))
        XCTAssertEqual(hud.title, "Needs Approval")
        hud.apply(LabEvent(.confirmed, run: 1, turn: 1))
        XCTAssertEqual(hud.phase, .checking)
        hud.apply(LabEvent(.posted, run: 1, turn: 1, verb: "click"))
        XCTAssertEqual(hud.phase, .planning)
        hud.apply(LabEvent(.finished, run: 1, note: "The File menu is open."))
        XCTAssertEqual(hud.phase, .done)
        XCTAssertEqual(hud.detail, "The File menu is open.")
        XCTAssertFalse(hud.isActive)
    }

    func testStaleRejectionShowsBlockedAndRelooks() {
        var hud = HUDState()
        hud.apply(LabEvent(.command, run: 1, turn: 1, verb: "click"))
        hud.apply(LabEvent(.rejected, run: 1, turn: 1, reason: .staleTarget))
        XCTAssertEqual(hud.title, "Blocked · Re-looking")
        XCTAssertTrue(hud.isActive)
        hud.apply(LabEvent(.request, run: 1, turn: 2))
        XCTAssertEqual(hud.phase, .planning)
    }

    func testTakeoverStaysPausedUntilNewRun() {
        var hud = HUDState()
        hud.apply(LabEvent(.command, run: 3, turn: 1, verb: "click"))
        hud.apply(LabEvent(.stopped, run: 3, reason: .takeover))
        XCTAssertEqual(hud.title, "Paused · You're Driving")
        XCTAssertTrue(hud.isResumable)
        XCTAssertFalse(hud.isActive)

        // Late events from the same run never resume it.
        hud.apply(LabEvent(.request, run: 3, turn: 2))
        hud.apply(LabEvent(.command, run: 3, turn: 2, verb: "click"))
        hud.voice(listening: true)
        XCTAssertEqual(hud.phase, .paused)

        hud.apply(LabEvent(.instruction, run: 4, note: "Try again"))
        XCTAssertEqual(hud.phase, .planning)
    }

    func testOlderRunEventsAreIgnored() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 5))
        hud.apply(LabEvent(.failed, run: 4, reason: .modelFailed))
        XCTAssertEqual(hud.phase, .planning)
        XCTAssertEqual(hud.run, 5)
    }

    func testFailedRequestNamesItsKind() {
        var hud = HUDState()
        hud.apply(LabEvent(.failed, run: 1, reason: .modelFailed, note: ProviderError.unauthorized.hint))
        XCTAssertEqual(hud.detail, "The provider rejected the API key (401). Check the key in Settings.")
        hud.apply(LabEvent(.failed, run: 2, reason: .modelFailed))
        XCTAssertEqual(hud.detail, Rejection.modelFailed.userText)
    }

    func testSupersededStopIsSilent() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 2))
        hud.apply(LabEvent(.stopped, run: 2, reason: .superseded))
        XCTAssertEqual(hud.phase, .planning)
    }

    func testStopReasonsAreStatedNotShownAsSuccess() {
        var hud = HUDState()
        hud.apply(LabEvent(.failed, run: 1, reason: .maxTurns))
        XCTAssertEqual(hud.phase, .failed)
        XCTAssertEqual(hud.detail, Rejection.maxTurns.userText)

        hud.apply(LabEvent(.stopped, run: 2, reason: .listeningLost))
        XCTAssertEqual(hud.phase, .failed)

        hud.apply(LabEvent(.stopped, run: 3, reason: .cancelled))
        XCTAssertEqual(hud.phase, .stopped)
        XCTAssertTrue(hud.isResumable)
    }

    func testRehearsalAndTakeoverRejection() {
        var hud = HUDState()
        hud.apply(LabEvent(.dryRun, run: 1, turn: 1, verb: "click"))
        XCTAssertEqual(hud.title, "Preview")
        XCTAssertTrue(hud.detail?.hasPrefix("Would click.") == true)
        hud.apply(LabEvent(.rejected, run: 1, turn: 1, reason: .takeover))
        XCTAssertEqual(hud.phase, .paused)
    }

    func testAPreviewIsNeverShownAsDone() {
        var hud = HUDState()
        hud.apply(LabEvent(.dryRun, run: 1, turn: 1, verb: "type", note: "Would type 5 characters."))
        let detail = hud.detail
        XCTAssertFalse(hud.isActive)
        // Talk goes on listening between the preview and the end of the run.
        hud.voice(listening: true)
        hud.apply(LabEvent(.finished, run: 1, note: "Would type 5 characters."))
        XCTAssertEqual(hud.phase, .preview)
        XCTAssertEqual(hud.detail, detail)
        XCTAssertFalse(hud.isResumable)
        hud.apply(LabEvent(.instruction, run: 2, note: "Open Notes"))
        hud.apply(LabEvent(.finished, run: 2, note: "Already open"))
        XCTAssertEqual(hud.phase, .done)
    }

    func testVoiceListeningOnlyWhileIdleOrPlanning() {
        var hud = HUDState()
        hud.voice(listening: true)
        XCTAssertEqual(hud.phase, .listening)
        hud.voice(listening: false)
        XCTAssertEqual(hud.phase, .ready)
        hud.apply(LabEvent(.confirmAsked, run: 1))
        hud.voice(listening: true)
        XCTAssertEqual(hud.phase, .needsApproval)
    }

    func testEveryRejectionHasEnglishText() {
        let all: [Rejection] = [.staleTarget, .windowChanged, .focusChanged, .streamStalled, .displayChanged,
                                .outOfBounds, .ownWindow, .secureField, .blockedApp, .blockedKey, .declined, .invalid,
                                .superseded, .inputFailed, .partialInput, .unknownTarget, .unavailable, .modelFailed,
                                .maxTurns, .noProgress, .timeout, .cancelled, .takeover, .listeningLost]
        for reason in all { XCTAssertFalse(reason.userText.isEmpty) }
    }
}

final class HUDLayoutTests: XCTestCase {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)

    func testPinnedToTopAndCentered() {
        let frame = HUDLayout.frame(for: CGSize(width: 380, height: 60), in: visible)
        XCTAssertEqual(frame.maxY, visible.maxY - HUDLayout.margin)
        XCTAssertEqual(frame.midX, visible.midX, accuracy: 1)
    }

    func testGrowingKeepsTopEdgeAndStaysOnScreen() {
        let small = HUDLayout.frame(for: CGSize(width: 380, height: 60), in: visible)
        let tall = HUDLayout.frame(for: CGSize(width: 380, height: 5000), in: visible)
        XCTAssertEqual(small.maxY, tall.maxY)
        XCTAssertTrue(visible.contains(tall))
        XCTAssertEqual(tall.height, visible.height - 2 * HUDLayout.margin)
    }

    func testNeverZeroSized() {
        for size in [CGSize.zero, CGSize(width: -10, height: -10), CGSize(width: CGFloat.nan, height: .infinity)] {
            let frame = HUDLayout.frame(for: size, in: visible)
            XCTAssertGreaterThanOrEqual(frame.width, HUDLayout.minSize.width)
            XCTAssertGreaterThanOrEqual(frame.height, HUDLayout.minSize.height)
            XCTAssertTrue(visible.contains(frame))
        }
    }

    func testOffsetScreen() {
        let second = CGRect(x: -1200, y: 200, width: 1200, height: 700)
        let frame = HUDLayout.frame(for: CGSize(width: 380, height: 80), in: second)
        XCTAssertTrue(second.contains(frame))
        XCTAssertEqual(frame.maxY, second.maxY - HUDLayout.margin)
    }
}

final class ProviderDraftTests: XCTestCase {
    func testPastedKeyWinsOverEnvironment() throws {
        var draft = ProviderDraft()
        draft.key = "  pasted  "
        let config = try draft.config(environment: ["OPENAI_API_KEY": "from-env"]).get()
        XCTAssertEqual(config.apiKey, "pasted")
        XCTAssertEqual(config.destinationHost, ProviderDraft.host)
        XCTAssertEqual(config.model, ProviderDraft.defaultModel)
    }

    func testEnvironmentKeyIsUsedWhenNothingPasted() throws {
        let config = try ProviderDraft().config(environment: ["OPENAI_API_KEY": "from-env"]).get()
        XCTAssertEqual(config.apiKey, "from-env")
    }

    func testOtherProvidersKeysAreNeverBorrowed() {
        let draft = ProviderDraft()
        XCTAssertTrue(draft.config(environment: ["ANTHROPIC_API_KEY": "x", "OPENAI_API_KEY": "  "])
                      == .failure(.missingKey))
    }

    func testModelIsRequired() {
        var draft = ProviderDraft()
        draft.key = "k"
        draft.model = " "
        XCTAssertTrue(draft.config(environment: [:]) == .failure(.missingModel))
    }

    func testGhostMarksCoverPointerActions() {
        XCTAssertEqual(GhostMark(.click(CGPoint(x: 5, y: 6), count: 2))?.verb, "double-click")
        XCTAssertEqual(GhostMark(.rightClick(CGPoint(x: 1, y: 1)))?.point, CGPoint(x: 1, y: 1))
        XCTAssertNil(GhostMark(.text("hello"))?.point)
    }

    func testGhostSinkSendsNothingAndReportsPoint() throws {
        let box = MarkBox()
        let sink = GhostSink { box.mark = $0 }
        XCTAssertTrue(sink.isDryRun)
        try sink.perform(.click(CGPoint(x: 42, y: 24), count: 1))
        XCTAssertEqual(box.mark?.point, CGPoint(x: 42, y: 24))
    }
}

final class MarkBox: @unchecked Sendable {
    var mark: GhostMark?
}

extension Result where Success == ProviderConfig, Failure == SetupProblem {
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.failure(a), .failure(b)): return a == b
        default: return false
        }
    }
}
