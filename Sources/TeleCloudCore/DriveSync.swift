import CryptoKit
import Darwin
import Foundation
import TelegramKit

public actor DriveSync {
    private static let journalPrefix = "telecloud-v1:journal:"
    private static let snapshotPrefix = "telecloud-v1:snapshot:"
    private static let maxJournalSize = 16 * 1024 * 1024
    private let store: MetadataStore
    private let settings: SettingsStore
    private let directory: URL
    private let backend: any RemoteBackend
    private let encryptionKey: @Sendable (Bool) throws -> Data
    private let chunkSize: Int
    private let minimumFree: Int64
    private let availableBytes: @Sendable (URL) throws -> Int64
    private let fm = FileManager.default

    init(store: MetadataStore, settings: SettingsStore, directory: URL, backend: any RemoteBackend,
         encryptionKey: @escaping @Sendable (Bool) throws -> Data, chunkSize: Int = 32 * 1024 * 1024,
         minimumFree: Int64 = 1_000_000_000, availableBytes: @escaping @Sendable (URL) throws -> Int64 = {
             try $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity.map(Int64.init) ?? 0
         }) throws {
        precondition(chunkSize > 0)
        self.store = store
        self.settings = settings
        self.directory = directory
        self.backend = backend
        self.encryptionKey = encryptionKey
        self.chunkSize = chunkSize
        self.minimumFree = minimumFree
        self.availableBytes = availableBytes
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func locked<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        let fd = open(directory.appendingPathComponent(".operation-lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.busy }
        defer { Darwin.close(fd) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { throw DriveError.busy }
            try await Task.sleep(for: .milliseconds(150))
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func configured() throws -> (DriveSettings, Int64) {
        let config = settings.load()
        guard let channel = config.channel else { throw DriveError.unconfigured }
        guard !config.paused else { throw DriveError.paused }
        if let previous = try store.head().channel, previous != channel { throw DriveError.conflict }
        return (config, channel)
    }

    private func withSession<T: Sendable>(channel: Int64, _ operation: (any RemoteSession) async throws -> T) async throws -> T {
        let session = try await backend.open(channel: channel)
        do {
            let result = try await operation(session)
            await session.close()
            return result
        } catch {
            await session.close()
            // Known remote damage invalidates previous eviction proofs. Keeping
            // local copies takes precedence over reclaiming disk space.
            switch error {
            case DriveError.inconsistent, DriveError.integrity, TelegramError.documentUnavailable, is DecodingError:
                try store.invalidateDownloadProofs()
            default: break
            }
            throw error
        }
    }

    private func validateParent(_ parent: UUID, moving id: UUID? = nil) throws {
        guard try store.item(parent)?.isFolder == true else { throw DriveError.missing }
        var next = parent
        var seen: Set<UUID> = []
        while next != DriveItem.rootID {
            guard next != id else { throw DriveError.conflict }
            guard seen.insert(next).inserted, let item = try store.item(next) else { throw DriveError.inconsistent }
            next = item.parent
        }
    }

    private func checkVersions(_ item: DriveItem, content: Int64?, metadata: Int64?) throws {
        guard content == nil || item.contentVersion == content,
              metadata == nil || item.metadataVersion == metadata else { throw DriveError.conflict }
    }

    public func create(parent: UUID, name: String, folder: Bool, type: String, contents: URL?, mayExist: Bool = false,
                       progress: Progress? = nil, requestID: String? = nil,
                       created: Date? = nil, modified: Date? = nil) async throws -> DriveItem {
        try await locked {
            let (config, channel) = try configured()
            try await prepare(channel: channel)
            if let requestID, let existing = try store.request(requestID) { return existing }
            let name = try DriveItem.checkedName(name)
            try validateParent(parent)
            if let existing = try store.child(named: name, of: parent) {
                if mayExist, folder, existing.isFolder { return existing }
                throw DriveError.collision
            }
            guard folder == (contents == nil) else { throw DriveError.unsupported }
            let date = Date()
            let item = DriveItem(id: UUID(), parent: parent, name: name, isFolder: folder, type: type, size: 0,
                                 created: created ?? date, modified: modified ?? date, contentVersion: 1, metadataVersion: 1,
                                 deleted: false, channel: channel, chunks: [], sha256: nil, encrypted: false)
            return try await submit([item], source: contents, config: config, channel: channel,
                                    progress: progress, requestID: requestID)[0]
        }
    }

    public func modify(id: UUID, baseContent: Int64?, baseMetadata: Int64?, parent: UUID?, name: String?, type: String?,
                       contents: URL?, progress: Progress? = nil, preserveConflict: Bool = false,
                       created: Date? = nil, modified: Date? = nil) async throws -> DriveItem {
        try await locked {
            let (config, channel) = try configured()
            try await prepare(channel: channel)
            guard id != DriveItem.rootID, var item = try store.item(id) else { throw DriveError.missing }
            let targetParent = parent ?? item.parent
            let targetName = try DriveItem.checkedName(name ?? item.name)
            if contents == nil, created == nil || created == item.created, modified == nil || modified == item.modified,
               targetParent == item.parent, targetName == item.name, type == nil || type == item.type {
                return item
            }
            if let contents, let baseContent, baseContent == item.contentVersion - 1,
               baseMetadata == item.metadataVersion - 1, targetParent == item.parent,
               targetName == item.name, type == nil || type == item.type,
               try sourceMatches(contents, item: item) {
                return item
            }
            do {
                try checkVersions(item, content: baseContent, metadata: baseMetadata)
            } catch DriveError.conflict {
                if preserveConflict, let contents, !item.isFolder, try !sourceMatches(contents, item: item) {
                    try await saveConflict(item, contents: contents, config: config, progress: progress)
                }
                throw DriveError.conflict
            }
            try validateParent(targetParent, moving: id)
            if let existing = try store.child(named: targetName, of: targetParent), existing.id != id {
                throw DriveError.collision
            }
            guard item.metadataVersion < Int64.max - 1 else { throw DriveError.inconsistent }
            if contents != nil {
                guard !item.isFolder else { throw DriveError.unsupported }
                item.contentVersion += 1
            }
            item.parent = targetParent
            item.name = targetName
            item.type = type ?? item.type
            item.created = created ?? item.created
            item.modified = modified ?? (contents == nil ? item.modified : Date())
            item.metadataVersion += 1
            return try await submit([item], source: contents, config: config, channel: channel, progress: progress)[0]
        }
    }

    private func saveConflict(_ item: DriveItem, contents: URL, config: DriveSettings, progress: Progress?) async throws {
        let hash = try sourceDigest(contents)
        let token = "conflict:\(item.id):\(item.contentVersion):\(hash)"
        var request = token
        while let existing = try store.request(request) {
            if existing.sha256 == hash { return }
            // The prior copy was itself edited. Preserve that edit too.
            request += ":\(existing.id)"
        }
        let id = UUID()
        let suffix = " (conflict \(id.uuidString.prefix(8)))"
        let path = item.name as NSString
        let ext = path.pathExtension
        let ending = ext.isEmpty || ext.utf8.count > 64 ? "" : "." + ext
        var stem = ending.isEmpty ? item.name : path.deletingPathExtension
        while stem.utf8.count + suffix.utf8.count + ending.utf8.count > 255 { stem.removeLast() }
        let name = try DriveItem.checkedName(stem + suffix + ending)
        guard try store.child(named: name, of: item.parent) == nil else { throw DriveError.collision }
        let now = Date()
        let copy = DriveItem(id: id, parent: item.parent, name: name, isFolder: false, type: item.type,
                             size: 0, created: now, modified: now, contentVersion: 1, metadataVersion: 1,
                             deleted: false, channel: item.channel, chunks: [], sha256: nil, encrypted: false)
        _ = try await submit([copy], source: contents, config: config, channel: item.channel,
                             progress: progress, requestID: request)
    }

    public func delete(id: UUID, baseContent: Int64?, baseMetadata: Int64?, recursive: Bool = false) async throws {
        try await locked {
            let (config, channel) = try configured()
            try await prepare(channel: channel)
            guard id != DriveItem.rootID else { throw DriveError.unsupported }
            guard let item = try store.item(id) else { return }
            try checkVersions(item, content: baseContent, metadata: baseMetadata)
            var items = [item]
            var index = 0
            while index < items.count {
                let folder = items[index]
                index += 1
                guard folder.isFolder else { continue }
                var cursor: String?
                while true {
                    let page = try store.children(of: folder.id, after: cursor, limit: 256)
                    guard let last = page.last else { break }
                    guard recursive else { throw DriveError.directoryNotEmpty }
                    items.append(contentsOf: page)
                    cursor = last.id.uuidString
                }
            }
            let now = Date()
            guard items.allSatisfy({ $0.metadataVersion < Int64.max - 1 }) else { throw DriveError.inconsistent }
            let tombstones = items.reversed().map { original in
                var item = original
                item.deleted = true
                item.modified = now
                item.metadataVersion += 1
                item.chunks = []
                item.sha256 = nil
                return item
            }
            _ = try await submit(tombstones, source: nil, config: config, channel: channel, progress: nil)
        }
    }

    public func retry(automatic: Bool = false, resumeSuspended: Bool = true) async throws {
        try await locked {
            let (config, channel) = try configured()
            if automatic {
                guard config.automaticSync, try !store.isUploadSuspended() else { return }
            } else if resumeSuspended {
                try store.resumeUpload()
            } else if try store.isUploadSuspended() {
                throw DriveError.paused
            }
            try await prepare(channel: channel)
        }
    }

    public func setPinned(id: UUID, pinned: Bool) async throws {
        try await locked { try store.setPinned(id, pinned: pinned) }
    }

    func evict(using cache: any DownloadCache, manual: Bool = false,
               now: Int64 = Int64(Date().timeIntervalSince1970)) async throws -> EvictionReport {
        try await locked {
            var report = EvictionReport()
            let config = settings.load()
            guard let channel = config.channel, !config.paused, try store.head().channel == channel else {
                if manual { throw config.paused ? DriveError.paused : DriveError.unconfigured }
                return report
            }
            var downloads = try store.downloads()
            guard manual || !downloads.isEmpty else { return report }
            let pending = Set(try store.pending()?.items.map(\.id) ?? [])
            let bySize = !manual && config.evictionPolicy == .cacheSize
            let inventory = manual || bySize ? try await cache.materialized() : nil
            if manual, let inventory {
                // A Mac upgraded from a previous release can have materialized files
                // with no local verification record. Establish proof before removal.
                let unknown = Set(inventory.keys).subtracting(pending).subtracting(downloads.map(\.id))
                let unverified = try unknown.filter { try !store.isPinned($0) && store.item($0)?.isFolder == false }
                if !unverified.isEmpty {
                    try await verifyExistingDownloads(unverified, channel: channel)
                    downloads = try store.downloads()
                }
            }
            var used: Int64 = 0
            if let inventory {
                report.retained = inventory.count
                for size in inventory.values { used += min(Int64.max - used, max(0, size)) }
            }
            for download in downloads {
                try Task.checkCancellation()
                let id = download.id
                guard let item = try store.item(id), !item.isFolder, item.channel == channel,
                      item.contentVersion == download.version, item.sha256 == download.checksum else {
                    try store.finishEviction(id)
                    continue
                }
                if let inventory, inventory[id] == nil {
                    // The system may still be installing a just-uploaded file.
                    if now < download.touched + 60 {
                        report.wake(at: now + 10)
                    } else {
                        try store.finishEviction(id)
                    }
                    continue
                }
                if bySize && used <= config.downloadBudget { continue }
                let due = max(download.retry, download.touched + Int64(config.evictionPolicy.delay))
                if !manual && now < due {
                    report.wake(at: due)
                    continue
                }
                guard !pending.contains(id), !(try store.isPinned(id)) else { continue }
                let current = settings.load()
                guard !current.paused, current.channel == channel,
                      manual || (config.evictionPolicy == current.evictionPolicy &&
                                 config.downloadBudget == current.downloadBudget) else { break }
                // An encrypted version is only recoverable on this Mac while its key is available.
                if item.encrypted, (try? encryptionKey(false)) == nil {
                    report.wake(at: now + 300)
                    continue
                }
                do {
                    try await cache.evict(id)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // An open file, an upload still settling in Finder, or a protected
                    // download may become eligible later. Never unlink a Finder URL.
                    let retry = now + min(300, 2 << download.failures)
                    try store.finishEviction(id, retry: retry)
                    report.wake(at: retry)
                    continue
                }
                try store.finishEviction(id)
                used -= inventory?[id] ?? 0
                report.removed += 1
                if inventory != nil { report.retained -= 1 }
            }
            return report
        }
    }

    private func verifyExistingDownloads(_ ids: Set<UUID>, channel: Int64) async throws {
        let work = try workspace()
        defer { try? fm.removeItem(at: work) }
        try await withSession(channel: channel) { session in
            // Reconstruct an isolated copy so a failed check cannot alter Finder's index.
            let recovered = try MetadataStore(url: work.appendingPathComponent("check.sqlite3"))
            try await rebuild(channel: channel, session: session, into: recovered)
            for id in ids {
                try Task.checkCancellation()
                guard let item = try store.item(id), !item.isFolder, try recovered.item(id) == item else { continue }
                let key = try item.encrypted ? SymmetricKey(data: encryptionKey(false)) : nil
                var hash = SHA256()
                var size: Int64 = 0
                for (index, chunk) in item.chunks.enumerated() {
                    guard chunk.size > 0, chunk.size <= chunkSize, Int64(chunk.size) <= item.size - size else {
                        throw DriveError.integrity
                    }
                    let bytes = try await verifyBlock(chunk, item: item, index: index, key: key, work: work, session: session)
                    hash.update(data: bytes)
                    size += Int64(bytes.count)
                }
                guard size == item.size, digest(hash.finalize()) == item.sha256 else { throw DriveError.integrity }
                try store.recordDownload(item, afterFetch: false)
            }
        }
    }

    public func recover() async throws {
        try await locked {
            let (_, channel) = try configured()
            guard try store.pending() == nil else { throw DriveError.busy }
            try await withSession(channel: channel) { try await rebuild(channel: channel, session: $0) }
        }
    }

    public func backup() async throws {
        try await locked {
            let (config, channel) = try configured()
            try await prepare(channel: channel)
            try await withSession(channel: channel) { session in
                _ = try await reconcile(channel: channel, session: session)
                try await sendBackup(config: config, channel: channel, session: session)
            }
        }
    }

    private func sendBackup(config: DriveSettings, channel: Int64, session: any RemoteSession) async throws {
        let snapshot = try store.snapshot(channel: channel)
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.maxJournalSize else { throw DriveError.unsupported }
        try checkSpace(main: Int64(data.count), extra: Int64(data.count), budget: config.cacheBudget)
        let work = try workspace()
        defer { try? fm.removeItem(at: work) }
        let file = work.appendingPathComponent("telecloud-snapshot.json")
        try data.write(to: file, options: .withoutOverwriting)
        let id = try await session.upload(channel: channel, file: file, tag: Self.snapshotPrefix + snapshot.id.uuidString)
        try fm.removeItem(at: file)
        try await session.downloadVerifiedCopy(channel: channel, message: id, to: file, maximumBytes: Int64(data.count))
        guard try Data(contentsOf: file) == data else { throw DriveError.integrity }
        try store.didBackUp(revision: snapshot.revision)
    }

    public func performMaintenance(automatic: Bool = true) async throws -> Bool {
        try await locked {
            let config = settings.load()
            guard !config.paused, !automatic || config.automaticSync, try !store.hasPendingChanges() else { return false }
            let (_, channel) = try configured()
            try cleanStaging(keeping: nil)
            return try await withSession(channel: channel) { session in
                let changed = try await reconcile(channel: channel, session: session)
                if try store.backupDue(config.backupFrequency) {
                    try await sendBackup(config: config, channel: channel, session: session)
                }
                return changed
            }
        }
    }

    private func reconcile(channel: Int64, session: any RemoteSession) async throws -> Bool {
        let head = try store.head()
        if head.channel == nil {
            try await rebuild(channel: channel, session: session)
            return true
        }
        let latest = try await session.latestJournal(channel: channel, prefix: Self.journalPrefix)
        let known = head.operation.map { Self.journalPrefix + $0.uuidString }
        if latest?.caption == known { return false }
        let records = try await session.documents(channel: channel, prefixes: [Self.journalPrefix])
            .sorted { $0.id < $1.id }
        guard let last = records.last, last.id == latest?.id else { throw DriveError.inconsistent }
        var cursor: Int64 = 0
        if let known {
            guard let match = records.first(where: { $0.caption == known }) else { throw DriveError.inconsistent }
            cursor = match.id
        }
        let work = try workspace()
        defer { try? fm.removeItem(at: work) }
        var tail: [Journal] = []
        for record in records where record.id > cursor {
            let entry: Journal = try await readRecord(record, at: work, channel: channel, session: session)
            guard record.caption == Self.journalPrefix + entry.operation.uuidString else { throw DriveError.inconsistent }
            tail.append(entry)
        }
        try store.fastForward(tail, channel: channel)
        return !tail.isEmpty
    }

    public func orphanedBlocks() async throws -> [Int64] {
        try await locked {
            let (_, channel) = try configured()
            return try await withSession(channel: channel) { try await scanOrphans(channel: channel, session: $0) }
        }
    }

    public func purgeOrphans(_ ids: [Int64]) async throws {
        try await locked {
            let (_, channel) = try configured()
            try await withSession(channel: channel) { session in
                let safe = try await scanOrphans(channel: channel, session: session)
                guard (1...100).contains(ids.count), Set(ids).count == ids.count, Set(ids).isSubset(of: safe) else {
                    throw DriveError.conflict
                }
                try await session.deleteDocuments(channel: channel, messages: ids)
            }
        }
    }

    // Retain all committed content versions, including tombstoned files. Refuse
    // cleanup if history is incomplete, diverges, or a local writer needs replay.
    private func scanOrphans(channel: Int64, session: any RemoteSession) async throws -> [Int64] {
        guard try !store.hasPendingChanges() else { throw DriveError.busy }
        let prefix = "telecloud-v1:block:"
        let records = try await session.documents(channel: channel,
            prefixes: [prefix, Self.journalPrefix, Self.snapshotPrefix]).sorted { $0.id < $1.id }
        let work = try workspace()
        defer { try? fm.removeItem(at: work) }
        var protected = Set<Int64>()
        var revision: Int64 = 0
        var operation: UUID?
        var cutoff: Int64 = 0
        for record in records where !record.caption.hasPrefix(prefix) {
            if record.caption.hasPrefix(Self.snapshotPrefix) {
                let snap: DriveSnapshot = try await readRecord(record, at: work, channel: channel, session: session)
                guard snap.format == 1, snap.channel == channel, snap.revision == revision,
                      snap.operation == operation else { throw DriveError.inconsistent }
                protected.formUnion(snap.items.flatMap(\.chunks).map(\.message))
            } else {
                let entry: Journal = try await readRecord(record, at: work, channel: channel, session: session)
                guard entry.format == 1, entry.previousOperation == operation, entry.base == revision,
                      entry.base <= Int64.max - Int64(entry.items.count), !entry.items.isEmpty,
                      entry.items.allSatisfy({ $0.channel == channel }),
                      record.caption == Self.journalPrefix + entry.operation.uuidString else { throw DriveError.inconsistent }
                protected.formUnion(entry.items.flatMap(\.chunks).map(\.message))
                revision = entry.lastRevision
                operation = entry.operation
                cutoff = record.id
            }
        }
        let head = try store.head()
        guard head.channel == channel, head.revision == revision, head.operation == operation else {
            throw DriveError.inconsistent
        }
        let local = try store.snapshot(channel: channel)
        protected.formUnion(local.items.flatMap(\.chunks).map(\.message))
        // An uncommitted tail may still belong to an interrupted operation.
        return records.compactMap { record in
            guard record.id < cutoff, !protected.contains(record.id), record.caption.hasPrefix(prefix) else { return nil }
            let fields = record.caption.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 2, let id = UUID(uuidString: String(fields[0])), let index = UInt(fields[1]),
                  record.caption == "\(prefix)\(id.uuidString):\(index)" else { return nil }
            return record.id
        }
    }

    public func materialize(id: UUID, version: Int64?, to destination: URL,
                            progress: Progress? = nil) async throws -> DriveItem {
        try await locked {
            let (config, channel) = try configured()
            guard let item = try store.item(id), !item.isFolder else { throw DriveError.missing }
            try checkVersions(item, content: version, metadata: nil)
            let largestChunk = Int64(item.chunks.map(\.size).max() ?? 0)
            guard largestChunk <= Int64(chunkSize) else { throw DriveError.integrity }
            let parallel = min(config.maxDownloads, item.chunks.count)
            try checkSpace(main: item.size, extra: 2 * (largestChunk + 28) * Int64(parallel), budget: config.cacheBudget)
            let work = try workspace()
            defer { try? fm.removeItem(at: work) }
            let key = try item.encrypted ? SymmetricKey(data: encryptionKey(false)) : nil
            progress?.totalUnitCount = max(1, item.size)
            let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard outFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
            do {
                try store.queueDownload(item)
                try await withSession(channel: channel) { session in
                    var sha = SHA256()
                    var received: Int64 = 0
                    for start in stride(from: 0, to: item.chunks.count, by: config.maxDownloads) {
                        let indices = start..<min(item.chunks.count, start + config.maxDownloads)
                        var batch: Int64 = 0
                        for index in indices {
                            let chunk = item.chunks[index]
                            guard chunk.size > 0, chunk.size <= chunkSize, chunk.message > 0,
                                  Int64(chunk.size) <= item.size - received - batch else { throw DriveError.integrity }
                            batch += Int64(chunk.size)
                        }
                        try checkTransfer(item)
                        let began = ContinuousClock.now
                        try await Transfers.fetch(indices, item: item, work: work, session: session)
                        for index in indices {
                            try checkTransfer(item)
                            let temp = work.appendingPathComponent("part-\(index)")
                            let bytes = try verifiedBytes(at: temp, chunk: item.chunks[index], item: item, index: index, key: key)
                            sha.update(data: bytes)
                            try output.write(contentsOf: bytes)
                            try fm.removeItem(at: temp)
                            received += Int64(bytes.count)
                            progress?.completedUnitCount = received
                        }
                        try await pace(batch, since: began, config: config, download: item)
                    }
                    guard received == item.size, digest(sha.finalize()) == item.sha256 else { throw DriveError.integrity }
                }
                try output.close()
                try checkTransfer(item)
                try store.completeDownload(item)
                progress?.completedUnitCount = progress?.totalUnitCount ?? 1
                return item
            } catch {
                if error is CancellationError { try? store.cancelDownload(item.id) }
                try? output.close()
                try? fm.removeItem(at: destination)
                throw error
            }
        }
    }

    private func prepare(channel: Int64) async throws {
        let pending = try store.pending()
        try cleanStaging(keeping: pending?.sourceName)
        if try store.head().channel == nil {
            guard pending == nil else { throw DriveError.inconsistent }
            try await withSession(channel: channel) { try await rebuild(channel: channel, session: $0) }
        }
        if let pending {
            guard try !store.isUploadSuspended() else { throw DriveError.paused }
            guard pending.channel == channel else { throw DriveError.conflict }
            let wait = pending.retryAfter?.timeIntervalSinceNow ?? 0
            if wait > 0 { throw TelegramError.rateLimited(seconds: Int(ceil(wait))) }
            try await withSession(channel: channel) { session in
                _ = try await finishWithBackoff(pending, session: session, progress: nil)
            }
        }
    }

    private func cleanStaging(keeping source: String?) throws {
        for entry in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            if name != source, name.hasPrefix("source-") || name.hasPrefix("work-") {
                try fm.removeItem(at: entry)
            }
        }
    }

    private func submit(_ items: [DriveItem], source: URL?, config: DriveSettings, channel: Int64, progress: Progress?,
                        requestID: String? = nil) async throws -> [DriveItem] {
        let head = try store.head()
        guard head.revision <= Int64.max - Int64(items.count) else { throw DriveError.inconsistent }
        let operation = UUID()
        let sourceName = source.map { _ in "source-\(operation.uuidString)" }
        var pending = Pending(operation: operation, base: head.revision, previousOperation: head.operation,
                              items: items, sourceName: sourceName, channel: channel, requestID: requestID)
        let journalEstimate = try JSONEncoder().encode(pending.journal).count
        guard journalEstimate <= Self.maxJournalSize else { throw DriveError.unsupported }
        if let source, let sourceName {
            let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
                throw DriveError.unsupported
            }
            try checkSpace(main: Int64(size), extra: 2 * min(Int64(chunkSize * config.maxUploads), Int64(size)) + 56 * Int64(config.maxUploads), budget: config.cacheBudget)
            let target = directory.appendingPathComponent(sourceName)
            do {
                try fm.copyItem(at: source, to: target)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                let handle = try FileHandle(forWritingTo: target)
                try handle.synchronize()
                try handle.close()
                let copiedSize = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard copiedSize == size else { throw DriveError.conflict }
                if config.encryption { _ = try encryptionKey(!store.hasEncryptedHistory()) }
                pending.items[0].size = Int64(size)
                pending.items[0].encrypted = config.encryption
                pending.items[0].chunks = []
                pending.items[0].sha256 = nil
                try store.save(pending)
            } catch {
                try? fm.removeItem(at: target)
                throw error
            }
        } else {
            try store.save(pending)
        }
        let queued = pending
        return try await withSession(channel: channel) { try await finishWithBackoff(queued, session: $0, progress: progress) }
    }

    private func finishWithBackoff(_ initial: Pending, session: any RemoteSession, progress: Progress?) async throws -> [DriveItem] {
        do {
            return try await finish(initial, session: session, progress: progress)
        } catch TelegramError.rateLimited(let seconds) {
            if var saved = try store.pending(), saved.operation == initial.operation {
                saved.retryAfter = Date().addingTimeInterval(TimeInterval(max(1, seconds)))
                try store.save(saved)
            }
            throw TelegramError.rateLimited(seconds: seconds)
        }
    }

    private func finish(_ initial: Pending, session: any RemoteSession, progress: Progress?) async throws -> [DriveItem] {
        var pending = initial
        // Reject writes on top of a missing or divergent chain. The only
        // legitimate newer head is our own journal after a lost acknowledgement.
        let head = try await session.latestJournal(channel: initial.channel, prefix: Self.journalPrefix)
        let expected = initial.previousOperation.map { Self.journalPrefix + $0.uuidString }
        let own = Self.journalPrefix + initial.operation.uuidString
        guard head?.caption == expected || (initial.inFlight == own && head?.caption == own) else {
            throw DriveError.inconsistent
        }
        let work = try workspace()
        defer { try? fm.removeItem(at: work) }
        if let sourceName = pending.sourceName {
            var item = pending.items[0]
            let input = try FileHandle(forReadingFrom: directory.appendingPathComponent(sourceName))
            defer { try? input.close() }
            let key = try item.encrypted ? SymmetricKey(data: encryptionKey(false)) : nil
            progress?.totalUnitCount = max(1, item.size)
            var sha = SHA256()
            var index = 0
            var processed: Int64 = 0
            let config = settings.load()
            while processed < item.size {
                try checkTransfer()
                let began = ContinuousClock.now
                let before = processed
                var parts = [UploadPart]()
                let checkpoint = index < item.chunks.count
                repeat {
                    try Task.checkCancellation()
                    let count = Int(min(Int64(chunkSize), item.size - processed))
                    guard let bytes = try input.read(upToCount: count), bytes.count == count else { throw DriveError.integrity }
                    let checksum = digest(SHA256.hash(data: bytes))
                    sha.update(data: bytes)
                    if checkpoint {
                        let saved = item.chunks[index]
                        guard saved.size == count, saved.sha256 == checksum else { throw DriveError.integrity }
                    } else {
                        let part = work.appendingPathComponent("telecloud-block-\(index).bin")
                        try checkSpace(main: 0, extra: 2 * Int64(count + 28), budget: Int64.max)
                        if let key {
                            let box = try AES.GCM.seal(bytes, using: key, authenticating: associatedData(item, index: index))
                            guard let combined = box.combined else { throw DriveError.integrity }
                            try combined.write(to: part, options: .withoutOverwriting)
                        } else {
                            try bytes.write(to: part, options: .withoutOverwriting)
                        }
                        let tag = "telecloud-v1:block:\(pending.operation.uuidString):\(index)"
                        let ambiguous = (pending.uncertainThrough ?? -1) >= index || pending.inFlight == tag
                        parts.append(UploadPart(index: index, file: part, tag: tag, checksum: checksum,
                                                count: count, ambiguous: ambiguous))
                    }
                    processed += Int64(count)
                    index += 1
                } while !checkpoint && parts.count < config.maxUploads && processed < item.size

                if !checkpoint {
                    // A crash can leave any subset of this batch on Telegram. Keep
                    // the high-water mark even if retry uses a smaller batch size.
                    pending.uncertainThrough = max(index - 1, pending.uncertainThrough ?? -1)
                    pending.inFlight = nil
                    try store.save(pending)
                    try checkTransfer()
                    let chunks = try await Transfers.send(parts, channel: pending.channel, session: session)
                    for part in parts { try fm.removeItem(at: part.file) }
                    item.chunks.append(contentsOf: chunks)
                }
                for position in (checkpoint ? index - 1 : index - parts.count)..<index {
                    try checkTransfer()
                    _ = try await verifyBlock(item.chunks[position], item: item, index: position,
                                              key: key, work: work, session: session)
                }
                if !checkpoint {
                    pending.items[0] = item
                    if (pending.uncertainThrough ?? -1) < index { pending.uncertainThrough = nil }
                    try store.save(pending)
                }
                progress?.completedUnitCount = processed
                try await pace((processed - before) * (checkpoint ? 1 : 2), since: began, config: config)
            }
            guard item.chunks.count == index, (try input.read(upToCount: 1))?.isEmpty != false else { throw DriveError.integrity }
            item.sha256 = digest(sha.finalize())
            pending.items[0] = item
            try store.save(pending)
        }
        try checkTransfer()
        let data = try JSONEncoder().encode(pending.journal)
        guard data.count <= Self.maxJournalSize else { throw DriveError.unsupported }
        let journal = work.appendingPathComponent("telecloud-journal.json")
        try data.write(to: journal, options: .withoutOverwriting)
        let tag = Self.journalPrefix + pending.operation.uuidString
        let message = try await publish(journal, tag: tag, pending: &pending, session: session)
        try fm.removeItem(at: journal)
        let readback = work.appendingPathComponent("verified-journal.json")
        try await session.downloadVerifiedCopy(channel: pending.channel, message: message, to: readback,
                                               maximumBytes: Int64(Self.maxJournalSize))
        // A retried encoding can have a different dictionary key order.
        guard let confirmed = try? JSONDecoder().decode(Journal.self, from: Data(contentsOf: readback)),
              confirmed == pending.journal else { throw DriveError.integrity }
        try store.commit(pending)
        if let source = pending.sourceName { try? fm.removeItem(at: directory.appendingPathComponent(source)) }
        progress?.completedUnitCount = progress?.totalUnitCount ?? 1
        CoreEnvironment.logger.info("Committed TeleCloud operation with \(pending.items.count) item changes")
        return pending.items
    }

    private func checkTransfer(_ download: DriveItem? = nil) throws {
        try Task.checkCancellation()
        guard !settings.load().paused else { throw DriveError.paused }
        if let download {
            try store.checkDownload(download)
        } else if try store.isUploadSuspended() {
            throw DriveError.paused
        }
    }

    // TDLib owns socket I/O. Pace aggregate plaintext bytes per batch, counting
    // both uploads and verification reads, with cancellation during long waits.
    private func pace(_ bytes: Int64, since start: ContinuousClock.Instant, config: DriveSettings,
                      download: DriveItem? = nil) async throws {
        guard config.bandwidthLimit > 0 else { return }
        let deadline = start.advanced(by: .seconds(Double(bytes) / Double(config.bandwidthLimit)))
        while ContinuousClock.now < deadline {
            try checkTransfer(download)
            if settings.load().bandwidthLimit != config.bandwidthLimit { return }
            try await Task.sleep(until: min(deadline, .now.advanced(by: .seconds(1))), clock: .continuous)
        }
    }

    private func verifyBlock(_ chunk: DriveChunk, item: DriveItem, index: Int, key: SymmetricKey?,
                             work: URL, session: any RemoteSession) async throws -> Data {
        let copy = work.appendingPathComponent("verified-\(index)")
        defer { try? fm.removeItem(at: copy) }
        let expected = chunk.size + (item.encrypted ? 28 : 0)
        try checkSpace(main: 0, extra: 2 * Int64(expected), budget: Int64.max)
        try await session.downloadVerifiedCopy(channel: item.channel, message: chunk.message, to: copy,
                                               maximumBytes: Int64(expected))
        return try verifiedBytes(at: copy, chunk: chunk, item: item, index: index, key: key)
    }

    private func verifiedBytes(at url: URL, chunk: DriveChunk, item: DriveItem, index: Int,
                               key: SymmetricKey?) throws -> Data {
        let stored = try Data(contentsOf: url, options: .mappedIfSafe)
        let bytes: Data
        if let key {
            do {
                bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: stored), using: key,
                                         authenticating: associatedData(item, index: index))
            } catch { throw DriveError.integrity }
        } else {
            bytes = stored
        }
        guard bytes.count == chunk.size, digest(SHA256.hash(data: bytes)) == chunk.sha256 else {
            throw DriveError.integrity
        }
        return bytes
    }

    private func publish(_ file: URL, tag: String, pending: inout Pending, session: any RemoteSession) async throws -> Int64 {
        if let inFlight = pending.inFlight {
            guard inFlight == tag else { throw DriveError.inconsistent }
            if let confirmed = try await session.find(channel: pending.channel, tag: tag) { return confirmed }
        } else {
            pending.inFlight = tag
            try store.save(pending)
        }
        return try await session.upload(channel: pending.channel, file: file, tag: tag)
    }

    private func rebuild(channel: Int64, session: any RemoteSession, into destination: MetadataStore? = nil) async throws {
        let records = try await session.documents(channel: channel, prefixes: [Self.journalPrefix, Self.snapshotPrefix])
        let work = try workspace()
        defer { try? fm.removeItem(at: work) }

        // A damaged optional snapshot must not make a complete journal unreadable.
        // Only skip an undecodable snapshot when its base history can be replayed.
        var latest: RemoteDocument?
        let snapshots = records.filter { $0.caption.hasPrefix(Self.snapshotPrefix) }.sorted { $0.id > $1.id }
        var snapshot: DriveSnapshot?
        for candidate in snapshots {
            let downloaded: DriveSnapshot
            do {
                downloaded = try await readRecord(candidate, at: work, channel: channel, session: session)
            } catch is DecodingError {
                guard records.contains(where: { $0.id < candidate.id && $0.caption.hasPrefix(Self.journalPrefix) })
                else { throw DriveError.inconsistent }
                continue
            }
            guard candidate.caption == Self.snapshotPrefix + downloaded.id.uuidString else { throw DriveError.inconsistent }
            let base = records.filter { $0.id < candidate.id && $0.caption.hasPrefix(Self.journalPrefix) }.max { $0.id < $1.id }
            guard base?.caption == downloaded.operation.map({ Self.journalPrefix + $0.uuidString }) else {
                throw DriveError.inconsistent
            }
            latest = candidate
            snapshot = downloaded
            break
        }

        var journals: [Journal] = []
        var seen: [UUID: Journal] = [:]
        var covered: Set<String> = []
        let entries = records.filter { $0.caption.hasPrefix(Self.journalPrefix) }
        for record in entries.sorted(by: { $0.id < $1.id }) {
            try Task.checkCancellation()
            if let latest, record.id < latest.id {
                covered.insert(record.caption)
                continue
            }
            if covered.contains(record.caption) { continue }
            let journal: Journal = try await readRecord(record, at: work, channel: channel, session: session)
            guard record.caption == Self.journalPrefix + journal.operation.uuidString else { throw DriveError.inconsistent }
            if let old = seen[journal.operation] {
                guard journal == old else { throw DriveError.inconsistent }
            } else {
                journals.append(journal)
                seen[journal.operation] = journal
            }
        }
        let head = try store.head()
        if let previous = head.operation {
            if let snapshot, head.revision <= snapshot.revision {
                guard covered.contains(Self.journalPrefix + previous.uuidString),
                      head.revision != snapshot.revision || snapshot.operation == previous else { throw DriveError.inconsistent }
            } else {
                guard let recovered = seen[previous], recovered.base >= 0,
                      recovered.base <= Int64.max - Int64(recovered.items.count), recovered.lastRevision == head.revision else {
                    throw DriveError.inconsistent
                }
            }
        }
        try (destination ?? store).rebuild(journals, channel: channel, snapshot: snapshot)
    }

    private func readRecord<T: Decodable>(_ record: RemoteDocument, at work: URL, channel: Int64,
                                          session: any RemoteSession) async throws -> T {
        guard (1...Int64(Self.maxJournalSize)).contains(record.size) else { throw DriveError.inconsistent }
        let target = work.appendingPathComponent("record-\(record.id).json")
        try checkSpace(main: 0, extra: 2 * record.size, budget: Int64.max)
        try await session.download(channel: channel, message: record.id, to: target, maximumBytes: record.size)
        defer { try? fm.removeItem(at: target) }
        guard try target.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(record.size) else {
            throw DriveError.integrity
        }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: target))
    }

    private func checkSpace(main: Int64, extra: Int64, budget: Int64) throws {
        let available = try availableBytes(directory)
        guard main >= 0, extra >= 0, main <= budget, available >= minimumFree,
              extra <= available - minimumFree, main <= available - minimumFree - extra else { throw DriveError.lowDisk }
    }

    private func workspace() throws -> URL {
        let url = directory.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func sourceMatches(_ url: URL, item: DriveItem) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map(Int64.init) == item.size else { return false }
        return try sourceDigest(url) == item.sha256
    }

    private func sourceDigest(_ url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw DriveError.unsupported }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var checksum = SHA256()
        while let data = try input.read(upToCount: min(chunkSize, 1024 * 1024)), !data.isEmpty {
            try Task.checkCancellation()
            checksum.update(data: data)
        }
        return digest(checksum.finalize())
    }

    private func associatedData(_ item: DriveItem, index: Int) -> Data {
        Data("telecloud-v1:\(item.id.uuidString):\(item.contentVersion):\(index)".utf8)
    }

    private func digest<T: Sequence>(_ bytes: T) -> String where T.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
