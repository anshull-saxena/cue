import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// How long the brain waits for a new look after a turn: long enough to see what its input did, never twice.
@MainActor final class PacingTests: XCTestCase {
    private let options = LiveOptions()
    private var interval: Double { 1000 / options.fps }

    func testInputGetsItsSettleTimeAndAWaitAddsNone() {
        func look(_ input: Double?, _ wait: Double?) -> Double? { Pacing(input: input, wait: wait).lookAt(settle: 120, interval: 100) }
        XCTAssertNil(look(nil, nil))
        XCTAssertEqual(look(1000, nil), 1120)
        XCTAssertEqual(look(nil, 1000), 900, "the wait itself watched the screen")
        XCTAssertEqual(look(1000, 1030), 1120, "a short wait does not cut the settle time of the click before it")
        XCTAssertEqual(look(1000, 1500), 1400, "a long wait already covered it")
        XCTAssertEqual(look(1500, 1000), 1620)
    }

    // MARK: Through the brain

    /// A screen that is checked every 100 ms, like the real capture, unless the test stalls it.
    private final class Screen: LiveFrameSource, @unchecked Sendable {
        private let lock = NSLock(), start = nowMs()
        private var frame = makeFrame(id: 1, signature: Screen.calm), stalled: Double?
        static let calm = [UInt8](repeating: 100, count: 2560)
        static let changed = [UInt8](repeating: 200, count: 40) + calm.dropFirst(40)
        var latest: LiveFrame? { lock.withLock { frame } }
        var checkedAt: Double { lock.withLock { stalled ?? tick } }
        private var tick: Double { start + ((nowMs() - start) / 100).rounded(.down) * 100 }
        func show(_ id: Int, changed: Bool = true) {
            lock.withLock { (frame, stalled) = (makeFrame(id: id, signature: changed ? Self.changed : Self.calm), nil) }
        }
        func stall() { lock.withLock { stalled = tick } }
    }

    private struct Request { let at: Double, frame: Int, checked: Double }

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Request] = []
        func add(_ request: Request) -> Int { lock.withLock { list.append(request); return list.count } }
        var all: [Request] { lock.withLock { list } }
    }

    private final class Times: InputSink, @unchecked Sendable {
        let isDryRun = false
        private let lock = NSLock()
        private var list: [Double] = []
        var all: [Double] { lock.withLock { list } }
        func perform(_ action: InputAction) throws { lock.withLock { list.append(nowMs()) } }
    }

    private let screen = Screen(), requests = Requests(), sink = Times(), events = Collector()

    private func start(_ replies: [[String]]) -> LiveBrain {
        let (screen, requests, events) = (screen, requests, events)
        let brain = LiveBrain(options: options, key: "k", frames: screen, desktop: FakeDesktop(), sink: sink, log: nil,
                              confirm: { _ in false }, onEvent: { events.add($0) }, reader: { _, _, first, line in
            let call = requests.add(Request(at: nowMs(), frame: screen.latest!.id, checked: screen.checkedAt))
            first()
            for text in call <= replies.count ? replies[call - 1] : ["done"] { line(text) }
        })
        brain.start()
        brain.submit("Close the warning")
        return brain
    }

    private func finish(_ brain: LiveBrain, line: UInt = #line) async {
        let ok = await waitUntil { self.events.kinds().contains(.finished) && !brain.isTaskOpen }
        XCTAssertTrue(ok, line: line)
    }

    func testAWaitThatRanOutAsksAtOnce() async {
        await finish(start([["wait 300"], ["done"]]))
        let gap = requests.all[1].at - requests.all[0].at
        XCTAssertGreaterThanOrEqual(gap, 300)
        // Settling again from the end of the wait took 420 ms at the very least.
        XCTAssertLessThan(gap, 400)
    }

    func testAWaitEndedByAChangeAsksAtOnceWithTheChangedScreen() async {
        let brain = start([["wait 5000", "click 100 60"], ["done"]])
        _ = await waitUntil { self.events.kinds().contains(.command) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let changed = nowMs()
        screen.show(2)
        await finish(brain)
        XCTAssertEqual(requests.all[1].frame, 2)
        XCTAssertLessThan(requests.all[1].at - changed, 100)
        XCTAssertTrue(sink.all.isEmpty, "the click planned before the change is dropped")
    }

    func testAShortWaitAfterAClickNeverShowsTheScreenFromBeforeIt() async {
        await finish(start([["click 100 60", "wait 10"], ["done"]]))
        XCTAssertGreaterThanOrEqual(requests.all[1].checked, sink.all[0] + options.settle)
    }

    func testAClickAloneStillGetsItsSettleTime() async {
        await finish(start([["click 100 60"], ["done"]]))
        XCTAssertGreaterThanOrEqual(requests.all[1].checked, sink.all[0] + options.settle)
    }

    func testAnOutdatedScreenAfterAWaitIsNotUsed() async {
        let brain = start([["wait 300"], ["done"]])
        _ = await waitUntil { self.events.kinds().contains(.command) }
        screen.stall()
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(requests.all.count, 1, "nothing has confirmed the old picture since the wait")
        screen.show(2, changed: false)
        await finish(brain)
        XCTAssertEqual(requests.all[1].frame, 2)
    }

    func testTakeoverDuringAWaitAsksNothingMore() async {
        let brain = start([["wait 300", "click 100 60"], ["click 100 60"]])
        _ = await waitUntil { self.events.kinds().contains(.command) }
        brain.stopTask(.takeover)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(requests.all.count, 1)
        XCTAssertTrue(sink.all.isEmpty)
        XCTAssertEqual(events.events.last?.reason, .takeover)
    }
}
