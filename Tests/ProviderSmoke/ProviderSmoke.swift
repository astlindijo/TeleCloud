import FileProvider
import Foundation
@testable import TeleCloudCore

// The real enumerator runs its callbacks on background tasks. Wait for exactly one
// page/batch before reading the observer, and fail promptly on a missing callback.
private final class Observer: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver {
    let suggestedPageSize = 1
    let suggestedBatchSize: Int
    private let finished = DispatchSemaphore(value: 0)
    private var error: Error?
    private(set) var items: [NSFileProviderItem] = []
    private(set) var deleted: [NSFileProviderItemIdentifier] = []
    private(set) var next: NSFileProviderPage?
    private(set) var anchor: NSFileProviderSyncAnchor?
    private(set) var more = false

    init(batchSize: Int = 1) { suggestedBatchSize = batchSize }

    func didEnumerate(_ items: [NSFileProviderItem]) { self.items += items }
    func didUpdate(_ items: [NSFileProviderItem]) { self.items += items }
    func didDeleteItems(withIdentifiers ids: [NSFileProviderItemIdentifier]) { deleted += ids }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        next = nextPage
        finished.signal()
    }

    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        self.anchor = anchor
        more = moreComing
        finished.signal()
    }

    func finishEnumeratingWithError(_ error: Error) {
        self.error = error
        finished.signal()
    }

    func wait() throws {
        precondition(finished.wait(timeout: .now() + 5) == .success, "Missing File Provider callback")
        if let error { throw error }
    }
}

private extension FileProviderEnumerator {
    func readPage(_ page: NSFileProviderPage) throws -> Observer {
        let observer = Observer()
        enumerateItems(for: observer, startingAt: page)
        try observer.wait()
        return observer
    }

    func changes(_ anchor: NSFileProviderSyncAnchor, limit: Int = 1) throws -> Observer {
        let observer = Observer(batchSize: limit)
        enumerateChanges(for: observer, from: anchor)
        try observer.wait()
        return observer
    }

    func current() throws -> NSFileProviderSyncAnchor {
        let observer = Observer()
        currentSyncAnchor { observer.finishEnumeratingChanges(upTo: $0!, moreComing: false) }
        try observer.wait()
        return observer.anchor!
    }
}

