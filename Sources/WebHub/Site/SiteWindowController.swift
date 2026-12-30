import AppKit
import WebKit
import ObjectiveC

// MARK: - 站点窗口

final class SiteWindowController: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, NSSearchFieldDelegate, NSTextFieldDelegate {
    private static let maxTabWidth: CGFloat = 150
    private static let defaultWindowSize = NSSize(width: 1360, height: 860)
    private static let defaultWindowMargin: CGFloat = 48

    let appID: String
    var appName: String
    var homeURL: URL
    var siteApp: WebApp
    private lazy var websiteDataStore: WKWebsiteDataStore = {
        let store = SharedStorage.dataStore(for: siteApp)
        SharedStorage.applyProxy(networkProxy, to: store)
        return store
    }()

    var window: NSWindow!
    var isShowingSavePasswordPrompt = false
    private var topBar: NSView!
    private var tabBar: NSView!
    private var tabStack: NSStackView!
    private var tabStackWidth: NSLayoutConstraint!
    var bookmarkIcons: [String: NSImage] = [:]
    var bookmarkIconRequests: Set<String> = []
    var bookmarkIconsInFlight: Set<String> = []
    var bookmarkBar: BookmarkScrollView!
    var bookmarkBarHeight: NSLayoutConstraint!
    var bookmarkStack: NSStackView!
    private var contentHost: NSView!
    var findBar: NSView!
    var findField: NSSearchField!
    var findStatus: NSTextField!
    var findRequestID = UUID()
    private var addressField: NSTextField!
    private var backButton: NSButton!
    private var forwardButton: NSButton!
    private var homeButton: NSButton!
    private var reloadButton: NSButton!
    private var newTabButton: NSButton!

    var tabs: [TabItem] = []
    var activeIndex = 0
    /// 按最近展示顺序记录标签，关闭当前标签时优先回到上一个展示的标签。
    private var tabActivationHistory: [TabItem] = []
    private var running = false
    var changingFullScreen = false
    private var sessionSaveWork: DispatchWorkItem?
    var windowGeometrySaveWork: DispatchWorkItem?
    /// 后台标签闲置 5 分钟后卸载，切回时重新加载。
    private let backgroundTabTimeout: TimeInterval = 5 * 60
    /// 本站点窗口专属菜单，等窗口成为 key 时才挂到全局
    var siteMenu: NSMenu?

    var activeTab: TabItem? {
        guard tabs.indices.contains(activeIndex) else { return nil }
        return tabs[activeIndex]
    }

    init(app: WebApp, url: URL) {
        self.siteApp = app
        self.appID = app.id
        self.appName = app.name
        self.homeURL = url
        super.init()
    }

    // MARK: 单宿主接口
    //
    // 站点窗口现在活在 WebHub 主进程里（Chrome 式），由 SiteWindowManager 统管。
    // 这些是它对外的把手。

    var siteAppID: String { appID }
    var siteAppName: String { appName }
    var hostWindow: NSWindow? { window }
    var networkProxy: NetworkProxyProfile? { NetworkProxyStore.shared.profile }

    func refreshNetworkProxy() {
        SharedStorage.applyProxy(networkProxy, to: websiteDataStore)
    }

    func updateConfiguration(_ app: WebApp) {
        guard app.id == appID else { return }
        appName = app.name
        if let url = URL(string: app.url) { homeURL = url }
        var liveApp = app
        // 已加载的 WebView 无法切换数据仓库，登录隔离变更在下次打开窗口时生效。
        liveApp.isolatedLogin = siteApp.isolatedLogin
        siteApp = liveApp
        if let tab = activeTab { updateWindowTitle(for: tab) }
        buildMenu()
    }

    /// 窗口被关掉时通知 manager（manager 据此让对应的 shim 退出、收起 Dock 图标）
    var onWindowClosed: (() -> Void)?

    /// 从 Dock / 应用中心再次点进来时，把已有窗口提到前面
    func focus() {
        guard let w = window else { return }
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: 生命周期

    func show() {
        buildWindow()
        buildToolbar()
        buildMenu()
        window.makeKeyAndOrderFront(nil)
        running = true
        observeAppState()

        restoreTabs()

        if let runningApp = NSRunningApplication.current as NSRunningApplication? {
            if #available(macOS 14.0, *) {
                runningApp.activate()
            } else {
                runningApp.activate(options: [.activateIgnoringOtherApps])
            }
        }
    }

    private func restoreTabs() {
        guard tabs.isEmpty else { return }
        if let session = AppStore.shared.session(for: appID), !session.urls.isEmpty {
            for (index, u) in session.urls.enumerated() {
                let title = session.titles.flatMap { index < $0.count ? $0[index] : nil }
                let url = URL(string: u) ?? homeURL
                let savedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
                tabs.append(TabItem(title: (savedTitle?.isEmpty == false ? savedTitle : nil) ?? url.host ?? WebHubLanguage.text("Loading…"), url: url))
            }
        }
        if let homeIndex = tabs.firstIndex(where: { isHomeURL($0.url) }) {
            selectTab(homeIndex)
        } else {
            addTab(url: homeURL, activate: true, at: 0)
        }
    }

