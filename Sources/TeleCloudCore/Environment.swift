import CryptoKit
import Foundation
import OSLog
import Security
import TelegramKit

public final class SettingsStore: Sendable {
    private let url: URL
    init(url: URL) { self.url = url }

    public func load() -> DriveSettings {
        (try? JSONDecoder().decode(DriveSettings.self, from: Data(contentsOf: url))) ?? DriveSettings()
    }

    public func save(_ value: DriveSettings) throws {
        guard value.validLimits else { throw DriveError.unsupported }
        guard value.cacheBudget > 0, value.downloadBudget > 0 else { throw DriveError.lowDisk }
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}

struct SharedKeychain: Sendable {
    let group: String
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.telecloud.TeleCloud",
         kSecAttrAccount as String: account, kSecAttrAccessGroup as String: group,
         kSecUseDataProtectionKeychain as String: true]
    }

    func read(_ account: String) throws -> Data? {
        var attributes = query(account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw DriveError.keychain(status) }
        return data
    }

    func write(_ data: Data, account: String, replace: Bool = true) throws {
        var attributes = query(account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem, replace {
            let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard update == errSecSuccess else { throw DriveError.keychain(update) }
        } else if status != errSecSuccess {
            throw DriveError.keychain(status)
        }
    }

    func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw DriveError.keychain(status) }
    }
}

private struct SavedCredentials: Codable {
    let id: Int32
    let hash: String
    let key: Data
}

public struct CoreEnvironment: Sendable {
    static let logger = Logger(subsystem: "com.telecloud.TeleCloud", category: "sync")
    private let root: URL
    private let library: URL
    private let keychain: SharedKeychain
    public let store: MetadataStore
    public let settings: SettingsStore
    public let sync: DriveSync
    public let eviction: EvictionCoordinator

    public static func live() throws -> CoreEnvironment {
        let bundle = Bundle.main
        guard let group = bundle.object(forInfoDictionaryKey: "TeleCloudAppGroup") as? String,
              let keychainGroup = bundle.object(forInfoDictionaryKey: "TeleCloudKeychainGroup") as? String,
              let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw DriveError.unconfigured
        }
        let candidate = bundle.bundleURL.pathExtension == "appex"
            ? bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            : bundle.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        return try CoreEnvironment(root: shared.appendingPathComponent("TeleCloud", isDirectory: true),
                                   library: candidate.appendingPathComponent("Frameworks/libtdjson.dylib"),
                                   keychain: SharedKeychain(group: keychainGroup))
    }

    private init(root: URL, library: URL, keychain: SharedKeychain) throws {
        self.root = root
        self.library = library
        self.keychain = keychain
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        store = try MetadataStore(url: root.appendingPathComponent("metadata.sqlite3"))
        settings = SettingsStore(url: root.appendingPathComponent("settings.json"))
        sync = try DriveSync(store: store, settings: settings, directory: root.appendingPathComponent("staging"),
                             backend: TelegramBackend(library: library, directory: root.appendingPathComponent("telegram"),
                                                      keychain: keychain),
                             encryptionKey: { create in try Self.recoveryKey(in: keychain, create: create) })
        eviction = EvictionCoordinator(sync: sync, cache: FinderCache())
    }

    public func hasCredentials() -> Bool {
        (try? keychain.read("telegram")) != nil
    }

    public func beginLogin(apiID: Int32, apiHash: String) async throws -> TelegramSession {
        guard apiID > 0, apiHash.count == 32, apiHash.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { throw DriveError.unconfigured }

        if let existing = try keychain.read("telegram") {
            let saved = try JSONDecoder().decode(SavedCredentials.self, from: existing)
            if saved.id != apiID || saved.hash != apiHash {
                guard settings.load().channel == nil else { throw DriveError.conflict }
                let corrected = SavedCredentials(id: apiID, hash: apiHash, key: saved.key)
                try keychain.write(JSONEncoder().encode(corrected), account: "telegram")
            }
        } else {
            let saved = SavedCredentials(id: apiID, hash: apiHash, key: try Self.randomKey())
            try keychain.write(JSONEncoder().encode(saved), account: "telegram", replace: false)
        }
        return try await openSession()
    }

    public func openSession() async throws -> TelegramSession {
        try await Self.session(library: library, directory: root.appendingPathComponent("telegram"), keychain: keychain)
    }

    public func clearCredentials() throws { try keychain.remove("telegram") }

    fileprivate static func session(library: URL, directory: URL, keychain: SharedKeychain) async throws -> TelegramSession {
        guard let data = try keychain.read("telegram") else { throw DriveError.unconfigured }
        let saved = try JSONDecoder().decode(SavedCredentials.self, from: data)
        return try await TelegramSession(libraryURL: library, directory: directory,
                                         credentials: TelegramCredentials(apiID: saved.id, apiHash: saved.hash, databaseKey: saved.key))
    }

    public func exportRecoveryKey() throws -> String {
        let canCreate = try store.head().channel != nil && !store.hasEncryptedHistory()
        return try Self.recoveryKey(in: keychain, create: canCreate).base64EncodedString()
    }

    public func importRecoveryKey(_ base64: String) throws {
        guard let data = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)), data.count == 32 else {
            throw DriveError.integrity
        }
        if let old = try keychain.read("file-key") {
            guard old == data else { throw DriveError.conflict }
        } else {
            try keychain.write(data, account: "file-key", replace: false)
        }
    }

    private static func randomKey() throws -> Data {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw DriveError.keychain(status) }
        return data
    }

    private static func recoveryKey(in keychain: SharedKeychain, create: Bool) throws -> Data {
        if let data = try keychain.read("file-key") {
            guard data.count == 32 else { throw DriveError.integrity }
            return data
        }
        guard create else { throw DriveError.missingKey }
        let data = try randomKey()
        do {
            try keychain.write(data, account: "file-key", replace: false)
            return data
        } catch DriveError.keychain(errSecDuplicateItem) {
            return try recoveryKey(in: keychain, create: false)
        }
    }
}

