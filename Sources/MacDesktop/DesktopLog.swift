import Foundation
import SkySteerCore

/// Only fixed event names, counters and timings cross the log boundary.
struct CaptureCounts: Encodable, Sendable {
    enum Drop: String {
        case invalidSample, missingStatus, missingBuffer, oldSample, idleWithoutFrame
        case expiredScreenshot, screenshotFailed, streamStopped
    }

    var complete = 0
    var idle = 0
    var clamped = 0
    var screenshots = 0
    private(set) var drops: [String: Int] = [:]

    mutating func drop(_ reason: Drop) {
        drops[reason.rawValue, default: 0] += 1
    }
}

final class DesktopLog: Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "SkySteer.diagnostics", qos: .utility)

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SkySteer", isDirectory: true)) {
        self.directory = directory
    }

    func record(_ event: LabEvent) {
        // Use host uptime in milliseconds so independent local runs can be aligned.
        append(TimingRecord(event: event, since: 0))
    }

    private struct CaptureRecord: Encodable, Sendable {
        let kind = "capture"
        let t_ms = labNow() * 1000
        let frame_id: Int?
        let ms: Double?
        let fresh: Bool?
        let counts: CaptureCounts
    }

    func capture(_ counts: CaptureCounts, frameID: Int?, fresh: Bool?, ms: Double?) {
        append(CaptureRecord(frame_id: frameID, ms: ms, fresh: fresh, counts: counts))
    }

    private func append<T: Encodable & Sendable>(_ record: T) {
        let date = Date()
        queue.async { [directory] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd"
                let url = directory.appendingPathComponent(formatter.string(from: date) + ".jsonl")
                var line = try JSONEncoder().encode(record)
                line.append(10)
                let fd = open(url.path, O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                try file.write(contentsOf: line)
            } catch {
                NSLog("SkySteer could not write the local timing log.")
            }
        }
    }

    func flush() { queue.sync {} }
}
