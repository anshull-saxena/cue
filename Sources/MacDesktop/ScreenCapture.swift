import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SkySteerCore

/// All timestamps are host uptime in seconds. Idle samples cannot create a frame.
struct FreshFrames {
    private(set) var frame: Frame?
    private(set) var freshAt: TimeInterval = 0

    mutating func receive(_ sample: Frame?, at time: TimeInterval, now: TimeInterval) {
        guard time.isFinite, time > freshAt, time <= now, frame != nil || sample != nil else { return }
        if let sample {
            guard sample.isValid else { return }
            frame = sample
        }
        freshAt = time
    }

    func ready(since: TimeInterval, now: TimeInterval) -> Bool {
        frame != nil && freshAt >= max(since, now - 0.25)
    }
}

public final class ScreenCapture: NSObject, ScreenSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private final class Capture: @unchecked Sendable {
        let stream: SCStream
        let filter: SCContentFilter
        let config: SCStreamConfiguration
        let display: CGDirectDisplayID
        let bounds: CGRect
        let started = labNow()

        init(display: SCDisplay, app: SCRunningApplication, delegate: ScreenCapture) {
            self.display = display.displayID
            bounds = CGDisplayBounds(display.displayID)
            filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
            let config = SCStreamConfiguration()
            let scale = min(1, 1280 / max(bounds.width, bounds.height))
            config.width = max(1, Int((bounds.width * scale).rounded()))
            config.height = max(1, Int((bounds.height * scale).rounded()))
            config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
            config.queueDepth = 3
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = false
            config.capturesAudio = false
            self.config = config
            stream = SCStream(filter: filter, configuration: config, delegate: delegate)
        }

        var isCurrentDisplay: Bool {
            display == CGMainDisplayID() && bounds == CGDisplayBounds(display) && CGDisplayIsAsleep(display) == 0
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "SkySteer.capture", qos: .userInitiated)
    private let onStopped: @Sendable () -> Void
    private let accessibility = Accessibility()
    private var active: Capture?
    private var frames = FreshFrames()
    private var generation = 0
    private var panelIsKey = false
    private var fallbackID: UUID?

    public init(onStopped: @escaping @Sendable () -> Void) {
        self.onStopped = onStopped
        super.init()
    }

    public func start() async throws {
        let token = try lock.withLock { () -> Int in
            guard active == nil else { throw Rejection.unavailable }
            generation += 1
            return generation
        }
        guard CGPreflightScreenCaptureAccess() else { throw Rejection.unavailable }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
              let ownApp = content.applications.first(where: { $0.processID == getpid() }) else {
            throw Rejection.unavailable
        }
        let capture = Capture(display: display, app: ownApp, delegate: self)
        try capture.stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try lock.withLock {
            guard generation == token else { throw CancellationError() }
            active = capture
        }
        do {
            try await capture.stream.startCapture()
            try Task.checkCancellation()
            guard lock.withLock({ active === capture }) else { throw CancellationError() }
        } catch {
            _ = remove(capture)
            try? await capture.stream.stopCapture()
            throw error
        }
    }

    private func remove(_ expected: Capture? = nil) -> Capture? {
        lock.withLock {
            if let expected, expected !== active { return nil }
            let previous = active
            generation += 1
            active = nil
            frames = FreshFrames()
            fallbackID = nil
            return previous
        }
    }

    public func stop() async {
        if let old = remove() { try? await old.stream.stopCapture() }
    }

    private func fail(_ capture: Capture) {
        guard remove(capture) != nil else { return }
        onStopped()
        Task { try? await capture.stream.stopCapture() }
    }

    public func setPanelIsKey(_ value: Bool) { lock.withLock { panelIsKey = value } }

    public func scene() -> DesktopScene {
        accessibility.scene(panelIsKey: lock.withLock { panelIsKey })
    }

    public func target(at point: CGPoint?) -> TargetInfo {
        accessibility.target(at: point)
    }

