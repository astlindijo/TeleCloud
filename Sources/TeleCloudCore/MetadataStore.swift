import Darwin
import Foundation
import SQLite3

private enum Binding {
    case text(String), number(Int64), bytes(Data), null
}

public final class MetadataStore: @unchecked Sendable {
    private let db: OpaquePointer
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(url: URL) throws {
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let connection else {
            sqlite3_close_v2(connection)
            throw DriveError.database(status)
        }
        db = connection
        sqlite3_busy_timeout(db, 5_000)
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = FULL")
        try transaction {
            let version = try rows("PRAGMA user_version", read: { sqlite3_column_int64($0, 0) }).first ?? 0
            guard version <= 4 else { throw DriveError.inconsistent }
            if version == 0 {
                try execute("""
                    CREATE TABLE drive_state (
                        key INTEGER PRIMARY KEY CHECK (key = 1), epoch TEXT NOT NULL,
                        revision INTEGER NOT NULL CHECK (revision >= 0), operation TEXT, channel INTEGER
                    );
                    CREATE TABLE items (
                        id TEXT PRIMARY KEY, parent TEXT NOT NULL, name_key TEXT NOT NULL,
                        deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
                        folder INTEGER NOT NULL CHECK (folder IN (0, 1)), size INTEGER NOT NULL CHECK (size >= 0),
                        payload BLOB NOT NULL
                    );
                    CREATE UNIQUE INDEX active_names ON items(parent, name_key) WHERE deleted = 0;
                    CREATE INDEX active_children ON items(parent, id) WHERE deleted = 0;
                    CREATE TABLE changes (revision INTEGER PRIMARY KEY, previous_parent TEXT, payload BLOB NOT NULL);
                    CREATE TABLE pending (key INTEGER PRIMARY KEY CHECK (key = 1), size INTEGER NOT NULL, payload BLOB NOT NULL);
                    CREATE TABLE requests (token TEXT PRIMARY KEY, item_id TEXT NOT NULL);
                    PRAGMA user_version = 1;
                    """)
                try run("INSERT INTO drive_state VALUES (1, ?, 0, NULL, NULL)", [.text(UUID().uuidString)])
            }
            if version < 2 {
                try execute("ALTER TABLE drive_state ADD COLUMN encrypted_history INTEGER NOT NULL DEFAULT 0 CHECK (encrypted_history IN (0, 1))")
                if version == 1 {
                    var cursor: Int64 = 0
                    while true {
                        let page = try changes(after: cursor, limit: 256)
                        if page.contains(where: { $0.item.encrypted }) {
                            try execute("UPDATE drive_state SET encrypted_history = 1")
                            break
                        }
                        guard let last = page.last else { break }
                        cursor = last.revision
                    }
                }
                try execute("PRAGMA user_version = 2")
            }
            if version < 3 {
                try execute("""
                    CREATE TABLE pins (id TEXT PRIMARY KEY);
                    CREATE TABLE downloads (
                        id TEXT PRIMARY KEY, version INTEGER NOT NULL, checksum TEXT NOT NULL,
                        touched INTEGER NOT NULL, retry INTEGER NOT NULL, failures INTEGER NOT NULL DEFAULT 0
                    );
                    CREATE INDEX downloads_age ON downloads(touched);
                    CREATE TABLE finder_events (
                        sequence INTEGER PRIMARY KEY, revision INTEGER, pin_payload BLOB
                    );
                    INSERT INTO finder_events(sequence,revision) SELECT revision,revision FROM changes;
                    CREATE TRIGGER record_change AFTER INSERT ON changes BEGIN
                        INSERT INTO finder_events(revision) VALUES (new.revision);
                    END;
                    PRAGMA user_version = 3;
                    """)
            }
            if version < 4 {
                try execute("""
                    CREATE TABLE transfer_control (
                        key INTEGER PRIMARY KEY CHECK (key = 1), suspended INTEGER NOT NULL,
                        backup_time INTEGER NOT NULL, backup_revision INTEGER NOT NULL
                    );
                    INSERT INTO transfer_control VALUES (1, 0, 0, 0);
                    CREATE TABLE download_queue (id TEXT PRIMARY KEY, version INTEGER NOT NULL);
                    PRAGMA user_version = 4;
                    """)
            }
        }
    }

    deinit { sqlite3_close_v2(db) }