@main
private enum ProviderSmoke {
    static func main() throws {
        let db = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("metadata.sqlite3")
        let writer = try MetadataStore(url: db)
        let reader = try MetadataStore(url: db)
        let root = FileProviderEnumerator(container: .rootContainer, store: .success(reader))
        let working = FileProviderEnumerator(container: .workingSet, store: .success(reader))
        let folder = item("Projects", folder: true)
        let folderID = NSFileProviderItemIdentifier.driveIdentifier(folder.id)
        let nested = FileProviderEnumerator(container: folderID, store: .success(reader))
        defer { [root, working, nested].forEach { $0.invalidate() } }

        let rootItem = FileProviderItem(rootDisplayName: "TeleCloud")
        precondition(rootItem.itemIdentifier == .rootContainer && rootItem.parentItemIdentifier == .rootContainer)
        precondition(rootItem.contentPolicy == .downloadLazilyAndEvictOnRemoteUpdate)
        var file = item("Readme.txt")
        let child = item("Nested.txt", parent: folder.id)
        let documentID = NSFileProviderItemIdentifier.driveIdentifier(file.id)
        let initial = Journal(format: 1, operation: UUID(), base: 0, previousOperation: nil,
                              items: [folder, file, child], requestID: nil)
        try writer.rebuild([initial], channel: -1001)
        let byName = NSFileProviderPage(rawValue: NSFileProviderPage.initialPageSortedByName as Data)
        let first = try root.readPage(byName)
        let second = try root.readPage(first.next!)
        precondition(first.items.count == 1 && second.items.count == 1 && second.next == nil)
        precondition(Set((first.items + second.items).map(\.itemIdentifier)) == [folderID, documentID])
        let byDate = NSFileProviderPage(rawValue: NSFileProviderPage.initialPageSortedByDate as Data)
        let nestedPage = try nested.readPage(byDate)
        precondition(nestedPage.items.map(\.filename) == [child.name] && nestedPage.next == nil)
        var cursor: NSFileProviderPage? = byDate
        var all = Set<NSFileProviderItemIdentifier>()
        while let page = cursor {
            let result = try working.readPage(page)
            precondition(result.items.count == 1 && all.insert(result.items[0].itemIdentifier).inserted)
            cursor = result.next
        }
        precondition(all == [folderID, documentID, .driveIdentifier(child.id)])

        let beforePin = try working.current()
        let online = try FileProviderItem(file, store: reader)
        precondition(online.documentSize?.int64Value == file.size && online.filename == file.name)
        precondition(online.creationDate == file.created && online.contentModificationDate == file.modified)
        precondition(online.contentPolicy == .inherited && online.parentItemIdentifier == .rootContainer)
        try writer.setPinned(file.id, pinned: true)
        let pin = try working.changes(beforePin)
        let pinned = pin.items[0] as! FileProviderItem
        precondition(pinned.itemIdentifier == documentID && pinned.contentPolicy == .downloadEagerlyAndKeepDownloaded)
        precondition(pinned.itemVersion.contentVersion == online.itemVersion.contentVersion)
        precondition(pinned.itemVersion.metadataVersion != online.itemVersion.metadataVersion)
        let base = try ProviderVersion.decodeMetadata(pinned.itemVersion.metadataVersion)
        precondition(base == file.metadataVersion && !pin.more)
        try checkActions(online: online, pinned: pinned, folder: rootItem)

        try writer.setPinned(file.id, pinned: false)
        let beforeMove = try working.current()
        file.parent = folder.id
        file.name = "Moved.txt"
        file.metadataVersion += 1
        try commit(file, to: writer)
        let unpin = try working.changes(pin.anchor!)
        precondition(unpin.more && unpin.anchor == beforeMove)
        precondition(unpin.items.first?.itemVersion?.metadataVersion == online.itemVersion.metadataVersion)
        let moved = try working.changes(unpin.anchor!)
        let update = moved.items[0] as! FileProviderItem
        precondition(!moved.more && update.itemIdentifier == documentID && update.parentItemIdentifier == folderID)
        precondition(update.filename == file.name && update.itemVersion.contentVersion == online.itemVersion.contentVersion)
        precondition(update.itemVersion.metadataVersion != online.itemVersion.metadataVersion)
        for container in [root, nested] {
            let move = try container.changes(beforeMove)
            precondition(move.items.map(\.itemIdentifier) == [documentID] && move.deleted.isEmpty)
        }
        file.deleted = true
        file.chunks = []
        file.sha256 = nil
        file.metadataVersion += 1
        try commit(file, to: writer)
        let removed = try nested.changes(beforeMove, limit: 10)
        precondition(removed.items.isEmpty && removed.deleted == [documentID] && !removed.more)
        let unaffected = try root.changes(moved.anchor!)
        precondition(unaffected.items.isEmpty && unaffected.deleted.isEmpty && unaffected.anchor == removed.anchor)
        let empty = try working.changes(removed.anchor!)
        precondition(!empty.more && empty.anchor == removed.anchor && empty.items.isEmpty && empty.deleted.isEmpty)

        try writer.rebuild([initial], channel: -1001)
        do {
            _ = try root.readPage(first.next!)
            preconditionFailure("A stale page survived a database rebuild")
        } catch let error as NSFileProviderError { precondition(error.code == .pageExpired) }
        do {
            _ = try working.changes(beforePin)
            preconditionFailure("A stale anchor survived a database rebuild")
        } catch let error as NSFileProviderError { precondition(error.code == .syncAnchorExpired) }
        print("File Provider offline checks passed")
    }

    private static func checkActions(online: FileProviderItem, pinned: FileProviderItem, folder: FileProviderItem) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "Config/Provider-Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        let config = plist["NSExtension"] as! [String: Any]
        let actions = config["NSExtensionFileProviderActions"] as! [[String: String]]
        func enabled(_ selection: [FileProviderItem]) -> [String] {
            actions.compactMap { entry in
                let rule = NSPredicate(format: entry["NSExtensionFileProviderActionActivationRule"]!)
                guard rule.evaluate(with: ["fileproviderItems": selection]) else { return nil }
                return entry["NSExtensionFileProviderActionIdentifier"]
            }
        }
        precondition(enabled([online]) == ["com.telecloud.TeleCloud.keepDownloaded"])
        precondition(enabled([pinned]) == ["com.telecloud.TeleCloud.allowOnlineOnly"])
        precondition(enabled([online, pinned]).isEmpty && enabled([folder]).isEmpty && enabled([]).isEmpty)
    }

    private static func item(_ name: String, parent: UUID = DriveItem.rootID, folder: Bool = false) -> DriveItem {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let hash = String(repeating: "a", count: 64)
        let chunks = folder ? [] : [DriveChunk(message: 42, size: 42, sha256: hash)]
        return DriveItem(id: UUID(), parent: parent, name: name, isFolder: folder,
                         type: folder ? "inode/directory" : "text/plain", size: folder ? 0 : 42,
                         created: date, modified: date, contentVersion: 1, metadataVersion: 1,
                         deleted: false, channel: -1001, chunks: chunks, sha256: folder ? nil : hash, encrypted: false)
    }

    private static func commit(_ item: DriveItem, to store: MetadataStore) throws {
        let head = try store.head()
        let pending = Pending(operation: UUID(), base: head.revision, previousOperation: head.operation,
                              items: [item], sourceName: nil, channel: item.channel, requestID: nil)
        try store.save(pending)
        try store.commit(pending)
    }
}