    public func latestFrame() -> Frame? {
        guard let capture = lock.withLock({ active }) else { return nil }
        guard capture.isCurrentDisplay else {
            fail(capture)
            return nil
        }
        return lock.withLock { active === capture ? frames.frame : nil }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard let capture = lock.withLock({ active }), capture.stream === stream else { return }
        fail(capture)
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                       of type: SCStreamOutputType) {
        guard type == .screen, let capture = lock.withLock({ active }), capture.stream === stream else { return }
        receive(sample, capture: capture)
    }

    private func receive(_ sample: CMSampleBuffer, capture: Capture,
                         fallback: (id: UUID, deadline: TimeInterval)? = nil) {
        guard lock.withLock({ active === capture }) else { return }
        guard capture.isCurrentDisplay else { return fail(capture) }
        guard sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let code = info[.status] as? Int, let status = SCFrameStatus(rawValue: code) else { return }
        switch status {
        case .blank, .suspended, .stopped: return fail(capture)
        case .started, .complete, .idle: break
        @unknown default: return fail(capture)
        }

        let time: TimeInterval
        if let ticks = info[.displayTime] as? UInt64, ticks != 0 {
            time = CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits(ticks))
        } else {
            guard status != .idle else { return }
            time = sample.presentationTimeStamp.seconds
        }
        guard time >= capture.started, time <= labNow() else { return }
        let pixels = status == .idle ? nil : sample.imageBuffer.flatMap(Self.copyBGRA)
        guard status == .idle || pixels != nil else { return }
        lock.withLock {
            guard active === capture else { return }
            if let fallback, fallback.id != fallbackID || labNow() > fallback.deadline { return }
            var image: Frame?
            if let pixels, let buffer = sample.imageBuffer {
                image = Frame(id: (frames.frame?.id ?? 0) + 1, width: CVPixelBufferGetWidth(buffer),
                              height: CVPixelBufferGetHeight(buffer), pixels: pixels, capturedAt: time,
                              geometry: FrameGeometry(origin: capture.bounds.origin, screenSize: capture.bounds.size))
            }
            frames.receive(image, at: time, now: labNow())
        }
    }

    static func copyBGRA(_ buffer: CVPixelBuffer) -> [UInt8]? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = CVPixelBufferGetWidth(buffer) * 4
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard row > 0, height > 0, stride >= row else { return nil }
        return [UInt8](unsafeUninitializedCapacity: row * height) { bytes, count in
            for y in 0..<height {
                memcpy(bytes.baseAddress! + y * row, base + y * stride, row)
            }
            count = row * height
        }
    }

    // The deadline belongs to the caller. A late screenshot cannot extend it or update another stream.
    private func requestScreenshot(_ capture: Capture, id: UUID, deadline: TimeInterval) {
        SCScreenshotManager.captureSampleBuffer(contentFilter: capture.filter, configuration: capture.config) {
            [weak self] sample, _ in
            guard let self, let sample, labNow() <= deadline, self.lock.withLock({ self.fallbackID == id }) else {
                return
            }
            self.receive(sample, capture: capture, fallback: (id, deadline))
        }
    }

    public func confirmFresh(since time: TimeInterval, timeout: TimeInterval) async -> Bool {
        guard let capture = lock.withLock({ active }), timeout.isFinite, time.isFinite else { return false }
        let start = labNow()
        let deadline = start + min(1, timeout)
        let id = UUID()
        var requested = false
        defer { lock.withLock { if fallbackID == id { fallbackID = nil } } }
        while !Task.isCancelled && labNow() < deadline {
            guard lock.withLock({ active === capture }) else { return false }
            guard capture.isCurrentDisplay, CGPreflightScreenCaptureAccess(),
                  (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool != true
            else {
                fail(capture)
                return false
            }
            if lock.withLock({ active === capture && frames.ready(since: time, now: labNow()) }) { return true }
            if !requested && labNow() - start >= 0.35 {
                requested = true
                guard lock.withLock({
                    guard active === capture else { return false }
                    fallbackID = id
                    return true
                }) else { return false }
                requestScreenshot(capture, id: id, deadline: deadline)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
