#if canImport(XCTest)
import Foundation
import TeleCloudCore
import XCTest

final class MetadataXCTests: XCTestCase {
    func testFreshDatabasePersistsEpochAcrossConnections() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("metadata.sqlite3")
        let first = try MetadataStore(url: url)
        let second = try MetadataStore(url: url)

        XCTAssertEqual(try first.revision(), 0)
        XCTAssertEqual(try first.anchorEpoch(), try second.anchorEpoch())
        XCTAssertEqual(try second.item(DriveItem.rootID), DriveItem.root)
    }
}
#endif
