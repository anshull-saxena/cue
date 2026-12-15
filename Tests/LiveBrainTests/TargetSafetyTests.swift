import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// What Execute may assume about a target it cannot fully read, and where typed text may go.
@MainActor final class TargetSafetyTests: XCTestCase {
    private var desktop: FakeDesktop!
    private var sink: RecordingSink!
    private var gate: LiveGate!
    private var asked: [ConfirmRequest] = []
    private var onAsk: () -> Bool = { true }
    private var executor: Executor!
    private var turn = 1

    override func setUp() async throws {
        desktop = FakeDesktop()
        asked = []
        onAsk = { true }
        turn = 1
        use(RecordingSink())
    }

    private func use(_ sink: RecordingSink) {
        self.sink = sink
        gate = LiveGate()
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(makeFrame(id: 1)))
        executor.ask = { [unowned self] request in
            self.asked.append(request)
            return self.onAsk()
        }
    }

    @discardableResult
    private func perform(_ line: String, windows: [WindowStamp]? = nil) async throws -> Rejection? {
        let context = StepContext(run: gate.ticket, turn: turn, frame: makeFrame(id: 1), windows: windows ?? desktop.windowList)
        let outcome = await executor.perform(try Step(line: line), context)
        if case .refused(_, _, let reason, _) = outcome { return reason }
        return nil
    }

    private func field(_ name: String = "") -> LiveTarget { known(name, role: "AXTextField") }
    private func popup(layer: Int, pid: Int32 = 90) -> WindowStamp {
        WindowStamp(id: 70, pid: pid, bounds: CGRect(x: 60, y: 30, width: 90, height: 60), isOwn: pid == getpid(), layer: layer)
    }

    // MARK: Reading the target

    func testUnlabeledCanvasThatCanBeReadNeedsNoApproval() async throws {
        desktop.targets = [known("", role: "AXGroup")]
        let refused = try await perform("click 100 60")
        XCTAssertNil(refused)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testFailedAccessibilityQueryNeedsApproval() async throws {
        desktop.targets = [LiveTarget()]
        onAsk = { false }
        let refused = try await perform("click 100 60")
        XCTAssertEqual(refused, .declined)
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testRehearsalWithoutAccessibilityStillPreviews() async throws {
        use(RecordingSink(dryRun: true))
        desktop.targets = [LiveTarget(), LiveTarget()]
        desktop.focused = LiveTarget()
        let click = try await perform("click 100 60"), type = try await perform("type hello")
        XCTAssertNil(click)
        XCTAssertNil(type)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1), .text("hello")])
    }

    func testPopupAboveNormalWindowsThatOpenedSinceTheFrameIsRefused() async throws {
        let before = desktop.windowList
        desktop.windowList.insert(popup(layer: 8), at: 0)
        let refused = try await perform("click 100 60", windows: before)
        XCTAssertEqual(refused, .windowChanged)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testPopupTheModelAlreadySawCanBeClicked() async throws {
        desktop.windowList.insert(popup(layer: 101), at: 0)
        let refused = try await perform("click 100 60")
        XCTAssertNil(refused)
    }

    func testPanelOfABlockedAppIsRefusedAtAnyLayer() async throws {
        desktop.windowList.insert(popup(layer: 3), at: 0)
        desktop.bundles[90] = "com.1password.1password"
        let refused = try await perform("click 100 60")
        XCTAssertEqual(refused, .blockedApp)
    }

    func testOwnPanelAtEitherEndOfADragIsRefused() async throws {
        desktop.windowList.insert(popup(layer: 25, pid: getpid()), at: 0)
        let refused = try await perform("drag 10 10 100 60")
        XCTAssertEqual(refused, .ownWindow)
        XCTAssertTrue(asked.isEmpty)
    }

    // MARK: After approval

    func testApprovalPanelThatIsStillClosingDoesNotVoidTheApproval() async throws {
        let button = known("Delete")
        desktop.targets = Array(repeating: button, count: 6)
        onAsk = { [unowned self] in
            let panel = self.popup(layer: 8, pid: getpid())
            self.desktop.windowList.insert(panel, at: 0)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 60_000_000)
                self.desktop.windowList.removeAll { $0 == panel }
            }
            return true
        }
        let refused = try await perform("click 100 60")
        XCTAssertNil(refused)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testDropPointIsCheckedAgainAfterApproval() async throws {
        let item = known("", role: "AXCell"), folder = known("", role: "AXCell")
        desktop.targets = [item, folder, item, folder]
        onAsk = { [unowned self] in
            self.desktop.windowList.insert(WindowStamp(id: 71, pid: 90, bounds: CGRect(x: 140, y: 80, width: 40, height: 30),
                                                       isOwn: false, layer: 8), at: 0)
            return true
        }
        let refused = try await perform("drag 10 10 150 90")
        XCTAssertEqual(refused, .windowChanged)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testSpeechDuringApprovalVoidsALateYes() async throws {
        desktop.targets = [known("Send")]
        onAsk = { [unowned self] in self.gate.advance(held: true); return true }
        let refused = try await perform("click 100 60")
        XCTAssertEqual(refused, .superseded)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testOldRunCannotClearTheApprovalOfANewerOne() {
        let old = gate.advance(), new = gate.advance()
        gate.setConfirming(true, run: new)
        gate.setConfirming(false, run: old)
        XCTAssertTrue(gate.isConfirming)
        XCTAssertThrowsError(try gate.post(.text("x"), run: new, sink: sink))
    }

    // MARK: Typing after a click

    func testTypingWaitsForTheClickedFieldToTakeFocus() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        try await perform("click 100 60")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.desktop.focused = clicked
        }
        let refused = try await perform("type hello")
        XCTAssertNil(refused)
        XCTAssertTrue(asked.isEmpty, "the fast path needs no approval")
        XCTAssertEqual(sink.actions.last, .text("hello"))
    }

    func testTypingIsRefusedWhenAnotherFieldKeepsFocus() async throws {
        desktop.targets = [field()]
        try await perform("click 100 60")
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .focusChanged)
        XCTAssertEqual(sink.actions.count, 1)
        // After another look it is the user's call, not an endless refusal.
        turn = 2
        onAsk = { false }
        let second = try await perform("type hello")
        XCTAssertEqual(second, .declined)
        XCTAssertEqual(asked.count, 1)
    }

    func testTypingIsRefusedWhenAnotherAppHasTheKeyboard() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        desktop.focused = clicked
        try await perform("click 100 60")
        desktop.front = (77, "com.example.other")
        desktop.focused = known("", role: "AXTextField", pid: 77)
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .focusChanged)
    }

    func testButtonThatOpensAFieldAllowsTypingOnlyWhenFocusMoved() async throws {
        desktop.targets = [known("Search")]
        try await perform("click 100 60")
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .focusChanged, "the old field still has the keyboard")

        desktop.targets = [known("Search")]
        try await perform("click 100 60")
        desktop.focused = field()
        let moved = try await perform("type hello")
        XCTAssertNil(moved)
    }

    func testUnreadableClickNeverProvesWhereTextGoes() async throws {
        desktop.targets = [LiveTarget(), LiveTarget()]
        try await perform("click 100 60")
        XCTAssertEqual(asked.count, 1)
        onAsk = { false }
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .declined)
        XCTAssertEqual(asked.count, 2)
    }

    func testSelectAllKeepsTheFieldAndTabLeavesIt() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        desktop.focused = clicked
        try await perform("click 100 60")
        try await perform("key cmd+a")
        try await perform("type one")
        try await perform("key tab")
        desktop.focused = field()
        let refused = try await perform("type two")
        XCTAssertNil(refused)
        XCTAssertEqual(sink.actions.suffix(2), [.key(KeyChord("tab")!), .text("two")])
    }

    func testTypingStopsWhenFocusMovesPartWay() async throws {
        let other = field()
        desktop.onFocus = { [unowned self] in if !self.sink.actions.isEmpty { self.desktop.focused = other } }
        let refused = try await perform("type abcdefghijklmnop")
        XCTAssertEqual(refused, .focusChanged)
        XCTAssertEqual(sink.actions, [.text("abcdefgh")])
    }

    func testInterruptedTypingReportsWhatIsAlreadyInTheField() async throws {
        executor.checkUser = { [unowned self] in
            if self.sink.actions.count == 1 { throw Refusal(code: "speaking", message: "the user started speaking", reason: .superseded) }
        }
        let context = StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1), windows: desktop.windowList)
        let part = await executor.perform(try Step(line: "type abcdefghijkl"), context)
        XCTAssertTrue(part.forModel.contains("first 8 of 12 characters"))

        use(RecordingSink())
        executor.checkUser = { [unowned self] in
            if self.sink.actions.count == 1 { throw Refusal(code: "speaking", message: "the user started speaking", reason: .superseded) }
        }
        let whole = await executor.perform(try Step(line: "type ALPHA-42"), StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1),
                                                                                       windows: desktop.windowList))
        XCTAssertEqual(whole.forModel, "ok")
    }

    func testElementsWithEqualHashesAreStillDifferent() {
        final class SameHash: NSObject {
            override var hash: Int { 7 }
            override func isEqual(_ object: Any?) -> Bool { self === object as AnyObject? }
        }
        let a = ElementRef(pid: 1, role: "AXTextField", object: SameHash()), b = ElementRef(pid: 1, role: "AXTextField", object: SameHash())
        XCTAssertEqual(a.hashValue, b.hashValue)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, a)
    }
}
