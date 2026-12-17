import Foundation
import WebHubIPC
import XCTest
@testable import WebHub

final class HelperLaunchTests: XCTestCase {
    func testEmbeddedHelperResolvesLauncherBundle() {
        let helper = URL(fileURLWithPath: "/Applications/WebHub.app/Contents/Resources/WebHubRunner.app")

        XCTAssertEqual(
            WebHubIPC.embeddedLauncherBundleURL(for: helper)?.path,
            "/Applications/WebHub.app"
        )
    }

    func testUnrelatedBundleDoesNotResolveAsEmbeddedHelper() {
        let helper = URL(fileURLWithPath: "/Users/example/WebHubRunner.app")

        XCTAssertNil(WebHubIPC.embeddedLauncherBundleURL(for: helper))
    }

    func testHelperArgumentsPreserveNameWhenIconIsMissing() {
        let app = WebApp.make(name: "工作台", url: "https://example.com")

        XCTAssertEqual(
            RunnerPackager.helperArguments(for: app, runtimeIconPath: nil),
            [app.id, "", app.name]
        )
        XCTAssertEqual(
            RunnerPackager.helperArguments(for: app, runtimeIconPath: "/tmp/icon.png"),
            [app.id, "/tmp/icon.png", app.name]
        )
    }
}
