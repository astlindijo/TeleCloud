import Foundation
import SQLite3
import Testing
@testable import TeleCloudCore

private enum MockFailure: Error { case offline, lostReply }

private actor DiskTelegram: RemoteBackend, RemoteSession {
    private let directory: URL
    private var records: [RemoteDocument] = []
    private var failAfterJournal = false
    private var offline = false
    private var measureTransfers = false
    private var loseBlock = false
    private var activeTransfers = 0
    private(set) var peak = 0
    private var nextID: Int64 = 1

    func measure(loseReply: Bool = false) {
        peak = 0
        measureTransfers = true
        loseBlock = loseReply
    }

    private func simulateLatency() async throws {
        guard measureTransfers else { return }
        activeTransfers += 1
        defer { activeTransfers -= 1 }
        peak = max(peak, activeTransfers)
        try await Task.sleep(for: .milliseconds(20))
    }
    private(set) var downloads = 0
    private var corruptJournal: Bool?

    func corruptVerification(journal: Bool) { corruptJournal = journal }

    func downloadVerifiedCopy(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws {
        let isJournal = records.first { $0.id == message }?.caption.hasPrefix("telecloud-v1:journal:")
        if let corruptJournal, isJournal == corruptJournal {
            self.corruptJournal = nil
            try Data([0xFF]).write(to: destination)
        } else {
            try FileManager.default.copyItem(at: path(message), to: destination)
        }
    }

    init(_ directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func open(channel: Int64) async throws -> any RemoteSession {
        if offline { throw MockFailure.offline }
        return self
    }

    func close() async {}

    func upload(channel: Int64, file: URL, tag: String) async throws -> Int64 {
        let block = tag.hasPrefix("telecloud-v1:block:")
        if block { try await simulateLatency() }
        let id = nextID
        nextID += 1
        try FileManager.default.copyItem(at: file, to: path(id))
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        records.append(RemoteDocument(id: id, caption: tag, size: Int64(size)))
        if block && loseBlock {
            loseBlock = false
            throw MockFailure.lostReply
        }
        if failAfterJournal, tag.hasPrefix("telecloud-v1:journal:") {
            failAfterJournal = false
            throw MockFailure.lostReply
        }
        return id
    }

    func download(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws {
        try await simulateLatency()
        downloads += 1
        let size = try path(message).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard Int64(size) <= maximumBytes else { throw DriveError.integrity }
        try FileManager.default.copyItem(at: path(message), to: destination)
    }

    func find(channel: Int64, tag: String) async throws -> Int64? {
        records.first { $0.caption == tag }?.id
    }

    func documents(channel: Int64, prefixes: [String]) async throws -> [RemoteDocument] {
        records.filter { record in prefixes.contains { record.caption.hasPrefix($0) } }.reversed()
    }

    func deleteDocuments(channel: Int64, messages: [Int64]) async throws {
        records.removeAll { messages.contains($0.id) }
    }

    func loseNextJournalResponse() { failAfterJournal = true }
    func setOffline(_ value: Bool) { offline = value }
    func journalCount() -> Int { records.filter { $0.caption.hasPrefix("telecloud-v1:journal:") }.count }
    func bytes(_ id: Int64) throws -> Data { try Data(contentsOf: path(id)) }
    func replace(_ id: Int64, with data: Data) throws { try data.write(to: path(id)) }
    private func path(_ id: Int64) -> URL { directory.appendingPathComponent(String(id)) }
}

private final class Fixture: Sendable {
    let root: URL
    let remote: DiskTelegram
    let settings: SettingsStore
    let store: MetadataStore
    let sync: DriveSync

    init(encrypt: Bool = false, space: Int64 = 1_000_000) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("telecloud-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        self.root = root
        remote = try DiskTelegram(root.appendingPathComponent("remote"))
        settings = SettingsStore(url: root.appendingPathComponent("settings.json"))
        var config = DriveSettings()
        config.channel = -1001
        config.encryption = encrypt
        try settings.save(config)
        store = try MetadataStore(url: root.appendingPathComponent("metadata.sqlite3"))
        sync = try DriveSync(store: store, settings: settings, directory: root.appendingPathComponent("staging"), backend: remote,
                             encryptionKey: { _ in Data(repeating: 12, count: 32) }, chunkSize: 4, minimumFree: 100,
                             availableBytes: { _ in space })
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func secondEngine(rebuild: Bool) throws -> (MetadataStore, DriveSync) {
        let db = rebuild ? "recovered.sqlite3" : "metadata.sqlite3"
        let store = try MetadataStore(url: root.appendingPathComponent(db))
        let engine = try DriveSync(store: store, settings: settings, directory: root.appendingPathComponent("staging"), backend: remote,
                                   encryptionKey: { _ in Data(repeating: 12, count: 32) }, chunkSize: 4, minimumFree: 100)
        return (store, engine)
    }

    func source(_ data: Data) throws -> URL {
        let url = root.appendingPathComponent("input-\(UUID())")
        try data.write(to: url)
        return url
    }

    func newFile(_ data: Data, name: String = "note.txt", parent: UUID = DriveItem.rootID,
                 request: String? = nil) async throws -> DriveItem {
        try await sync.create(parent: parent, name: name, folder: false, type: "text/plain", contents: source(data), requestID: request)
    }

    func folder(_ name: String, parent: UUID = DriveItem.rootID) async throws -> DriveItem {
        try await sync.create(parent: parent, name: name, folder: true, type: "inode/directory", contents: nil)
    }
}

@Test func onDemandEncryptedChunksAndRecovery() async throws {
    let f = try Fixture(encrypt: true)
    let bytes = Data("abcdefghijkl".utf8)
    let dir = try await f.folder("Documents")
    let item = try await f.newFile(bytes, parent: dir.id)
    #expect(item.chunks.count == 3)
    #expect(item.encrypted)
    let first = try #require(item.chunks.first)
    #expect(try await f.remote.bytes(first.message).count == 32)
    #expect(try await f.remote.bytes(first.message) != bytes.prefix(4))
    #expect(try f.store.children(of: dir.id, after: nil, limit: 10) == [item])
    #expect(await f.remote.downloads == 0)
    let output = f.root.appendingPathComponent("materialized")
    _ = try await f.sync.materialize(id: item.id, version: item.contentVersion, to: output)
    #expect(try Data(contentsOf: output) == bytes)
    try FileManager.default.removeItem(at: output)
    #expect(try f.store.item(item.id) == item)
    #expect(try f.store.stats().remoteBytes == Int64(bytes.count))

    let (store, engine) = try f.secondEngine(rebuild: true)
    let epoch = try store.anchorEpoch()
    try await engine.recover()
    #expect(try store.anchorEpoch() != epoch)
    #expect(try store.item(item.id) == item)
    #expect(try store.revision() == 2)
    _ = try await engine.materialize(id: item.id, version: nil, to: output)
    #expect(try Data(contentsOf: output) == bytes)
}

@Test func durableQueueRecoversAfterLostJournalAcknowledgement() async throws {
    let f = try Fixture()
    await f.remote.loseNextJournalResponse()
    let text = Data("interrupted".utf8)
    await #expect(throws: MockFailure.lostReply) {
        try await f.newFile(text, request: "finder-stable-template")
    }
    #expect(try f.store.revision() == 0)
    #expect(try f.store.hasPendingChanges())
    #expect(try f.store.stats().pendingBytes == Int64(text.count))
    #expect(await f.remote.journalCount() == 1)

    let (reopened, engine) = try f.secondEngine(rebuild: false)
    try await engine.retry()
    let original = try #require(try reopened.child(named: "note.txt", of: DriveItem.rootID))
    let replay = try await engine.create(parent: DriveItem.rootID, name: "note.txt", folder: false, type: "text/plain",
                                         contents: nil, requestID: "finder-stable-template")
    #expect(original.id == replay.id)
    #expect(try reopened.revision() == 1)
    #expect(try !reopened.hasPendingChanges())
    #expect(await f.remote.journalCount() == 1)
}

@Test func offlineWriteAndProgressResume() async throws {
    let f = try Fixture()
    _ = try await f.folder("Bootstrap")
    await f.remote.setOffline(true)
    await #expect(throws: MockFailure.offline) {
        try await f.newFile(Data("local bytes".utf8), request: "offline-file")
    }
    #expect(try f.store.hasPendingChanges())
    #expect(try f.store.item(DriveItem.rootID) != nil)
    await f.remote.setOffline(false)
    try await f.sync.retry()
    let item = try #require(try f.store.child(named: "NOTE.TXT", of: DriveItem.rootID))
    let output = f.root.appendingPathComponent("download")
    let progress = Progress(totalUnitCount: 1)
    _ = try await f.sync.materialize(id: item.id, version: nil, to: output, progress: progress)
    #expect(progress.completedUnitCount == 11)
}

@Test func renameMoveVersionsAndRecursiveDeletion() async throws {
    let f = try Fixture()
    let a = try await f.folder("A")
    let b = try await f.folder("B")
    let original = try await f.newFile(Data([1, 2]), parent: a.id)
    let moved = try await f.sync.modify(id: original.id, baseContent: 1, baseMetadata: 1, parent: b.id,
                                        name: "renamed.txt", type: nil, contents: nil)
    #expect(moved.id == original.id)
    #expect(moved.contentVersion == original.contentVersion)
    #expect(moved.metadataVersion == original.metadataVersion + 1)
    #expect(try f.store.recent(limit: 1).first?.previousParent == a.id)
    await #expect(throws: DriveError.conflict) {
        try await f.sync.modify(id: moved.id, baseContent: 1, baseMetadata: 1, parent: nil,
                                name: "stale.txt", type: nil, contents: nil)
    }
    await #expect(throws: DriveError.directoryNotEmpty) {
        try await f.sync.delete(id: b.id, baseContent: nil, baseMetadata: nil)
    }
    try await f.sync.delete(id: b.id, baseContent: nil, baseMetadata: nil, recursive: true)
    #expect(try f.store.item(moved.id) == nil)
    #expect(try f.store.item(b.id) == nil)
    #expect(try f.store.changes(after: 4, limit: 10).map(\.item.id) == [moved.id, b.id])
    let (fresh, engine) = try f.secondEngine(rebuild: true)
    try await engine.recover()
    #expect(try fresh.item(a.id) == a)
    #expect(try fresh.item(moved.id) == nil)
}

