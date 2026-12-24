import AppKit

extension SiteWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        windowSizeSaveWork?.cancel()
        persistWindowSize()
        saveSessionImmediately()
        NotificationCenter.default.removeObserver(self)
        for tab in tabs { unloadTab(tab) }
        tabs.removeAll()
        // 单宿主：窗口没了就告诉 manager，让它收掉本站点的 shim 与 Dock 图标
        onWindowClosed?()
    }

    /// 单宿主下菜单是全局的，谁成为 key window 谁切自己那份
    func windowDidBecomeKey(_ notification: Notification) {
        if let m = siteMenu, NSApplication.shared.mainMenu !== m {
            WindowHelpMenus.shared.activate(m)
        }
    }

    func windowDidResize(_ notification: Notification) {
        updateTabStackWidth()
        guard !changingFullScreen, !window.styleMask.contains(.fullScreen) else { return }
        scheduleWindowSizeSave()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        persistWindowSize()
        changingFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        changingFullScreen = false
        persistWindowSize()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        changingFullScreen = false
        persistWindowSize()
    }

}
