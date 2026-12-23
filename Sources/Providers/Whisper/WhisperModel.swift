import CryptoKit
import Foundation

/// A Whisper model that can be downloaded, pinned to one file with the checksum its publisher lists.
public struct WhisperModel: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let detail: String
    let file: String
    public let bytes: Int64
    let sha256: String
    /// What the helper takes while it is loaded, measured on Apple Silicon.
    public let memoryMB: Int

    /// The revision of huggingface.co/ggerganov/whisper.cpp the files and checksums are from.
    static let revision = "5359861c739e955e79d9a303bcbc70fb988958b1"
    var url: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/\(Self.revision)/\(file)")! }

    public static let turbo = WhisperModel(
        id: "large-v3-turbo-q5_0", name: "Large v3 Turbo", detail: "Mixed languages", file: "ggml-large-v3-turbo-q5_0.bin",
        bytes: 574_041_195, sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2", memoryMB: 810)
    public static let small = WhisperModel(
        id: "small-q5_1", name: "Small", detail: "Lightest, best in English", file: "ggml-small-q5_1.bin",
        bytes: 190_085_487, sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb", memoryMB: 440)
    public static let turboFull = WhisperModel(
        id: "large-v3-turbo", name: "Large v3 Turbo (full)", detail: "More memory", file: "ggml-large-v3-turbo.bin",
        bytes: 1_624_555_275, sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69", memoryMB: 1_880)
    public static let offered = [turbo, small, turboFull]

    public static func named(_ id: String?) -> WhisperModel? { offered.first { $0.id == id } }

    /// The one that understands mixed languages, unless the Mac is short of memory.
    public static func recommended(memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> WhisperModel {
        memory >= 8 << 30 ? turbo : small
    }

    /// Whisper needs the GPU of Apple Silicon to be fast enough to talk to.
    public static var isSupported: Bool {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }
}

public enum WhisperError: Error, Equatable, Sendable, LocalizedError {
    case download(Int), offline, noSpace, checksum, disk, notInstalled, noHelper, damaged, stopped, unsupported

    public var errorDescription: String? {
        switch self {
        case .download(let status): return "The speech model could not be downloaded (\(status))."
        case .offline: return "The speech model could not be downloaded. Check your connection, then try again."
        case .noSpace: return "There is not enough free space for the speech model."
        case .checksum: return "The downloaded speech model was damaged and has been removed. Download it again."
        case .disk: return "The speech model could not be saved."
        case .notInstalled: return "Download the speech model in Settings first."
        case .noHelper: return "This build has no speech helper. Install Open Voice Cursor again."
        case .damaged: return "The speech model could not be read. Delete it in Settings and download it again."
        case .stopped: return "Local speech recognition stopped unexpectedly."
        case .unsupported: return "Local speech recognition needs a Mac with Apple Silicon."
        }
    }
}

/// The models on this Mac, in Application Support. A file is there under its name only once its checksum was right.
public struct WhisperLibrary: Sendable {
    public let folder: URL

    public static let standardFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Open Voice Cursor/Models", isDirectory: true)

    public init(folder: URL = WhisperLibrary.standardFolder) { self.folder = folder }

    public func path(_ model: WhisperModel) -> URL { folder.appendingPathComponent(model.file) }

    /// Looks at the size only: reading half a gigabyte at each launch would be slow, and Whisper refuses a damaged file.
    public func isInstalled(_ model: WhisperModel) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: path(model).path))?[.size] as? NSNumber
        return size?.int64Value == model.bytes
    }

    public func remove(_ model: WhisperModel) { try? FileManager.default.removeItem(at: path(model)) }

    /// `progress` goes from 0 to 1 and comes on any thread. At 1 the checksum is still to be checked.
    public func download(_ model: WhisperModel, configuration: URLSessionConfiguration = .ephemeral,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw WhisperError.disk }
        let room = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let room, room < model.bytes + (200 << 20) { throw WhisperError.noSpace }
        let partial = folder.appendingPathComponent(model.file + ".partial")
        try? FileManager.default.removeItem(at: partial)
        try await Fetch(expected: model.bytes, to: partial, progress: progress).run(model.url, configuration: configuration)
        do { try install(model, from: partial) } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    /// Checks the whole file and only then gives it its name.
    func install(_ model: WhisperModel, from partial: URL) throws {
        guard try Self.checksum(partial) == model.sha256 else { throw WhisperError.checksum }
        do {
            var target = path(model)
            _ = try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: partial, to: target)
            var values = URLResourceValues()
            // It can be downloaded again at any time.
            values.isExcludedFromBackup = true
            try? target.setResourceValues(values)
        } catch { throw WhisperError.disk }
    }

    static func checksum(_ file: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw WhisperError.disk }
        defer { try? handle.close() }
        var hash = SHA256()
        while let piece = try autoreleasepool(invoking: { try handle.read(upToCount: 8 << 20) }), !piece.isEmpty {
            try Task.checkCancellation()
            hash.update(data: piece)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// One download straight to disk. It carries nothing about the user, and follows a redirect only to HTTPS.
    private final class Fetch: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let expected: Int64, target: URL, progress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Void, Error>?, problem: Error?, shown = -1

        init(expected: Int64, to target: URL, progress: @escaping @Sendable (Double) -> Void) {
            (self.expected, self.target, self.progress) = (expected, target, progress)
        }

        func run(_ url: URL, configuration: URLSessionConfiguration) async throws {
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 6 * 3600
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let task = session.downloadTask(with: url)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.withLock { waiting = continuation }
                    task.resume()
                }
            } onCancel: { task.cancel() }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > expected { return downloadTask.cancel() }
            let share = Double(totalBytesWritten) / Double(expected), step = Int(share * 200)
            let isNews = lock.withLock { () -> Bool in
                defer { shown = max(shown, step) }
                return step > shown
            }
            if isNews { progress(min(share, 1)) }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            let failure: Error? = status != 200 ? WhisperError.download(status)
                : (try? FileManager.default.moveItem(at: location, to: target)) == nil ? WhisperError.disk : nil
            lock.withLock { problem = failure }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, problem) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?) in
                defer { waiting = nil }
                return (waiting, self.problem)
            }
            if let error {
                let isCancelled = (error as? URLError)?.code == .cancelled
                continuation?.resume(throwing: isCancelled ? CancellationError() : WhisperError.offline)
            } else if let problem { continuation?.resume(throwing: problem) } else { continuation?.resume() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url?.scheme == "https" ? request : nil)
        }
    }
}
