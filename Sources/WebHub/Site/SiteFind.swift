import AppKit
import WebKit

extension SiteWindowController {
    @objc func showFindBar() {
        findBar.isHidden = false
        window.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    @objc func closeFindBar() {
        findRequestID = UUID()
        clearFindSelection(in: activeTab?.webView)
        findBar.isHidden = true
        findStatus.stringValue = ""
        window.makeFirstResponder(activeTab?.webView)
    }

    @objc func findNext() {
        if findBar.isHidden { showFindBar() }
        searchPage(backwards: false)
    }

    @objc func findPrevious() {
        if findBar.isHidden { showFindBar() }
        searchPage(backwards: true)
    }

    func searchPage(backwards: Bool) {
        let request = UUID()
        findRequestID = request
        guard let webView = activeTab?.webView, !findField.stringValue.isEmpty else {
            findStatus.stringValue = ""
            clearFindSelection(in: activeTab?.webView)
            return
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        webView.find(findField.stringValue, configuration: config) { [weak self, weak webView] result in
            guard let self, let webView else { return }
            if self.findBar.isHidden || self.activeTab?.webView !== webView {
                self.clearFindSelection(in: webView)
                return
            }
            guard self.findRequestID == request else { return }
            self.findStatus.stringValue = result.matchFound ? "" : WebHubLanguage.text("No Matches")
        }
    }

    func clearFindSelection(in webView: WKWebView?) {
        guard let webView else { return }
        let selector = NSSelectorFromString("_hideFindUI")
        if webView.responds(to: selector) { webView.perform(selector) }
    }
}