@Test func detectsCorruptionAndDoesNotLeavePartialMaterialization() async throws {
    let f = try Fixture()
    let item = try await f.newFile(Data("content".utf8))
    let chunk = try #require(item.chunks.first)
    try await f.remote.replace(chunk.message, with: Data("FAKE".utf8))
    let output = f.root.appendingPathComponent("output")
    await #expect(throws: DriveError.integrity) {
        try await f.sync.materialize(id: item.id, version: nil, to: output)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try f.store.item(item.id) == item)
}

@Test func lowDiskAndUnsafeNamesCannotPublish() async throws {
    let f = try Fixture(space: 120)
    await #expect(throws: DriveError.lowDisk) {
        try await f.newFile(Data(repeating: 0, count: 21))
    }
    await #expect(throws: DriveError.invalidName) { try await f.folder("../escape") }
    #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("escape").path))
    #expect(try !f.store.hasPendingChanges())
    #expect(await f.remote.journalCount() == 0)
}

@Test func emptyFilesAndCaseInsensitiveCollisions() async throws {
    let f = try Fixture()
    let item = try await f.newFile(Data(), name: "Café")
    #expect(item.chunks.isEmpty)
    await #expect(throws: DriveError.collision) {
        try await f.newFile(Data(), name: "CAFE\u{301}")
    }
    let output = f.root.appendingPathComponent("empty")
    _ = try await f.sync.materialize(id: item.id, version: 1, to: output)
    #expect(try Data(contentsOf: output).isEmpty)
}