    private func isHomeURL(_ url: URL) -> Bool {
        guard var candidate = URLComponents(url: url, resolvingAgainstBaseURL: false),
              var home = URLComponents(url: homeURL, resolvingAgainstBaseURL: false) else { return url == homeURL }
        // 根地址导航后通常会补上斜杠，匹配主页时将两种写法视为相同地址。
        if candidate.path.isEmpty { candidate.path = "/" }
        if home.path.isEmpty { home.path = "/" }
        return candidate == home
    }

    /// 当前屏幕的可见区域（扣掉菜单栏与 Dock）
    private func visibleScreenFrame() -> NSRect {
        NSScreen.active?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func buildWindow() {
        let session = AppStore.shared.session(for: appID)
        let savedSize = session?.windowSize?.size
        let savedPosition = WindowPositionPreference.isEnabled ? session?.windowPosition?.point : nil
        let visible = visibleScreenFrame()
        let defaultWidth = min(Self.defaultWindowSize.width,
                               max(760, visible.width - Self.defaultWindowMargin))
        let defaultHeight = min(Self.defaultWindowSize.height,
                                max(480, visible.height - Self.defaultWindowMargin))
        let width = savedSize.map { min(max(760, $0.width), visible.width) }
            ?? min(defaultWidth, visible.width)
        let height = savedSize.map { min(max(480, $0.height), visible.height) }
            ?? min(defaultHeight, visible.height)
        window = SiteWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.tabbingMode = .disallowed
        window.title = appName
        window.isExcludedFromWindowsMenu = true
        // ⚠️ ARC 下必须关掉：默认 true 时窗口 close 后会被系统 release 一次，
        // 而 controller 仍持有 window 引用 → 变成野指针，再访问 isVisible 就 SIGSEGV。
        // 这是「关掉一个站点窗口后偶发崩溃」的根源。
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: min(760, width), height: min(480, height))
        // 位置记忆关闭时居中打开；开启时恢复到当前活动显示器并限制在可见区域。
        let x = min(max(savedPosition?.x ?? visible.midX - width / 2, visible.minX), visible.maxX - width)
        let y = min(max(savedPosition?.y ?? visible.midY - height / 2, visible.minY), visible.maxY - height)
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
        window.delegate = self

        let root = AppearanceBackgroundView(backgroundColor: SiteChromeColors.toolbar)
        window.contentView = root

        // 工具栏（标签栏下面一行）
        let topBar = AppearanceBackgroundView(backgroundColor: SiteChromeColors.toolbar)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)
        self.topBar = topBar

