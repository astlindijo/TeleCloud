import FileProvider
import Foundation
import TeleCloudCore
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction, @unchecked Sendable {
    private let domain: NSFileProviderDomain
    private let environment: Result<CoreEnvironment, Error>
    private let tasks = FileProviderTasks()

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        environment = Result { try CoreEnvironment.live() }
        super.init()
        try? environment.get().eviction.schedule()
    }

    func invalidate() {
        tasks.invalidate()
    }

    func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        completionHandler()
        try? environment.get().eviction.schedule()
    }

    func pendingItemsDidChange(completionHandler: @escaping () -> Void) {
        completionHandler()
        try? environment.get().eviction.schedule()
    }

    func performAction(
        identifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers identifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        run(missing: identifiers.first ?? .rootContainer, failure: completionHandler) { progress in
            let pin: Bool
            switch identifier.rawValue {
            case "com.telecloud.TeleCloud.keepDownloaded": pin = true
            case "com.telecloud.TeleCloud.allowOnlineOnly": pin = false
            default: throw DriveError.unsupported
            }
            guard !identifiers.isEmpty else { throw DriveError.missing }
            let environment = try self.environment.get()
            guard let manager = NSFileProviderManager(for: self.domain) else {
                throw ProviderFailure.error(.providerNotFound)
            }
            progress.totalUnitCount = Int64(identifiers.count)
            for identifier in identifiers {
                try Task.checkCancellation()
                let item = try Self.load(identifier, from: environment.store)
                guard !item.isFolder else { throw DriveError.unsupported }
                try await environment.sync.setPinned(id: item.id, pinned: pin)
                self.signalChanges(parents: [item.parent])
                if pin {
                    try await manager.requestDownloadForItem(withIdentifier: identifier, requestedRange: nil)
                } else {
                    environment.eviction.schedule()
                }
                progress.completedUnitCount += 1
            }
            completionHandler(nil)
        }
    }

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        run(missing: identifier, failure: { completionHandler(nil, $0) }) { _ in
            if identifier == .rootContainer {
                completionHandler(FileProviderItem(rootDisplayName: self.domain.displayName), nil)
            } else {
                let store = try self.environment.get().store
                completionHandler(try FileProviderItem(Self.load(identifier, from: store), store: store), nil)
            }
        }
    }

    func fetchContents(
        for identifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        run(missing: identifier, kind: .downloading, failure: { completionHandler(nil, nil, $0) }) { progress in
            let environment = try self.environment.get()
            let current = try FileProviderItem(Self.load(identifier, from: environment.store), store: environment.store)
            if let requestedVersion, !Self.matches(current.itemVersion, requestedVersion) {
                throw ProviderFailure.error(.versionNoLongerAvailable)
            }

            guard let manager = NSFileProviderManager(for: self.domain) else {
                throw ProviderFailure.error(.providerNotFound)
            }
            let destination = try manager.temporaryDirectoryURL()
                .appendingPathComponent(UUID().uuidString, isDirectory: false)

            do {
                let item = try await environment.sync.materialize(
                    id: identifier.requireDriveID(),
                    version: ProviderVersion.decode(requestedVersion?.contentVersion),
                    to: destination,
                    progress: progress
                )
                try Task.checkCancellation()
                let providerItem = try FileProviderItem(item, store: environment.store)
                if let requestedVersion, !Self.matches(providerItem.itemVersion, requestedVersion) {
                    throw ProviderFailure.error(.versionNoLongerAvailable)
                }
                completionHandler(destination, providerItem, nil)
                environment.eviction.schedule()
            } catch {
                try? FileManager.default.removeItem(at: destination)
                if let driveError = error as? DriveError, case .conflict = driveError {
                    throw ProviderFailure.error(.versionNoLongerAvailable)
                }
                throw error
            }
        }
    }

    func createItem(
        basedOn template: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents: URL?,
        options: NSFileProviderCreateItemOptions,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let parentIdentifier = template.parentItemIdentifier
        return run(missing: parentIdentifier, kind: contents == nil ? nil : .uploading,
                   failure: { completionHandler(nil, [], false, $0) }) { progress in
            let environment = try self.environment.get()
            let parent = try parentIdentifier.requireDriveID()
            let type = template.contentType ?? .data
            let folder = type.conforms(to: .directory) || type.conforms(to: .package)
            let mayExist = options.contains(.mayAlreadyExist)
            try Self.validateRegularContent(contents, type: type)

            if mayExist, !folder, contents == nil {
                let match = try Self.datalessMatch(template, in: environment.store, parent: parent)
                completionHandler(match, [], false, nil)
                return
            }

            do {
                let item = try await environment.sync.create(
                    parent: parent,
                    name: template.filename,
                    folder: folder,
                    type: Self.mimeType(type, name: template.filename, folder: folder),
                    contents: contents,
                    mayExist: mayExist && folder,
                    progress: progress,
                    requestID: template.itemIdentifier.rawValue,
                    created: fields.contains(.creationDate) ? template.creationDate ?? nil : nil,
                    modified: fields.contains(.contentModificationDate) ? template.contentModificationDate ?? nil : nil
                )
                completionHandler(try FileProviderItem(item, store: environment.store), fields.subtracting(Self.storedFields), false, nil)
                self.signalChanges(parents: [parent])
                if !item.isFolder { environment.eviction.schedule() }
            } catch let error as DriveError {
                if case .collision = error,
                   let existing = try environment.store.child(named: template.filename, of: parent) {
                    throw NSError.fileProviderErrorForCollision(with: try FileProviderItem(existing, store: environment.store))
                }
                throw error
            }
        }
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents: URL?,
        options: NSFileProviderModifyItemOptions,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let identifier = item.itemIdentifier
        return run(missing: identifier, kind: contents == nil ? nil : .uploading,
                   failure: { completionHandler(nil, [], false, $0) }) { progress in
            let environment = try self.environment.get()
            let original = try Self.load(identifier, from: environment.store)
            let updates = changedFields.intersection(Self.storedFields)
            guard !updates.isEmpty else {
                // An unchanged pending set tells macOS these fields are unsupported.
                // Keep Finder-only data such as tags local instead of clearing it.
                completionHandler(try FileProviderItem(original, store: environment.store), changedFields, false, nil)
                return
            }

            let name = updates.contains(.filename) ? item.filename : nil
            let parent: UUID?
            if updates.contains(.parentItemIdentifier) {
                parent = try item.parentItemIdentifier.requireDriveID()
                if let parent, parent != DriveItem.rootID {
                    _ = try Self.load(item.parentItemIdentifier, from: environment.store)
                }
            } else {
                parent = nil
            }
            let newContents = updates.contains(.contents) ? contents : nil
            if updates.contains(.contents), newContents == nil, !original.isFolder {
                throw DriveError.unsupported
            }
            let contentType = item.contentType ?? .data
            try Self.validateRegularContent(newContents, type: contentType)
            let mimeType = name.map { Self.mimeType(contentType, name: $0, folder: original.isFolder) }

            do {
                let contentBase = try ProviderVersion.decode(baseVersion.contentVersion)
                let metadataBase = try ProviderVersion.decodeMetadata(baseVersion.metadataVersion)
                if updates.contains(.contents), !original.isFolder, contentBase == nil {
                    throw DriveError.conflict
                }
                if !updates.subtracting(.contents).isEmpty, metadataBase == nil {
                    throw DriveError.conflict
                }
                let changed = try await environment.sync.modify(
                    id: original.id,
                    baseContent: contentBase,
                    baseMetadata: metadataBase,
                    parent: parent,
                    name: name,
                    type: mimeType,
                    contents: newContents,
                    progress: progress,
                    preserveConflict: true,
                    created: updates.contains(.creationDate) ? item.creationDate ?? nil : nil,
                    modified: updates.contains(.contentModificationDate) ? item.contentModificationDate ?? nil : nil
                )
                completionHandler(try FileProviderItem(changed, store: environment.store), changedFields.subtracting(updates), false, nil)
                self.signalChanges(parents: [original.parent, changed.parent])
                if !changed.isFolder { environment.eviction.schedule() }
            } catch let error as DriveError {
                if case .conflict = error {
                    // The sync engine may have committed a sibling containing the
                    // stale local edit. Refresh Finder even though this edit failed.
                    self.signalChanges(parents: [original.parent, parent ?? original.parent])
                }
                if case .collision = error,
                   let existing = try environment.store.child(named: name ?? original.name, of: parent ?? original.parent) {
                    throw NSError.fileProviderErrorForCollision(with: try FileProviderItem(existing, store: environment.store))
                }
                throw error
            }
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions,
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        run(missing: identifier, failure: completionHandler) { _ in
            let environment = try self.environment.get()
            let id = try identifier.requireDriveID()
            guard let original = try environment.store.item(id) else {
                completionHandler(nil)
                return
            }
            do {
                let contentBase = try ProviderVersion.decode(baseVersion.contentVersion)
                let metadataBase = try ProviderVersion.decodeMetadata(baseVersion.metadataVersion)
                // File Provider may propose a deletion while solving a version conflict.
                // Only tombstone the known remote item when both version components are present.
                if contentBase == nil || metadataBase == nil {
                    throw DriveError.conflict
                }
                try await environment.sync.delete(
                    id: id,
                    baseContent: contentBase,
                    baseMetadata: metadataBase,
                    recursive: options.contains(.recursive)
                )
            } catch let error as DriveError {
                switch error {
                case .missing:
                    break
                case .conflict:
                    if let newest = try environment.store.item(id), !newest.deleted {
                        throw NSError.fileProviderErrorForRejectedDeletion(of: try FileProviderItem(newest, store: environment.store))
                    }
                    throw error
                default:
                    throw error
                }
            }
            completionHandler(nil)
            self.signalChanges(parents: [original.parent])
        }
    }

    func enumerator(
        for container: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        if container == .trashContainer {
            throw CocoaError(.featureUnsupported)
        }
        if container != .workingSet { _ = try container.requireDriveID() }
        return FileProviderEnumerator(container: container, store: environment.map(\.store))
    }

    private static let storedFields: NSFileProviderItemFields = [
        .contents, .filename, .parentItemIdentifier, .creationDate, .contentModificationDate
    ]

    private func run(
        missing identifier: NSFileProviderItemIdentifier,
        kind: Progress.FileOperationKind? = nil,
        failure: @escaping (Error) -> Void,
        operation: @escaping (Progress) async throws -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: kind == nil ? 1 : -1)
        progress.isCancellable = true
        if let kind {
            progress.kind = .file
            progress.fileOperationKind = kind
        }
        tasks.start(progress: progress) {
            do {
                try Task.checkCancellation()
                try await operation(progress)
                if progress.totalUnitCount <= 0 { progress.totalUnitCount = 1 }
                progress.completedUnitCount = progress.totalUnitCount
            } catch {
                failure(ProviderFailure.mapped(error, missingIdentifier: identifier))
            }
        }
        return progress
    }

    private func signalChanges(parents: [UUID]) {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        let containers = Set(parents.map(NSFileProviderItemIdentifier.driveIdentifier)).union([.workingSet])
        for container in containers {
            manager.signalEnumerator(for: container) { _ in }
        }
    }

    private static func load(_ identifier: NSFileProviderItemIdentifier, from store: MetadataStore) throws -> DriveItem {
        guard let item = try store.item(identifier.requireDriveID()), !item.deleted else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        }
        return item
    }

    private static func matches(_ lhs: NSFileProviderItemVersion, _ rhs: NSFileProviderItemVersion) -> Bool {
        lhs.contentVersion == rhs.contentVersion && lhs.metadataVersion == rhs.metadataVersion
    }

    private static func datalessMatch(
        _ template: NSFileProviderItem,
        in store: MetadataStore,
        parent: UUID
    ) throws -> FileProviderItem? {
        guard let candidate = try store.child(named: template.filename, of: parent), !candidate.isFolder else {
            return nil
        }
        if template.itemIdentifier.driveID == candidate.id { return try FileProviderItem(candidate, store: store) }
        // A version pair by itself may be shared by unrelated files. Reject an unidentified
        // dataless placeholder rather than rebinding it to a different remote document.
        return nil
    }

    private static func mimeType(_ type: UTType, name: String, folder: Bool) -> String {
        if folder { return type.preferredMIMEType ?? "inode/directory" }
        let suffix = (name as NSString).pathExtension
        return UTType(filenameExtension: suffix)?.preferredMIMEType ??
            type.preferredMIMEType ?? "application/octet-stream"
    }

    private static func validateRegularContent(_ contents: URL?, type: UTType) throws {
        if type.conforms(to: .symbolicLink) {
            throw DriveError.unsupported
        }
        if let contents {
            let values = try contents.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw DriveError.unsupported
            }
        }
    }
}
