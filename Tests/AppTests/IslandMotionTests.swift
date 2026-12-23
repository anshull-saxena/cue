import AppKit
import CueCore
import LiveBrain
import SwiftUI
import XCTest
@testable import CueApp

/// Films the real island while it opens and closes: `CUE_MOTION=folder swift test --filter IslandMotionTests`. It shows Cue's own
/// window for some seconds and pictures nothing else, so it runs only when asked for.
@MainActor final class IslandMotionTests: XCTestCase {
    struct Shot { let at: Double, box: CGRect, image: CGImage }

    private var folder: String!
    override func setUp() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CUE_MOTION"] else { throw XCTSkip("shows a window") }
        self.folder = folder
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    /// One picture of `window` alone, in a part of the screen that does not move with it.
    private func shot(_ window: NSWindow, _ area: CGRect, since start: Double) -> Shot? {
        typealias Make = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
              let image = unsafeBitCast(symbol, to: Make.self)(area, 8, UInt32(window.windowNumber), 1 << 4)?.takeRetainedValue() else { return nil }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var (left, right, top, bottom) = (width, -1, height, -1)
        for y in 0..<height { for x in 0..<width where pixels[y * width + x] > 200 {
            (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y))
        } }
        let box = right < 0 ? .zero : CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        return Shot(at: nowMs() - start, box: box, image: image)
    }

    private func film(_ name: String, _ window: @autoclosure () -> NSWindow?, area: CGRect, for seconds: Double, _ change: () -> Void) async throws {
        var shots: [Shot] = []
        let start = nowMs()
        change()
        while nowMs() - start < seconds * 1000 {
            if let window = window(), let shot = shot(window, area, since: start) { shots.append(shot) }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        var text = "", last = CGRect.null
        for shot in shots where shot.box != last {
            text += String(format: "%6.0f ms  w %4.0f  h %4.0f  mid %6.1f  top %3.0f\n", shot.at, shot.box.width, shot.box.height, shot.box.midX, shot.box.minY)
            last = shot.box
        }
        let gaps = zip(shots.dropFirst(), shots).map { $0.at - $1.at }
        text += "shots \(shots.count), longest gap \(Int(gaps.max() ?? 0)) ms\n"
        try text.write(toFile: "\(folder!)/\(name).txt", atomically: true, encoding: .utf8)
        for shot in shots {
            XCTAssertEqual(shot.box.midX, area.width / 2, accuracy: 1, "\(name) at \(Int(shot.at)) ms: it left the middle")
            XCTAssertEqual(shot.box.minY, shots[0].box.minY, "\(name) at \(Int(shot.at)) ms: it left its edge")
        }
        // Twelve moments of the first 660 ms, side by side.
        guard let first = shots.first else { return }
        let columns = 4, size = CGSize(width: first.image.width / 2, height: first.image.height / 2)
        let sheet = CGContext(data: nil, width: Int(size.width) * columns, height: Int(size.height) * 3, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        sheet.setFillColor(CGColor(red: 0.5, green: 0.6, blue: 0.75, alpha: 1))
        sheet.fill(CGRect(x: 0, y: 0, width: sheet.width, height: sheet.height))
        for index in 0..<12 {
            guard let shot = shots.min(by: { abs($0.at - Double(index * 60)) < abs($1.at - Double(index * 60)) }) else { continue }
            sheet.draw(shot.image, in: CGRect(x: CGFloat(index % columns) * size.width, y: CGFloat(2 - index / columns) * size.height, width: size.width, height: size.height))
        }
        let png = NSBitmapImageRep(cgImage: sheet.makeImage()!).representation(using: .png, properties: [:])!
        try png.write(to: URL(fileURLWithPath: "\(folder!)/\(name).png"))
    }

    func testFilmsTheIsland() async throws {
        let model = await connectedModel(FakeBackend(grants: .executeAndTalk))
        var panel: HUDPanel!
        let controller = HUDPanelController(model: model, connect: {}, makePanel: {
            panel = HUDPanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
            return panel
        })
        defer { panel.orderOut(nil) }
        let screen = NSScreen.screens[0].frame
        let area = CGRect(x: screen.midX - 240, y: 0, width: 480, height: 240)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        try await film("open", panel, area: area, for: 1) { controller.state.reach(true) }
        try await film("close", panel, area: area, for: 1.2) { controller.state.reach(false) }
        await model.startExecute()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        model.submitTask("Export this report as a PDF.")
        try await film("heard", panel, area: area, for: 1) { model.receive(LabEvent(.instruction, run: 1, note: "Export this report as a PDF."), generation: model.generation) }
        try await film("question", panel, area: area, for: 1) { model.receive(LabEvent(.asked, run: 2, note: "Which report, the one from May or the one from June?"), generation: model.generation) }
    }

    func testFilmsSettings() async throws {
        let model = AppModel(backend: FakeBackend(grants: .execute))
        let delegate = AppDelegate(model: model, history: TraceModel(folder: "/nonexistent"), activate: {})
        delegate.hud = HUDPanelController(model: model, connect: {})
        defer { delegate.hud?.state.setupInFront = true }
        let screen = NSScreen.screens[0].frame
        let area = CGRect(x: screen.midX - 360, y: 0, width: 720, height: 940)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        var window: NSWindow? { NSApp.windows.first { $0 is SettingsWindow && $0.isVisible } }
        try await film("settings-open", window, area: area, for: 1.2) { delegate.showConnect() }
        let settings = try XCTUnwrap(window)
        try await film("settings-close", settings, area: area, for: 0.7) { settings.close() }
        XCTAssertFalse(settings.isVisible)
    }

    private final class Pace: NSObject {
        var ticks: [Double] = []
        @objc func tick(_ link: CADisplayLink) { ticks.append(CACurrentMediaTime() * 1000) }
    }

    /// How evenly the main thread gets to draw, without the camera above in its way.
    func testKeepsPace() async throws {
        let model = AppModel(backend: FakeBackend(grants: .execute))
        let delegate = AppDelegate(model: model, history: TraceModel(folder: "/nonexistent"), activate: {})
        var panel: HUDPanel!
        delegate.hud = HUDPanelController(model: model, connect: {}, makePanel: {
            panel = HUDPanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
            return panel
        })
        try await Task.sleep(nanoseconds: 1_500_000_000)
        var text = ""
        func pace(_ name: String, _ seconds: Double, _ change: () -> Void) async throws {
            let pace = Pace(), link = NSScreen.screens[0].displayLink(target: pace, selector: #selector(Pace.tick))
            link.add(to: .main, forMode: .common)
            try await Task.sleep(nanoseconds: 100_000_000)
            let start = CACurrentMediaTime() * 1000
            change()
            let called = CACurrentMediaTime() * 1000 - start
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            link.invalidate()
            let late = zip(pace.ticks.dropFirst(), pace.ticks).filter { $0 - $1 > 12 }.map { "\(Int($1 - start))+\(Int($0 - $1))" }
            text += "   late: \(late.joined(separator: " "))\n"
            let during = pace.ticks.filter { $0 >= start - 20 }, gaps = zip(during.dropFirst(), during).map { $0 - $1 }.sorted()
            text += String(format: "%@: call %.1f ms, %d frames, median gap %.1f, longest %.1f, over 12 ms: %d\n", name, called, gaps.count,
                           gaps[gaps.count / 2], gaps.last!, gaps.filter { $0 > 12 }.count)
        }
        let state = delegate.hud!.state
        for round in 1...2 {
            try await pace("island open \(round)", 0.6) { state.reach(true) }
            try await pace("island close \(round)", 0.9) { state.reach(false) }
        }
        for round in 1...2 {
            try await pace("settings open \(round)", 0.8) { delegate.showConnect() }
            let window = try XCTUnwrap(NSApp.windows.first { $0 is SettingsWindow && $0.isVisible })
            try await pace("settings close \(round)", 0.6) { window.close() }
        }
        try text.write(toFile: "\(folder!)/pace.txt", atomically: true, encoding: .utf8)
    }
}