@Test func independentWritersSerializeAndShareMigrations() async throws {
    let f = try Fixture()
    let (store, engine) = try f.secondEngine(rebuild: false)
    let root = DriveItem.rootID
    async let a = f.folder("A")
    async let b = engine.create(parent: root, name: "B", folder: true, type: "inode/directory", contents: nil)
    let results = try await [a, b]
    #expect(try Set(store.children(of: root, after: nil, limit: 10).map(\.id)) == Set(results.map(\.id)))
    #expect(try store.revision() == 2)
    #expect(try f.store.anchorEpoch() == store.anchorEpoch())
    #expect(await f.remote.journalCount() == 2)
}

@Test func modifiedContentCanReplayWithoutOverwritingADifferentEdit() async throws {
    let f = try Fixture()
    let original = try await f.newFile(Data("v1".utf8))
    let update = try f.source(Data("v2".utf8))
    await f.remote.loseNextJournalResponse()
    await #expect(throws: MockFailure.lostReply) {
        try await f.sync.modify(id: original.id, baseContent: 1, baseMetadata: 1,
                                parent: nil, name: nil, type: nil, contents: update)
    }
    let current = try await f.sync.modify(id: original.id, baseContent: 1, baseMetadata: 1,
                                          parent: nil, name: nil, type: nil, contents: update)
    #expect(current.contentVersion == 2)
    #expect(await f.remote.journalCount() == 2)
    let competing = try f.source(Data("v3".utf8))
    await #expect(throws: DriveError.conflict) {
        try await f.sync.modify(id: original.id, baseContent: 1, baseMetadata: 1,
                                parent: nil, name: nil, type: nil, contents: competing)
    }
}

