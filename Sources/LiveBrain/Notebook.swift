import Foundation

/// What the user asked Cue to log or remember: one plain file on this Mac that they can open, copy and delete. Only a
/// `save_note` writes here, never a transcript, a screenshot or the notes a task takes for itself.
public struct Notebook: Sendable {
    public static var defaultFile: String { NSHomeDirectory() + "/Library/Application Support/Cue/Notes.md" }
    public let file: String
    public init(file: String = Notebook.defaultFile) { self.file = file }

    static let longest = 4000

    /// Returns once it is on the disk. False when it could not be written.
    func save(_ text: String, at date: Date = Date()) -> Bool {
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.longest))
        guard !text.isEmpty else { return false }
        let manager = FileManager.default, format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        let entry = "- **\(format.string(from: date))** " + text.replacingOccurrences(of: "\n", with: "\n  ") + "\n"
        do {
            try manager.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            if !manager.fileExists(atPath: file) {
                guard manager.createFile(atPath: file, contents: Data("# Cue notes\n\n".utf8), attributes: [.posixPermissions: 0o600]) else { return false }
            }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(entry.utf8))
            try handle.synchronize()
            return true
        } catch { return false }
    }
}
