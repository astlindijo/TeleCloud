import Foundation
import Testing
@testable import TeleCloudCore

private actor FolderDestination {
    private(set) var uploads: [String: Data] = [:]
    private var loseReply = false

    func interruptNextReply() { loseReply = true }

    func send(_ file: URL, _ tag: String) throws -> Int64 {
        uploads[tag] = try Data(contentsOf: file)
        if loseReply {
            loseReply = false
            throw TestFailure.interrupted
        }
        return 1
    }

    func find(_ tag: String) -> Int64? { uploads[tag] == nil ? nil : 1 }

    enum TestFailure: Error { case interrupted }
}

@Test func folderUploadsWaitForStableFilesAndRecoverWithoutDuplicates() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("folder-upload-test-\(UUID())")
    let folder = root.appendingPathComponent("inbox")
    let database = root.appendingPathComponent("state")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = folder.appendingPathComponent("Report.txt")
    let original = Data("first".utf8)
    let final = Data("complete contents".utf8)
    try original.write(to: file)
    try fm.createSymbolicLink(at: folder.appendingPathComponent("Link.txt"), withDestinationURL: file)
    try original.write(to: folder.appendingPathComponent(".private"))
    let destination = FolderDestination()
    let first = FolderUploads(folder: folder, state: database, channel: -1001)

    let scan: (FolderUploads) async throws -> FolderUploads.Report = { uploader in
        try await uploader.scan(send: { try await destination.send($0, $1) }, find: { await destination.find($0) })
    }
    #expect(try await scan(first).waiting == 1)
    try final.write(to: file)
    #expect(try await scan(first).waiting == 1)
    await destination.interruptNextReply()
    await #expect(throws: FolderDestination.TestFailure.interrupted) { try await scan(first) }
    #expect(await destination.uploads.count == 1)
    let restarted = FolderUploads(folder: folder, state: database, channel: -1001)
    #expect(try await scan(restarted).waiting == 1)
    #expect(try await scan(restarted).uploaded == ["Report.txt"])
    #expect(try await scan(restarted).uploaded.isEmpty)
    #expect(await destination.uploads.count == 1)
    #expect(await destination.uploads.values.first == final)
    #expect(try Data(contentsOf: file) == final)
}
