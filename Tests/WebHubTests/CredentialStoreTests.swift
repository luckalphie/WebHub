import XCTest
@testable import WebHub

final class CredentialStoreTests: XCTestCase {
    func testRegistrableDomainKeepsIPv4Address() {
        XCTAssertEqual(CredentialStore.registrableDomain("127.0.0.1"), "127.0.0.1")
    }

    func testRegistrableDomainKeepsIPv6Address() {
        XCTAssertEqual(CredentialStore.registrableDomain("[::1]"), "::1")
    }

    func testRegistrableDomainStillUsesPublicSuffix() {
        XCTAssertEqual(
            CredentialStore.registrableDomain("login.example.com.cn"),
            "example.com.cn"
        )
    }
}
