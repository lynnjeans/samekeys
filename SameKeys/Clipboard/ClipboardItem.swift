import AppKit
import CryptoKit
import Foundation
import ImageIO

/// One copy, as the history keeps it in memory: what the list and search
/// need, not the copy itself. The contents, in every form they were copied
/// in, stay on disk in the `ClipboardStore` and are read back only when the
/// item is pasted (SK-313). A history of screenshots once held half a
/// gigabyte in memory this way.
struct ClipboardItem: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var date: Date
    /// The app it was copied from, when known.
    var sourceBundleID: String?
    var isPinned = false
    /// The pasteboard types it was copied in, from `keptTypes`.
    var types: [String]
    /// The plain text, cut to `textLimit` characters, if it has any.
    var text: String?
    /// The copied file's URL, for a file.
    var fileURL: URL?
    /// The contents' size in bytes, every form together.
    var size: Int
    /// A hash of the contents, to tell when the same thing is copied again.
    var digest: String
    /// A small PNG preview, for an image. Kept in a file of its own, not in
    /// the index.
    var thumbnail: Data?

    private enum CodingKeys: String, CodingKey {
        case id, date, sourceBundleID, isPinned, types, text, fileURL, size, digest
    }

    /// The forms kept, in the order they are offered back. Anything else an
    /// app puts on the pasteboard, such as private formats, is left out.
    static let keptTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .png, .tiff, .rtf, .html, .string,
    ]

    /// How much of the text is kept in memory, for the preview and search.
    static let textLimit = 4096

    /// The longer side of a thumbnail, in pixels.
    static let thumbnailSize = 96

    /// Describes `contents` without keeping them. Making the thumbnail
    /// decodes the image, so this belongs off the main thread for images.
    init(id: UUID = UUID(), date: Date, sourceBundleID: String? = nil, contents: [String: Data], isPinned: Bool = false) {
        self.id = id
        self.date = date
        self.sourceBundleID = sourceBundleID
        self.isPinned = isPinned
        types = Self.keptTypes.map(\.rawValue).filter { contents[$0] != nil }
        text = contents[NSPasteboard.PasteboardType.string.rawValue]
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { String($0.prefix(Self.textLimit)) }
        fileURL = contents[NSPasteboard.PasteboardType.fileURL.rawValue]
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap(URL.init(string:))
        size = contents.values.reduce(0) { $0 + $1.count }
        digest = Self.digest(of: contents)
        thumbnail = (contents[NSPasteboard.PasteboardType.png.rawValue]
            ?? contents[NSPasteboard.PasteboardType.tiff.rawValue])
            .flatMap(Self.thumbnail(of:))
    }

    enum Kind: Sendable {
        case text, richText, image, file
    }

    var kind: Kind {
        let types = Set(types)
        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) { return .file }
        if types.contains(NSPasteboard.PasteboardType.png.rawValue)
            || types.contains(NSPasteboard.PasteboardType.tiff.rawValue) { return .image }
        if types.contains(NSPasteboard.PasteboardType.rtf.rawValue)
            || types.contains(NSPasteboard.PasteboardType.html.rawValue) { return .richText }
        return .text
    }

    /// Whether this is the same copy as `other`, ignoring when and where:
    /// copying the same thing again moves it to the top instead of adding it.
    func hasSameContents(as other: ClipboardItem) -> Bool {
        digest == other.digest
    }

    private static func digest(of contents: [String: Data]) -> String {
        var hash = SHA256()
        for type in contents.keys.sorted() {
            hash.update(data: Data(type.utf8))
            withUnsafeBytes(of: contents[type]!.count.littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: contents[type]!)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func thumbnail(of image: Data) -> Data? {
        // No cache: the full image is decoded once, for the thumbnail only.
        guard let source = CGImageSourceCreateWithData(image as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: false,
                  kCGImageSourceThumbnailMaxPixelSize: thumbnailSize,
              ] as CFDictionary) else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }
}
