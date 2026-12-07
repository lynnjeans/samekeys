import Foundation
import Observation

/// The copies SameKeys has kept, newest first. Pinned items never count
/// against the limits and are never dropped.
@MainActor
@Observable
final class ClipboardHistory {
    private(set) var items: [ClipboardItem] = [] {
        didSet { onChange?(items) }
    }

    /// Called after every change, with the items as they now are.
    @ObservationIgnored var onChange: (([ClipboardItem]) -> Void)?

    /// How many unpinned items are kept.
    var limit: Int {
        didSet { trim() }
    }

    /// How many bytes the unpinned items may take up together, on disk.
    /// Screenshots run to 10 MB each; without this, 200 of them took
    /// half a gigabyte (SK-313).
    let maximumTotalSize: Int

    static let defaultMaximumTotalSize = 200 * 1024 * 1024

    init(items: [ClipboardItem] = [], limit: Int = 200, maximumTotalSize: Int = defaultMaximumTotalSize) {
        self.items = items
        self.limit = limit
        self.maximumTotalSize = maximumTotalSize
        trim()
    }

    /// Adds a copy at the top. The same contents copied again move up
    /// instead of appearing twice, keeping their pin and their id; the id
    /// kept is returned, so the caller can delete what it wrote for the
    /// new one.
    @discardableResult
    func add(_ item: ClipboardItem) -> ClipboardItem.ID {
        var item = item
        var updated = items
        if let index = updated.firstIndex(where: { $0.hasSameContents(as: item) }) {
            item.isPinned = updated[index].isPinned
            item.id = updated[index].id
            item.thumbnail = updated[index].thumbnail
            updated.remove(at: index)
        }
        updated.insert(item, at: 0)
        // One change, saved once: removing the old place first would save
        // a history without the item and delete its contents.
        items = updated
        trim()
        return item.id
    }

    func setPinned(_ id: ClipboardItem.ID, _ pinned: Bool) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned = pinned
        // Unpinning can put the history over its limit.
        trim()
    }

    func remove(_ id: ClipboardItem.ID) {
        items.removeAll { $0.id == id }
    }

    /// Empties the history, keeping pinned items.
    func clear() {
        items.removeAll { !$0.isPinned }
    }

    /// Drops the oldest unpinned items beyond the limit or the total size.
    /// The newest copy always stays.
    private func trim() {
        var unpinned = 0
        var size = 0
        let kept = items.filter { item in
            guard !item.isPinned else { return true }
            unpinned += 1
            size += item.size
            return unpinned <= limit && (unpinned == 1 || size <= maximumTotalSize)
        }
        // Assigned only when something goes, so a no-op saves nothing.
        if kept.count != items.count { items = kept }
    }
}
