import CoreGraphics
import Foundation
import SkySteerCore
@testable import LiveBrain

final class FakeFrames: LiveFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var frame: LiveFrame?
    init(_ frame: LiveFrame?) { self.frame = frame }
    var latest: LiveFrame? {
        get { lock.withLock { frame } }
        set { lock.withLock { frame = newValue } }
    }
    var checkedAt: Double { nowMs() }
}

final class RecordingSink: InputSink, @unchecked Sendable {
    let isDryRun: Bool
    private let lock = NSLock()
    private var recorded: [InputAction] = []
    var failWith: Rejection?
    init(dryRun: Bool = false) { isDryRun = dryRun }
    var actions: [InputAction] { lock.withLock { recorded } }
    func perform(_ action: InputAction) throws {
        if let failWith { throw failWith }
        lock.withLock { recorded.append(action) }
    }
}

@MainActor final class FakeDesktop: LiveDesktop {
    var targets: [LiveTarget] = []
    var focused = LiveTarget()
    var displayRect = CGRect(x: 0, y: 0, width: 200, height: 120)
    var front: (pid: Int32, bundleID: String?)? = (42, "com.example.editor")
    var bundles: [Int32: String] = [42: "com.example.editor"]
    var windowList: [WindowStamp] = [WindowStamp(id: 1, pid: 42, bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: false)]
    var secureInput = false
    var opened: [String] = []

    func target(at point: CGPoint) -> LiveTarget { targets.isEmpty ? LiveTarget(label: "Open") : targets.removeFirst() }
    func focus() -> LiveTarget { focused }
    func display() -> CGRect { displayRect }
    func frontApp() -> (pid: Int32, bundleID: String?)? { front }
    func bundleID(pid: Int32) -> String? { bundles[pid] }
    func windows() -> [WindowStamp] { windowList }
    func openApp(_ name: String, dryRun: Bool) async throws { opened.append(name) }
}

/// A 200 x 120 frame filled with one gray level, optionally with a bright square drawn at `mark`.
func makeFrame(id: Int, fill: UInt8 = 100, mark: CGRect? = nil, signature: [UInt8] = []) -> LiveFrame {
    let width = 200, height = 120
    var pixels = [UInt8](repeating: fill, count: width * height * 4)
    if let mark {
        for y in Int(mark.minY)..<Int(mark.maxY) {
            for x in Int(mark.minX)..<Int(mark.maxX) {
                let i = (y * width + x) * 4
                pixels[i] = 250; pixels[i + 1] = 250; pixels[i + 2] = 250
            }
        }
    }
    let geometry = LiveGeometry(display: CGRect(x: 0, y: 0, width: width, height: height),
                                pixels: CGSize(width: width, height: height))
    return LiveFrame(id: id, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), geometry: geometry, capturedAt: Double(id),
                     signature: signature, pixels: pixels, width: width, height: height)
}

final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LabEvent] = []
    func add(_ event: LabEvent) { lock.withLock { items.append(event) } }
    var events: [LabEvent] { lock.withLock { items } }
    func kinds() -> [LabEvent.Kind] { events.map(\.kind) }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

@MainActor func waitUntil(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = nowMs() + timeout * 1000
    while !condition() {
        if nowMs() > deadline { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}
