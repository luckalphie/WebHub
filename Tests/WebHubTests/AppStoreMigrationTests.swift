import Foundation
import XCTest
@testable import WebHub

final class AppStoreMigrationTests: XCTestCase {
    func testHasLegacyEntryFindsOnlyMatchingSite() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebHubMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("bookmarks.json")
        let payload = ["site-a": [["id": UUID().uuidString]]]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)

        XCTAssertTrue(AppStore.hasLegacyEntry(for: "site-a", files: [file]))
        XCTAssertFalse(AppStore.hasLegacyEntry(for: "site-b", files: [file]))
    }

    func testHasLegacyEntryIgnoresInvalidFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebHubMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("bookmarks.json")
        try Data("not json".utf8).write(to: file)

        XCTAssertFalse(AppStore.hasLegacyEntry(for: "site-a", files: [file]))
    }
}
