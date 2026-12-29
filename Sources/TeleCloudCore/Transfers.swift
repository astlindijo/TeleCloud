import Foundation

/// One batch is bounded by the user's transfer setting. Tasks exchange file
/// URLs and message IDs only. The drive actor hashes plaintext in file order.
struct UploadPart: Sendable {
    let index: Int
    let file: URL
    let tag: String
    let checksum: String
    let count: Int
    let ambiguous: Bool
}

enum Transfers {
    static func send(_ parts: [UploadPart], channel: Int64, session: any RemoteSession) async throws -> [DriveChunk] {
        try await withThrowingTaskGroup(of: (Int, DriveChunk).self) { group in
            for part in parts {
                group.addTask {
                    try Task.checkCancellation()
                    let message: Int64
                    if part.ambiguous, let existing = try await session.find(channel: channel, tag: part.tag) {
                        message = existing
                    } else {
                        message = try await session.upload(channel: channel, file: part.file, tag: part.tag)
                    }
                    guard message > 0 else { throw DriveError.integrity }
                    return (part.index, DriveChunk(message: message, size: part.count, sha256: part.checksum))
                }
            }
            var sent = [(Int, DriveChunk)]()
            for try await result in group { sent.append(result) }
            return sent.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    static func fetch(_ indices: Range<Int>, item: DriveItem, work: URL, session: any RemoteSession) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in indices {
                let chunk = item.chunks[index]
                let url = work.appendingPathComponent("part-\(index)")
                group.addTask {
                    try Task.checkCancellation()
                    let size = chunk.size + (item.encrypted ? 28 : 0)
                    try await session.download(channel: item.channel, message: chunk.message, to: url, maximumBytes: Int64(size))
                    guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { throw DriveError.integrity }
                }
            }
            try await group.waitForAll()
        }
    }
}
