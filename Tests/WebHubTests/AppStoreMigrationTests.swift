import Foundation
import XCTest
@testable import WebHub

final class AppStoreMigrationTests: XCTestCase {
    func testLauncherWindowSizeDecodesLegacyFrameWithoutKeepingPosition() throws {
        let legacy = #"{"x":780,"y":361,"width":1000,"height":750}"#
        let decoded = try JSONDecoder().decode(SavedWindowSize.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.size, NSSize(width: 1000, height: 750))
    }

    func testSiteSessionDecodesLegacyWindowFrameAsSizeOnly() throws {
        let legacy = #"{"urls":["https://example.com"],"activeIndex":0,"windowFrame":{"x":-1000,"y":300,"width":1100,"height":800}}"#
        let session = try JSONDecoder().decode(TabSession.self, from: Data(legacy.utf8))
        XCTAssertEqual(session.windowSize?.size, NSSize(width: 1100, height: 800))
    }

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
