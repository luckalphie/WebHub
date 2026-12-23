import AppKit
import XCTest
@testable import WebHub

final class TabToolTipRetentionTests: XCTestCase {
    func testTabRetainsTooltipOwner() {
        let url = URL(string: "https://example.com")!
        let app = WebApp.make(name: "Test", url: url.absoluteString)
        let controller = SiteWindowController(app: app, url: url)
        let tab = TabItem(title: "Test", url: url)
        weak var weakOwner: TabToolTipOwner?

        autoreleasepool {
            let owner = TabToolTipOwner(controller: controller, tab: tab)
            weakOwner = owner
            tab.tooltipOwner = owner
        }

        XCTAssertNotNil(weakOwner, "NSView.addToolTip does not retain its owner; TabItem must")
    }
}
