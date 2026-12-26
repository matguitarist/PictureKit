import Foundation

/// What happens to a file a new one replaces.
public enum Disposal: Sendable, Hashable {
    /// To the Trash, where the person can get it back. The default for anything the person put there.
    case trash
    /// Deleted: caches, and files only the app ever made.
    case delete
    /// Left where it is.
    case keep

    /// Moves `url` to the Trash and returns where it is there. When two threads make a process's first moves at the same
    /// moment, macOS refuses one ("Directory not found") though the file is there, so moves take turns here. An app that
    /// also moves its own files to the Trash calls this instead of `trashItem`, to share the turn.
    ///
    /// The lock is on `FileManager.default` because ArchiveKit (0.4.1 or later) takes its turn there too, and neither kit
    /// knows the other: a lock of our own wouldn't stop its moves.
    @discardableResult
    public static func moveToTrash(_ url: URL) throws -> URL {
        let turn = FileManager.default
        objc_sync_enter(turn)
        defer { objc_sync_exit(turn) }
        var inTrash: NSURL?
        try turn.trashItem(at: url, resultingItemURL: &inTrash)
        return inTrash as URL? ?? url
    }

    func apply(to url: URL) {
        switch self {
        case .trash: _ = try? Self.moveToTrash(url)
        case .delete: try? FileManager.default.removeItem(at: url)
        case .keep: break
        }
    }

    /// Puts `replacement`, a finished file in the same folder, at `url`; a file already there goes per `self`
    /// (`.keep` overwrites it). The old file is only let go once the new one is in place, so a failure at any step
    /// leaves one of the two whole. A trashed file is named "<name> (replaced)" in the Trash.
    func replace(_ url: URL, with replacement: URL) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            try fileManager.moveItem(at: replacement, to: url)
            return
        }
        guard self == .trash else {
            _ = try fileManager.replaceItemAt(url, withItemAt: replacement)
            return
        }
        let backup = Self.unused("\(url.deletingPathExtension().lastPathComponent) (replaced)", url.pathExtension,
                                 in: url.deletingLastPathComponent())
        _ = try fileManager.replaceItemAt(url, withItemAt: replacement, backupItemName: backup.lastPathComponent,
                                          options: .withoutDeletingBackupItem)
        // Should the Trash refuse it, it stays beside the new file: nothing the person put there is ever deleted.
        _ = try? Self.moveToTrash(backup)
    }

    /// `name.ext` in `folder`, or `name 2.ext`, `name 3.ext`… the first not taken.
    static func unused(_ name: String, _ ext: String, in folder: URL) -> URL {
        var candidate = folder.appending(path: name).appendingPathExtension(ext)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appending(path: "\(name) \(number)").appendingPathExtension(ext)
            number += 1
        }
        return candidate
    }

    /// A hidden path beside `url` to write a file before it replaces `url`.
    static func temporary(beside url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).\(url.pathExtension)")
    }
}

/// Pictures kept as files named by what they belong to, whatever their format: `Covers/<id>` is `<id>.heic` today and
/// may be `<id>.png` from an older version.
public enum PictureFile {
    /// Most compact first, the order a picture is looked for in.
    public static let imageExtensions = ["heic", "webp", "avif", "png", "jpg", "jpeg", "gif", "tiff", "bmp"]

    /// Set on a file converting didn't make smaller, so it isn't tried again.
    public static let checkedAttribute = "com.matguitarist.picturekit.checked"

