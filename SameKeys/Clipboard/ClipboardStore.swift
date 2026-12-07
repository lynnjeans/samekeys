import Foundation
import OSLog

/// Keeps the clipboard history on disk, in
/// `~/Library/Application Support/SameKeys/Clipboard/`.
///
/// Each copy's contents go in a file of their own, written once when the
/// copy is made — off the main thread, as soon as it is read — and deleted
/// when it leaves the history. They are read back only to paste the item,
/// so the history in memory stays small however much it holds (SK-313).
/// An image's thumbnail has a small file of its own. The index holds the
/// order, dates, pins and what the list and search need. The folder is
/// readable by the user only.
struct ClipboardStore: Sendable {
    let folder: URL

    static var defaultFolder: URL {
        URL.sameKeysSupport.appending(path: "Clipboard")
    }

    init(folder: URL = Self.defaultFolder) {
        self.folder = folder
    }

    private var indexURL: URL { folder.appending(path: "index.json") }
    private var itemsFolder: URL { folder.appending(path: "items") }
    private var thumbnailsFolder: URL { folder.appending(path: "thumbnails") }

    private func contentsURL(_ id: UUID) -> URL {
        itemsFolder.appending(path: "\(id.uuidString).plist")
    }

    private func thumbnailURL(_ id: UUID) -> URL {
        thumbnailsFolder.appending(path: "\(id.uuidString).png")
    }

    private struct Index: Codable {
        var version = 2
        var items: [ClipboardItem]
    }

    /// The index before SK-313, which held only the order, dates and pins.
    private struct IndexV1: Decodable {
        struct Entry: Decodable {
            var id: UUID
            var date: Date
            var sourceBundleID: String?
            var isPinned: Bool
        }
        var items: [Entry]
    }

    private struct Version: Decodable {
        var version: Int
    }

    // MARK: Contents

    /// Writes a new copy's contents. Called as soon as the copy is read.
    func writeContents(_ contents: [String: Data], of item: ClipboardItem) throws {
        try prepareFolders()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(contents).write(to: contentsURL(item.id), options: .atomic)
        if let thumbnail = item.thumbnail {
            try thumbnail.write(to: thumbnailURL(item.id), options: .atomic)
        }
    }

    /// An item's contents, in every form it was copied in; nil when its
    /// file is missing or unreadable.
    func contents(of id: UUID) -> [String: Data]? {
        // Mapped, not read: a read of a 10 MB file leaves its buffer with
        // the allocator, which keeps it for reuse, and reading a whole old
        // history at once kept about 100 MB that way.
        guard let data = try? Data(contentsOf: contentsURL(id), options: .alwaysMapped) else { return nil }
        return try? PropertyListDecoder().decode([String: Data].self, from: data)
    }

    /// Deletes an item's files: for a copy that never made it into the
    /// history, such as the same thing copied again.
    func removeContents(of id: UUID) {
        try? FileManager.default.removeItem(at: contentsURL(id))
        try? FileManager.default.removeItem(at: thumbnailURL(id))
    }

    // MARK: History

    /// The saved history, newest first. Entries whose contents file is
    /// missing are dropped, and files no entry names are deleted; nothing
    /// here ever fails loudly. A history saved before SK-313 is described
    /// from its contents once and saved again in the new form.
    func load() -> [ClipboardItem] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let version = (try? JSONDecoder().decode(Version.self, from: data))?.version ?? 0
        var items: [ClipboardItem]
        var migrated = false
        if version >= 2, let index = try? JSONDecoder().decode(Index.self, from: data) {
            let present = Set(ids(in: itemsFolder))
            items = index.items.filter { present.contains($0.id) }
            for index in items.indices {
                items[index].thumbnail = try? Data(contentsOf: thumbnailURL(items[index].id))
            }
            migrated = items.count != index.items.count
        } else if version == 1, let index = try? JSONDecoder().decode(IndexV1.self, from: data) {
            items = index.items.compactMap { entry in
                // One item's contents at a time: an old history can hold
                // hundreds of megabytes.
                autoreleasepool {
                    guard let contents = contents(of: entry.id) else { return nil }
                    return ClipboardItem(id: entry.id, date: entry.date, sourceBundleID: entry.sourceBundleID,
                                         contents: contents, isPinned: entry.isPinned)
                }
            }
            migrated = true
            Logger.clipboard.notice("Clipboard history moved to the index of SK-313: \(items.count, privacy: .public) items")
        } else {
            Logger.clipboard.error("Clipboard index unreadable; starting empty")
            return []
        }
        if migrated {
            do {
                try save(items)
                for item in items where item.thumbnail != nil {
                    try? item.thumbnail?.write(to: thumbnailURL(item.id), options: .atomic)
                }
            } catch {
                Logger.clipboard.error("Could not save the clipboard history: \(String(describing: error), privacy: .public)")
            }
        }
        removeFiles(except: Set(items.map(\.id)))
        return items
    }

    /// Records `items` as the history and deletes the files of the items
    /// the last saved history had and this one does not. Files of copies
    /// written but not yet in the history are left alone.
    func save(_ items: [ClipboardItem]) throws {
        try prepareFolders()
        let previous = (try? Data(contentsOf: indexURL))
            .flatMap { try? JSONDecoder().decode(IndexV1.self, from: $0) }
            .map { Set($0.items.map(\.id)) } ?? []
        try JSONEncoder().encode(Index(items: items)).write(to: indexURL, options: .atomic)
        for id in previous.subtracting(items.map(\.id)) {
            removeContents(of: id)
        }
    }

    private func prepareFolders() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: itemsFolder, withIntermediateDirectories: true)
        try manager.createDirectory(at: thumbnailsFolder, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    private func ids(in folder: URL) -> [UUID] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
    }

    /// Deletes files no item names, left by a copy that was written as the
    /// app quit or by an older version. Only run at launch, before any copy
    /// is being written.
    private func removeFiles(except kept: Set<UUID>) {
        for id in Set(ids(in: itemsFolder) + ids(in: thumbnailsFolder)) where !kept.contains(id) {
            removeContents(of: id)
        }
    }
}