struct RemoteDocument: Sendable {
    let id: Int64
    let caption: String
    let size: Int64
}

protocol RemoteSession: Sendable {
    func deleteDocuments(channel: Int64, messages: [Int64]) async throws
    func latestJournal(channel: Int64, prefix: String) async throws -> RemoteDocument?
    func downloadVerifiedCopy(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws
    func upload(channel: Int64, file: URL, tag: String) async throws -> Int64
    func download(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws
    func documents(channel: Int64, prefixes: [String]) async throws -> [RemoteDocument]
    func find(channel: Int64, tag: String) async throws -> Int64?
    func close() async
}

extension RemoteSession {
    func latestJournal(channel: Int64, prefix: String) async throws -> RemoteDocument? {
        try await documents(channel: channel, prefixes: [prefix]).max { $0.id < $1.id }
    }
}

protocol RemoteBackend: Sendable {
    func open(channel: Int64) async throws -> any RemoteSession
}

private struct TelegramBackend: RemoteBackend {
    let library: URL
    let directory: URL
    let keychain: SharedKeychain

    func open(channel: Int64) async throws -> any RemoteSession {
        let session = try await CoreEnvironment.session(library: library, directory: directory, keychain: keychain)
        do {
            try await session.waitUntilReady()
            _ = try await session.privateChannel(id: channel)
            return TelegramDriveSession(session: session)
        } catch {
            await session.close()
            throw error
        }
    }
}

private struct TelegramDriveSession: RemoteSession {
    let session: TelegramSession

    func deleteDocuments(channel: Int64, messages: [Int64]) async throws {
        try await session.deleteDocuments(channel: channel, messages: messages)
    }

    func latestJournal(channel: Int64, prefix: String) async throws -> RemoteDocument? {
        var cursor: Int64?
        repeat {
            try Task.checkCancellation()
            let page = try await session.documentHistory(in: channel, before: cursor, limit: 100)
            if let newest = page.documents.filter({ $0.caption.hasPrefix(prefix) }).max(by: { $0.id < $1.id }) {
                return RemoteDocument(id: newest.id, caption: newest.caption, size: newest.size)
            }
            if let next = page.nextBefore, let cursor, next >= cursor { throw DriveError.inconsistent }
            cursor = page.nextBefore
        } while cursor != nil
        return nil
    }

    func downloadVerifiedCopy(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws {
        try await session.downloadVerifiedCopy(channel: channel, message: message, to: destination, maximumBytes: maximumBytes)
    }

    func upload(channel: Int64, file: URL, tag: String) async throws -> Int64 {
        try await session.upload(channel: channel, file: file, tag: tag)
    }

    func download(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws {
        try await session.download(channel: channel, message: message, to: destination, maximumBytes: maximumBytes)
    }

    func documents(channel: Int64, prefixes: [String]) async throws -> [RemoteDocument] {
        var records: [RemoteDocument] = []
        var cursor: Int64?
        repeat {
            try Task.checkCancellation()
            let page = try await session.documentHistory(in: channel, before: cursor, limit: 100)
            records += page.documents.filter { document in
                (!document.caption.hasPrefix("telecloud-v1:block:") || document.isCleanupCandidate)
                    && prefixes.contains { document.caption.hasPrefix($0) }
            }.map {
                RemoteDocument(id: $0.id, caption: $0.caption, size: $0.size)
            }
            if let next = page.nextBefore, let cursor, next >= cursor { throw DriveError.inconsistent }
            cursor = page.nextBefore
        } while cursor != nil
        return records
    }

    func find(channel: Int64, tag: String) async throws -> Int64? {
        try await session.find(channel: channel, tag: tag)
    }

    func close() async { await session.close() }
}
