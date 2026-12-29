import FileProvider
import Foundation
import TeleCloudCore

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let container: NSFileProviderItemIdentifier
    private let store: Result<MetadataStore, Error>
    private let tasks = FileProviderTasks()

    init(container: NSFileProviderItemIdentifier, store: Result<MetadataStore, Error>) {
        self.container = container
        self.store = store
        super.init()
    }

    func invalidate() {
        tasks.invalidate()
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        tasks.start {
            do {
                try Task.checkCancellation()
                let store = try self.store.get()
                let epoch = try store.anchorEpoch()
                let rawPage = page.rawValue
                let isInitialPage =
                    rawPage == NSFileProviderPage.initialPageSortedByName as Data ||
                    rawPage == NSFileProviderPage.initialPageSortedByDate as Data

                let cursor: String?
                if isInitialPage {
                    cursor = nil
                } else {
                    guard let uuid = Self.decodeToken(rawPage, epoch: epoch).flatMap(UUID.init(uuidString:)) else {
                        throw ProviderFailure.error(.pageExpired)
                    }
                    cursor = uuid.uuidString
                }

                let limit = Self.boundedSize(observer.suggestedPageSize)
                let items = try self.page(in: store, after: cursor, limit: limit + 1)
                let next = items.count > limit ? items[limit - 1].id : nil
                guard try store.anchorEpoch() == epoch else {
                    throw ProviderFailure.error(.pageExpired)
                }

                try Task.checkCancellation()
                observer.didEnumerate(try items.prefix(limit).map { try FileProviderItem($0, store: store) })
                observer.finishEnumerating(upTo: next.map {
                    NSFileProviderPage(rawValue: Self.token(epoch: epoch, value: $0.uuidString))
                })
            } catch {
                observer.finishEnumeratingWithError(ProviderFailure.mapped(error, missingIdentifier: self.container))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        tasks.start {
            do {
                try Task.checkCancellation()
                let store = try self.store.get()
                let epoch = try store.anchorEpoch()
                let revision = try store.finderRevision()
                guard try store.anchorEpoch() == epoch else {
                    completionHandler(nil)
                    return
                }
                completionHandler(Self.anchor(epoch: epoch, revision: revision))
            } catch {
                completionHandler(nil)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        tasks.start {
            do {
                try Task.checkCancellation()
                let store = try self.store.get()
                let epoch = try store.anchorEpoch()
                guard let start = Self.decodeToken(anchor.rawValue, epoch: epoch).flatMap(Int64.init),
                      start >= 0, start <= (try store.finderRevision()) else {
                    throw ProviderFailure.error(.syncAnchorExpired)
                }

                let limit = Self.boundedSize(observer.suggestedBatchSize)
                let changes = try store.finderChanges(after: start, limit: limit + 1)
                let batch = changes.prefix(limit)
                let relevant = try self.relevantChanges(batch, in: store)
                guard try store.anchorEpoch() == epoch else {
                    throw ProviderFailure.error(.syncAnchorExpired)
                }

                try Task.checkCancellation()
                observer.didUpdate(try relevant.filter { !$0.deleted }.map { try FileProviderItem($0, store: store) })
                observer.didDeleteItems(withIdentifiers: relevant.filter(\.deleted).map {
                    NSFileProviderItemIdentifier.driveIdentifier($0.id)
                })
                observer.finishEnumeratingChanges(
                    upTo: Self.anchor(epoch: epoch, revision: batch.last?.revision ?? start),
                    moreComing: changes.count > limit
                )
            } catch {
                observer.finishEnumeratingWithError(ProviderFailure.mapped(error, missingIdentifier: self.container))
            }
        }
    }

    private func page(in store: MetadataStore, after cursor: String?, limit: Int) throws -> [DriveItem] {
        if container == .workingSet {
            return try store.workingSet(after: cursor, limit: limit)
        }
        let id = try container.requireDriveID()
        if id != DriveItem.rootID {
            guard let item = try store.item(id), !item.deleted else { throw DriveError.missing }
            guard item.isFolder else { return [] }
        }
        return try store.children(of: id, after: cursor, limit: limit)
    }

    private func relevantChanges(_ changes: ArraySlice<DriveChange>, in store: MetadataStore) throws -> [DriveItem] {
        let relevantIDs: Set<UUID>?
        if container == .workingSet {
            relevantIDs = nil
        } else {
            let id = try container.requireDriveID()
            let isFolder = try id == DriveItem.rootID || store.item(id)?.isFolder == true
            relevantIDs = Set(changes.filter { change in
                if isFolder {
                    return change.item.parent == id || change.previousParent == id || change.item.id == id
                }
                return change.item.id == id
            }.map { $0.item.id })
        }

        // Send only the last update for an item in each batch, including any relocation
        // out of the observed folder with its actual new parent.
        var seen = Set<UUID>()
        return changes.reversed().compactMap { change -> DriveItem? in
            let id = change.item.id
            guard relevantIDs?.contains(id) ?? true, seen.insert(id).inserted else { return nil }
            return change.item
        }.reversed()
    }

    private static func boundedSize(_ suggested: Int?) -> Int {
        max(1, min(suggested ?? 200, 500))
    }

    private static func anchor(epoch: UUID, revision: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(rawValue: token(epoch: epoch, value: String(revision)))
    }

    private static func token(epoch: UUID, value: String) -> Data {
        Data("\(epoch.uuidString):\(value)".utf8)
    }

    private static func decodeToken(_ data: Data, epoch: UUID) -> String? {
        guard data.count <= 500 else { return nil }
        let components = String(decoding: data, as: UTF8.self).split(separator: ":", maxSplits: 1)
        guard components.count == 2, components[0] == epoch.uuidString else { return nil }
        return String(components[1])
    }
}
