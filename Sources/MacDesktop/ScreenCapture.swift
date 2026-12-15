import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SkySteerCore

/// All timestamps are host uptime in seconds. Idle samples cannot create a frame.
struct FreshFrames {
    private(set) var frame: Frame?
    private(set) var freshAt: TimeInterval = 0

    // Display time can refer to the next refresh. Never let it advance the local clock.
    static func streamTime(displayTime: TimeInterval?, receivedAt: TimeInterval, idle: Bool) -> TimeInterval {
        guard !idle, let displayTime, displayTime.isFinite, displayTime > 0 else { return receivedAt }
        return min(displayTime, receivedAt)
    }

    @discardableResult
    mutating func receive(_ sample: Frame?, at time: TimeInterval, now: TimeInterval) -> Bool {
        guard time.isFinite, time > freshAt, time <= now, frame != nil || sample != nil else { return false }
        if let sample {
            guard sample.isValid else { return false }
            frame = sample
        }
        freshAt = time
        return true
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
    private let log = DesktopLog()
    private var counts = CaptureCounts()
    private var generation = 0
    private var panelIsKey = false
    private var fallbackID: UUID?

    public init(onStopped: @escaping @Sendable () -> Void) {
        self.onStopped = onStopped
        super.init()
    }

    package func record(_ event: LabEvent) { log.record(event) }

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
            if previous != nil {
                log.capture(counts, frameID: frames.frame?.id, fresh: nil, ms: nil)
                counts = CaptureCounts()
            }
            generation += 1
            active = nil
            frames = FreshFrames()
            fallbackID = nil
            return previous
        }
    }

    public func stop() async {
        if let old = remove() {
            try? await old.stream.stopCapture()
            log.flush()
        }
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
        let receivedAt = labNow()
        guard capture.isCurrentDisplay else { return fail(capture) }
        guard sample.isValid else { return drop(.invalidSample, capture) }
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let code = info[.status] as? Int, let status = SCFrameStatus(rawValue: code) else {
            return drop(.missingStatus, capture)
        }
        switch status {
        case .blank, .suspended, .stopped:
            drop(.streamStopped, capture)
            return fail(capture)
        case .started, .complete, .idle: break
        @unknown default: return fail(capture)
        }

        let displayTime = (info[.displayTime] as? UInt64).map {
            CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits($0))
        }
        let time = FreshFrames.streamTime(displayTime: displayTime, receivedAt: receivedAt, idle: status == .idle)
        if status == .idle {
            lock.withLock {
                guard active === capture else { return }
                guard frames.frame != nil else { return counts.drop(.idleWithoutFrame) }
                if frames.receive(nil, at: time, now: receivedAt) { counts.idle += 1 }
                else { counts.drop(.oldSample) }
            }
            return
        }
        guard time >= capture.started else { return drop(.oldSample, capture) }
        guard let buffer = sample.imageBuffer else { return drop(.missingBuffer, capture) }
        publish(buffer, capture: capture, time: time, clamped: (displayTime ?? 0) > receivedAt)
    }

    private func drop(_ reason: CaptureCounts.Drop, _ capture: Capture) {
        lock.withLock { if active === capture { counts.drop(reason) } }
    }

    private func publish(_ buffer: CVPixelBuffer, capture: Capture, time: TimeInterval,
                         clamped: Bool = false, screenshot: (id: UUID, deadline: TimeInterval)? = nil) {
        guard let pixels = Self.copyBGRA(buffer) else { return drop(.invalidSample, capture) }
        let geometry = FrameGeometry(origin: capture.bounds.origin, screenSize: capture.bounds.size)
        lock.withLock {
            guard active === capture else { return }
            if let screenshot, screenshot.id != fallbackID || labNow() > screenshot.deadline {
                return counts.drop(.expiredScreenshot)
            }
            let image = Frame(id: (frames.frame?.id ?? 0) + 1, width: CVPixelBufferGetWidth(buffer),
                              height: CVPixelBufferGetHeight(buffer), pixels: pixels,
                              capturedAt: time, geometry: geometry)
            guard frames.receive(image, at: time, now: labNow()) else { return counts.drop(.oldSample) }
            if clamped { counts.clamped += 1 }
            if screenshot != nil { counts.screenshots += 1 } else { counts.complete += 1 }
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

    // SCScreenshotManager supplies a single image, without SCStream frame attachments.
    static func screenshotBuffer(_ sample: CMSampleBuffer?) -> CVPixelBuffer? {
        guard let sample, sample.isValid, sample.dataReadiness == .ready else { return nil }
        return sample.imageBuffer
    }

    private func requestScreenshot(_ capture: Capture, id: UUID, deadline: TimeInterval) {
        // Use the start of this request as a lower bound. A later stream update must win.
        let requestedAt = labNow()
        SCScreenshotManager.captureSampleBuffer(contentFilter: capture.filter, configuration: capture.config) {
            [weak self] sample, error in
            guard let self, self.lock.withLock({ self.active === capture }) else { return }
            guard labNow() <= deadline, self.lock.withLock({ self.fallbackID == id }) else {
                return self.drop(.expiredScreenshot, capture)
            }
            guard capture.isCurrentDisplay else { return self.fail(capture) }
            guard error == nil, let buffer = Self.screenshotBuffer(sample) else {
                return self.drop(.screenshotFailed, capture)
            }
            self.publish(buffer, capture: capture, time: requestedAt, screenshot: (id, deadline))
        }
    }

    public func confirmFresh(since time: TimeInterval, timeout: TimeInterval) async -> Bool {
        guard let capture = lock.withLock({ active }), timeout.isFinite, time.isFinite else { return false }
        let start = labNow()
        let deadline = start + min(1, timeout)
        let id = UUID()
        var requested = false
        var fresh = false
        defer {
            lock.withLock {
                if fallbackID == id { fallbackID = nil }
                guard active === capture else { return }
                log.capture(counts, frameID: frames.frame?.id, fresh: fresh, ms: (labNow() - start) * 1000)
                counts = CaptureCounts()
            }
        }
        while !Task.isCancelled && labNow() < deadline {
            guard lock.withLock({ active === capture }) else { return false }
            guard capture.isCurrentDisplay, CGPreflightScreenCaptureAccess(),
                  (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool != true
            else {
                fail(capture)
                return false
            }
            if lock.withLock({ active === capture && frames.ready(since: time, now: labNow()) }) {
                fresh = true
                return true
            }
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
