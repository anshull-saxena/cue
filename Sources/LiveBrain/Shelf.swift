import AppKit
import CoreImage

/// What Cue holds for the user between two places: a picture of the screen, what was selected, or text it wrote. In memory
/// only, for as long as the session runs. The clipboard is borrowed for the moment of a copy or a paste and then given back.
@MainActor public final class Shelf {
    struct Item {
        let name: String, about: String
        /// One dictionary for each thing, such as each copied file, with everything the app put there.
        let contents: [[NSPasteboard.PasteboardType: Data]]
        var size: Int { contents.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } } }
    }
    private(set) var items: [Item] = []
    static let most = 12, largest = 200_000_000
    /// Managers of clipboard history leave these out, and password managers mark what they copy with the second.
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType"), concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let board: NSPasteboard, folder: URL
    init(board: NSPasteboard = .general,
         folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("cue-shelf-\(ProcessInfo.processInfo.processIdentifier)")) {
        (self.board, self.folder) = (board, folder)
    }

    /// The newest with this name. A model that does not remember the name means the last thing.
    func item(_ name: String) -> Item? {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        return items.last { $0.name.lowercased() == name } ?? (["", "last", "it"].contains(name) ? items.last : nil)
    }

    /// For the model, with every request.
    var block: String? {
        guard !items.isEmpty else { return nil }
        return "On your shelf, ready for put:\n" + items.map { "- \($0.name): \($0.about)" }.joined(separator: "\n")
    }

    private func add(_ name: String, _ about: String, _ contents: [[NSPasteboard.PasteboardType: Data]]) -> Bool {
        let name = String(name.trimmingCharacters(in: .whitespaces).prefix(60)), item = Item(name: name.isEmpty ? "item \(items.count + 1)" : name, about: about, contents: contents)
        guard item.size <= Self.largest else { return false }
        items.removeAll { $0.name.lowercased() == item.name.lowercased() }
        items.append(item)
        while items.count > Self.most || items.reduce(0, { $0 + $1.size }) > Self.largest { items.removeFirst() }
        return true
    }

    // MARK: Taking

    func keep(picture: CGImage, as name: String) -> Bool {
        guard let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else { return false }
        return add(name, "picture, \(picture.width) x \(picture.height)", [[.png: png]])
    }

    func keep(text: String, as name: String) -> Bool { add(name, "text, \(text.count) characters", [[.string: Data(text.utf8)]]) }

    enum Copied: Equatable { case kept(String), nothing, secret, tooBig }
    /// After cmd+c. `before` is the count of the clipboard from before it.
    func keepCopied(since before: Int, as name: String) async -> Copied {
        let deadline = Date().addingTimeInterval(0.8)
        while board.changeCount == before, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        guard board.changeCount != before else { return .nothing }
        // Some apps clear first and write a moment later.
        while (board.pasteboardItems ?? []).isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        borrowed?.count = board.changeCount
        let found = board.pasteboardItems ?? []
        guard !found.isEmpty else { return .nothing }
        guard !found.contains(where: { $0.types.contains(Self.concealed) }) else { return .secret }
        let contents = Self.contents(of: found), files = found.filter { $0.types.contains(.fileURL) }.count
        let text = found.compactMap { $0.string(forType: .string) }.joined(separator: "\n")
        let about = files > 0 ? "\(files) file\(files == 1 ? "" : "s")" : found.contains { $0.types.contains(.png) || $0.types.contains(.tiff) } && text.isEmpty
            ? "picture" : "text, \(text.count) characters"
        return add(name, about, contents) ? .kept(about) : .tooBig
    }

    // MARK: The clipboard of the user

    /// `count` is the clipboard as Cue left it, `original` as the user did.
    private var borrowed: (contents: [[NSPasteboard.PasteboardType: Data]], original: Int, count: Int)?
    private var giveBack: Task<Void, Never>?
    var changeCount: Int { board.changeCount }

    private static func contents(of items: [NSPasteboardItem]) -> [[NSPasteboard.PasteboardType: Data]] {
        items.map { item in Dictionary(uniqueKeysWithValues: Set(item.types).compactMap { type in item.data(forType: type).map { (type, $0) } }) }
    }

    private func write(_ contents: [[NSPasteboard.PasteboardType: Data]], isOurs: Bool) {
        board.clearContents()
        board.writeObjects(contents.map { content in
            let item = NSPasteboardItem()
            content.forEach { item.setData($1, forType: $0) }
            if isOurs { item.setData(Data(), forType: Self.transient) }
            return item
        })
    }

    /// Remembers what the user has copied, once until it is given back.
    func borrow() {
        giveBack?.cancel()
        giveBack = nil
        if borrowed == nil { borrowed = (Self.contents(of: board.pasteboardItems ?? []), board.changeCount, board.changeCount) }
    }

    func load(_ item: Item) {
        borrow()
        write(item.contents, isOurs: true)
        borrowed?.count = board.changeCount
    }

    /// An app may take a moment to read what was pasted. When the user has copied something themselves meanwhile, that stays.
    func release(after seconds: Double) {
        giveBack?.cancel()
        giveBack = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))) != nil else { return }
            self?.restore()
        }
    }

    func restore() {
        guard let old = borrowed else { return }
        borrowed = nil
        if board.changeCount == old.count, old.count != old.original { write(old.contents, isOurs: false) }
    }

    // MARK: A file

    /// For a window that only takes files. Gone with the session.
    func file(of item: Item) -> URL? {
        if let data = item.contents.first?[.fileURL], let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
        let type: (NSPasteboard.PasteboardType, String) = item.contents.first?[.png] != nil ? (.png, "png") : item.contents.first?[.tiff] != nil ? (.tiff, "tiff") : (.string, "txt")
        guard let data = item.contents.first?[type.0] else { return nil }
        let safe = String(item.name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        let url = folder.appendingPathComponent(safe + "." + type.1)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch { return nil }
    }

    func clear() {
        giveBack?.cancel()
        restore()
        items = []
        try? FileManager.default.removeItem(at: folder)
    }
}

extension LiveFrame {
    /// The screen, or a part of it in pixels of the 1280 image, as sharp as it was captured. Without Cue's own windows.
    func picture(of region: CGRect? = nil) -> CGImage? {
        let source: CIImage, scale: CGFloat
        if let buffer = original?.buffer {
            source = CIImage(cvPixelBuffer: buffer)
            scale = CGFloat(CVPixelBufferGetWidth(buffer)) / geometry.pixels.width
        } else if let image = CIImage(data: jpeg) {
            (source, scale) = (image, image.extent.width / geometry.pixels.width)
        } else { return nil }
        var cut = source.extent
        if let region {
            cut = CGRect(x: region.minX * scale, y: source.extent.height - region.maxY * scale, width: region.width * scale, height: region.height * scale)
                .integral.intersection(source.extent)
        }
        guard cut.width >= 1, cut.height >= 1 else { return nil }
        return OriginalBuffer.context.createCGImage(source, from: cut, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}
