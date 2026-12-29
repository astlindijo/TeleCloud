import FileProvider
import Foundation
import UniformTypeIdentifiers

struct LocalDownload: Sendable {
    let id: UUID
    let version: Int64
    let checksum: String
    let touched: Int64
    let retry: Int64
    let failures: Int64
}

public struct EvictionReport: Sendable {
    public internal(set) var removed = 0
    public internal(set) var retained = 0
    var nextAttempt: Int64?

    mutating func wake(at time: Int64) {
        nextAttempt = min(nextAttempt ?? time, time)
    }
}

protocol DownloadCache: Sendable {
    func materialized() async throws -> [UUID: Int64]
    func evict(_ id: UUID) async throws
}

struct FinderCache: DownloadCache {
    private func manager() throws -> NSFileProviderManager {
        let domain = NSFileProviderDomain(identifier: .init("telecloud-storage"), displayName: "TeleCloud")
        guard let manager = NSFileProviderManager(for: domain) else { throw DriveError.unconfigured }
        return manager
    }

    func evict(_ id: UUID) async throws {
        // macOS checks open descriptors, dirty edits and non-evictable status atomically.
        try await manager().evictItem(identifier: .init(rawValue: id.uuidString))
    }

    func materialized() async throws -> [UUID: Int64] {
        let enumerator = try manager().enumeratorForMaterializedItems()
        defer { enumerator.invalidate() }
        var page = NSFileProviderPage(Data())
        var files: [UUID: Int64] = [:]
        while true {
            try Task.checkCancellation()
            let batch = try await withCheckedThrowingContinuation { continuation in
                enumerator.enumerateItems(for: CachePage(continuation), startingAt: page)
            }
            files.merge(batch.files) { _, updated in updated }
            guard let next = batch.next else { return files }
            page = next
        }
    }
}

private final class CachePage: NSObject, NSFileProviderEnumerationObserver {
    typealias Result = (files: [UUID: Int64], next: NSFileProviderPage?)
    private var files: [UUID: Int64] = [:]
    private let continuation: CheckedContinuation<Result, Error>

    init(_ continuation: CheckedContinuation<Result, Error>) {
        self.continuation = continuation
    }

    func didEnumerate(_ items: [any NSFileProviderItemProtocol]) {
        for item in items where item.contentType != .folder {
            if let id = UUID(uuidString: item.itemIdentifier.rawValue) {
                files[id] = max(0, item.documentSize??.int64Value ?? 0)
            }
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        continuation.resume(returning: (files, nextPage))
    }

    func finishEnumeratingWithError(_ error: Error) { continuation.resume(throwing: error) }
}

/// The extension and menu app each coalesce triggers locally. DriveSync serializes
/// both processes and persists deadlines so a later activation can resume the work.
public actor EvictionCoordinator {
    private let sync: DriveSync
    private let cache: any DownloadCache
    private var timer: Task<Void, Never>?
    private var running = false
    private var rescan = false

    init(sync: DriveSync, cache: any DownloadCache) {
        self.sync = sync
        self.cache = cache
    }

    public nonisolated func schedule() {
        Task(priority: .utility) { await self.run() }
    }

    public func removeDownloads() async throws -> EvictionReport {
        let report = try await sync.evict(using: cache, manual: true)
        schedule()
        return report
    }

    public func materializedBytes() async throws -> Int64 {
        try await cache.materialized().values.reduce(0) { sum, size in
            sum + min(Int64.max - sum, max(0, size))
        }
    }

    private func run() async {
        if running {
            rescan = true
            return
        }
        running = true
        defer { running = false }
        timer?.cancel()
        repeat {
            rescan = false
            let wake: Int64?
            do {
                wake = try await sync.evict(using: cache).nextAttempt
            } catch {
                CoreEnvironment.logger.notice("Finder cache check deferred")
                wake = Int64(Date().timeIntervalSince1970) + 60
            }
            if !rescan, let wake {
                let delay = max(1, Double(wake) - Date().timeIntervalSince1970)
                timer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    await self?.run()
                }
            }
        } while rescan
    }
}
