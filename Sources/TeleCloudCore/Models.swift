import Foundation

public enum DriveError: LocalizedError, Equatable, Sendable {
    case missing, invalidName, collision, conflict, unconfigured, paused, lowDisk, integrity
    case unsupported, busy, inconsistent, directoryNotEmpty, missingKey, keychain(Int32), database(Int32)

    public var errorDescription: String? {
        switch self {
        case .missing: "The item could not be found."
        case .invalidName: "This name cannot be used in TeleCloud."
        case .collision: "An item already uses this name."
        case .conflict: "The item changed before this operation could finish."
        case .unconfigured: "Connect Telegram and select a private storage channel."
        case .paused: "TeleCloud synchronization is paused."
        case .lowDisk: "The transfer exceeds the staging budget or available disk space."
        case .integrity: "The downloaded contents failed verification."
        case .unsupported: "TeleCloud cannot perform this operation."
        case .busy: "A previous sync operation needs to finish."
        case .inconsistent: "The metadata history could not be verified."
        case .directoryNotEmpty: "The folder is not empty."
        case .missingKey: "Import the TeleCloud recovery key to access encrypted files."
        case .keychain(let status): "Keychain access failed (\(status))."
        case .database(let code): "The metadata database could not complete the operation (\(code))."
        }
    }
}

public struct DriveChunk: Codable, Equatable, Sendable {
    public let message: Int64
    public let size: Int
    public let sha256: String
}

public struct DriveItem: Codable, Equatable, Sendable {
    public static let rootID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    public let id: UUID
    public var parent: UUID
    public var name: String
    public let isFolder: Bool
    public var type: String
    public var size: Int64
    public var created: Date
    public var modified: Date
    public var contentVersion: Int64
    public var metadataVersion: Int64
    public var deleted: Bool
    public var channel: Int64
    public var chunks: [DriveChunk]
    public var sha256: String?
    public var encrypted: Bool

    public static let root = DriveItem(
        id: rootID, parent: rootID, name: "TeleCloud", isFolder: true, type: "inode/directory",
        size: 0, created: Date(timeIntervalSince1970: 0), modified: Date(timeIntervalSince1970: 0),
        contentVersion: 1, metadataVersion: 1, deleted: false, channel: 0, chunks: [],
        sha256: nil, encrypted: false
    )

    static func checkedName(_ name: String) throws -> String {
        let normalized = name.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty, normalized != ".", normalized != "..",
              normalized.utf8.count <= 255, !normalized.contains("/"), !normalized.contains(":"),
              normalized.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw DriveError.invalidName
        }
        return normalized
    }

    static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}

public struct DriveChange: Sendable {
    public let revision: Int64
    public let item: DriveItem
    public let previousParent: UUID?
}

public struct DriveStats: Sendable {
    public let remoteBytes: Int64
    public let files: Int64
    public let pendingUploads: Int64
    public let pendingBytes: Int64
}

struct Journal: Codable, Equatable, Sendable {
    let format: Int
    let operation: UUID
    let base: Int64
    let previousOperation: UUID?
    let items: [DriveItem]
    let requestID: String?

    var lastRevision: Int64 { base + Int64(items.count) }
}

struct DriveSnapshot: Codable, Sendable {
    let format: Int
    let id: UUID
    let channel: Int64
    let revision: Int64
    let operation: UUID?
    let encryptedHistory: Bool
    let items: [DriveItem]
    let requests: [String: String]
}

struct Pending: Codable, Sendable {
    let operation: UUID
    let base: Int64
    let previousOperation: UUID?
    var items: [DriveItem]
    let sourceName: String?
    let channel: Int64
    let requestID: String?
    var inFlight: String? = nil
    var uncertainThrough: Int? = nil
    var retryAfter: Date? = nil

    var journal: Journal {
        Journal(format: 1, operation: operation, base: base, previousOperation: previousOperation, items: items, requestID: requestID)
    }
}

public enum EvictionPolicy: String, CaseIterable, Codable, Sendable {
    case immediate, fiveMinutes, thirtyMinutes, oneDay, cacheSize

    var delay: TimeInterval {
        switch self {
        case .immediate, .cacheSize: 0
        case .fiveMinutes: 300
        case .thirtyMinutes: 1_800
        case .oneDay: 86_400
        }
    }
}

public enum BackupFrequency: String, CaseIterable, Codable, Sendable {
    case manual, hourly, daily, weekly

    var interval: Int64? {
        switch self {
        case .manual: nil
        case .hourly: 3_600
        case .daily: 86_400
        case .weekly: 604_800
        }
    }
}

public struct DriveSettings: Codable, Sendable {
    public var channel: Int64?
    public var channelTitle: String?
    public var paused = false
    public var encryption = false
    public var cacheBudget: Int64 = 10_000_000_000
    public var evictionPolicy: EvictionPolicy = .immediate
    public var downloadBudget: Int64 = 10_000_000_000

    public var maxUploads: Int = 1
    public var maxDownloads: Int = 1
    public var automaticSync: Bool = true
    public var backupFrequency: BackupFrequency = .daily
    public var bandwidthLimit: Int64 = 0

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        channel = try values.decodeIfPresent(Int64.self, forKey: .channel)
        channelTitle = try values.decodeIfPresent(String.self, forKey: .channelTitle)
        paused = try values.decode(Bool.self, forKey: .paused)
        encryption = try values.decode(Bool.self, forKey: .encryption)
        cacheBudget = try values.decode(Int64.self, forKey: .cacheBudget)
        evictionPolicy = try values.decodeIfPresent(EvictionPolicy.self, forKey: .evictionPolicy) ?? .immediate
        downloadBudget = try values.decodeIfPresent(Int64.self, forKey: .downloadBudget) ?? downloadBudget
        maxUploads = try values.decodeIfPresent(Int.self, forKey: .maxUploads) ?? maxUploads
        maxDownloads = try values.decodeIfPresent(Int.self, forKey: .maxDownloads) ?? maxDownloads
        automaticSync = try values.decodeIfPresent(Bool.self, forKey: .automaticSync) ?? automaticSync
        backupFrequency = try values.decodeIfPresent(BackupFrequency.self, forKey: .backupFrequency) ?? backupFrequency
        bandwidthLimit = try values.decodeIfPresent(Int64.self, forKey: .bandwidthLimit) ?? bandwidthLimit
        guard validLimits else { throw DriveError.unsupported }
    }

    var validLimits: Bool {
        (1...4).contains(maxUploads) && (1...4).contains(maxDownloads) && bandwidthLimit >= 0
    }
}