    private func execute(_ sql: String) throws {
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw DriveError.database(status) }
    }

    private func withStatement<T>(_ sql: String, _ bindings: [Binding], _ action: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        var prepared: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &prepared, nil)
        guard status == SQLITE_OK, let prepared else { throw DriveError.database(status) }
        defer { sqlite3_finalize(prepared) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, binding) in bindings.enumerated() {
            let position = Int32(offset + 1)
            let status: Int32
            switch binding {
            case .text(let value): status = sqlite3_bind_text(prepared, position, value, -1, copy)
            case .number(let value): status = sqlite3_bind_int64(prepared, position, value)
            case .null: status = sqlite3_bind_null(prepared, position)
            case .bytes(let value):
                status = value.withUnsafeBytes { sqlite3_bind_blob(prepared, position, $0.baseAddress, Int32($0.count), copy) }
            }
            guard status == SQLITE_OK else { throw DriveError.database(status) }
        }
        return try action(prepared)
    }

    private func rows<T>(_ sql: String, _ bindings: [Binding] = [], read: (OpaquePointer) throws -> T) throws -> [T] {
        try withStatement(sql, bindings) { statement in
            var result: [T] = []
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { return result }
                guard status == SQLITE_ROW else { throw DriveError.database(status) }
                result.append(try read(statement))
            }
        }
    }

    private func run(_ sql: String, _ bindings: [Binding] = []) throws {
        try withStatement(sql, bindings) {
            let status = sqlite3_step($0)
            guard status == SQLITE_DONE else { throw DriveError.database(status) }
        }
    }

    private func transaction<T>(_ action: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try action()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func string(_ row: OpaquePointer, _ col: Int32) -> String? {
        sqlite3_column_text(row, col).map { String(cString: $0) }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ row: OpaquePointer, _ col: Int32) throws -> T {
        guard let bytes = sqlite3_column_blob(row, col) else { throw DriveError.inconsistent }
        return try decoder.decode(type, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, col))))
    }

    public func item(_ id: UUID) throws -> DriveItem? {
        if id == DriveItem.rootID { return .root }
        return try rows("SELECT payload FROM items WHERE id = ? AND deleted = 0", [.text(id.uuidString)]) {
            try decode(DriveItem.self, $0, 0)
        }.first
    }

    public func child(named name: String, of parent: UUID) throws -> DriveItem? {
        try rows("SELECT payload FROM items WHERE parent = ? AND name_key = ? AND deleted = 0",
                 [.text(parent.uuidString), .text(DriveItem.nameKey(name))]) {
            try decode(DriveItem.self, $0, 0)
        }.first
    }

    public func children(of parent: UUID, after cursor: String?, limit: Int) throws -> [DriveItem] {
        try rows("SELECT payload FROM items WHERE parent = ? AND id > ? AND deleted = 0 ORDER BY id LIMIT ?",
                 [.text(parent.uuidString), .text(cursor ?? ""), .number(Int64(max(0, limit)))]) {
            try decode(DriveItem.self, $0, 0)
        }
    }

    public func workingSet(after cursor: String?, limit: Int) throws -> [DriveItem] {
        try rows("SELECT payload FROM items WHERE id > ? AND deleted = 0 ORDER BY id LIMIT ?",
                 [.text(cursor ?? ""), .number(Int64(max(0, limit)))]) { try decode(DriveItem.self, $0, 0) }
    }

    private func readChange(_ row: OpaquePointer) throws -> DriveChange {
        DriveChange(revision: sqlite3_column_int64(row, 0), item: try decode(DriveItem.self, row, 2),
                    previousParent: string(row, 1).flatMap(UUID.init(uuidString:)))
    }

    public func changes(after revision: Int64, limit: Int) throws -> [DriveChange] {
        try rows("SELECT revision, previous_parent, payload FROM changes WHERE revision > ? ORDER BY revision LIMIT ?",
                 [.number(revision), .number(Int64(max(0, limit)))], read: readChange)
    }

    public func recent(limit: Int) throws -> [DriveChange] {
        try rows("SELECT revision, previous_parent, payload FROM changes ORDER BY revision DESC LIMIT ?",
                 [.number(Int64(max(0, limit)))], read: readChange)
    }

    func head() throws -> (epoch: UUID, revision: Int64, operation: UUID?, channel: Int64?) {
        let result = try rows("SELECT epoch, revision, operation, channel FROM drive_state") { row in
            guard let epoch = string(row, 0).flatMap(UUID.init(uuidString:)) else { throw DriveError.inconsistent }
            let channel = sqlite3_column_type(row, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(row, 3)
            return (epoch, sqlite3_column_int64(row, 1), string(row, 2).flatMap(UUID.init(uuidString:)), channel)
        }
        guard let head = result.first else { throw DriveError.inconsistent }
        return head
    }

    public func revision() throws -> Int64 { try head().revision }
    public func finderRevision() throws -> Int64 {
        try rows("SELECT COALESCE(MAX(sequence),0) FROM finder_events") { sqlite3_column_int64($0, 0) }[0]
    }

    public func finderChanges(after revision: Int64, limit: Int) throws -> [DriveChange] {
        try rows("""
            SELECT e.sequence,c.previous_parent,COALESCE(c.payload,e.pin_payload)
            FROM finder_events e LEFT JOIN changes c ON c.revision=e.revision
            WHERE e.sequence > ? ORDER BY e.sequence LIMIT ?
            """, [.number(revision), .number(Int64(max(0, limit)))], read: readChange)
    }

    public func isPinned(_ id: UUID) throws -> Bool {
        try !rows("SELECT 1 FROM pins WHERE id=?", [.text(id.uuidString)]) { _ in true }.isEmpty
    }

    func setPinned(_ id: UUID, pinned: Bool) throws {
        try transaction {
            guard let item = try item(id), !item.isFolder else { throw DriveError.missing }
            guard try isPinned(id) != pinned else { return }
            if pinned {
                try run("INSERT INTO pins VALUES (?)", [.text(id.uuidString)])
            } else {
                try run("DELETE FROM pins WHERE id=?", [.text(id.uuidString)])
                try run("UPDATE downloads SET retry=0,failures=0 WHERE id=?", [.text(id.uuidString)])
            }
            try run("INSERT INTO finder_events(pin_payload) VALUES (?)", [.bytes(try encoder.encode(item))])
        }
    }

    func recordDownload(_ item: DriveItem, afterFetch: Bool) throws {
        guard let checksum = item.sha256, !item.isFolder, !item.deleted else { throw DriveError.integrity }
        let now = Int64(Date().timeIntervalSince1970)
        // Give Finder time to install the materialized file and service the initiating open.
        try run("INSERT OR REPLACE INTO downloads VALUES (?,?,?,?,?,0)",
                [.text(item.id.uuidString), .number(item.contentVersion), .text(checksum),
                 .number(now), .number(afterFetch ? now + 3 : 0)])
    }

    public func hasEvictionWork() throws -> Bool {
        try !rows("SELECT 1 FROM downloads WHERE id NOT IN (SELECT id FROM pins) LIMIT 1") { _ in true }.isEmpty
    }

    public func dataVersion() throws -> Int64 {
        try rows("PRAGMA data_version") { sqlite3_column_int64($0, 0) }[0]
    }

    func downloads() throws -> [LocalDownload] {
        try rows("""
            SELECT d.id,d.version,d.checksum,d.touched,d.retry,d.failures
            FROM downloads d JOIN items i ON d.id=i.id
            WHERE i.deleted=0 AND i.folder=0 AND d.id NOT IN (SELECT id FROM pins)
            ORDER BY d.touched, d.rowid
            """) { row in
                guard let id = string(row, 0).flatMap(UUID.init(uuidString:)),
                      let checksum = string(row, 2) else { throw DriveError.inconsistent }
                return LocalDownload(id: id, version: sqlite3_column_int64(row, 1), checksum: checksum,
                                     touched: sqlite3_column_int64(row, 3), retry: sqlite3_column_int64(row, 4),
                                     failures: sqlite3_column_int64(row, 5))
            }
    }

    func invalidateDownloadProofs() throws {
        // This drops only eligibility records. Finder still owns all contents.
        try run("DELETE FROM downloads")
    }

    func finishEviction(_ id: UUID, retry: Int64? = nil) throws {
        if let retry {
            try run("UPDATE downloads SET retry=?,failures=MIN(10,failures+1) WHERE id=?",
                    [.number(retry), .text(id.uuidString)])
        } else {
            try run("DELETE FROM downloads WHERE id=?", [.text(id.uuidString)])
        }
    }
    public func anchorEpoch() throws -> UUID { try head().epoch }

    public func stats() throws -> DriveStats {
        try rows("""
            SELECT (SELECT COALESCE(SUM(size), 0) FROM items WHERE folder = 0 AND deleted = 0),
                (SELECT COUNT(*) FROM items WHERE folder = 0 AND deleted = 0),
                (SELECT COUNT(*) FROM pending WHERE size >= 0),
                (SELECT COALESCE(MAX(size), 0) FROM pending WHERE size >= 0)
            """) { row in
            DriveStats(remoteBytes: sqlite3_column_int64(row, 0), files: sqlite3_column_int64(row, 1),
                       pendingUploads: sqlite3_column_int64(row, 2), pendingBytes: sqlite3_column_int64(row, 3))
        }[0]
    }

    public func queuedDownloads() throws -> [DriveItem] {
        try rows("SELECT payload FROM download_queue q JOIN items i ON i.id=q.id WHERE i.deleted=0 ORDER BY q.rowid") {
            try decode(DriveItem.self, $0, 0)
        }
    }

    func queueDownload(_ item: DriveItem) throws {
        try run("INSERT OR REPLACE INTO download_queue VALUES (?,?)",
                [.text(item.id.uuidString), .number(item.contentVersion)])
    }

    public func cancelDownload(_ id: UUID) throws {
        try run("DELETE FROM download_queue WHERE id=?", [.text(id.uuidString)])
    }

    func checkDownload(_ item: DriveItem) throws {
        let pending = try rows("SELECT version FROM download_queue WHERE id=?", [.text(item.id.uuidString)]) {
            sqlite3_column_int64($0, 0)
        }
        guard pending.first == item.contentVersion else { throw CancellationError() }
    }

    func completeDownload(_ item: DriveItem) throws {
        try transaction {
            try checkDownload(item)
            try recordDownload(item, afterFetch: true)
            try cancelDownload(item.id)
        }
    }

    public func cancelUpload() throws {
        try run("UPDATE transfer_control SET suspended=1 WHERE EXISTS (SELECT 1 FROM pending WHERE size>=0)")
    }

    public func isUploadSuspended() throws -> Bool {
        try rows("SELECT suspended FROM transfer_control") { sqlite3_column_int($0, 0) != 0 }.first == true
    }

    func resumeUpload() throws {
        try run("UPDATE transfer_control SET suspended=0")
    }

    func backupDue(_ frequency: BackupFrequency) throws -> Bool {
        guard let interval = frequency.interval else { return false }
        return try rows("""
            SELECT 1 FROM transfer_control, drive_state
            WHERE revision > backup_revision AND unixepoch()-backup_time >= ?
            """, [.number(interval)]) { _ in true }.first == true
    }

    func didBackUp(revision: Int64) throws {
        try run("UPDATE transfer_control SET backup_time=unixepoch(),backup_revision=?", [.number(revision)])
    }

    func pending() throws -> Pending? {
        try rows("SELECT payload FROM pending") { try decode(Pending.self, $0, 0) }.first
    }

    public func hasPendingChanges() throws -> Bool {
        try !rows("SELECT 1 FROM pending") { _ in true }.isEmpty
    }

    func hasEncryptedHistory() throws -> Bool {
        try rows("SELECT encrypted_history FROM drive_state") { sqlite3_column_int($0, 0) != 0 }.first ?? false
    }

    func save(_ pending: Pending) throws {
        let size = pending.sourceName == nil ? -1 : pending.items[0].size
        try lock.withLock {
            try run("INSERT OR REPLACE INTO pending VALUES (1, ?, ?)", [.number(size), .bytes(try encoder.encode(pending))])
        }
    }

    func request(_ token: String) throws -> DriveItem? {
        guard let id = try rows("SELECT item_id FROM requests WHERE token = ?", [.text(token)], read: {
            string($0, 0).flatMap(UUID.init(uuidString:))
        }).first ?? nil else { return nil }
        return try item(id)
    }

    private func write(_ item: DriveItem) throws -> Data {
        let data = try encoder.encode(item)
        try run("""
            INSERT INTO items VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET parent=excluded.parent, name_key=excluded.name_key,
                deleted=excluded.deleted, folder=excluded.folder, size=excluded.size, payload=excluded.payload
            """, [.text(item.id.uuidString), .text(item.parent.uuidString), .text(DriveItem.nameKey(item.name)),
                  .number(item.deleted ? 1 : 0), .number(item.isFolder ? 1 : 0), .number(item.size), .bytes(data)])
        try run("DELETE FROM download_queue WHERE id=? AND (version<>? OR ?=1)",
                [.text(item.id.uuidString), .number(item.contentVersion), .number(item.deleted ? 1 : 0)])
        if item.deleted {
            try finishEviction(item.id)
            try run("DELETE FROM requests WHERE item_id=?", [.text(item.id.uuidString)])
            try run("DELETE FROM pins WHERE id=?", [.text(item.id.uuidString)])
        }
        return data
    }

    private func validate(_ item: DriveItem, channel: Int64) throws {
        guard item.id != DriveItem.rootID, item.channel == channel,
              (1..<Int64.max).contains(item.metadataVersion), (1...item.metadataVersion).contains(item.contentVersion),
              item.size >= 0, try DriveItem.checkedName(item.name) == item.name else {
            throw DriveError.inconsistent
        }
        if item.isFolder || item.deleted {
            guard item.chunks.isEmpty, item.sha256 == nil, !item.isFolder || item.size == 0 else {
                throw DriveError.inconsistent
            }
            return
        }
        func validDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard let hash = item.sha256, validDigest(hash) else { throw DriveError.inconsistent }
        var remaining = item.size
        for chunk in item.chunks {
            guard (1...32 * 1024 * 1024).contains(chunk.size), Int64(chunk.size) <= remaining,
                  chunk.message > 0, validDigest(chunk.sha256) else { throw DriveError.inconsistent }
            remaining -= Int64(chunk.size)
        }
        guard remaining == 0 else { throw DriveError.inconsistent }
    }

    private func validateTransition(from previous: DriveItem?, to item: DriveItem) throws {
        guard let previous else {
            guard item.contentVersion == 1, item.metadataVersion == 1, !item.deleted else { throw DriveError.inconsistent }
            return
        }
        guard previous.isFolder == item.isFolder, previous.metadataVersion < Int64.max,
              item.metadataVersion == previous.metadataVersion + 1 else { throw DriveError.inconsistent }
        if item.deleted {
            guard item.contentVersion == previous.contentVersion else { throw DriveError.inconsistent }
        } else if item.contentVersion == previous.contentVersion {
            guard item.chunks == previous.chunks, item.sha256 == previous.sha256,
                  item.size == previous.size, item.encrypted == previous.encrypted else { throw DriveError.inconsistent }
        } else {
            guard !item.isFolder, previous.contentVersion < Int64.max,
                  item.contentVersion == previous.contentVersion + 1 else { throw DriveError.inconsistent }
        }
    }

    private func apply(_ journal: Journal, channel: Int64) throws {
        let head = try head()
        guard journal.format == 1, journal.base == head.revision, journal.previousOperation == head.operation,
              head.channel == nil || head.channel == channel, !journal.items.isEmpty,
              journal.base <= Int64.max - Int64(journal.items.count) else { throw DriveError.inconsistent }
        for (offset, item) in journal.items.enumerated() {
            try validate(item, channel: channel)
            let previous = try self.item(item.id)
            try validateTransition(from: previous, to: item)
            if item.deleted {
                guard previous != nil, try children(of: item.id, after: nil, limit: 1).isEmpty else { throw DriveError.inconsistent }
            } else {
                guard try self.item(item.parent)?.isFolder == true else { throw DriveError.inconsistent }
                var ancestor = item.parent
                var visited: Set<UUID> = [item.id]
                while ancestor != DriveItem.rootID {
                    guard visited.insert(ancestor).inserted, let parent = try self.item(ancestor) else { throw DriveError.inconsistent }
                    ancestor = parent.parent
                }
            }
            let data = try write(item)
            try run("INSERT INTO changes VALUES (?, ?, ?)",
                    [.number(journal.base + Int64(offset) + 1), previous.map { .text($0.parent.uuidString) } ?? .null, .bytes(data)])
        }
        if let requestID = journal.requestID {
            try run("INSERT INTO requests VALUES (?, ?)", [.text(requestID), .text(journal.items[0].id.uuidString)])
        }
        try run("UPDATE drive_state SET revision = ?, operation = ?, channel = ?",
                [.number(journal.lastRevision), .text(journal.operation.uuidString), .number(channel)])
        if journal.items.contains(where: \.encrypted) {
            try execute("UPDATE drive_state SET encrypted_history = 1")
        }
    }

    func commit(_ pending: Pending) throws {
        try transaction {
            guard try self.pending()?.operation == pending.operation else { throw DriveError.inconsistent }
            try apply(pending.journal, channel: pending.channel)
            if pending.sourceName != nil {
                try recordDownload(pending.items[0], afterFetch: false)
            }
            try resumeUpload()
            try run("DELETE FROM pending")
        }
    }

    func snapshot(channel: Int64) throws -> DriveSnapshot {
        try transaction {
            let state = try head()
            guard state.channel == channel else { throw DriveError.inconsistent }
            let items = try rows("SELECT payload FROM items WHERE deleted = 0 ORDER BY id") { try decode(DriveItem.self, $0, 0) }
            let tokens = try rows("SELECT token, item_id FROM requests JOIN items ON item_id = id WHERE deleted = 0") {
                guard let token = string($0, 0), let id = string($0, 1) else { throw DriveError.inconsistent }
                return (token, id)
            }
            return DriveSnapshot(format: 1, id: UUID(), channel: channel, revision: state.revision, operation: state.operation,
                                 encryptedHistory: try hasEncryptedHistory(), items: items,
                                 requests: Dictionary(uniqueKeysWithValues: tokens))
        }
    }

    private func install(_ snapshot: DriveSnapshot, channel: Int64) throws {
        guard snapshot.format == 1, snapshot.channel == channel, snapshot.revision >= 0,
              (snapshot.operation == nil) == (snapshot.revision == 0),
              snapshot.revision >= Int64(snapshot.items.count) else { throw DriveError.inconsistent }
        let branches = Dictionary(grouping: snapshot.items, by: \.parent)
        var queue = branches[DriveItem.rootID] ?? []
        var installed: Set<UUID> = []
        var index = 0
        while index < queue.count {
            let item = queue[index]
            index += 1
            try validate(item, channel: channel)
            guard !item.deleted, installed.insert(item.id).inserted else { throw DriveError.inconsistent }
            _ = try write(item)
            if item.isFolder { queue.append(contentsOf: branches[item.id] ?? []) }
        }
        guard installed.count == snapshot.items.count else { throw DriveError.inconsistent }
        for (token, id) in snapshot.requests {
            guard let uuid = UUID(uuidString: id), installed.contains(uuid) else { throw DriveError.inconsistent }
            try run("INSERT INTO requests VALUES (?, ?)", [.text(token), .text(uuid.uuidString)])
        }
        let encrypted = snapshot.encryptedHistory || snapshot.items.contains(where: \.encrypted)
        try run("UPDATE drive_state SET revision = ?, operation = ?, encrypted_history = ?",
                [.number(snapshot.revision), snapshot.operation.map { .text($0.uuidString) } ?? .null,
                 .number(encrypted ? 1 : 0)])
    }

    func fastForward(_ journals: [Journal], channel: Int64) throws {
        try transaction {
            guard try pending() == nil else { throw DriveError.busy }
            for entry in journals { try apply(entry, channel: channel) }
        }
    }

    func rebuild(_ journals: [Journal], channel: Int64, snapshot: DriveSnapshot? = nil) throws {
        try transaction {
            guard try pending() == nil else { throw DriveError.busy }
            try execute("DELETE FROM finder_events; DELETE FROM changes; DELETE FROM items; DELETE FROM requests")
            try run("UPDATE drive_state SET epoch = ?, revision = 0, operation = NULL, channel = ?, encrypted_history = 0",
                    [.text(UUID().uuidString), .number(channel)])
            if let snapshot { try install(snapshot, channel: channel) }
            for journal in journals { try apply(journal, channel: channel) }
            try execute("""
                DELETE FROM download_queue WHERE id NOT IN (SELECT id FROM items WHERE deleted=0 AND folder=0);
                DELETE FROM downloads WHERE id NOT IN (SELECT id FROM items WHERE deleted=0 AND folder=0);
                DELETE FROM pins WHERE id NOT IN (SELECT id FROM items WHERE deleted=0 AND folder=0);
                """)
        }
    }
}
