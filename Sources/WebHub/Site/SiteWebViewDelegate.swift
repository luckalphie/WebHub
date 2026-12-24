import AppKit
import WebKit

extension SiteWindowController {
    // MARK: WKNavigationDelegate

    private var supportedDomains: [String] {
        let configured = AppStore.shared.apps.first(where: { $0.id == appID }) ?? siteApp
        return configured.supportedDomains ?? []
    }

    /// 该用默认浏览器打开的地址；nil 表示留在窗口内
    private func externalDestination(for url: URL, unwrapRedirects: Bool = true) -> URL? {
        SiteNavigationPolicy.externalDestination(
            for: url,
            homeHost: homeURL.host ?? "",
            supportedDomains: supportedDomains,
            unwrapRedirects: unwrapRedirects
        )
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload,
           let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme == "blob" || WKWebView.handlesURLScheme(scheme) {
            decisionHandler(.download)
            return
        }
        // 只拦「用户真的要去别处」的情况：点击链接，或者要开新窗口。
        // 自动重定向（SSO 回调、登录跳转）不拦 —— 否则会在浏览器里莫名蹦出页面。
        let isUserClick = navigationAction.navigationType == .linkActivated
        let wantsNewWindow = navigationAction.targetFrame == nil
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        let isWebLink = scheme == "http" || scheme == "https"
        let isExternalClick = isUserClick && (navigationAction.targetFrame?.isMainFrame == true || !isWebLink)

        if isExternalClick || wantsNewWindow,
           let url = navigationAction.request.url,
           let destination = externalDestination(for: url, unwrapRedirects: isUserClick) {
            // 中转链接直接开真实地址，别让浏览器停在包装页上
            NSWorkspace.shared.open(destination)
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let response = navigationResponse.response as? HTTPURLResponse
        let disposition = response?.value(forHTTPHeaderField: "Content-Disposition")?
            .split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased()
        let isDownload = disposition == "attachment" || (navigationResponse.isForMainFrame && !navigationResponse.canShowMIMEType)
        decisionHandler(isDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        SiteDownloads.shared.start(download, in: window)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        SiteDownloads.shared.start(download, in: window)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        updateToolbarState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let tab = tabs.first(where: { $0.webView === webView }) {
            tab.favicon = nil
            tab.faviconURL = nil
            tab.faviconRequestID = UUID()
            updateFaviconButton(for: tab)
        }
        updateToolbarState()
        updateAddress()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateToolbarState()
        updateAddress()

        if !findBar.isHidden, activeTab?.webView === webView { searchPage(backwards: false) }

        guard let tab = tabs.first(where: { $0.webView === webView }) else { return }
        if let host = webView.url?.host {
            tab.title = webView.title?.isEmpty == false ? webView.title! : host
        }
        if tabs.indices.contains(activeIndex), tabs[activeIndex].webView === webView {
            updateWindowTitle(for: tab)
        }
        webView.evaluateJavaScript("window.__webhubRefreshFavicon?.()", completionHandler: nil)
        tab.titleButton?.title = tab.title
        persistSession()
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        updateAddress()
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let url = navigationAction.request.url ?? URL(string: "about:blank")!
        if let destination = externalDestination(for: url, unwrapRedirects: navigationAction.navigationType == .linkActivated) {
            NSWorkspace.shared.open(destination)
            return nil
        }

        let tab = addTab(url: url, activate: false)
        // 脚本弹窗可能要在登录后通知父页面，关联仍存在时不要卸载其中之一。
        if navigationAction.navigationType == .other || navigationAction.navigationType == .formSubmitted {
            tab.popupOpener = tabs.first { $0.webView === webView }
        }
        let popup = loadTab(tab, popupConfiguration: configuration)
        selectTab(tabs.count - 1)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let index = tabs.firstIndex(where: { $0.webView === webView }) else { return }
        closeTab(at: index)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        guard ns.code != NSURLErrorCancelled else { return }
        if ns.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            NSLog("ATS blocked: %@", webView.url?.absoluteString ?? "")
        }
    }

    // 支持文件上传
    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        guard let window = window else {
            completionHandler(nil)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.resolvesAliases = true
        panel.prompt = WebHubLanguage.text("Choose")
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    private func scriptDialog(_ message: String, from frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        let origin = frame.securityOrigin
        let source = origin.host.isEmpty ? appName : origin.host
        alert.messageText = WebHubLanguage.format("Message from %@", source)
        alert.informativeText = message
        alert.addButton(withTitle: WebHubLanguage.text("OK"))
        return alert
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let window else { completionHandler(); return }
        scriptDialog(message, from: frame).beginSheetModal(for: webView.window ?? window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let window else { completionHandler(false); return }
        let alert = scriptDialog(message, from: frame)
        alert.addButton(withTitle: WebHubLanguage.text("Cancel"))
        alert.beginSheetModal(for: webView.window ?? window) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let window else { completionHandler(nil); return }
        let alert = scriptDialog(prompt, from: frame)
        alert.addButton(withTitle: WebHubLanguage.text("Cancel"))
        let input = NSTextField(string: defaultText ?? "")
        input.frame = NSRect(x: 0, y: 0, width: 260, height: input.intrinsicContentSize.height)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: webView.window ?? window) { response in
            completionHandler(response == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    // MARK: 消息

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "tab",
           message.frameInfo.isMainFrame,
           let body = message.body as? [String: Any],
           body["type"] as? String == "favicon",
           let url = body["url"] as? String,
           let webView = message.webView {
            updateFavicon(for: webView, url: url)
            return
        }
        guard message.name == "autofill",
              message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String,
              let senderWebView = message.webView,
              tabs.contains(where: { $0.webView === senderWebView }) else { return }

        let host = message.frameInfo.securityOrigin.host.lowercased()
        guard !host.isEmpty, senderWebView.url?.host?.lowercased() == host else { return }
        let store = CredentialStore.shared

        switch type {
        case "requestCredential":
            // 页面找到了登录框 → 用已保存的凭据自动填充
            guard let found = store.find(forHost: host, appID: siteApp.usesIsolatedLogin ? appID : nil) else { return }
            let user = AutofillScript.jsLiteral(found.credential.username)
            let pass = AutofillScript.jsLiteral(found.credential.password)
            senderWebView.evaluateJavaScript(
                "window.__webhubFill(\(user), \(pass))", in: message.frameInfo,
                in: .world(name: "WebHub Autofill"), completionHandler: nil)

        case "saveCredential":
            guard let window, !isShowingSavePasswordPrompt,
                  let username = body["username"] as? String,
                  let password = body["password"] as? String,
                  !username.isEmpty, !password.isEmpty else { return }
            let scope = siteApp.usesIsolatedLogin ? appID : nil
            if let existing = store.load(host: host, appID: scope), existing.username == username, existing.password == password { return }
            let alert = NSAlert()
            alert.messageText = WebHubLanguage.text("Save password?")
            alert.informativeText = host
            alert.addButton(withTitle: WebHubLanguage.text("Save"))
            alert.addButton(withTitle: WebHubLanguage.text("Cancel"))
            isShowingSavePasswordPrompt = true
            alert.beginSheetModal(for: window) { [weak self] response in
                defer { self?.isShowingSavePasswordPrompt = false }
                guard response == .alertFirstButtonReturn else { return }
                if !store.save(host: host, username: username, password: password, appID: scope) {
                    NSLog("WebHub: Failed to save credential for %@", host)
                }
            }

        default:
            break
        }
    }
}