@Test func corruptRemoteJournalDoesNotClearLocalIndex() async throws {
    let f = try Fixture()
    let original = try await f.folder("Saved")
    let epoch = try f.store.anchorEpoch()
    let bytes = try await f.remote.bytes(1)
    try await f.remote.replace(1, with: Data(repeating: 0, count: bytes.count))
    await #expect(throws: DecodingError.self) { try await f.sync.recover() }
    #expect(try f.store.item(original.id) == original)
    #expect(try f.store.anchorEpoch() == epoch)
    #expect(try f.store.revision() == 1)
}

@Test func snapshotRestoresHierarchyAndReplaysOnlyTheJournalTail() async throws {
    let f = try Fixture(encrypt: true)
    let folder = try await f.folder("Parent")
    let file = try await f.newFile(Data("snapshot".utf8), parent: folder.id, request: "existing-finder-upload")
    try await f.sync.backup()
    let renamed = try await f.sync.modify(id: file.id, baseContent: file.contentVersion, baseMetadata: file.metadataVersion,
                                         parent: nil, name: "After.txt", type: nil, contents: nil)
    let (rebuilt, engine) = try f.secondEngine(rebuild: true)
    try await engine.recover()
    #expect(await f.remote.downloads == 2)
    #expect(try rebuilt.hasEncryptedHistory())
    #expect(try rebuilt.item(folder.id) == folder)
    #expect(try rebuilt.item(file.id) == renamed)
    #expect(try rebuilt.revision() == 3)
    #expect(try rebuilt.changes(after: 0, limit: 10).map(\.revision) == [3])
    let replay = try await engine.create(parent: folder.id, name: file.name, folder: false, type: "text/plain",
                                         contents: nil, requestID: "existing-finder-upload")
    #expect(replay == renamed)
}

