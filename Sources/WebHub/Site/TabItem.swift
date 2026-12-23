import AppKit
import WebKit

final class TabItem {
    let id = UUID()
    var webView: WKWebView?
    var title: String
    var url: URL
    var favicon: NSImage?
    var faviconURL: String?
    var faviconRequestID = UUID()
    weak var faviconButton: NSButton?
    weak var titleButton: NSButton?
    var titleObservation: NSKeyValueObservation?
    var urlObservation: NSKeyValueObservation?
    var unloadWork: DispatchWorkItem?
    var unloadDeadline: Date?
    var isUnloadDeferred = false
    let mediaMonitor = TabMediaMonitor()
    weak var popupOpener: TabItem?
    // NSView.addToolTip 不持有 owner；必须是强引用，否则悬停时 NSToolTipManager 会访问已释放的 owner。
    var tooltipOwner: TabToolTipOwner?

    init(title: String, url: URL) {
        self.title = title
        self.url = url
    }
}
