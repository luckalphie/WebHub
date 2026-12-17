import Foundation
import XCTest
@testable import WebHub

final class IconFetcherTests: XCTestCase {
    func testFallbackIconURLsPreservePort() throws {
        let base = try XCTUnwrap(URL(string: "https://example.test:8443/path"))
        let candidates = IconFetcher.iconCandidates(html: nil, base: base)

        XCTAssertEqual(candidates.map(\.port), [8443, 8443, 8443, 8443])
        XCTAssertEqual(candidates.map(\.path), ["/apple-touch-icon.png", "/apple-touch-icon-precomposed.png", "/favicon.ico", "/favicon.png"])
    }

    func testDeclaredRelativeIconIsResolvedAgainstPageURL() throws {
        let base = try XCTUnwrap(URL(string: "https://example.test:8443/path/"))
        let candidates = IconFetcher.iconCandidates(html: "<link rel=\"shortcut icon\" href=\"icon.png\">", base: base)

        XCTAssertEqual(candidates.first?.absoluteString, "https://example.test:8443/path/icon.png")
    }
}
