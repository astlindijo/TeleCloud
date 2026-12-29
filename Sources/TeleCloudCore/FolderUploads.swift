import CryptoKit
import Darwin
import Foundation
import TelegramKit

public actor FolderUploads {
    public struct Report: Sendable {
        public var uploaded: [String] = []
        public var waiting = 0
        public var skipped = 0
    }

    private struct Stamp: Equatable, Codable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private struct Entry: Codable {
        let id: UUID
        let digest: Data
        var stamp: Stamp
        var message: Int64?
    }

    private static let maximumBytes: Int64 = 2_000_000_000
    private let folder: URL
    private let state: URL
    private let channel: Int64
    private var observed: [String: Stamp] = [:]

    public init(folder: URL, state: URL, channel: Int64) {
        self.folder = folder
        self.state = state
        self.channel = channel
    }

    public func scan(session: TelegramSession) async throws -> Report {
        try await scan(send: { file, tag in
            _ = try await session.privateChannel(id: self.channel)
            return try await session.upload(channel: self.channel, file: file, tag: tag)
        }, find: { tag in
            try await session.find(channel: self.channel, tag: tag)
        })
    }

    func scan(send: @Sendable (URL, String) async throws -> Int64,
              find: @Sendable (String) async throws -> Int64?) async throws -> Report {
        let fm = FileManager.default
        try fm.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(state.appendingPathComponent("folder.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DriveError.busy }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw DriveError.busy }
        let identity = Data("\(channel)\n\(folder.standardizedFileURL.path)".utf8)
        let name = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let index = state.appendingPathComponent(name + ".json")
        var entries: [String: Entry] = [:]
        if fm.fileExists(atPath: index.path) {
            entries = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: index))
        }

        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles])
        let previous = observed
        observed = [:]
        var report = Report()
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let filename = file.lastPathComponent
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let stamp = Stamp(info)
            guard stamp.size > 0, stamp.size <= Self.maximumBytes else { report.skipped += 1; continue }
            observed[filename] = stamp
            if let entry = entries[filename], entry.stamp == stamp, entry.message != nil { continue }
            guard previous[filename] == stamp else { report.waiting += 1; continue }

            let work = fm.temporaryDirectory.appendingPathComponent("TeleCloud-folder-upload-\(UUID())", isDirectory: true)
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: work) }
            let copy = work.appendingPathComponent(filename)
            guard let hash = try stage(file, to: copy, matching: stamp) else { report.waiting += 1; continue }
            let old = entries[filename]
            var entry = old.flatMap { $0.digest == hash ? $0 : nil }
                ?? Entry(id: UUID(), digest: hash, stamp: stamp)
            entry.stamp = stamp
            let tag = "telecloud-folder-v1:\(entry.id.uuidString)"
            if entry.message == nil {
                entries[filename] = entry
                try JSONEncoder().encode(entries).write(to: index, options: .atomic)
                if old?.id == entry.id { entry.message = try await find(tag) }
                if entry.message == nil {
                    try Task.checkCancellation()
                    entry.message = try await send(copy, tag)
                }
                guard let message = entry.message, message > 0 else { throw DriveError.integrity }
                report.uploaded.append(filename)
            }
            entries[filename] = entry
            try JSONEncoder().encode(entries).write(to: index, options: .atomic)
        }
        return report
    }

    private func stage(_ file: URL, to copy: URL, matching stamp: Stamp) throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_mode & S_IFMT == S_IFREG, Stamp(current) == stamp else { return nil }
        let outFD = open(copy.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        defer { try? output.close() }
        var hash = SHA256()
        var bytes: Int64 = 0
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            bytes += Int64(data.count)
            guard bytes <= stamp.size else { return nil }
            hash.update(data: data)
            try output.write(contentsOf: data)
        }
        guard fstat(fd, &current) == 0, Stamp(current) == stamp, bytes == stamp.size,
              lstat(file.path, &current) == 0, Stamp(current) == stamp else { return nil }
        try output.close()
        return Data(hash.finalize())
    }
}