        // 标签栏（最顶）
        tabBar = TitlebarBackgroundView(backgroundColor: SiteChromeColors.titleBar)
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tabBar)

        tabStack = NSStackView()
        tabStack.orientation = .horizontal
        tabStack.spacing = 4
        tabStack.alignment = .centerY
        tabStack.distribution = .fillEqually
        tabStack.translatesAutoresizingMaskIntoConstraints = false
        // 标签变多时允许压缩，绝不让标签栏把窗口往宽撑
        tabStack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        tabStack.setHuggingPriority(.defaultLow, for: .horizontal)
        tabBar.addSubview(tabStack)
        (tabBar as? TitlebarBackgroundView)?.tabStack = tabStack
        tabStackWidth = tabStack.widthAnchor.constraint(equalToConstant: 0)
        tabStackWidth.isActive = true
        newTabButton = toolbarButton("plus", WebHubLanguage.text("New Tab"), #selector(newTab))
        newTabButton.isBordered = false
        tabBar.addSubview(newTabButton)

        bookmarkBar = BookmarkScrollView()
        bookmarkBar.onBookmarkDrop = { [weak self] id, index in
            self?.reorderBookmark(id, to: index)
        }
        bookmarkBar.translatesAutoresizingMaskIntoConstraints = false
        bookmarkBar.hasHorizontalScroller = true
        bookmarkBar.autohidesScrollers = true
        bookmarkBar.drawsBackground = false
        root.addSubview(bookmarkBar)
        bookmarkStack = NSStackView()
        bookmarkStack.orientation = .horizontal
        bookmarkStack.alignment = .centerY
        bookmarkStack.spacing = 6
        bookmarkBar.documentView = bookmarkStack
        bookmarkBarHeight = bookmarkBar.heightAnchor.constraint(equalToConstant: 0)
        refreshBookmarks()

        // 内容区
        contentHost = NSView()
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentHost)

        let findBar = AppearanceBackgroundView(backgroundColor: .controlBackgroundColor)
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        root.addSubview(findBar, positioned: .above, relativeTo: contentHost)
        self.findBar = findBar
        findField = NSSearchField()
        findField.placeholderString = WebHubLanguage.text("Find in Page")
        findField.delegate = self
        findField.sendsSearchStringImmediately = true
        findStatus = NSTextField(labelWithString: "")
        findStatus.textColor = .secondaryLabelColor
        let previous = NSButton(title: "‹", target: self, action: #selector(findPrevious))
        let next = NSButton(title: "›", target: self, action: #selector(findNext))
        let close = NSButton(title: "×", target: self, action: #selector(closeFindBar))
        previous.toolTip = WebHubLanguage.text("Previous Match")
        next.toolTip = WebHubLanguage.text("Next Match")
        close.toolTip = WebHubLanguage.text("Close Find")
        let findStack = NSStackView(views: [findField, findStatus, previous, next, close])
        findStack.orientation = .horizontal
        findStack.alignment = .centerY
        findStack.spacing = 6
        findStack.translatesAutoresizingMaskIntoConstraints = false
        findBar.addSubview(findStack)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: contentHost.topAnchor),
            findBar.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            findStack.leadingAnchor.constraint(equalTo: findBar.leadingAnchor, constant: 8),
            findStack.trailingAnchor.constraint(equalTo: findBar.trailingAnchor, constant: -8),
            findStack.topAnchor.constraint(equalTo: findBar.topAnchor, constant: 6),
            findStack.bottomAnchor.constraint(equalTo: findBar.bottomAnchor, constant: -6),
            findField.widthAnchor.constraint(equalToConstant: 220)
        ])

        NSLayoutConstraint.activate([
            // 标签栏在最顶（让开红绿灯）
            tabBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabBar.topAnchor.constraint(equalTo: root.topAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: 44),

            // 工具栏（后退/前进/主页/刷新 + 地址栏）在标签栏下面
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 42),

            tabStack.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor, constant: 84),
            tabStack.widthAnchor.constraint(lessThanOrEqualTo: tabBar.widthAnchor, constant: -130),
            newTabButton.leadingAnchor.constraint(equalTo: tabStack.trailingAnchor, constant: 4),
            newTabButton.trailingAnchor.constraint(lessThanOrEqualTo: tabBar.trailingAnchor, constant: -6),
            newTabButton.centerYAnchor.constraint(equalTo: tabBar.centerYAnchor),
            tabStack.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),

            bookmarkBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            bookmarkBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            bookmarkBar.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            bookmarkBarHeight,
            contentHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.topAnchor.constraint(equalTo: bookmarkBar.bottomAnchor),
            contentHost.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    private func buildToolbar() {
        guard let topBar = self.topBar else { return }

        backButton = toolbarButton("chevron.left", WebHubLanguage.text("Back"), #selector(goBack))
        forwardButton = toolbarButton("chevron.right", WebHubLanguage.text("Forward"), #selector(goForward))
        homeButton = toolbarButton("house", WebHubLanguage.text("Home"), #selector(goHome))
        reloadButton = toolbarButton("arrow.clockwise", WebHubLanguage.text("Reload"), #selector(reload))

        let buttons = [backButton!, forwardButton!, homeButton!, reloadButton!]
        for b in buttons { topBar.addSubview(b) }

        addressField = CopyableTextField()
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressField.isBezeled = true
        addressField.bezelStyle = .roundedBezel
        addressField.font = NSFont.systemFont(ofSize: 12.5)
        addressField.usesSingleLineMode = true
        addressField.textColor = SiteChromeColors.addressText
        addressField.backgroundColor = SiteChromeColors.address
        addressField.isEditable = true
        addressField.isSelectable = true
        addressField.delegate = self
        addressField.target = self
        addressField.action = #selector(openAddress)
        addressField.focusRingType = .none
        addressField.lineBreakMode = .byTruncatingMiddle
        // 不加这两行，NSTextField 会按 URL 全长索要宽度，把窗口顶得比屏幕还宽
        addressField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addressField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topBar.addSubview(addressField)

        var constraints: [NSLayoutConstraint] = [
            backButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 16),
            backButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor)
        ]
        var prev: NSView = backButton
        for b in buttons.dropFirst() {
            constraints.append(b.leadingAnchor.constraint(equalTo: prev.trailingAnchor, constant: 6))
            constraints.append(b.centerYAnchor.constraint(equalTo: topBar.centerYAnchor))
            prev = b
        }
        constraints += [
            addressField.leadingAnchor.constraint(equalTo: prev.trailingAnchor, constant: 12),
            addressField.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),
            addressField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            addressField.heightAnchor.constraint(equalToConstant: 32)
        ]
        NSLayoutConstraint.activate(constraints)

        updateToolbarState()
    }

    private func toolbarButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton()
        b.translatesAutoresizingMaskIntoConstraints = false
        if #available(macOS 11.0, *) {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        }
        b.imagePosition = .imageOnly
        b.bezelStyle = .texturedRounded
        b.toolTip = tip
        b.target = self
        b.action = action
        b.widthAnchor.constraint(equalToConstant: 32).isActive = true
        return b
    }

    // MARK: 标签管理

    @discardableResult
    func addTab(url: URL, activate: Bool, title: String? = nil, at index: Int? = nil) -> TabItem {
        let savedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tab = TabItem(title: (savedTitle?.isEmpty == false ? savedTitle : nil) ?? url.host ?? WebHubLanguage.text("Loading…"), url: url)
        let insertionIndex = index ?? tabs.count
        if !tabs.isEmpty, insertionIndex <= activeIndex { activeIndex += 1 }
        tabs.insert(tab, at: insertionIndex)
        if activate {
            selectTab(insertionIndex)
        } else {
            rebuildTabBar()
        }
        return tab
    }

    func openBookmarkInCurrentTab(_ url: URL) {
        guard let tab = activeTab else {
            addTab(url: url, activate: true)
            persistSession()
            return
        }
        loadTab(tab).load(URLRequest(url: url))
    }

    func loadTab(_ tab: TabItem, popupConfiguration: WKWebViewConfiguration? = nil) -> WKWebView {
        if let webView = tab.webView { return webView }
        let cfg = popupConfiguration ?? WKWebViewConfiguration()
        if popupConfiguration == nil {
            cfg.websiteDataStore = websiteDataStore
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
            // WebKit 默认关闭网页元素全屏，视频播放器需要开启 Fullscreen API。
            cfg.preferences.isElementFullscreenEnabled = true
            cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        } else {
            // 保留 WebKit 为弹窗提供的关联配置，同时避免标签之间共用消息处理器。
            cfg.userContentController = WKUserContentController()
        }

        // 自动填充脚本
        let host = tab.url.host ?? ""
        cfg.userContentController.addUserScript(AutofillScript.make(host: host))
        cfg.userContentController.addUserScript(WKUserScript(
            source: Self.faviconObserverScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        cfg.userContentController.addUserScript(VideoFullscreenGesture.userScript)
        cfg.userContentController.add(self, contentWorld: .world(name: "WebHub Autofill"), name: "autofill")
        cfg.userContentController.add(self, name: "tab")
        tab.mediaMonitor.install(in: cfg.userContentController)

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = SafariUserAgent.value
        wv.isInspectable = true
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.translatesAutoresizingMaskIntoConstraints = false

        tab.webView = wv
        tab.titleObservation = wv.observe(\.title, options: [.new]) { [weak self, weak tab] webView, _ in
            guard let self = self, let tab = tab,
                  self.tabs.contains(where: { $0 === tab }) else { return }
            let title = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let updated = title, !updated.isEmpty else { return }
            guard tab.title != updated else { return }
            tab.title = updated
            if self.activeTab === tab { self.updateWindowTitle(for: tab) }
            tab.titleButton?.title = updated
            self.persistSession()
        }
        tab.urlObservation = wv.observe(\.url, options: [.new]) { [weak self, weak tab, weak wv] _, _ in
            DispatchQueue.main.async { [weak self, weak tab, weak wv] in
                guard let self = self, let tab = tab, let webView = wv,
                      self.tabs.contains(where: { $0 === tab }), tab.webView === webView,
                      let url = webView.url else { return }
                tab.url = url
                if self.activeTab === tab {
                    self.updateAddress()
                    self.updateToolbarState()
                }
                self.persistSession()
            }
        }

        // 弹窗的原始请求由 WebKit 加载，以保留 window.opener 和表单请求。
        if popupConfiguration == nil { wv.load(URLRequest(url: tab.url)) }
        return wv
    }

    func unloadTab(_ tab: TabItem) {
        tab.unloadWork?.cancel()
        tab.unloadWork = nil
        guard let webView = tab.webView else { return }
        tab.url = webView.url ?? tab.url
        tab.titleObservation?.invalidate()
        tab.titleObservation = nil
        tab.urlObservation?.invalidate()
        tab.urlObservation = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "autofill", contentWorld: .world(name: "WebHub Autofill"))
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "tab")
        tab.mediaMonitor.uninstall(from: webView.configuration.userContentController)
        webView.removeFromSuperview()
        tab.webView = nil
        tab.unloadDeadline = nil
    }

    private func scheduleTabUnload(_ tab: TabItem, retrying: Bool = false) {
        tab.unloadWork?.cancel()
        guard let webView = tab.webView else { return }
        let delay = retrying ? 30 : backgroundTabTimeout
        let deadline = Date().addingTimeInterval(delay)
        tab.unloadDeadline = deadline
        tab.isUnloadDeferred = retrying
        let work = DispatchWorkItem { [weak self, weak tab, weak webView] in
            Task { @MainActor in
                guard let self, let tab, let webView, tab.webView === webView,
                      tab.unloadDeadline == deadline, self.activeTab !== tab else { return }
                let hasActiveMedia = await tab.mediaMonitor.hasActiveMedia(in: webView)
                guard tab.webView === webView, tab.unloadDeadline == deadline, self.activeTab !== tab else { return }
                let hasPopup = tab.popupOpener?.webView != nil || self.tabs.contains { $0.popupOpener === tab }
                if hasActiveMedia || webView.fullscreenState != .notInFullscreen
                    || webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none || hasPopup {
                    self.scheduleTabUnload(tab, retrying: true)
                    return
                }
                self.unloadTab(tab)
                self.persistSession()
            }
        }
        tab.unloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 标签关闭按钮 + 切换
    @objc private func tabClicked(_ sender: NSButton) {
        selectTab(sender.tag)
    }

    @objc private func closeTabClicked(_ sender: NSButton) {
        closeTab(at: sender.tag)
    }

    @objc private func duplicateTabFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let tab = tabs.first(where: { $0.id == id }) else { return }
        duplicateTab(tab)
        persistSession()
    }

    private func duplicateTab(_ source: TabItem) {
        // 切换标签会移除原 WebView，必须先读取检查器的显示状态。
        let inspectorWasVisible = source.webView.map { inspectorIsVisible(for: $0) } ?? false
        let tab = addTab(url: source.webView?.url ?? source.url, activate: true, title: source.title)
        guard inspectorWasVisible, let webView = tab.webView else { return }
        // 等新 WebView 加入窗口后打开检查器，才能正确停靠到窗口。
        DispatchQueue.main.async { [weak self, weak tab, weak webView] in
            guard let self, let tab, let webView, tab.webView === webView,
                  self.activeTab === tab, let inspector = self.inspector(for: webView) else { return }
            let selector = NSSelectorFromString("show")
            guard inspector.responds(to: selector) else { return }
            inspector.perform(selector)
        }
    }

    // WebKit 尚未公开控制本地检查器窗口的 API；运行时检查以兼容系统版本变化。
    private func inspector(for webView: WKWebView) -> NSObject? {
        let selector = NSSelectorFromString("_inspector")
        guard webView.responds(to: selector) else { return nil }
        return webView.perform(selector)?.takeUnretainedValue() as? NSObject
    }

    private func inspectorIsVisible(for webView: WKWebView) -> Bool {
        guard let inspector = inspector(for: webView) else { return false }
        let selector = NSSelectorFromString("isVisible")
        guard inspector.responds(to: selector), let method = class_getInstanceMethod(type(of: inspector), selector) else { return false }
        let implementation = method_getImplementation(method)
        let invoke = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
        return invoke(inspector, selector)
    }

    @objc private func closeTabFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        closeTab(at: index)
    }

    @objc private func closeOtherTabsFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let keptTab = tabs.first(where: { $0.id == id }) else { return }
        let otherTabs = tabs.filter { $0.id != id }
        guard !otherTabs.isEmpty else { return }

        otherTabs.forEach(unloadTab)
        tabs = [keptTab]
        tabActivationHistory = [keptTab]
        activeIndex = 0
        selectTab(0)
        persistSession()
    }

    @objc private func openTabInDefaultBrowser(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let tab = tabs.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.open(tab.webView?.url ?? tab.url)
    }

    private func tabContextMenu(for id: UUID) -> NSMenu {
        let menu = NSMenu()
        let bookmark = NSMenuItem(title: WebHubLanguage.text("Bookmark This Page"), action: #selector(bookmarkTab(_:)), keyEquivalent: "")
        bookmark.target = self
        bookmark.representedObject = id
        menu.addItem(bookmark)
        let duplicate = NSMenuItem(title: WebHubLanguage.text("Duplicate Tab"), action: #selector(duplicateTabFromMenu(_:)), keyEquivalent: "")
        duplicate.target = self
        duplicate.representedObject = id
        menu.addItem(duplicate)
        let openInBrowser = NSMenuItem(title: WebHubLanguage.text("Open in Default Browser"), action: #selector(openTabInDefaultBrowser(_:)), keyEquivalent: "")
        openInBrowser.target = self
        openInBrowser.representedObject = id
        menu.addItem(openInBrowser)
        menu.addItem(NSMenuItem.separator())
        let closeOthers = NSMenuItem(title: WebHubLanguage.text("Close Other Tabs"), action: #selector(closeOtherTabsFromMenu(_:)), keyEquivalent: "")
        closeOthers.target = self
        closeOthers.representedObject = id
        closeOthers.isEnabled = tabs.count > 1
        menu.addItem(closeOthers)
        let close = NSMenuItem(title: WebHubLanguage.text("Close Tab"), action: #selector(closeTabFromMenu(_:)), keyEquivalent: "")
        close.target = self
        close.representedObject = id
        menu.addItem(close)
        return menu
    }

    func selectTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        let previous = activeTab
        let tab = tabs[index]
        if previous !== tab, !findBar.isHidden { clearFindSelection(in: previous?.webView) }
        if let previous, previous !== tab {
            previous.webView?.isHidden = true
            scheduleTabUnload(previous)
        }
        activeIndex = index
        tabActivationHistory.removeAll { $0 === tab }
        tabActivationHistory.insert(tab, at: 0)
        tab.unloadWork?.cancel()
        tab.unloadWork = nil
        tab.unloadDeadline = nil

        let webView = loadTab(tab)
        // 隐藏后台标签，保留 WebView 与窗口的关联，直到标签真正闲置。
        if webView.superview == nil {
            // WebKit 停靠检查器时会调整网页视图的布局；固定四边约束会遮住检查器。
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.frame = contentHost.bounds
            webView.autoresizingMask = [.width, .height]
            contentHost.addSubview(webView)
        }
        webView.isHidden = false

        if !findBar.isHidden { searchPage(backwards: false) }

        rebuildTabBar()
        updateAddress(force: true)
        updateToolbarState()
        updateWindowTitle(for: tab)
        persistSession()
    }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        let selected = activeTab
        let tab = tabs.remove(at: index)
        tabActivationHistory.removeAll { $0 === tab }
        unloadTab(tab)

        // 最后一个标签关掉 = 关窗口；applicationShouldTerminateAfterLastWindowClosed
        // 会让整个进程一起退出，Dock 图标也随之消失
        if tabs.isEmpty {
            clearSession()
            window.performClose(nil)
            if !window.isVisible { return }
            // performClose 被系统拒掉时的兜底，避免留下一个空窗口
            addTab(url: homeURL, activate: true)
            return
        }

        let newIndex: Int
        if selected === tab {
            // 当前标签关闭后，优先回到最近一次展示过且仍存在的标签。
            if let previous = tabActivationHistory.first(where: { previous in
                tabs.contains(where: { $0 === previous })
            }), let previousIndex = tabs.firstIndex(where: { $0 === previous }) {
                newIndex = previousIndex
            } else {
                newIndex = min(index, tabs.count - 1)
            }
        } else {
            // 关闭非当前标签时保持当前展示内容不变。
            newIndex = selected.flatMap { selected in tabs.firstIndex(where: { $0 === selected }) } ?? min(index, tabs.count - 1)
        }
        activeIndex = newIndex
        selectTab(newIndex)
        persistSession()
    }

    /// 标签被关光：下次打开应该回到主页，而不是恢复上一次那批页面
    private func clearSession() {
        let saved = AppStore.shared.session(for: appID)
        AppStore.shared.saveSession(TabSession(urls: [], activeIndex: 0,
                                               windowSize: saved?.windowSize,
                                               windowPosition: saved?.windowPosition), for: appID)
    }

    private func rebuildTabBar() {
        let existing = tabStack.arrangedSubviews.compactMap { $0 as? DraggableTabView }
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.tabID, $0) })
        let currentIDs = Set(tabs.map(\.id))
        for holder in existing where !currentIDs.contains(holder.tabID) {
            holder.equalWidthConstraint?.isActive = false
            tabStack.removeArrangedSubview(holder)
            holder.removeFromSuperview()
        }

        for (i, tab) in tabs.enumerated() {
            if let holder = existingByID[tab.id] {
                if tabStack.arrangedSubviews.firstIndex(of: holder) != i {
                    tabStack.removeArrangedSubview(holder)
                    tabStack.insertArrangedSubview(holder, at: i)
                }
                let menu = tabContextMenu(for: tab.id)
                holder.menu = menu
                for case let button as NSButton in holder.subviews {
                    button.tag = i
                    button.menu = menu
                }
                let selected = i == activeIndex
                holder.backgroundColor = selected ? SiteChromeColors.selectedTab : .clear
                tab.titleButton?.font = NSFont.systemFont(ofSize: 12, weight: selected ? .medium : .regular)
                tab.titleButton?.contentTintColor = selected ? .labelColor : .secondaryLabelColor
                if selected { (tabBar as? TitlebarBackgroundView)?.selectedTab = holder }
                holder.equalWidthConstraint?.isActive = false
                holder.equalWidthConstraint = holder.widthAnchor.constraint(equalTo: tabStack.widthAnchor, multiplier: 1 / CGFloat(tabs.count), constant: -tabStack.spacing * CGFloat(tabs.count - 1) / CGFloat(tabs.count))
                holder.equalWidthConstraint?.isActive = true
                continue
            }
            let holder = DraggableTabView(tabID: tab.id, backgroundColor: i == activeIndex
                ? SiteChromeColors.selectedTab : .clear)
            holder.onActivate = { [weak self] id in
                guard let self, let index = self.tabs.firstIndex(where: { $0.id == id }),
                      index != self.activeIndex else { return }
                self.selectTab(index)
            }
            holder.onDrop = { [weak self] id, index in self?.reorderTab(id, to: index) }
            holder.layer?.cornerRadius = 7
            holder.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            holder.translatesAutoresizingMaskIntoConstraints = false
            holder.menu = tabContextMenu(for: tab.id)

            // 标题和图标按钮之间、标签两侧的留白也要能切换标签。
            let selectionButton = NSButton(title: "", target: self, action: #selector(tabClicked(_:)))
            selectionButton.tag = i
            selectionButton.menu = tabContextMenu(for: tab.id)
            selectionButton.isBordered = false
            selectionButton.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(selectionButton)
            holder.enableDragging(on: selectionButton)

            let faviconButton = NSButton(title: "", target: self, action: #selector(tabClicked(_:)))
            faviconButton.tag = i
            faviconButton.menu = tabContextMenu(for: tab.id)
            faviconButton.isBordered = false
            tab.faviconButton = faviconButton
            updateFaviconButton(for: tab)
            faviconButton.imagePosition = .imageOnly
            faviconButton.imageScaling = .scaleProportionallyDown
            faviconButton.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(faviconButton)
            holder.enableDragging(on: faviconButton)

            let titleBtn = NSButton(title: tab.title, target: self, action: #selector(tabClicked(_:)))
            titleBtn.tag = i
            titleBtn.menu = tabContextMenu(for: tab.id)
            titleBtn.isBordered = false
            titleBtn.alignment = .left
            titleBtn.font = NSFont.systemFont(ofSize: 12, weight: i == activeIndex ? .medium : .regular)
            titleBtn.contentTintColor = i == activeIndex ? .labelColor : .secondaryLabelColor
            titleBtn.lineBreakMode = .byTruncatingTail
            // 标签标题同样要允许压缩，否则标签一多就把窗口撑宽
            titleBtn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleBtn.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(titleBtn)
            tab.titleButton = titleBtn
            holder.enableDragging(on: titleBtn)

            let closeBtn = NSButton(title: "", target: self, action: #selector(closeTabClicked(_:)))
            closeBtn.tag = i
            closeBtn.menu = tabContextMenu(for: tab.id)
            closeBtn.isBordered = false
            if #available(macOS 11.0, *) {
                closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: WebHubLanguage.text("Close Tab"))
            }
            closeBtn.contentTintColor = .tertiaryLabelColor
            closeBtn.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(closeBtn)
            holder.removeAllToolTips()
            let tooltipOwner = TabToolTipOwner(controller: self, tab: tab)
            tab.tooltipOwner = tooltipOwner
            holder.addToolTip(NSRect(x: 0, y: 0, width: Self.maxTabWidth, height: 38), owner: tooltipOwner, userData: nil)

            let preferredTabWidth = holder.widthAnchor.constraint(equalToConstant: Self.maxTabWidth)
            // 空间充足时先扩展标签，窗口变窄或标签过多时再压缩。
            preferredTabWidth.priority = .defaultHigh
            NSLayoutConstraint.activate([
                preferredTabWidth,
                holder.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxTabWidth),
                holder.heightAnchor.constraint(equalToConstant: 38),
                selectionButton.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                selectionButton.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                selectionButton.topAnchor.constraint(equalTo: holder.topAnchor),
                selectionButton.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                faviconButton.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 7),
                faviconButton.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                faviconButton.widthAnchor.constraint(equalToConstant: 20),
                faviconButton.heightAnchor.constraint(equalToConstant: 20),
                titleBtn.leadingAnchor.constraint(equalTo: faviconButton.trailingAnchor, constant: 4),
                titleBtn.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                titleBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -4),
                closeBtn.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -5),
                closeBtn.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                closeBtn.widthAnchor.constraint(equalToConstant: 14)
            ])

            tabStack.insertArrangedSubview(holder, at: i)
            if i == activeIndex { (tabBar as? TitlebarBackgroundView)?.selectedTab = holder }
            // 每个标签平分可用宽度，避免 NSStackView 将内容绘制到自身边界之外。
            holder.equalWidthConstraint = holder.widthAnchor.constraint(equalTo: tabStack.widthAnchor, multiplier: 1 / CGFloat(tabs.count), constant: -tabStack.spacing * CGFloat(tabs.count - 1) / CGFloat(tabs.count))
            holder.equalWidthConstraint?.isActive = true
        }
        tabBar.needsDisplay = true
        updateTabStackWidth()
    }

    private func reorderTab(_ id: UUID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }), index >= 0, index < tabs.count, from != index else { return }
        let selected = activeTab
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: index)
        if let selected, let selectedIndex = tabs.firstIndex(where: { $0 === selected }) { activeIndex = selectedIndex }
        rebuildTabBar()
        persistSession()
    }

    func updateTabStackWidth() {
        guard tabStackWidth != nil, tabBar != nil else { return }
        let available = max(0, tabBar.bounds.width - 130)
        let preferred = CGFloat(tabs.count) * Self.maxTabWidth + CGFloat(max(tabs.count - 1, 0)) * tabStack.spacing
        tabStackWidth.constant = min(available, preferred)
        tabBar.needsDisplay = true
    }

    func tooltipText(for tab: TabItem) -> String {
        var tooltip = tab.title
        if tab.webView != nil, tab !== activeTab, let deadline = tab.unloadDeadline {
            if tab.isUnloadDeferred {
                tooltip += WebHubLanguage.text("\nPage is in use. Unloading deferred.")
            } else {
                let seconds = max(0, Int(ceil(deadline.timeIntervalSinceNow)))
                tooltip += WebHubLanguage.format("\nPage unloads in %@", "\(seconds / 60):\(String(format: "%02d", seconds % 60))")
            }
        }
        return tooltip
    }

    private static let faviconObserverScript = """
    (() => {
      let lastURL = null;
      let scheduled = false;
      const send = () => {
        scheduled = false;
        const links = Array.from(document.querySelectorAll('link[rel]'))
          .filter(link => /(^|\\s)(icon|shortcut icon|apple-touch-icon)(\\s|$)/i.test(link.rel) && link.href);
        const link = links.find(item => /apple-touch-icon/i.test(item.rel)) || links[0];
        const url = link?.href || '';
        if (url !== lastURL && window.webkit?.messageHandlers?.tab) {
          lastURL = url;
          window.webkit.messageHandlers.tab.postMessage({type: 'favicon', url});
        }
      };
      window.__webhubRefreshFavicon = send;
      send();
      const hasLink = node => node.nodeType === Node.ELEMENT_NODE &&
        (node.matches('link[rel]') || node.querySelector('link[rel]'));
      new MutationObserver(records => {
        const changed = records.some(record => record.type === 'attributes'
          ? record.target.matches('link')
          : [...record.addedNodes, ...record.removedNodes].some(hasLink));
        if (changed && !scheduled) {
          scheduled = true;
          setTimeout(send, 0);
        }
      }).observe(document.documentElement, {
        subtree: true, childList: true, attributes: true, attributeFilter: ['rel', 'href']
      });
    })();
    """

    func updateFaviconButton(for tab: TabItem) {
        tab.faviconButton?.image = tab.favicon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: WebHubLanguage.text("Website"))
    }

    func updateFavicon(for webView: WKWebView, url: String) {
        guard let tab = tabs.first(where: { $0.webView === webView }) else { return }
        if url.isEmpty {
            tab.faviconRequestID = UUID()
            tab.faviconURL = nil
            tab.favicon = nil
            updateFaviconButton(for: tab)
            return
        }
        guard tab.faviconURL != url,
              let iconURL = URL(string: url),
              ["http", "https"].contains(iconURL.scheme?.lowercased() ?? "") else { return }
        let requestedURL = iconURL.absoluteString
        let pageURL = webView.url?.absoluteString
        tab.faviconURL = requestedURL
        let requestID = UUID()
        tab.faviconRequestID = requestID
        IconFetcher.fetchTabIcon(from: requestedURL, proxy: networkProxy) { [weak self, weak tab, weak webView] png in
            guard let self = self, let tab = tab, let webView = webView,
                  self.tabs.contains(where: { $0 === tab }), tab.webView === webView,
                  tab.faviconRequestID == requestID else { return }
            tab.favicon = png.flatMap(NSImage.init(data:))
            self.updateFaviconButton(for: tab)
            if let png = png, let pageURL = pageURL, webView.url?.absoluteString == pageURL {
                self.updateBookmarkIcon(png, for: pageURL)
            }
        }
    }

    func updateAddress(force: Bool = false) {
        if !force, addressField.currentEditor() != nil { return }
        guard let tab = activeTab else { return }
        let address = tab.webView?.url?.absoluteString ?? tab.url.absoluteString
        addressField.stringValue = address == "about:blank" ? "" : address
    }

    func updateWindowTitle(for tab: TabItem) {
        window.title = "\(appName) - \(tab.title)"
    }

    func updateToolbarState() {
        let wv = activeTab?.webView
        backButton?.isEnabled = wv?.canGoBack ?? false
        forwardButton?.isEnabled = wv?.canGoForward ?? false
    }

    func persistSession() {
        sessionSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveSessionImmediately() }
        sessionSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func saveSessionImmediately() {
        sessionSaveWork?.cancel()
        sessionSaveWork = nil
        let urls = tabs.map { $0.webView?.url?.absoluteString ?? $0.url.absoluteString }
        guard !urls.isEmpty else { return }
        let saved = AppStore.shared.session(for: appID)
        AppStore.shared.saveSession(TabSession(urls: urls, activeIndex: activeIndex, titles: tabs.map(\.title),
                                               windowSize: saved?.windowSize,
                                               windowPosition: saved?.windowPosition), for: appID)
    }

    // MARK: 动作

    @objc func goBack() { activeTab?.webView?.goBack() }
    @objc func goForward() { activeTab?.webView?.goForward() }
    @objc func goHome() { activeTab?.webView?.load(URLRequest(url: homeURL)) }
    @objc func reload() {
        guard let wv = activeTab?.webView else { return }
        if wv.url == nil { wv.load(URLRequest(url: homeURL)) } else { wv.reload() }
    }

    @objc func newTab() {
        addTab(url: URL(string: "about:blank")!, activate: true, title: WebHubLanguage.text("New Tab"))
        persistSession()
        window.makeFirstResponder(addressField)
    }

    @objc func openAddress() {
        let text = addressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let address = text.contains("://") ? text : "https://\(text)"
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"), url.host?.isEmpty == false else { NSSound.beep(); return }
        activeTab?.webView?.load(URLRequest(url: url))
        window.makeFirstResponder(activeTab?.webView)
    }

    @objc func focusAddress() {
        window.makeFirstResponder(addressField)
        addressField.selectText(nil)
    }

    @objc func closeCurrentTab() {
        closeTab(at: activeIndex)
    }

    // MARK: 站点级「退出 / 隐藏 / 关于」
    //
    // 单宿主下这些动作只影响当前站点窗口：关掉它 = 该站点的 shim 退出、
    // Dock 图标消失，其他站点窗口与 WebHub 主进程完全不受影响。
    // 要退出整个 WebHub（连带所有站点），只有在应用中心窗口里 Cmd+Q。

    @objc func closeSite() {
        guard let w = window else { return }
        w.performClose(nil)
    }

    @objc func hideSite() {
        window?.orderOut(nil)
    }

    @objc func aboutSite() {
        let alert = NSAlert()
        alert.messageText = appName
        alert.informativeText = homeURL.absoluteString
        alert.addButton(withTitle: WebHubLanguage.text("OK"))
        alert.runModal()
    }

    private func observeAppState() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillTerminate),
            name: NSApplication.willTerminateNotification, object: nil)
    }

    @objc private func appWillTerminate() {
        persistWindowGeometry()
        saveSessionImmediately()
    }

    func persistWindowGeometry() {
        windowGeometrySaveWork?.cancel()
        windowGeometrySaveWork = nil
        guard let window = window, !changingFullScreen, !window.styleMask.contains(.fullScreen) else { return }
        let frame = window.frame
        guard frame.width > 0, frame.height > 0 else { return }
        AppStore.shared.saveSiteWindowGeometry(
            size: frame.size,
            position: WindowPositionPreference.isEnabled ? frame.origin : nil,
            for: appID
        )
    }

    func scheduleWindowGeometrySave() {
        windowGeometrySaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistWindowGeometry() }
        windowGeometrySaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: 菜单

    private func buildMenu() {
        let mainMenu = buildSiteMenu()

        // 单宿主下所有站点窗口共享同一个 NSApplication：
        // 不能在这里直接抢全局 mainMenu，否则后开的站点会把前面的菜单顶掉。
        // 改为记下来，等本窗口成为 key window 时再切换（见 windowDidBecomeKey）。
        siteMenu = mainMenu
        if window?.isKeyWindow == true {
            WindowHelpMenus.shared.activate(mainMenu)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === findField else { return }
        searchPage(backwards: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === addressField, commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            updateAddress(force: true)
            window.makeFirstResponder(activeTab?.webView)
            return true
        }
        guard control === findField else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { closeFindBar(); return true }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { findPrevious() } else { findNext() }
            return true
        }
        return false
    }
}
