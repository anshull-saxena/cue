import CoreMedia
import CoreVideo
import SkySteerCore
import XCTest
@testable import MacDesktop

final class CaptureTests: XCTestCase {
    func testUpcomingVSyncIsClampedAndDelayedFrameIsNotRestamped() {
        let now = 500.0
        XCTAssertEqual(FreshFrames.streamTime(displayTime: now + 0.014, receivedAt: now, idle: false), now)
        XCTAssertEqual(FreshFrames.streamTime(displayTime: now - 1, receivedAt: now, idle: false), now - 1)
        XCTAssertEqual(FreshFrames.streamTime(displayTime: nil, receivedAt: now, idle: false), now)
        let frame = Frame(id: 1, width: 1, height: 1, pixels: [0, 1, 2, 255], capturedAt: now)
        var frames = FreshFrames()
        XCTAssertTrue(frames.receive(frame, at: now, now: now))
        XCTAssertFalse(frames.receive(frame, at: now - 1, now: now))
        XCTAssertFalse(frames.ready(since: now + 0.001, now: now + 0.05))
    }

    func testIdleWithoutDisplayTimeRequiresAnExistingImage() {
        var frames = FreshFrames()
        let idle = FreshFrames.streamTime(displayTime: nil, receivedAt: 3, idle: true)
        XCTAssertEqual(idle, 3)
        XCTAssertFalse(frames.receive(nil, at: idle, now: 3))
        let frame = Frame(id: 1, width: 1, height: 1, pixels: [0, 1, 2, 255], capturedAt: 2)
        XCTAssertTrue(frames.receive(frame, at: 2, now: 2))
        XCTAssertTrue(frames.receive(nil, at: idle, now: 3))
        XCTAssertTrue(frames.ready(since: 2.9, now: 3.1))
        XCTAssertEqual(frames.frame?.capturedAt, 2)
    }

    func testScreenshotWithNoStreamStatusHasUsablePixels() throws {
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 12, 8, kCVPixelFormatType_32BGRA, nil, &pixels), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixels)
        let format = try CMVideoFormatDescription(imageBuffer: buffer)
        let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: format,
                                        sampleTiming: CMSampleTimingInfo(duration: .invalid,
                                                                         presentationTimeStamp: .zero,
                                                                         decodeTimeStamp: .invalid))
        XCTAssertNil(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false))
        let received = try XCTUnwrap(ScreenCapture.screenshotBuffer(sample))
        XCTAssertEqual(try XCTUnwrap(ScreenCapture.copyBGRA(received)).count, 12 * 8 * 4)
        try sample.invalidate()
        XCTAssertNil(ScreenCapture.screenshotBuffer(sample))
    }

    func testWindowStackIgnoresFloatingSurfacesAndAssignsMenuToFrontProcess() throws {
        let display = CGRect(x: 0, y: 0, width: 1504, height: 846)
        func entry(_ id: Int, _ pid: Int, _ layer: Int, _ bounds: CGRect) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: NSNumber(value: pid),
             kCGWindowLayer as String: layer, kCGWindowBounds as String: bounds.dictionaryRepresentation]
        }
        let menu = CGRect(x: 0, y: 0, width: display.width, height: 30)
        let stack = [entry(11, 101, 1000, display), entry(12, 102, 24, menu),
                     entry(13, 103, 0, CGRect(x: 40, y: 100, width: 120, height: 60)),
                     entry(14, 104, 0, display)]
        let windows = Accessibility.windows(stack, display: display, frontPID: 104, bundle: { "app-\($0)" })
        let scene = DesktopScene(windows: windows, focus: Focus(app: "app-104", windowID: 14))
        XCTAssertFalse(windows.contains { $0.pid == 101 || $0.pid == 102 })
        XCTAssertEqual(scene.topWindow(at: CGPoint(x: 135, y: 14))?.app, "app-104")
        XCTAssertTrue(scene.topWindow(at: CGPoint(x: 135, y: 14))?.isMenuBar == true)
        XCTAssertEqual(scene.topWindow(at: CGPoint(x: 550, y: 370))?.id, 14)
        XCTAssertEqual(scene.topWindow(at: CGPoint(x: 60, y: 110))?.id, 13)
    }

    func testPrivateJSONLContainsOnlyTimingsAndCaptureCounters() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DesktopLog(directory: directory)
        log.record(LabEvent(.command, run: 1, frameID: 7, verb: "type", typeLength: 12, note: "private text"))
        log.record(LabEvent(.rejected, run: 1, frameID: 8, verb: "private-key", reason: .staleTarget,
                            changed: 0.23, note: "private image"))
        var counts = CaptureCounts()
        counts.drop(.missingStatus)
        counts.drop(.missingStatus)
        log.capture(counts, frameID: 8, fresh: false, ms: 1000)
        log.flush()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.pathExtension, "jsonl")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let content = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(content.contains("private"))
        let lines = try content.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0]["type_length"] as? Int, 12)
        XCTAssertEqual(lines[1]["reason"] as? String, "staleTarget")
        XCTAssertEqual(lines[1]["frame_id"] as? Int, 8)
        XCTAssertEqual(lines[1]["changed"] as? Double, 0.23)
        let capture = try XCTUnwrap(lines[2]["counts"] as? [String: Any])
        XCTAssertEqual(capture["drops"] as? [String: Int], ["missingStatus": 2])
    }
}