@Test func migratesVersionOneWithoutLosingEncryptedHistoryOrAnchors() async throws {
    let f = try Fixture(encrypt: true)
    let file = try await f.newFile(Data("protected".utf8))
    let epoch = try f.store.anchorEpoch()
    let url = f.root.appendingPathComponent("metadata.sqlite3")
    var connection: OpaquePointer?
    try #require(sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
    defer { sqlite3_close_v2(connection) }
    try #require(sqlite3_exec(connection, """
        ALTER TABLE drive_state DROP COLUMN encrypted_history;
        DROP TRIGGER record_change;
        DROP TABLE finder_events;
        DROP TABLE pins;
        DROP TABLE downloads;
        DROP TABLE transfer_control;
        DROP TABLE download_queue;
        PRAGMA user_version = 1;
        """, nil, nil, nil) == SQLITE_OK)

    let migrated = try MetadataStore(url: url)
    #expect(try migrated.anchorEpoch() == epoch)
    #expect(try migrated.item(file.id) == file)
    #expect(try migrated.hasEncryptedHistory())
}

@Test func legacySettingsAdoptImmediatePolicyWithoutLosingChannel() throws {
    let old = Data(#"{"channel":-1001,"paused":true,"encryption":true,"cacheBudget":15000000000}"#.utf8)
    let settings = try JSONDecoder().decode(DriveSettings.self, from: old)
    #expect(settings.evictionPolicy == .immediate)
    #expect(settings.channel == -1001)
    #expect(settings.paused && settings.encryption)
    #expect(settings.cacheBudget == 15_000_000_000)
    #expect(settings.downloadBudget == 10_000_000_000)
}

@Test func badRemoteReadbackPreservesSourceAndPreventsEviction() async throws {
    for corruptJournal in [false, true] {
        let f = try Fixture(encrypt: true)
        let bytes = Data("Important file".utf8)
        let original = try f.source(bytes)
        await f.remote.corruptVerification(journal: corruptJournal)
        await #expect(throws: DriveError.integrity) {
            try await f.sync.create(parent: DriveItem.rootID, name: "new", folder: false, type: "text/plain", contents: original)
        }
        #expect(try !f.store.hasEvictionWork())
        #expect(try f.store.hasPendingChanges())
        #expect(try f.store.revision() == 0)
        #expect(try Data(contentsOf: original) == bytes)
        try await f.sync.retry()
        #expect(try f.store.hasEvictionWork())
        #expect(try Data(contentsOf: original) == bytes)
    }
}

private actor TestCache: DownloadCache {
    private var files: [UUID: Int64]
    private var busy: Set<UUID>
    private(set) var attempts: [UUID] = []

    init(_ items: [DriveItem], busy: Set<UUID> = []) {
        files = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.size) })
        self.busy = busy
    }

    func materialized() async throws -> [UUID: Int64] { files }

    func evict(_ id: UUID) async throws {
        attempts.append(id)
        if busy.contains(id) { throw POSIXError(.EBUSY) }
        files.removeValue(forKey: id)
    }

    func close(_ id: UUID) { busy.remove(id) }
}

@Test func onlineOnlyReleasesAFileThenRematerializesWithoutChangingMetadata() async throws {
    let f = try Fixture(encrypt: true)
    let data = Data("open this from Finder".utf8)
    let source = try f.source(data)
    let item = try await f.sync.create(parent: DriveItem.rootID, name: "read.txt", folder: false,
                                       type: "text/plain", contents: source)
    let cache = TestCache([item])
    let report = try await f.sync.evict(using: cache)
    #expect(report.removed == 1)
    #expect(try !f.store.hasEvictionWork())
    #expect(try f.store.item(item.id) == item)
    #expect(try Data(contentsOf: source) == data)

    let destination = f.root.appendingPathComponent("reopened")
    _ = try await f.sync.materialize(id: item.id, version: 1, to: destination)
    #expect(try Data(contentsOf: destination) == data)
    let download = try #require(try f.store.downloads().first)
    let second = TestCache([item], busy: [item.id])
    let grace = try await f.sync.evict(using: second, now: download.touched)
    #expect(grace.nextAttempt == download.touched + 3)
    #expect(await second.attempts.isEmpty)
    let blocked = try await f.sync.evict(using: second, now: download.touched + 3)
    #expect(blocked.removed == 0)
    let retry = try #require(blocked.nextAttempt)
    await second.close(item.id)
    let (_, restarted) = try f.secondEngine(rebuild: false)
    _ = try await restarted.evict(using: second, now: retry - 1)
    #expect(await second.attempts.count == 1)
    _ = try await restarted.evict(using: second, now: retry)
    #expect(await second.attempts == [item.id, item.id])
    #expect(try !f.store.hasEvictionWork())
    #expect(try f.store.item(item.id) == item)
    #expect(try Data(contentsOf: destination) == data)
    #expect(await f.remote.journalCount() == 1)
}

@Test func timePoliciesRespectTheEntireConfiguredDelay() async throws {
    for (policy, seconds) in [(EvictionPolicy.fiveMinutes, 300), (.thirtyMinutes, 1_800), (.oneDay, 86_400)] {
        let f = try Fixture()
        var config = f.settings.load()
        config.evictionPolicy = policy
        try f.settings.save(config)
        let item = try await f.newFile(Data([1]))
        let cache = TestCache([item])
        let download = try #require(try f.store.downloads().first)
        let due = download.touched + Int64(seconds)
        let waiting = try await f.sync.evict(using: cache, now: due - 1)
        #expect(waiting.nextAttempt == due)
        #expect(await cache.attempts.isEmpty)
        _ = try await f.sync.evict(using: cache, now: due)
        #expect(await cache.attempts == [item.id])
    }
}

@Test func cacheLimitReclaimsOldestEligibleDownloadsAndManualRemovalPreservesPins() async throws {
    let f = try Fixture()
    var settings = f.settings.load()
    settings.evictionPolicy = .cacheSize
    settings.downloadBudget = 5
    try f.settings.save(settings)
    let kept = try await f.newFile(Data([1,2]), name: "Pinned")
    let oldest = try await f.newFile(Data([3,4]), name: "Oldest")
    let newest = try await f.newFile(Data([5,6,7]), name: "Newest")
    let cache = TestCache([kept, oldest, newest])
    try await f.sync.setPinned(id: kept.id, pinned: true)
    let (store, restarted) = try f.secondEngine(rebuild: false)
    #expect(try store.isPinned(kept.id))
    #expect(try store.revision() == 3)
    #expect(try store.finderRevision() == 4)
    #expect(try store.finderChanges(after: 3, limit: 1).first?.item.id == kept.id)
    _ = try await restarted.evict(using: cache)
    #expect(await cache.attempts == [oldest.id])
    let report = try await restarted.evict(using: cache, manual: true)
    #expect(report.removed == 1 && report.retained == 1)
    #expect(await cache.attempts == [oldest.id, newest.id])
    try await restarted.setPinned(id: kept.id, pinned: false)
    _ = try await restarted.evict(using: cache, manual: true)
    #expect(await cache.attempts.last == kept.id)
    #expect(await f.remote.journalCount() == 3)
}

@Test func unsyncedEditsPreventAutomaticAndManualEviction() async throws {
    let f = try Fixture()
    let original = try await f.newFile(Data("old".utf8))
    let cache = TestCache([original])
    await f.remote.setOffline(true)
    let changed = try f.source(Data("changed".utf8))
    await #expect(throws: MockFailure.offline) {
        try await f.sync.modify(id: original.id, baseContent: 1, baseMetadata: 1, parent: nil, name: nil,
                                type: nil, contents: changed)
    }
    _ = try await f.sync.evict(using: cache)
    _ = try await f.sync.evict(using: cache, manual: true)
    #expect(await cache.attempts.isEmpty)
    await f.remote.setOffline(false)
    try await f.sync.retry()
    _ = try await f.sync.evict(using: cache)
    #expect(await cache.attempts == [original.id])
    #expect(try f.store.item(original.id)?.contentVersion == 2)
}

@Test func manualRemovalRequiresProofForPreUpgradeDownloads() async throws {
    let f = try Fixture()
    let item = try await f.newFile(Data("legacy".utf8))
    try f.store.finishEviction(item.id)
    let cache = TestCache([item])
    let chunk = try #require(item.chunks.first)
    let bytes = try await f.remote.bytes(chunk.message)
    try await f.remote.replace(chunk.message, with: Data(repeating: 0, count: bytes.count))
    await #expect(throws: DriveError.integrity) {
        try await f.sync.evict(using: cache, manual: true)
    }
    #expect(await cache.attempts.isEmpty)
    try await f.remote.replace(chunk.message, with: bytes)
    let report = try await f.sync.evict(using: cache, manual: true)
    #expect(report.removed == 1)
    #expect(try f.store.item(item.id) == item)
    #expect(await cache.attempts == [item.id])
}

@Test func downloadsSurviveRestartAndRespectCancellation() async throws {
    let f = try Fixture()
    let item = try await f.newFile(Data("hello".utf8))
    let url = f.root.appendingPathComponent("output")
    await f.remote.setOffline(true)
    await #expect(throws: MockFailure.self) { try await f.sync.materialize(id: item.id, version: 1, to: url) }
    let (store, _) = try f.secondEngine(rebuild: false)
    #expect(try store.queuedDownloads() == [item])
    try store.cancelDownload(item.id)
    #expect(try f.store.queuedDownloads().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test func manualRetryReleasesSuspendedUpload() async throws {
    let f = try Fixture()
    try await f.sync.recover()
    await f.remote.setOffline(true)
    await #expect(throws: MockFailure.self) { try await f.newFile(Data("pending".utf8)) }
    try f.store.cancelUpload()
    await f.remote.setOffline(false)
    let (store, sync) = try f.secondEngine(rebuild: false)
    try await sync.retry(automatic: true)
    await #expect(throws: DriveError.paused) { try await sync.retry(resumeSuspended: false) }
    #expect(try store.isUploadSuspended())
    #expect(try store.revision() == 0)
    try await sync.retry()
    #expect(try store.revision() == 1)
    #expect(try !store.isUploadSuspended())
}

@Test func staleEditCreatesOnlyOneRecoverableCopy() async throws {
    let f = try Fixture()
    let file = try await f.newFile(Data("original".utf8))
    let current = try await f.sync.modify(id: file.id, baseContent: 1, baseMetadata: 1, parent: nil,
                                          name: nil, type: nil, contents: f.source(Data("current".utf8)))
    let stale = Data("mine".utf8)
    for _ in 1...2 {
        await #expect(throws: DriveError.conflict) {
            try await f.sync.modify(id: file.id, baseContent: 1, baseMetadata: 1, parent: nil, name: nil,
                                    type: nil, contents: f.source(stale), preserveConflict: true)
        }
    }
    let (store, sync) = try f.secondEngine(rebuild: true)
    try await sync.recover()
    let siblings = try store.workingSet(after: nil, limit: 10)
    #expect(siblings.count == 2)
    #expect(siblings.contains(current))
    let copy = try #require(siblings.first { $0.id != file.id })
    #expect(copy.name.hasSuffix(".txt"))
    let url = f.root.appendingPathComponent("restored")
    _ = try await sync.materialize(id: copy.id, version: nil, to: url)
    #expect(try Data(contentsOf: url) == stale)
}

@Test func maintenanceAppliesDeletionWithoutResettingAnchorsAndBacksUpOnce() async throws {
    let f = try Fixture()
    let file = try await f.newFile(Data("v1".utf8))
    let (store, sync) = try f.secondEngine(rebuild: true)
    try await sync.recover()
    let epoch = try store.anchorEpoch()
    try await f.sync.delete(id: file.id, baseContent: 1, baseMetadata: 1)
    #expect(try await sync.performMaintenance())
    #expect(try store.item(file.id) == nil)
    #expect(try store.anchorEpoch() == epoch)
    #expect(try await !sync.performMaintenance())
    let records = try await f.remote.documents(channel: -1001, prefixes: ["telecloud-v1:snapshot:"])
    #expect(records.count == 1)
    #expect(try await sync.orphanedBlocks().isEmpty)
}

@Test func cleanupRechecksConfirmedIDsAndRetainsHistoricalVersions() async throws {
    let f = try Fixture()
    let orphan = try await f.remote.upload(channel: -1001, file: f.source(Data([1])),
                                            tag: "telecloud-v1:block:\(UUID()):0")
    let file = try await f.newFile(Data("original".utf8))
    try await f.sync.delete(id: file.id, baseContent: 1, baseMetadata: 1)
    #expect(try await f.sync.orphanedBlocks() == [orphan])
    await #expect(throws: DriveError.conflict) { try await f.sync.purgeOrphans([file.chunks[0].message]) }
    try await f.sync.purgeOrphans([orphan])
    #expect(try await f.sync.orphanedBlocks().isEmpty)
}

@Test func boundedParallelismResumesAmbiguousBatchWithSmallerLimit() async throws {
    let f = try Fixture(encrypt: true)
    var config = f.settings.load()
    config.maxUploads = 3
    config.maxDownloads = 2
    try f.settings.save(config)
    let bytes = Data("abcdefghijklmno".utf8)
    await f.remote.measure(loseReply: true)
    await #expect(throws: MockFailure.self) { try await f.newFile(bytes) }
    #expect(await f.remote.peak == 3)
    #expect(try f.store.revision() == 0)
    #expect(try !f.store.hasEvictionWork())
    await #expect(throws: DriveError.busy) { try await f.sync.orphanedBlocks() }
    config.maxUploads = 1
    try f.settings.save(config)
    let (store, sync) = try f.secondEngine(rebuild: false)
    try await sync.retry()
    let item = try #require(try store.child(named: "note.txt", of: DriveItem.rootID))
    let blocks = try await f.remote.documents(channel: -1001, prefixes: ["telecloud-v1:block:"])
    #expect(blocks.count == 4)
    #expect(Set(blocks.map(\.caption)).count == 4)
    await f.remote.measure()
    let url = f.root.appendingPathComponent("received")
    _ = try await sync.materialize(id: item.id, version: 1, to: url)
    #expect(await f.remote.peak == 2)
    #expect(try Data(contentsOf: url) == bytes)
    #expect(try store.queuedDownloads().isEmpty)
}

@Test func manualModeAndBackupIntegrity() async throws {
    let f = try Fixture()
    _ = try await f.folder("Parent")
    var config = f.settings.load()
    config.automaticSync = false
    try f.settings.save(config)
    #expect(try await !f.sync.performMaintenance())
    #expect(try f.store.backupDue(.daily))
    await f.remote.corruptVerification(journal: false)
    await #expect(throws: DriveError.integrity) { try await f.sync.backup() }
    #expect(try f.store.backupDue(.daily))
    _ = try await f.sync.performMaintenance(automatic: false)
    #expect(try !f.store.backupDue(.hourly))
    #expect(try !f.store.backupDue(.manual))
    config.maxUploads = 5
    #expect(throws: DriveError.unsupported) { try f.settings.save(config) }
}

@Test func importedDatesSurviveRenameRecoveryAndOnlineOnly() async throws {
    let f = try Fixture()
    let created = Date(timeIntervalSince1970: 1_600_000_000)
    let modified = Date(timeIntervalSince1970: 1_700_000_000)
    let item = try await f.sync.create(parent: DriveItem.rootID, name: "test", folder: false, type: "text/plain",
                                       contents: f.source(Data([7])), created: created, modified: modified)
    let renamed = try await f.sync.modify(id: item.id, baseContent: 1, baseMetadata: 1, parent: nil,
                                          name: "renamed", type: nil, contents: nil)
    #expect(renamed.created == created && renamed.modified == modified)
    let (store, sync) = try f.secondEngine(rebuild: true)
    try await sync.recover()
    #expect(try store.item(item.id) == renamed)
}

@Test func missingRemoteHeadStopsCleanupAndPublication() async throws {
    let f = try Fixture()
    let original = try await f.newFile(Data("hi".utf8))
    let records = try await f.remote.documents(channel: -1001, prefixes: ["telecloud-v1:journal:"])
    try await f.remote.deleteDocuments(channel: -1001, messages: records.map(\.id))
    await #expect(throws: DriveError.inconsistent) { try await f.sync.orphanedBlocks() }
    await #expect(throws: DriveError.inconsistent) { try await f.sync.performMaintenance() }
    #expect(try !f.store.hasEvictionWork())
    await #expect(throws: DriveError.inconsistent) { try await f.folder("new") }
    #expect(try f.store.item(original.id) == original)
    #expect(try f.store.revision() == 1)
}

@Test func forgedManifestAndVersionRollbackLeaveIndexIntact() async throws {
    let f = try Fixture()
    let item = try await f.newFile(Data("payload".utf8))
    let head = try f.store.head()
    for attack in 0...2 {
        var changed = item
        changed.metadataVersion += 1
        switch attack {
        case 0: changed.chunks.removeAll()
        case 1: changed.metadataVersion = Int64.max
        default: changed.sha256 = String(repeating: "c", count: 64)
        }
        let journal = Journal(format: 1, operation: UUID(), base: head.revision, previousOperation: head.operation,
                              items: [changed], requestID: nil)
        #expect(throws: DriveError.inconsistent) { try f.store.fastForward([journal], channel: -1001) }
        #expect(try f.store.item(item.id) == item)
        #expect(try f.store.revision() == head.revision)
    }
}

@Test func downloadCancellationDuringPacingDoesNotPublishPartialFile() async throws {
    let f = try Fixture()
    let item = try await f.newFile(Data("cancel".utf8))
    var config = f.settings.load()
    config.bandwidthLimit = 2
    try f.settings.save(config)
    let url = f.root.appendingPathComponent("output")
    let download = Task { try await f.sync.materialize(id: item.id, version: 1, to: url) }
    defer { download.cancel() }
    for _ in 0..<100 {
        if await f.remote.downloads > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try f.store.queuedDownloads() == [item])
    try f.store.cancelDownload(item.id)
    await #expect(throws: CancellationError.self) { try await download.value }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try f.store.queuedDownloads().isEmpty)
}

@Test func damagedSnapshotReplaysCompleteJournalInstead() async throws {
    let f = try Fixture()
    let first = try await f.newFile(Data("history".utf8))
    try await f.sync.backup()
    let snapshots = try await f.remote.documents(channel: -1001, prefixes: ["telecloud-v1:snapshot:"])
    let snapshot = try #require(snapshots.first)
    try await f.remote.replace(snapshot.id, with: Data(repeating: 0, count: Int(snapshot.size)))
    let second = try await f.folder("After backup")
    let (store, engine) = try f.secondEngine(rebuild: true)
    try await engine.recover()
    #expect(try store.item(first.id) == first)
    #expect(try store.item(second.id) == second)
    #expect(try store.revision() == 2)
}
