import Foundation
import XCTest
@testable import WebHub

final class SiteNavigationPolicyTests: XCTestCase {
    func testSupportedDomainKeepsSubdomainsInsideSite() throws {
        let target = try XCTUnwrap(URL(string: "https://mail.example.com/inbox"))

        XCTAssertNil(SiteNavigationPolicy.externalDestination(
            for: target,
            homeHost: "example.com",
            supportedDomains: ["example.com"]
        ))
    }

    func testWildcardKeepsAllHTTPHostsInsideSite() throws {
        let target = try XCTUnwrap(URL(string: "https://anything.test/path"))

        XCTAssertNil(SiteNavigationPolicy.externalDestination(
            for: target,
            homeHost: "example.com",
            supportedDomains: ["*"]
        ))
    }

    func testUnwrapsRedirectWrapperBeforeExternalDecision() throws {
        let inner = "https://real.example.org/page"
        let encoded = inner.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? inner
        let target = try XCTUnwrap(URL(string: "https://docs.example.com/link?url=\(encoded)"))

        XCTAssertEqual(
            SiteNavigationPolicy.externalDestination(
                for: target,
                homeHost: "docs.example.com",
                supportedDomains: []
            )?.absoluteString,
            inner
        )
    }

    func testExternalProtocolAlwaysGoesOutside() throws {
        let target = try XCTUnwrap(URL(string: "mailto:someone@example.com"))

        XCTAssertEqual(
            SiteNavigationPolicy.externalDestination(
                for: target,
                homeHost: "example.com",
                supportedDomains: ["*"]
            ),
            target
        )
    }
}