    /// The files already there for `base`, in any picture format, most compact first.
    public static func existing(base: URL, extensions: [String] = imageExtensions) -> [URL] {
        extensions.map { base.appendingPathExtension($0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The first picture there for `base`.
    public static func find(base: URL) -> URL? { existing(base: base).first }

    /// Writes `data` as `base` plus the extension its format takes, converted to `style` (nil writes it as it is, or
    /// as a lossless PNG when its format has no file extension of its own).
    /// An earlier picture at `base`, in any format, goes per `replaced` (`.keep` keeps those in another format and
    /// overwrites one in the same format). The folder is made when missing. Throws when `data` isn't a picture:
    /// nothing is written or removed then.
    @discardableResult
    public static func store(_ data: Data, at base: URL, style: PictureStyle?, replaced: Disposal = .trash) throws -> URL {
        let picture: ConvertedPicture
        if let style {
            picture = try Pictures.convert(data, to: style)
        } else {
            guard let info = Pictures.info(data) else { throw PictureError.unreadable }
            if let type = info.type, Pictures.hasFileExtension(type) {
                picture = ConvertedPicture(data: data, width: info.width, height: info.height, type: type, converted: false)
            } else {
                // A type ImageIO reads but that has no file extension (a Windows cursor): kept as a lossless PNG
                // rather than as bytes named after a type they aren't.
                picture = try Pictures.convert(data, to: PictureStyle(format: .png, onlyWhenSmaller: false))
            }
        }
        try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        let destination = base.appendingPathExtension(picture.fileExtension)
        // Written in full first; earlier pictures go only once it's in place.
        let temporary = Disposal.temporary(beside: destination)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try picture.data.write(to: temporary)
        try replaced.replace(destination, with: temporary)
        for old in existing(base: base) where old.pathExtension.lowercased() != destination.pathExtension.lowercased() { replaced.apply(to: old) }
        return destination
    }

    /// Copies the picture at `url` to `base`, converted to `style`. A file that isn't a picture (a video, a PDF) is
    /// copied as it is, with its own extension, without reading it into memory.
    @discardableResult
    public static func copy(_ url: URL, to base: URL, style: PictureStyle?, replaced: Disposal = .trash) throws -> URL {
        if Pictures.info(at: url) != nil {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > Pictures.largestFile {
                throw PictureError.tooLarge
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return try store(data, at: base, style: style, replaced: replaced)
        }
        try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        let ext = url.pathExtension.lowercased()
        let destination = ext.isEmpty ? base : base.appendingPathExtension(ext)
        let temporary = Disposal.temporary(beside: destination)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: url, to: temporary)
        try replaced.replace(destination, with: temporary)
        for old in existing(base: base) where old.pathExtension.lowercased() != destination.pathExtension.lowercased() {
            replaced.apply(to: old)
        }
        return destination
    }

    /// Whether a picture file is worth converting to `style`: not in its format yet, and not tried before (by
    /// PictureKit, or by an app's own older attribute in `alsoChecked`).
    public static func isWorthCompressing(_ url: URL, to style: PictureStyle, alsoChecked: [String] = []) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard imageExtensions.contains(ext), ext != style.format.fileExtension, !(style.format == .jpeg && ext == "jpeg") else { return false }
        if ([checkedAttribute] + alsoChecked).contains(where: { hasAttribute($0, url) }) { return false }
        // One beside it already has the name it would take.
        return !FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension(style.format.fileExtension).path)
    }

    /// Rewrites a picture file in `style` beside it, then disposes of the original. Returns the new file, or nil when
    /// it was left as it was; a file converting doesn't make smaller, or that can't be read, is marked so it isn't
    /// tried again.
    @discardableResult
    public static func compress(_ url: URL, to style: PictureStyle, original: Disposal = .trash) -> URL? {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > Pictures.largestFile {
            mark(url)
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard let picture = try? Pictures.convert(data, to: style), picture.converted else {
            mark(url)
            return nil
        }
        let destination = url.deletingPathExtension().appendingPathExtension(picture.fileExtension)
        guard destination != url, !FileManager.default.fileExists(atPath: destination.path),
              (try? picture.data.write(to: destination, options: .atomic)) != nil else { return nil }
        original.apply(to: url)
        return destination
    }

    /// Marks a file as tried, so `isWorthCompressing` skips it.
    public static func mark(_ url: URL, attribute: String = checkedAttribute) {
        _ = setxattr(url.path, attribute, [1], 1, 0, 0)
    }

    static func hasAttribute(_ name: String, _ url: URL) -> Bool {
        getxattr(url.path, name, nil, 0, 0, 0) >= 0
    }
}
