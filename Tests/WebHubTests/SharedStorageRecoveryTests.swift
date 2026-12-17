import Foundation
import XCTest
@testable import WebHub

final class SharedStorageRecoveryTests: XCTestCase {
    func testRecoveryIgnoresIsolatedProfiles() {
        let shared = UUID()
        let isolated = UUID()

        XCTAssertEqual(
            SharedStorage.recoveredSharedIdentifier(from: [shared, isolated], excluding: [isolated]),
            shared
        )
    }

    func testRecoveryRequiresUniqueSharedProfile() {
        let isolated = UUID()

        XCTAssertNil(SharedStorage.recoveredSharedIdentifier(
            from: [UUID(), UUID(), isolated],
            excluding: [isolated]
        ))
    }

    func testIsolatedStoreIdentifierIsStableForImportedIDs() throws {
        let first = try XCTUnwrap(SharedStorage.websiteStoreIdentifier(for: "legacy:workspace"))
        let second = try XCTUnwrap(SharedStorage.websiteStoreIdentifier(for: "legacy:workspace"))
        let other = try XCTUnwrap(SharedStorage.websiteStoreIdentifier(for: "legacy:other"))

        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(first.uuidString.count, 36)
    }

    func testUUIDAppIDKeepsExistingStoreIdentifier() {
        let id = UUID()

        XCTAssertEqual(SharedStorage.websiteStoreIdentifier(for: id.uuidString), id)
    }
}
