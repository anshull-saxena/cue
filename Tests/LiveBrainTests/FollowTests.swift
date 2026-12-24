import CoreGraphics
import CueCore
import Providers
import XCTest
@testable import LiveBrain

/// `click_each`: one thing after the other without a request for each.
@MainActor final class FollowTests: XCTestCase {
    /// Targets shown one at a time on an 8 x 8 grid, like the Speed Grid of Desktop CUA Arena, which is not published: the
    /// order comes from the same generator and seed. Draws real pixels, and hands them out like a screen capture does.
    final class Grid: LiveFrameSource, InputSink, @unchecked Sendable {
        static let size = 8
        private let lock = NSLock()
        let width: Int, height: Int, count: Int, interval: Double, delay: Double
        private(set) var cells: [Int] = []
        private var hitAt: [Double] = [], missed = 0, sent: LiveFrame?, shown = 0, clicked = 0
        /// What to draw besides, by how many were hit.
        var extra: (Int) -> [CGRect] = { _ in [] }
        var stopsAfter = Int.max, keepsOld = false
        init(width: Int = 640, height: Int = 400, count: Int = 10, interval: Double = 17, delay: Double = 12, seed: Int = 3141) {
            (self.width, self.height, self.count, self.interval, self.delay) = (width, height, count, interval, delay)
            var state = seed
            while cells.count < count + 1 {
                state = (1_664_525 * state + 1_013_904_223) % 4_294_967_296
                let cell = state * Self.size * Self.size / 4_294_967_296
                if cells.last != cell { cells.append(cell) }
            }
            sent = draw(0)
        }
        var hits: [Double] { lock.withLock { hitAt } }
        var misses: Int { lock.withLock { missed } }
        func rect(_ cell: Int) -> CGRect {
            let side = height / 10, left = (width - side * 8) / 2, top = height / 10
            return CGRect(x: left + cell % 8 * side + 3, y: top + cell / 8 * side + 3, width: side - 6, height: side - 6)
        }
        private func draw(_ index: Int) -> LiveFrame {
            var pixels = [UInt8](repeating: 245, count: width * height * 4)
            func paint(_ rect: CGRect, _ color: (UInt8, UInt8, UInt8)) {
                for y in Int(rect.minY)..<Int(rect.maxY) { for x in Int(rect.minX)..<Int(rect.maxX) {
                    let at = (y * width + x) * 4
                    (pixels[at], pixels[at + 1], pixels[at + 2]) = color
                } }
            }
            for cell in 0..<64 { paint(rect(cell), (225, 220, 215)) }
            if index < min(count, stopsAfter) { paint(rect(cells[index]), (235, 99, 37)) }
            if keepsOld, index > 0 { paint(rect(cells[index - 1]), (235, 99, 37)) }
            extra(index).forEach { paint($0, (235, 99, 37)) }
            let signature = pixels.withUnsafeBufferPointer { Signature.of(bgra: $0.baseAddress!, width: width, height: height, stride: width * 4) }
            return LiveFrame(id: index + 1, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                             geometry: LiveGeometry(display: CGRect(x: 0, y: 0, width: width, height: height), pixels: CGSize(width: width, height: height)),
                             capturedAt: nowMs(), signature: signature, pixels: pixels, width: width, height: height)
        }
        var checkedAt: Double { nowMs() }
        var latest: LiveFrame? { lock.withLock { sent } }
        func perform(_ action: InputAction) throws {
            guard case .click(let point, _) = action else { return }
            let next: Int? = lock.withLock {
                guard clicked < count, rect(cells[clicked]).contains(point) else { missed += 1; return nil }
                clicked += 1
                hitAt.append(nowMs())
                return clicked
            }
            guard let next else { return }
            // The page draws with the next refresh of the screen, and the capture takes a moment more.
            let due = (nowMs() / interval).rounded(.up) * interval + interval + delay
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + (due - nowMs()) / 1000) { [self] in
                let frame = draw(next)
                lock.withLock { sent = frame }
            }
        }
    }

    private func context(_ grid: Grid, _ desktop: FakeDesktop) -> StepContext {
        StepContext(run: 0, turn: 1, frame: grid.latest!, windows: desktop.windowList, front: 42, focus: nil)
    }
    private func desktop(_ grid: Grid) -> FakeDesktop {
        let desktop = FakeDesktop(), all = CGRect(x: 0, y: 0, width: grid.width, height: grid.height)
        desktop.displayRect = all
        desktop.windowList = [WindowStamp(id: 1, pid: 42, bounds: all, isOwn: false)]
        return desktop
    }
    private func follow(_ grid: Grid, _ desktop: FakeDesktop, times: Int = 10, gate: LiveGate = LiveGate()) async -> (Outcome, Executor) {
        let executor = Executor(sink: grid, gate: gate, desktop: desktop, frames: grid), first = grid.rect(grid.cells[0])
        let step = Step(name: "click_each", command: .clickEach(x: first.midX, y: first.midY, times: times))
        return (await executor.perform(step, context(grid, desktop)), executor)
    }

    func testEveryTargetIsHitOnce() async {
        let grid = Grid(), (outcome, executor) = await follow(grid, desktop(grid))
        XCTAssertTrue(outcome.ran)
        XCTAssertEqual(grid.hits.count, 10)
        XCTAssertEqual(grid.misses, 0)
        XCTAssertEqual(executor.remark, "clicked 10 of 10")
    }

    func testItEndsWhenNothingLikeItComes() async {
        let grid = Grid()
        grid.stopsAfter = 4
        let (outcome, executor) = await follow(grid, desktop(grid))
        XCTAssertTrue(outcome.ran)
        XCTAssertEqual(grid.hits.count, 4)
        XCTAssertEqual(grid.misses, 0)
        XCTAssertEqual(executor.remark?.hasPrefix("clicked 4 of 10"), true)
    }

    /// Two that look the same: which one is meant is for the model to say.
    func testItEndsWhenSeveralLookAlike() async {
        let grid = Grid()
        grid.extra = { [grid] in $0 == 3 ? [grid.rect(grid.cells[3] == 63 ? 0 : 63)] : [] }
        let (_, executor) = await follow(grid, desktop(grid))
        XCTAssertEqual(grid.hits.count, 3)
        XCTAssertEqual(grid.misses, 0)
        XCTAssertEqual(executor.remark?.contains("several"), true)
    }

    /// A button that stays where it is has not gone, so it is not clicked again and again.
    func testAThingThatStaysIsClickedOnce() async {
        let grid = Grid()
        grid.keepsOld = true
        let (_, executor) = await follow(grid, desktop(grid))
        XCTAssertEqual(grid.hits.count, 1)
        XCTAssertEqual(grid.misses, 0)
        XCTAssertEqual(executor.remark?.hasPrefix("clicked 1 of 10"), true)
    }

    func testAStopEndsItAtOnce() async {
        let grid = Grid(count: 40), gate = LiveGate(), desktop = desktop(grid)
        let stop = Task {
            while grid.hits.count < 3 { try? await Task.sleep(nanoseconds: 1_000_000) }
            gate.advance(stop: true)
            return grid.hits.count
        }
        let (outcome, _) = await follow(grid, desktop, times: 40, gate: gate), atStop = await stop.value
        XCTAssertFalse(outcome.ran)
        XCTAssertLessThanOrEqual(grid.hits.count, atStop + 1)
    }

    func testAnotherAppOrWindowEndsIt() async {
        for change in ["app", "window", "blocked"] {
            let grid = Grid(), desktop = desktop(grid)
            Task { @MainActor in
                while grid.hits.count < 3 { try? await Task.sleep(nanoseconds: 1_000_000) }
                switch change {
                case "app": desktop.front = (43, "com.example.other")
                case "window": desktop.windowList = [WindowStamp(id: 5, pid: 42, bounds: desktop.displayRect, isOwn: false)]
                default: desktop.bundles = [42: "com.1password.1password"]
                }
            }
            _ = await follow(grid, desktop)
            XCTAssertLessThanOrEqual(grid.hits.count, 4, change)
        }
    }

    func testABackgroundHasNoLookalike() {
        let grid = Grid(), frame = grid.latest!
        XCTAssertNil(Lookalike(in: frame, at: CGPoint(x: 2, y: 2)))
        XCTAssertNil(Lookalike(in: frame, at: CGPoint(x: -1, y: 5)))
        let target = grid.rect(grid.cells[0]), thing = Lookalike(in: frame, at: CGPoint(x: target.midX, y: target.midY))
        XCTAssertEqual(thing?.shape.bounds, target)
        XCTAssertEqual(thing?.places(in: frame).count, 1)
    }

    func testTheLineIsRead() throws {
        XCTAssertEqual(try Step(line: "click_each 640 (400) 10").command, .clickEach(x: 640, y: 400, times: 10))
        XCTAssertEqual(try Step(line: "click_each 1 2 900").command, .clickEach(x: 1, y: 2, times: 50))
        XCTAssertThrowsError(try Step(line: "click_each 1 2"))
    }

    /// For BENCHMARKS.md, with `CUE_GRID` set to the number of runs: a picture of 1280 x 800, 60 a second, with the pointer
    /// gliding. The page, the capture and the model are made up, so this is the time Cue itself needs between two hits.
    func testHowLongBetweenTwoHits() async throws {
        guard let runs = ProcessInfo.processInfo.environment["CUE_GRID"].flatMap(Int.init) else { throw XCTSkip("a measurement") }
        for _ in 0..<runs {
            let grid = Grid(width: 1280, height: 800), desktop = desktop(grid)
            desktop.pointerAt = CGPoint(x: 640, y: 700)
            _ = await follow(grid, desktop)
            let gaps = zip(grid.hits.dropFirst(), grid.hits).map { $0 - $1 }.sorted()
            print("GRID | hits \(grid.hits.count)/10 | misses \(grid.misses) | median \(Int(gaps.isEmpty ? -1 : gaps[gaps.count / 2])) ms | slowest \(Int(gaps.last ?? -1)) ms")
        }
    }
}
