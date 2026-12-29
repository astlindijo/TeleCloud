import FileProvider
import Foundation
import TeleCloudCore
import UniformTypeIdentifiers

final class FileProviderItem: NSObject, NSFileProviderItem {
    private let item: DriveItem?
    private let displayName: String
    private let pinned: Bool

    init(_ item: DriveItem, store: MetadataStore) throws {
        self.item = item
        displayName = item.name
        pinned = try !item.isFolder && store.isPinned(item.id)
        super.init()
    }

    init(rootDisplayName: String) {
        item = nil
        displayName = rootDisplayName
        pinned = false
        super.init()
    }

    var itemIdentifier: NSFileProviderItemIdentifier { .driveIdentifier(item?.id ?? DriveItem.rootID) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .driveIdentifier(item?.parent ?? DriveItem.rootID) }
    var filename: String { displayName }
    var creationDate: Date? { item?.created }
    var contentModificationDate: Date? { item?.modified }
    var documentSize: NSNumber? { item.flatMap { $0.isFolder ? nil : NSNumber(value: $0.size) } }

    var contentType: UTType {
        guard let item else { return .folder }
        let storedType = UTType(mimeType: item.type)
        if item.isFolder {
            return storedType.flatMap { $0.conforms(to: .package) ? $0 : nil } ?? .folder
        }
        let extensionType = UTType(filenameExtension: (item.name as NSString).pathExtension)
        if let storedType, storedType != .data, !storedType.isDynamic {
            return storedType
        }
        return extensionType ?? .data
    }

    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(
            contentVersion: ProviderVersion.encode(item?.contentVersion ?? 0),
            metadataVersion: ProviderVersion.metadata(item?.metadataVersion ?? 0, pinned: pinned)
        )
    }

    var capabilities: NSFileProviderItemCapabilities {
        let access: NSFileProviderItemCapabilities = [.allowsReading, .allowsWriting]
        guard item != nil else { return access }
        return access.union([.allowsRenaming, .allowsReparenting, .allowsDeleting])
    }

    var contentPolicy: NSFileProviderContentPolicy {
        if pinned { return .downloadEagerlyAndKeepDownloaded }
        // A newly published version shouldn't trigger a background download for
        // an unpinned file. The next open will materialize it through fetchContents.
        return item == nil ? .downloadLazilyAndEvictOnRemoteUpdate : .inherited
    }

    var userInfo: [AnyHashable: Any]? {
        guard let item, !item.isFolder else { return nil }
        return ["teleCloudAvailability": pinned ? "offline" : "online"]
    }

    var isUploaded: Bool { true }
}

extension NSFileProviderItemIdentifier {
    static func driveIdentifier(_ id: UUID) -> Self {
        id == DriveItem.rootID ? .rootContainer : .init(rawValue: id.uuidString)
    }

    var driveID: UUID? {
        self == .rootContainer ? DriveItem.rootID : UUID(uuidString: rawValue)
    }

    func requireDriveID() throws -> UUID {
        guard let driveID else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: self)
        }
        return driveID
    }
}

enum ProviderVersion {
    private static let pinSuffix = Data(":offline".utf8)

    // Pinning changes Finder's local metadata, independent of the Telegram version.
    static func metadata(_ version: Int64, pinned: Bool) -> Data {
        pinned ? encode(version) + pinSuffix : encode(version)
    }

    static func decodeMetadata(_ version: Data) throws -> Int64? {
        if version.suffix(pinSuffix.count) == pinSuffix {
            let raw = version.dropLast(pinSuffix.count)
            guard !raw.isEmpty else { throw DriveError.conflict }
            return try decode(raw)
        }
        return try decode(version)
    }

    static func encode(_ version: Int64) -> Data {
        Data(String(version).utf8)
    }

    static func decode(_ version: Data?) throws -> Int64? {
        guard let version, version != NSFileProviderItemVersion.beforeFirstSyncComponent else {
            return nil
        }
        guard let value = Int64(String(decoding: version, as: UTF8.self)), value >= 0 else {
            throw DriveError.conflict
        }
        return value
    }
}
