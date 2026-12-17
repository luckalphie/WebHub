import Foundation
import WebKit
import XCTest
@testable import WebHub

@MainActor
final class SharedStorageTests: XCTestCase {
    func testClearingOneSiteKeepsOtherSiteCookies() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        for host in ["one.example.com", "accounts.example.com", "other.example.org"] {
            let cookie = try XCTUnwrap(HTTPCookie(properties: [
                .domain: host,
                .path: "/",
                .name: "test",
                .value: "value",
                .expires: Date().addingTimeInterval(300)
            ]))
            await store.httpCookieStore.setCookie(cookie)
        }
        let initial = await store.httpCookieStore.allCookies()
        XCTAssertEqual(initial.count, 3)

        await withCheckedContinuation { continuation in
            SharedStorage.clearSiteData(for: "one.example.com", in: store) {
                continuation.resume()
            }
        }

        let remaining = await store.httpCookieStore.allCookies()
        XCTAssertEqual(remaining.map(\.domain), ["other.example.org"])
    }
}
