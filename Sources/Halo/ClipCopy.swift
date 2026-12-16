// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import ImageIO
import HaloCore
import UniformTypeIdentifiers

/// One copy in the clip queue, and what the shelf shows for it.
final class ClipCopy {
    let items: [[(type: String, data: Data)]]
    /// The paired Mac's name when the copy came from it.
    let from: String?
    /// For the shelf: the first line of text, a file's name, or nil for an image.
    private let copiedTitle: String?
    let thumbnail: NSImage?
    let preparedDragImage: ImageDrag.Image?
    /// Looks like a key: shown without its contents, and left out of a batch carried to the other Mac.
    let hidden: Bool

    init(items: [[(type: String, data: Data)]], from: String?, title: String?, thumbnail: NSImage?,
         preparedDragImage: ImageDrag.Image? = nil, hidden: Bool) {
        self.items = items
        self.from = from
        copiedTitle = title
        self.thumbnail = hidden ? nil : thumbnail
        self.preparedDragImage = preparedDragImage
        self.hidden = hidden
    }

    /// A copied file stands in for text or a picture the copy does not have.
    convenience init(items: [[(type: String, data: Data)]], from: String?, preview: (title: String?, thumbnail: NSImage?),
                     file: (title: String, icon: NSImage)? = nil, preparedDragImage: ImageDrag.Image? = nil, hidden: Bool) {
        self.init(items: items, from: from, title: preview.title ?? file?.title, thumbnail: preview.thumbnail ?? file?.icon,
                  preparedDragImage: preparedDragImage, hidden: hidden)
    }

    /// Looked up when shown, on the main thread, as the app's language can change.
    var title: String? { hidden ? L("Key · Hidden") : copiedTitle }

    /// Shown when there is no thumbnail.
    var symbol: String { hidden ? "lock.fill" : title != nil ? "text.alignleft" : "doc.on.clipboard" }

    /// A hidden copy goes back marked as concealed, so clipboard histories that honour the marker leave it out.
    func pasteboardItems() -> [NSPasteboardItem] {
        let items = hidden ? items.map { $0 + [("org.nspasteboard.ConcealedType", Data())] } : items
        return items.map(NSPasteboardItem.init)
    }

    /// The image a drag offers as a file, for a copy that is one image and not a file.
    var dragImage: ImageDrag.Image? { ImageDrag.Image.single(items).flatMap { preparedDragImage ?? ImageDrag.Image($0) } }

    /// The copy as dragged out of the shelf. An image that is not a file also offers a file: web pages and apps
    /// built on them (Chrome, Claude, Slack) take a dropped image only as a file, and a file promise does not reach
    /// them. The file is written only when an app asks for it during the drag (see `DragFiles`).
    func draggingWriters(id: UUID) -> [NSPasteboardWriting] {
        // A key goes as itself, with its mark: the image writer offers the raw types.
        guard !hidden, dragImage != nil, let types = items.first else { return pasteboardItems() }
        return [ImageDrag(id: id, copy: self, types: types.map { .init($0.type) })]
    }
}

/// Offer the original formats and a file URL lazily. AppKit can retain the writer after a drop, so the queue alone
/// keeps the image data alive.
final class ImageDrag: NSObject, NSPasteboardWriting {
    struct Image {
        let type: UTType
        let data: Data
        private init(type: UTType, data: Data) {
            self.type = type
            self.data = data
        }

        /// PNG as it was (also what screenshot tools built with Qt write under their own type), JPEG, HEIC or GIF;
        /// TIFF is the fallback when there is no smaller representation.
        init?(_ types: [(type: String, data: Data)]) {
            let kinds: [(String, UTType)] = [("public.png", .png), ("com.trolltech.anymime.image--png", .png),
                                              ("public.jpeg", .jpeg), ("public.heic", .heic), ("com.compuserve.gif", .gif),
                                              ("public.tiff", .tiff)]
            for (name, type) in kinds {
                if let data = types.first(where: { $0.type == name })?.data {
                    self.init(type: type, data: data)
                    return
                }
            }
            return nil
        }

        /// The copy's only item, if it has one and it is not a file.
        static func single(_ items: [[(type: String, data: Data)]]) -> [(type: String, data: Data)]? {
            guard items.count == 1, let first = items.first, !first.contains(where: { $0.type == "public.file-url" }) else { return nil }
            return first
        }

        /// Prepare the browser-friendly image on the collector's worker, keeping the original pasteboard data.
        static func prepare(_ items: [[(type: String, data: Data)]], availableBytes: Int) -> Image? {
            guard availableBytes > 0, let first = single(items), let image = Image(first), image.type == .tiff,
                  let png = ClipPreview.png(for: image.data), png.count <= availableBytes else { return nil }
            return Image(type: .png, data: png)
        }
    }

    private let id: UUID
    private weak var copy: ClipCopy?
    private let types: [NSPasteboard.PasteboardType]

    init(id: UUID, copy: ClipCopy, types: [NSPasteboard.PasteboardType]) {
        self.id = id
        self.copy = copy
        self.types = types
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        types + [.fileURL]
    }

    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        .promised
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard let copy, let types = copy.items.first else { return nil }
        guard type == .fileURL else { return types.first { $0.type == type.rawValue }?.data }
        guard let image = copy.dragImage else { return nil }
        return DragFiles.file(id: id, ext: image.type.preferredFilenameExtension ?? "png", data: image.data)
            .map { NSString(string: $0.absoluteString) }
    }
}

/// Files for images dragged out of the shelf. Each lasts as long as its copy stays in the queue, as the app it was
/// dropped on may read it after the drop.
enum DragFiles {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Halo Drags", isDirectory: true)
    private static let lock = NSLock()
    private static var liveIDs: Set<UUID> = []

    /// The copy's file, written the first time it is asked for; dragged again, the same file is given.
    static func file(id: UUID, ext: String, data: Data) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard liveIDs.contains(id) else { return nil }
        let folder = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        if let name = try? FileManager.default.contentsOfDirectory(atPath: folder.path).first {
            return folder.appendingPathComponent(name)
        }
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = folder.appendingPathComponent("\(L("Image")) \(format.string(from: Date())).\(ext)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Self.folder.path)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    /// Removes the files of copies no longer in the queue; with none kept, the folder itself.
    static func keep(_ ids: [UUID]) {
        lock.lock()
        defer { lock.unlock() }
        liveIDs = Set(ids)
        if ids.isEmpty {
            try? FileManager.default.removeItem(at: folder)
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let kept = Set(ids.map(\.uuidString))
        for name in names where !kept.contains(name) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }
}

extension NSPasteboardItem {
    convenience init(_ types: [(type: String, data: Data)]) {
        self.init()
        for (type, data) in types { setData(data, forType: .init(type)) }
    }
}
